#!/usr/bin/env bash
# Copyright (c) 2026 Axelspire Inc. All rights reserved.
# Proprietary. Unauthorized use prohibited. support3am@axelspire.com
#
# Fleet cutover helper for per-customer region-deny SCPs.
#
# Pass A 0.2.41+ creates 3am-region-deny-<customer-id> and never rewrites the
# legacy shared name 3am-region-deny (historically p-0n0msfyr on the shared
# 3AM / Workloads OUs). Existing accounts that predate that change still
# inherit the shared policy until operators attach a per-customer SCP and
# then detach (and later delete) the legacy one.
#
# Run from the Org management account. This script never deletes the legacy
# policy unless you pass an explicit confirm flag after status shows zero
# remaining attachments.
#
# Usage:
#   ./migrate-region-deny-scp.sh status
#   ./migrate-region-deny-scp.sh attach \
#     --customer-id 3am-demo --account-id 085068687349 \
#     --allowed-regions eu-west-1,us-east-1
#   ./migrate-region-deny-scp.sh detach-legacy --i-confirm-detach-legacy
#   ./migrate-region-deny-scp.sh delete-legacy --i-confirm-delete-legacy

set -Eeuo pipefail

_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bootstrap-region-scp.inc.sh
source "${_script_dir}/bootstrap-region-scp.inc.sh"

LEGACY_POLICY_ID_DEFAULT="p-0n0msfyr"
LEGACY_POLICY_ID="${LEGACY_POLICY_ID_DEFAULT}"
COMMAND=""
CUSTOMER_ID=""
ACCOUNT_ID=""
ALLOWED_REGIONS_CSV="eu-west-1,us-east-1"
CONFIRM_DETACH=false
CONFIRM_DELETE=false
REGION_POLICY_FILE="/tmp/3am-region-deny-migrate.json"

die () { echo "ERROR: $*" >&2; exit 1; }
log () { echo "$*" >&2; }
need_aws () {
  command -v aws >/dev/null 2>&1 || die "aws CLI required (run from Org management CloudShell / SSO)"
}

usage () {
  cat <<'EOF'
migrate-region-deny-scp.sh — attach per-customer region deny; retire shared SCP

Commands:
  status
      List legacy shared SCP targets and whether named per-customer policies exist.
  attach --customer-id <id> --account-id <12> [--allowed-regions CSV]
      Create/update 3am-region-deny-<id> and attach it to the workload account.
      Does not detach or rewrite the legacy shared SCP.
  detach-legacy --i-confirm-detach-legacy [--legacy-policy-id p-…]
      Detach the legacy shared SCP from every current target. Refuses unless
      every known deployments customer account already has a per-customer SCP
      attached (3am-demo + quantum today). Prefer status first.
  delete-legacy --i-confirm-delete-legacy [--legacy-policy-id p-…]
      Delete the legacy shared SCP only when list-targets-for-policy is empty.

Flags:
  --legacy-policy-id <id>   default p-0n0msfyr (resolved by Name if missing)
  --allowed-regions CSV     default eu-west-1,us-east-1 (attach only)
EOF
}

resolve_legacy_policy_id () {
  local id name_lookup
  id="${LEGACY_POLICY_ID}"
  if aws organizations describe-policy --policy-id "${id}" >/dev/null 2>&1; then
    printf '%s\n' "${id}"
    return 0
  fi
  name_lookup=$(aws organizations list-policies --filter SERVICE_CONTROL_POLICY \
    --query "Policies[?Name==\`${LEGACY_REGION_DENY_SCP_NAME}\`].Id | [0]" \
    --output text 2>/dev/null || echo "")
  if [ -n "${name_lookup}" ] && [ "${name_lookup}" != "None" ]; then
    printf '%s\n' "${name_lookup}"
    return 0
  fi
  die "legacy region-deny SCP not found (tried id=${id}, name=${LEGACY_REGION_DENY_SCP_NAME})"
}

write_region_policy_file () {
  local regions_json
  regions_json=$(printf '"%s"' "${ALLOWED_REGIONS_CSV//,/\",\"}")
  cat > "${REGION_POLICY_FILE}" <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "DenyAllOutsideAllowedRegions",
      "Effect": "Deny",
      "NotAction": [
        "iam:*", "organizations:*", "route53:*", "cloudfront:*",
        "waf:*", "waf-regional:*", "wafv2:*", "support:*", "sts:*",
        "kms:*", "s3:GetAccountPublicAccessBlock", "s3:ListAllMyBuckets",
        "health:*", "tag:*", "globalaccelerator:*"
      ],
      "Resource": "*",
      "Condition": {
        "StringNotEquals": { "aws:RequestedRegion": [${regions_json}] }
      }
    }
  ]
}
EOF
  if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool < "${REGION_POLICY_FILE}" >/dev/null \
      || die "generated ${REGION_POLICY_FILE} is not valid JSON"
  fi
}

get_or_create_scp () {
  local name=$1 file=$2 id
  id=$(aws organizations list-policies --filter SERVICE_CONTROL_POLICY \
        --query "Policies[?Name==\`${name}\`].Id | [0]" --output text)
  if [ "$id" = "None" ] || [ -z "$id" ]; then
    log "creating SCP '${name}' from ${file}"
    id=$(aws organizations create-policy \
          --name "${name}" --type SERVICE_CONTROL_POLICY \
          --description "per-customer region deny (migrate-region-deny-scp.sh)" \
          --content "file://${file}" \
          --query 'Policy.PolicySummary.Id' --output text)
  else
    log "updating SCP '${name}' (${id}) body from ${file}"
    aws organizations update-policy --policy-id "${id}" \
      --content "file://${file}" >/dev/null
  fi
  printf '%s\n' "${id}"
}

attach_policy_if_missing () {
  local policy=$1 target=$2 hit
  hit=$(aws organizations list-policies-for-target \
        --target-id "${target}" --filter SERVICE_CONTROL_POLICY \
        --query "Policies[?Id==\`${policy}\`].Id | [0]" --output text)
  if [ "$hit" = "None" ] || [ -z "$hit" ]; then
    log "attaching ${policy} -> ${target}"
    aws organizations attach-policy --policy-id "${policy}" --target-id "${target}"
  else
    log "${policy} already attached to ${target}"
  fi
}

# Known fleet accounts that still need a per-customer SCP before legacy detach.
# Keep in sync with 3am-deployments/customers/*/customer.hcl.
known_customer_accounts () {
  cat <<'EOF'
3am-demo 085068687349
quantum 869197067148
EOF
}

cmd_status () {
  local legacy_id targets name cid aid pid attached
  legacy_id=$(resolve_legacy_policy_id)
  log "Legacy shared SCP id: ${legacy_id}"
  aws organizations describe-policy --policy-id "${legacy_id}" \
    --query '{Name:Policy.PolicySummary.Name,Arn:Policy.PolicySummary.Arn}' \
    --output table >&2 || true
  log ""
  log "Legacy attachments (list-targets-for-policy):"
  targets=$(aws organizations list-targets-for-policy --policy-id "${legacy_id}" \
    --query 'Targets[].{Type:Type,Name:Name,TargetId:TargetId}' --output text 2>/dev/null || true)
  if [ -z "${targets}" ]; then
    log "  (none — safe to consider delete-legacy after Dan approval)"
  else
    printf '%s\n' "${targets}" | while read -r line; do
      log "  ${line}"
    done
  fi
  log ""
  log "Per-customer region-deny policies (fleet checklist):"
  while read -r cid aid; do
    [ -n "${cid}" ] || continue
    name=$(region_deny_scp_name "${cid}")
    pid=$(aws organizations list-policies --filter SERVICE_CONTROL_POLICY \
      --query "Policies[?Name==\`${name}\`].Id | [0]" --output text)
    if [ -z "${pid}" ] || [ "${pid}" = "None" ]; then
      log "  MISSING policy ${name} (account ${aid})"
      continue
    fi
    attached=$(aws organizations list-policies-for-target \
      --target-id "${aid}" --filter SERVICE_CONTROL_POLICY \
      --query "Policies[?Id==\`${pid}\`].Id | [0]" --output text 2>/dev/null || echo "")
    if [ -n "${attached}" ] && [ "${attached}" != "None" ]; then
      log "  OK ${name} (${pid}) attached to ${aid}"
    else
      log "  EXISTS ${name} (${pid}) but NOT attached to account ${aid}"
    fi
  done < <(known_customer_accounts)
}

cmd_attach () {
  local name pid
  [ -n "${CUSTOMER_ID}" ] || die "attach requires --customer-id"
  [ -n "${ACCOUNT_ID}" ] || die "attach requires --account-id"
  echo "${ACCOUNT_ID}" | grep -qE '^[0-9]{12}$' \
    || die "--account-id must be a 12-digit AWS account id"
  echo "${CUSTOMER_ID}" | grep -qE '^[a-z0-9-]+$' \
    || die "--customer-id must be lowercase alphanumeric with hyphens"
  [ -n "${ALLOWED_REGIONS_CSV}" ] || die "--allowed-regions must be non-empty"
  name=$(region_deny_scp_name "${CUSTOMER_ID}")
  write_region_policy_file
  pid=$(get_or_create_scp "${name}" "${REGION_POLICY_FILE}")
  attach_policy_if_missing "${pid}" "${ACCOUNT_ID}"
  log "DONE: ${name} (${pid}) on account ${ACCOUNT_ID}; allowed-regions=${ALLOWED_REGIONS_CSV}"
  log "Legacy shared SCP was not modified. Re-run status; detach-legacy only after the fleet checklist is green."
}

fleet_ready_for_detach () {
  local cid aid name pid attached missing=0
  while read -r cid aid; do
    [ -n "${cid}" ] || continue
    name=$(region_deny_scp_name "${cid}")
    pid=$(aws organizations list-policies --filter SERVICE_CONTROL_POLICY \
      --query "Policies[?Name==\`${name}\`].Id | [0]" --output text)
    if [ -z "${pid}" ] || [ "${pid}" = "None" ]; then
      log "block: missing ${name}"
      missing=1
      continue
    fi
    attached=$(aws organizations list-policies-for-target \
      --target-id "${aid}" --filter SERVICE_CONTROL_POLICY \
      --query "Policies[?Id==\`${pid}\`].Id | [0]" --output text 2>/dev/null || echo "")
    if [ -z "${attached}" ] || [ "${attached}" = "None" ]; then
      log "block: ${name} (${pid}) not attached to ${aid}"
      missing=1
    fi
  done < <(known_customer_accounts)
  return "${missing}"
}

cmd_detach_legacy () {
  local legacy_id target_ids tid
  ${CONFIRM_DETACH} || die "detach-legacy requires --i-confirm-detach-legacy"
  fleet_ready_for_detach || die "refuse detach: fleet per-customer SCPs incomplete (see status)"
  legacy_id=$(resolve_legacy_policy_id)
  target_ids=$(aws organizations list-targets-for-policy --policy-id "${legacy_id}" \
    --query 'Targets[].TargetId' --output text)
  if [ -z "${target_ids}" ] || [ "${target_ids}" = "None" ]; then
    log "legacy ${legacy_id} already has no attachments"
    return 0
  fi
  for tid in ${target_ids}; do
    log "detaching ${legacy_id} from ${tid}"
    aws organizations detach-policy --policy-id "${legacy_id}" --target-id "${tid}"
  done
  log "DONE: detached legacy ${legacy_id}. Run status, then delete-legacy only with Dan approval."
}

cmd_delete_legacy () {
  local legacy_id targets
  ${CONFIRM_DELETE} || die "delete-legacy requires --i-confirm-delete-legacy"
  legacy_id=$(resolve_legacy_policy_id)
  targets=$(aws organizations list-targets-for-policy --policy-id "${legacy_id}" \
    --query 'Targets[].TargetId' --output text)
  if [ -n "${targets}" ] && [ "${targets}" != "None" ]; then
    die "refuse delete: legacy ${legacy_id} still attached to: ${targets}"
  fi
  log "deleting legacy SCP ${legacy_id}"
  aws organizations delete-policy --policy-id "${legacy_id}"
  log "DONE: deleted legacy ${legacy_id}"
}

# --- argv ---
[ $# -ge 1 ] || { usage; exit 1; }
COMMAND=$1
shift

while [ $# -gt 0 ]; do
  case "$1" in
    --customer-id) CUSTOMER_ID=$2; shift 2 ;;
    --account-id) ACCOUNT_ID=$2; shift 2 ;;
    --allowed-regions) ALLOWED_REGIONS_CSV=$2; shift 2 ;;
    --legacy-policy-id) LEGACY_POLICY_ID=$2; shift 2 ;;
    --i-confirm-detach-legacy) CONFIRM_DETACH=true; shift ;;
    --i-confirm-delete-legacy) CONFIRM_DELETE=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

need_aws
case "${COMMAND}" in
  status) cmd_status ;;
  attach) cmd_attach ;;
  detach-legacy) cmd_detach_legacy ;;
  delete-legacy) cmd_delete_legacy ;;
  *) usage; die "unknown command: ${COMMAND}" ;;
esac
