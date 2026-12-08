#!/usr/bin/env bash
# Smoke-test bootstrap-frontdoor-upload.inc.sh (token + soft-fail).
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

# Soft-fail: bogus URL must not exit non-zero
set +e
maybe_upload_pass_a_outputs_to_frontdoor '{"account_id":"123456789012"}' '123456789012' \
  'https://127.0.0.1:1/nope' >/tmp/3am-fd-upload-test.out 2>/tmp/3am-fd-upload-test.err
rc=$?
set -e
[[ "${rc}" -eq 0 ]] || errors+=("upload soft-fail returned ${rc}")
grep -q "Can't upload the file to AxelSpire" /tmp/3am-fd-upload-test.err \
  || errors+=("missing soft-fail message")

for f in customer-org-setup.sh single-account-setup.sh; do
  path="${REPO_ROOT}/_scripts/${f}"
  grep -q 'bootstrap-frontdoor-upload.inc.sh' "${path}" \
    || errors+=("${f}: does not source frontdoor upload include")
  grep -q -- '--frontdoor-upload' "${path}" \
    || errors+=("${f}: missing --frontdoor-upload flag")
  grep -qE 'BOOTSTRAP_VERSION="0\.2\.(39|40|[0-9]+)"' "${path}" \
    || errors+=("${f}: missing BOOTSTRAP_VERSION")
  grep -q 'BOOTSTRAP_VERSION="0.2.40"' "${path}" \
    || errors+=("${f}: expected BOOTSTRAP_VERSION 0.2.40 (current)")
done

rm -f /tmp/3am-fd-upload-test.out /tmp/3am-fd-upload-test.err

if ((${#errors[@]})); then
  echo "Frontdoor upload include check FAILED:" >&2
  printf '  - %s\n' "${errors[@]}" >&2
  exit 1
fi
echo "Frontdoor upload include check OK"
