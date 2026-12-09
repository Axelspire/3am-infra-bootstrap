#!/usr/bin/env bash
# Smoke-test bootstrap-frontdoor-upload.inc.sh (token + soft-fail + pass label).
set -Eeuo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INC="${REPO_ROOT}/_scripts/bootstrap-frontdoor-upload.inc.sh"
# shellcheck source=../bootstrap-frontdoor-upload.inc.sh
source "${INC}"

errors=()

tok="$(frontdoor_pass_a_upload_token 123456789012)" || errors+=("token fn failed")
[[ "${#tok}" -eq 12 ]] || errors+=("token length ${#tok} != 12")
[[ "${tok}" =~ ^[0-9a-f]{12}$ ]] || errors+=("token not hex: ${tok}")

expected="$(printf '%s' '123456789012' | sha256sum | awk '{print substr($1,1,12)}')"
[[ "${tok}" == "${expected}" ]] || errors+=("token mismatch ${tok} != ${expected}")

pass_a_json='{"account_id":"123456789012","phase5":{"deployment_role_arn":""}}'
pass_b_json='{"account_id":"123456789012","phase5":{"deployment_role_arn":"arn:aws:iam::123456789012:role/ThreeAM-Deployment"}}'
[[ "$(frontdoor_outputs_pass_label "${pass_a_json}")" == "Pass A" ]] \
  || errors+=("expected Pass A label for empty deployment_role_arn")
[[ "$(frontdoor_outputs_pass_label "${pass_b_json}")" == "Pass B" ]] \
  || errors+=("expected Pass B label for non-empty deployment_role_arn")

# Soft-fail: bogus URL must not exit non-zero
set +e
maybe_upload_pass_a_outputs_to_frontdoor "${pass_b_json}" '123456789012' \
  'https://127.0.0.1:1/nope' >/tmp/3am-fd-upload-test.out 2>/tmp/3am-fd-upload-test.err
rc=$?
set -e
[[ "${rc}" -eq 0 ]] || errors+=("upload soft-fail returned ${rc}")
grep -q "Can't upload to AxelSpire Frontdoor" /tmp/3am-fd-upload-test.err \
  || errors+=("missing soft-fail message")
grep -q "Hand over securely to AxelSpire" /tmp/3am-fd-upload-test.err \
  || errors+=("soft-fail should tell customer to hand over securely")
grep -q "Pass B" /tmp/3am-fd-upload-test.err \
  || errors+=("soft-fail should mention Pass B for Pass B-shaped JSON")
grep -q "bootstrap-upload.html" /tmp/3am-fd-upload-test.err \
  || errors+=("soft-fail should point at bootstrap-upload.html")

for f in customer-org-setup.sh single-account-setup.sh; do
  path="${REPO_ROOT}/_scripts/${f}"
  grep -q 'bootstrap-frontdoor-upload.inc.sh' "${path}" \
    || errors+=("${f}: does not source frontdoor upload include")
  grep -q -- '--frontdoor-upload' "${path}" \
    || errors+=("${f}: missing --frontdoor-upload flag")
  grep -q 'BOOTSTRAP_VERSION="0.2.47"' "${path}" \
    || errors+=("${f}: expected BOOTSTRAP_VERSION 0.2.47 (current)")
  grep -q 'frontdoor_inject_external_id_for_upload' "${path}" \
    || errors+=("${f}: expected External ID inject into Frontdoor upload body")
  grep -q '_FRONDOOR_EID_FOR_UPLOAD' "${path}" \
    || errors+=("${f}: expected External ID cache for Frontdoor upload inject")
  grep -q 'frontdoor_upload_current_outputs' "${path}" \
    || errors+=("${f}: expected shared Frontdoor upload helper")
  grep -q 'do_frontdoor_upload' "${path}" \
    || errors+=("${f}: expected frontdoor-upload command")
  grep -q -- '--no-frontdoor-upload' "${path}" \
    || errors+=("${f}: expected --no-frontdoor-upload flag")
  grep -q 'APPLY_AUTO_FRONDOOR_UPLOAD' "${path}" \
    || errors+=("${f}: expected apply auto Frontdoor upload")
done

# Multi-account: External ID must be read under workload creds BEFORE restore_mgmt_creds.
org="${REPO_ROOT}/_scripts/customer-org-setup.sh"
python3 - "${org}" <<'PY' || errors+=("customer-org-setup: External ID cache must precede restore_mgmt_creds in resolve_outputs")
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text()
# Narrow to resolve_outputs block (starts at resolve_outputs, ends before print_outputs_human).
start = text.find("\nresolve_outputs ()")
end = text.find("\nprint_outputs_human ()", start)
block = text[start:end] if start >= 0 and end > start else ""
cache = block.find("_FRONDOOR_EID_FOR_UPLOAD=\"$(phase5_read_external_id_value")
restore = block.find("restore_mgmt_creds")
if cache < 0 or restore < 0 or cache > restore:
    raise SystemExit(1)
PY

grep -q 'Uploaded ${pass_label} outputs-json' "${INC}" \
  || errors+=("upload success message should use pass_label (not hard-coded Pass A)")
grep -q 'Hand over securely to AxelSpire' "${INC}" \
  || errors+=("soft-fail must tell customer to hand over outputs-json (+ External ID for Pass B)")
grep -q 'bootstrap-upload.html' "${INC}" \
  || errors+=("soft-fail must point at bootstrap-upload.html form")

# Pass B upload inject: External ID rides POST body only.
injected="$(frontdoor_inject_external_id_for_upload "${pass_b_json}" 'secret-external-id-value')"
printf '%s' "${injected}" | grep -qE '"external_id_value"[[:space:]]*:[[:space:]]*"secret-external-id-value"' \
  || errors+=("Pass B inject should add phase5.external_id_value")
# Pass A must not get the secret even if a value is passed.
pass_a_injected="$(frontdoor_inject_external_id_for_upload "${pass_a_json}" 'secret-external-id-value')"
if printf '%s' "${pass_a_injected}" | grep -q 'external_id_value'; then
  errors+=("Pass A inject must not add external_id_value")
fi

rm -f /tmp/3am-fd-upload-test.out /tmp/3am-fd-upload-test.err

if ((${#errors[@]})); then
  echo "Frontdoor upload include check FAILED:" >&2
  printf '  - %s\n' "${errors[@]}" >&2
  exit 1
fi
echo "Frontdoor upload include check OK"
