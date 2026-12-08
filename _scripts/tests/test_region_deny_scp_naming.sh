#!/usr/bin/env bash
# Prove region-deny SCP naming is per-customer and setup scripts no longer
# create/update the legacy shared "3am-region-deny" policy name.
set -Eeuo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INC="${REPO_ROOT}/_scripts/bootstrap-region-scp.inc.sh"
# shellcheck source=../bootstrap-region-scp.inc.sh
source "${INC}"

errors=()
die () { echo "ERROR: $*" >&2; exit 1; }
pass () { echo "PASS: $*"; }

[[ "${LEGACY_REGION_DENY_SCP_NAME}" == "3am-region-deny" ]] \
  || errors+=("LEGACY_REGION_DENY_SCP_NAME mismatch")
[[ "${ROOT_USER_DENY_SCP_NAME}" == "3am-root-user-deny" ]] \
  || errors+=("ROOT_USER_DENY_SCP_NAME mismatch")

name="$(region_deny_scp_name '3am-demo')"
[[ "${name}" == "3am-region-deny-3am-demo" ]] || errors+=("unexpected name for 3am-demo: ${name}")
name="$(region_deny_scp_name 'quantum')"
[[ "${name}" == "3am-region-deny-quantum" ]] || errors+=("unexpected name for quantum: ${name}")
pass "region_deny_scp_name builds per-customer names"

if region_deny_scp_name '' 2>/dev/null; then
  errors+=("empty customer_id should fail")
fi

long_cid="$(printf 'a%.0s' {1..120})"
if region_deny_scp_name "${long_cid}" 2>/dev/null; then
  errors+=("overlong SCP name should fail")
fi
pass "region_deny_scp_name rejects empty/overlong ids"

for f in customer-org-setup.sh single-account-setup.sh; do
  path="${REPO_ROOT}/_scripts/${f}"
  grep -q 'bootstrap-region-scp.inc.sh' "${path}" \
    || errors+=("${f}: does not source region-scp include")
  grep -q 'region_deny_scp_name' "${path}" \
    || errors+=("${f}: missing region_deny_scp_name usage")
  grep -q 'warn_legacy_shared_region_deny' "${path}" \
    || errors+=("${f}: missing legacy shared SCP warning")
  # Must not call get_or_create_scp with the bare legacy shared name.
  if grep -nE 'get_or_create_scp[[:space:]]+3am-region-deny[[:space:]]' "${path}"; then
    errors+=("${f}: still creates/updates shared 3am-region-deny")
  fi
  # Multi-account attaches region deny to the workload account, not the OU.
  if [[ "${f}" == "customer-org-setup.sh" ]]; then
    grep -q 'attach_policy_if_missing "${REGION_POLICY_ID}" "${ACCOUNT_ID}"' "${path}" \
      || errors+=("${f}: region deny must attach to ACCOUNT_ID")
    if grep -n 'attach_policy_if_missing "${REGION_POLICY_ID}" "${OU_ID}"' "${path}"; then
      errors+=("${f}: region deny must not attach to OU_ID")
    fi
  fi
  grep -q 'BOOTSTRAP_VERSION="0.2.41"' "${path}" \
    || errors+=("${f}: expected BOOTSTRAP_VERSION 0.2.41")
  pass "${f}: per-customer region SCP wiring"
done

if ((${#errors[@]})); then
  printf 'FAIL:\n' >&2
  printf '  - %s\n' "${errors[@]}" >&2
  exit 1
fi
echo "All region-deny SCP naming checks passed."
