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

# Soft-fail: bogus URL must not exit non-zero; CLI lines use BOOTSTRAP_* names.
BOOTSTRAP_SCRIPT_NAME="customer-org-setup.sh"
BOOTSTRAP_VARIANT="multi-account"
set +e
maybe_upload_pass_a_outputs_to_frontdoor "${pass_b_json}" '123456789012' \
  'https://127.0.0.1:1/nope' >/tmp/3am-fd-upload-test.out 2>/tmp/3am-fd-upload-test.err
rc=$?
set -e
[[ "${rc}" -eq 0 ]] || errors+=("upload soft-fail returned ${rc}")
grep -q "Can't upload to AxelSpire directly" /tmp/3am-fd-upload-test.err \
  || errors+=("missing soft-fail lead-in")
grep -q './customer-org-setup.sh frontdoor-upload' /tmp/3am-fd-upload-test.err \
  || errors+=("soft-fail should show frontdoor-upload retry CLI")
if grep -q 'frontdoor-upload --aws-account-id' /tmp/3am-fd-upload-test.err; then
  errors+=("frontdoor-upload soft-fail CLI must not require --aws-account-id")
fi
grep -q './customer-org-setup.sh handoff-paste' /tmp/3am-fd-upload-test.err \
  || errors+=("soft-fail should show handoff-paste CLI (not cat)")
if grep -q 'handoff-paste --aws-account-id' /tmp/3am-fd-upload-test.err; then
  errors+=("handoff-paste soft-fail CLI must not require --aws-account-id")
fi
grep -q "bootstrap-upload.html" /tmp/3am-fd-upload-test.err \
  || errors+=("soft-fail should point at bootstrap-upload.html")
grep -q "3am-support@axelspire.com" /tmp/3am-fd-upload-test.err \
  || errors+=("soft-fail should point at 3am-support@axelspire.com")
grep -qE 'EXTERNAL-ID|JSON \+ External ID|handoff-paste output' /tmp/3am-fd-upload-test.err \
  || errors+=("Pass B soft-fail should mention External ID / handoff-paste paste")
if grep -qE '\bcat\b' /tmp/3am-fd-upload-test.err; then
  errors+=("soft-fail must not tell the customer to cat the JSON file")
fi

# handoff-paste markers: Pass A = JSON only; Pass B = JSON + External ID.
pass_a_paste="$(frontdoor_print_handoff_paste_blocks "${pass_a_json}" '')"
printf '%s\n' "${pass_a_paste}" | grep -q 'BEGIN OUTPUTS-JSON' \
  || errors+=("Pass A handoff-paste missing OUTPUTS-JSON begin marker")
printf '%s\n' "${pass_a_paste}" | grep -q 'END OUTPUTS-JSON' \
  || errors+=("Pass A handoff-paste missing OUTPUTS-JSON end marker")
if printf '%s\n' "${pass_a_paste}" | grep -q 'EXTERNAL-ID'; then
  errors+=("Pass A handoff-paste must not print EXTERNAL-ID block")
fi
printf '%s\n' "${pass_a_paste}" | grep -q 'Open https://axelspire.com/dashboard/bootstrap-upload.html and paste this entire output into the form (include the ===== BEGIN/END ===== lines).' \
  || errors+=("Pass A handoff-paste missing form hint after markers")
PASS_A_PASTE="${pass_a_paste}" python3 - <<'PY' || errors+=("Pass A form hint must follow END OUTPUTS-JSON with two blank lines")
import os
text = os.environ["PASS_A_PASTE"]
needle = "===== END OUTPUTS-JSON =====\n\n\nOpen https://axelspire.com/dashboard/bootstrap-upload.html"
if needle not in text:
    raise SystemExit(1)
PY
pass_b_paste="$(frontdoor_print_handoff_paste_blocks "${pass_b_json}" 'secret-external-id-value')"
printf '%s\n' "${pass_b_paste}" | grep -q 'BEGIN EXTERNAL-ID' \
  || errors+=("Pass B handoff-paste missing EXTERNAL-ID begin marker")
printf '%s\n' "${pass_b_paste}" | grep -q 'secret-external-id-value' \
  || errors+=("Pass B handoff-paste should print External ID between markers")
if printf '%s\n' "${pass_b_paste}" | grep -q 'external_id_value'; then
  errors+=("handoff-paste JSON block must stay ARN-only (no external_id_value)")
fi
printf '%s\n' "${pass_b_paste}" | grep -q 'Open https://axelspire.com/dashboard/bootstrap-upload.html and paste this entire output into the form (OUTPUTS-JSON and EXTERNAL-ID blocks, including the ===== BEGIN/END ===== lines).' \
  || errors+=("Pass B handoff-paste missing form hint after markers")
PASS_B_PASTE="${pass_b_paste}" python3 - <<'PY' || errors+=("Pass B form hint must follow END EXTERNAL-ID with two blank lines")
import os
text = os.environ["PASS_B_PASTE"]
needle = "===== END EXTERNAL-ID =====\n\n\nOpen https://axelspire.com/dashboard/bootstrap-upload.html"
if needle not in text:
    raise SystemExit(1)
PY

for f in customer-org-setup.sh single-account-setup.sh; do
  path="${REPO_ROOT}/_scripts/${f}"
  grep -q 'bootstrap-frontdoor-upload.inc.sh' "${path}" \
    || errors+=("${f}: does not source frontdoor upload include")
  grep -q -- '--frontdoor-upload' "${path}" \
    || errors+=("${f}: missing --frontdoor-upload flag")
  grep -q 'BOOTSTRAP_VERSION="1.0.1"' "${path}" \
    || errors+=("${f}: expected BOOTSTRAP_VERSION 1.0.1 (current)")
  grep -q 'frontdoor_account_id_from_outputs_file' "${path}" \
    || errors+=("${f}: frontdoor-upload should seed account_id from on-disk outputs JSON")
  grep -q 'frontdoor_default_outputs_path\|3am-org-setup-outputs.json\|3am-single-account-setup-outputs.json' "${path}" \
    || errors+=("${f}: handoff-paste should read on-disk outputs JSON")
  grep -q 'frontdoor_print_handoff_form_hint' "${path}" \
    || errors+=("${f}: handoff-paste must print form URI hint at end")
  if [ "${f}" = "customer-org-setup.sh" ]; then
    grep -q '_handoff_paste_soft_assume' "${path}" \
      || errors+=("${f}: handoff-paste must soft-assume (never die via assume_workload_creds)")
    # Must not call die-capable assume_workload_creds for paste eid fetch.
    python3 - "${path}" <<'PY' || errors+=("${f}: do_handoff_paste must not call assume_workload_creds")
import pathlib, sys
text = pathlib.Path(sys.argv[1]).read_text()
start = text.find("\ndo_handoff_paste ()")
end = text.find("\nphase0_persist_identity_ssm ()", start)
block = text[start:end] if start >= 0 and end > start else ""
if "assume_workload_creds" in block:
    raise SystemExit(1)
if "_handoff_paste_soft_assume" not in block:
    raise SystemExit(1)
# restore_mgmt_creds logs to stdout — must be silenced between paste markers.
if "restore_mgmt_creds >/dev/null 2>&1" not in block:
    raise SystemExit(1)
PY
  fi
  grep -q 'frontdoor_inject_external_id_for_upload' "${path}" \
    || errors+=("${f}: expected External ID inject into Frontdoor upload body")
  grep -q '_FRONDOOR_EID_FOR_UPLOAD' "${path}" \
    || errors+=("${f}: expected External ID cache for Frontdoor upload inject")
  grep -q 'frontdoor_upload_current_outputs' "${path}" \
    || errors+=("${f}: expected shared Frontdoor upload helper")
  grep -q 'do_frontdoor_upload' "${path}" \
    || errors+=("${f}: expected frontdoor-upload command")
  grep -q 'do_handoff_paste' "${path}" \
    || errors+=("${f}: expected handoff-paste command")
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
grep -q 'handoff-paste' "${INC}" \
  || errors+=("soft-fail include must advertise handoff-paste")
grep -q 'BEGIN OUTPUTS-JSON' "${INC}" \
  || errors+=("include must define OUTPUTS-JSON paste markers")
grep -q 'BEGIN EXTERNAL-ID' "${INC}" \
  || errors+=("include must define EXTERNAL-ID paste markers")
grep -q 'bootstrap-upload.html' "${INC}" \
  || errors+=("soft-fail must point at bootstrap-upload.html form")
grep -q 'frontdoor_print_handoff_form_hint' "${INC}" \
  || errors+=("include must define form URI hint after paste markers")
if grep -qE 'cat \$HOME/3am-org-setup-outputs\.json' "${INC}"; then
  errors+=("include must not tell customers to cat \$HOME/3am-org-setup-outputs.json")
fi
grep -q 'FRONDOOR_UPLOAD_MAX_TIME:-30' "${INC}" \
  || errors+=("default upload max-time should be 30s (5s was too short for CloudShell)")
grep -q 'FRONDOOR_UPLOAD_CONNECT_TIMEOUT:-10' "${INC}" \
  || errors+=("default upload connect-timeout should be 10s")
if grep -qE -- '--max-time 5\b|--connect-timeout 5\b' "${INC}"; then
  errors+=("upload include must not hard-code 5s curl timeouts")
fi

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
