# Copyright (c) 2026 Axelspire Inc. All rights reserved.
# Proprietary. Unauthorized use prohibited. support3am@axelspire.com
#
# Shared helpers for per-customer region-deny SCPs.
# Sourced by customer-org-setup.sh and single-account-setup.sh.
#
# Do NOT share one mutable Org-wide region SCP across customers. Pass A used
# to create/update a single policy named "3am-region-deny" and attach it to
# the shared 3AM OU; the next customer's --allowed-regions rewrote the body
# for every account under that OU. Region deny is now named
# 3am-region-deny-<customer-id> and attached to the workload account (or, for
# single-account, the Org root under that per-customer name).

# Legacy shared name — never create or update this from Pass A again.
LEGACY_REGION_DENY_SCP_NAME="3am-region-deny"
ROOT_USER_DENY_SCP_NAME="3am-root-user-deny"

# Organizations policy Name max length is 128.
region_deny_scp_name () {
  local cid="${1:-}"
  if [ -z "${cid}" ]; then
    echo "region_deny_scp_name: customer_id required" >&2
    return 1
  fi
  local name="3am-region-deny-${cid}"
  if [ "${#name}" -gt 128 ]; then
    echo "region_deny_scp_name: SCP name exceeds 128 characters: ${name}" >&2
    return 1
  fi
  printf '%s\n' "${name}"
}
