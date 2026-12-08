#!/usr/bin/env bash
# Static checks for migrate-region-deny-scp.sh (no AWS calls).
set -Eeuo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="${REPO_ROOT}/_scripts/migrate-region-deny-scp.sh"
errors=()

[[ -x "${SCRIPT}" ]] || chmod +x "${SCRIPT}"

grep -q 'bootstrap-region-scp.inc.sh' "${SCRIPT}" \
  || errors+=("migrate script must source bootstrap-region-scp.inc.sh")
grep -q 'region_deny_scp_name' "${SCRIPT}" \
  || errors+=("migrate script must use region_deny_scp_name")
grep -q 'p-0n0msfyr' "${SCRIPT}" \
  || errors+=("migrate script must default legacy id p-0n0msfyr")
grep -q '085068687349' "${SCRIPT}" \
  || errors+=("migrate script must list 3am-demo account")
grep -q '869197067148' "${SCRIPT}" \
  || errors+=("migrate script must list quantum account")
grep -q 'i-confirm-detach-legacy' "${SCRIPT}" \
  || errors+=("detach must require explicit confirm flag")
grep -q 'i-confirm-delete-legacy' "${SCRIPT}" \
  || errors+=("delete must require explicit confirm flag")
# Must never update the shared name via get_or_create_scp with bare legacy name.
if grep -nE 'get_or_create_scp[[:space:]]+\$\{LEGACY|get_or_create_scp[[:space:]]+3am-region-deny[[:space:]]' "${SCRIPT}"; then
  errors+=("migrate must not create/update shared 3am-region-deny by name")
fi
# Attach target must be account id, not OU.
grep -q 'attach_policy_if_missing "${pid}" "${ACCOUNT_ID}"' "${SCRIPT}" \
  || errors+=("attach must target ACCOUNT_ID")

if ! bash -n "${SCRIPT}"; then
  errors+=("bash -n failed on migrate-region-deny-scp.sh")
fi

if ((${#errors[@]})); then
  printf 'FAIL:\n' >&2
  printf '  - %s\n' "${errors[@]}" >&2
  exit 1
fi
echo "All migrate-region-deny-scp checks passed."
