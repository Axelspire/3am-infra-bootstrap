# Copyright (c) 2026 Axelspire Inc. All rights reserved.
# Proprietary. Unauthorized use prohibited. support3am@axelspire.com

# bootstrap-frontdoor-upload.inc.sh — outputs-json upload to Frontdoor.
# Sourced by customer-org-setup.sh and single-account-setup.sh.
#
# Default: apply auto-uploads after writing outputs JSON. Retry with the
# `frontdoor-upload` command (or `outputs-json --frontdoor-upload`).
# Soft-fail: never abort outputs-json / apply if upload fails — print
# retry + `handoff-paste` (marked copy/paste for the public form).
# Auth token = first 12 hex chars of sha256(AWS account id).
#
# Pass label: Pass B when phase5.deployment_role_arn is non-empty; else Pass A.
# (Same endpoint; Frontdoor routes by JSON shape.)

FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT="${FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT:-https://axelspire.com/dashboard/api/pass-a/upload}"
# Browser form (no SSO): paste/upload outputs-json + External ID when CloudShell upload fails.
FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL_DEFAULT="${FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL_DEFAULT:-https://axelspire.com/dashboard/bootstrap-upload.html}"
FRONDOOR_SUPPORT_EMAIL_DEFAULT="${FRONDOOR_SUPPORT_EMAIL_DEFAULT:-3am-support@axelspire.com}"

frontdoor_pass_a_upload_token () {
  local account_id="${1:-}"
  [[ "${account_id}" =~ ^[0-9]{12}$ ]] || return 1
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "${account_id}" | sha256sum | awk '{print substr($1,1,12)}'
    return 0
  fi
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "${account_id}" | shasum -a 256 | awk '{print substr($1,1,12)}'
    return 0
  fi
  if command -v openssl >/dev/null 2>&1; then
    printf '%s' "${account_id}" | openssl dgst -sha256 | awk '{print substr($NF,1,12)}'
    return 0
  fi
  return 1
}

# Returns Pass B when phase5.deployment_role_arn is non-empty; else Pass A.
frontdoor_outputs_pass_label () {
  local json="${1:-}"
  local role=""
  if command -v jq >/dev/null 2>&1; then
    role="$(printf '%s' "${json}" | jq -r '.phase5.deployment_role_arn // empty' 2>/dev/null || true)"
  else
    # Best-effort without jq (role ARN always contains :role/).
    if printf '%s' "${json}" | grep -qE '"deployment_role_arn"[[:space:]]*:[[:space:]]*"arn:aws:iam::'; then
      role="arn"
    fi
  fi
  if [ -n "${role}" ] && [ "${role}" != "null" ]; then
    printf 'Pass B'
  else
    printf 'Pass A'
  fi
}

# Inject phase5.external_id_value into a Pass B upload body only.
# Stdout / on-disk outputs-json stay ARN-only; the secret rides the HTTPS POST.
# Args: json_string [external_id_value]
# Prints JSON (original on any soft-fail). Never exits non-zero.
frontdoor_inject_external_id_for_upload () {
  local json="${1:-}"
  local eid="${2:-}"
  local role=""
  local out=""

  if [ -z "${json}" ] || [ -z "${eid}" ]; then
    printf '%s' "${json}"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "WARN: jq missing — Frontdoor upload will omit External ID value (ARN-only JSON)." >&2
    printf '%s' "${json}"
    return 0
  fi
  role="$(printf '%s' "${json}" | jq -r '.phase5.deployment_role_arn // empty' 2>/dev/null || true)"
  if [ -z "${role}" ] || [ "${role}" = "null" ]; then
    printf '%s' "${json}"
    return 0
  fi
  out="$(printf '%s' "${json}" | jq --arg eid "${eid}" \
    '.phase5.external_id_value = $eid' 2>/dev/null || true)"
  if [ -z "${out}" ]; then
    echo "WARN: could not inject External ID into Frontdoor upload body." >&2
    printf '%s' "${json}"
    return 0
  fi
  printf '%s' "${out}"
}

# Retry / handoff-paste CLI lines for soft-fail guidance.
# Uses BOOTSTRAP_SCRIPT_NAME when set by the sourcing script.
# Flagless: frontdoor-upload reads account_id from the on-disk outputs JSON
# when --aws-account-id is omitted (same file handoff-paste uses).
frontdoor_retry_upload_cli () {
  local script="${BOOTSTRAP_SCRIPT_NAME:-setup.sh}"
  printf './%s frontdoor-upload' "${script}"
}

# account_id from last apply outputs JSON ($HOME/3am-*-outputs.json).
# Prints 12-digit id on success; returns 1 if missing / invalid.
frontdoor_account_id_from_outputs_file () {
  local path json account_id=""
  if ! declare -F frontdoor_default_outputs_path >/dev/null 2>&1; then
    return 1
  fi
  path="$(frontdoor_default_outputs_path)"
  [ -f "${path}" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  json="$(cat "${path}" 2>/dev/null || true)"
  [ -n "${json}" ] || return 1
  account_id="$(jq -r '.account_id // empty' <<<"${json}" 2>/dev/null || true)"
  [[ "${account_id}" =~ ^[0-9]{12}$ ]] || return 1
  printf '%s' "${account_id}"
}

# Always flagless — handoff-paste reads the on-disk outputs JSON (account_id is inside).
frontdoor_handoff_paste_cli () {
  local script="${BOOTSTRAP_SCRIPT_NAME:-setup.sh}"
  printf './%s handoff-paste' "${script}"
}

# Default path written by apply (LOG_DIR defaults to $HOME).
frontdoor_default_outputs_path () {
  local dir="${LOG_DIR:-${HOME}}"
  if [ "${BOOTSTRAP_VARIANT:-}" = "single-account" ]; then
    printf '%s/3am-single-account-setup-outputs.json' "${dir}"
  else
    printf '%s/3am-org-setup-outputs.json' "${dir}"
  fi
}

# After paste markers: blank lines + form URI / what to paste (Pass A vs Pass B).
# Args: pass_label
frontdoor_print_handoff_form_hint () {
  local pass_label="${1:-Pass A}"
  local form_url="${FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL:-$FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL_DEFAULT}"

  echo ""
  echo ""
  if [ "${pass_label}" = "Pass B" ]; then
    echo "Open ${form_url} and paste this entire output into the form (OUTPUTS-JSON and EXTERNAL-ID blocks, including the ===== BEGIN/END ===== lines)."
  else
    echo "Open ${form_url} and paste this entire output into the form (include the ===== BEGIN/END ===== lines)."
  fi
}

# Print marked blocks for the public bootstrap-upload form.
# Args: arn_only_json [external_id_value]
# External ID block only for Pass B. Form accepts the whole paste (markers + JSON).
frontdoor_print_handoff_paste_blocks () {
  local json="${1:-}"
  local eid="${2:-}"
  local pass_label=""

  pass_label="$(frontdoor_outputs_pass_label "${json}")"

  echo "===== BEGIN OUTPUTS-JSON (copy everything below into the upload form) ====="
  printf '%s\n' "${json}"
  echo "===== END OUTPUTS-JSON ====="

  if [ "${pass_label}" = "Pass B" ]; then
    echo ""
    echo "===== BEGIN EXTERNAL-ID (included automatically when you paste the whole output) ====="
    if [ -n "${eid}" ]; then
      printf '%s\n' "${eid}"
    else
      echo "# ERROR: External ID unavailable in this session."
      echo "# Read it in the workload account:"
      echo "#   aws secretsmanager get-secret-value --secret-id /3am/license/external-id --query SecretString --output text"
    fi
    echo "===== END EXTERNAL-ID ====="
  fi

  frontdoor_print_handoff_form_hint "${pass_label}"
}

# Soft-fail guidance after upload failure (Dan / customer CloudShell copy).
# Args: pass_label [account_id]
_frontdoor_upload_fail_msg () {
  local pass_label="${1:-Pass A}"
  local account_id="${2:-}"
  local form_url="${FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL:-$FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL_DEFAULT}"
  local support="${FRONDOOR_SUPPORT_EMAIL:-$FRONDOOR_SUPPORT_EMAIL_DEFAULT}"
  local retry_cli paste_cli

  retry_cli="$(frontdoor_retry_upload_cli "${account_id}")"
  paste_cli="$(frontdoor_handoff_paste_cli)"

  echo "WARN: Can't upload to AxelSpire directly - you can retry with:" >&2
  echo "WARN:   ${retry_cli}" >&2
  echo "WARN: Alternatively, you can upload output file using this form:" >&2
  echo "WARN:   ${form_url}" >&2
  echo "WARN: First print the contents of the file here:" >&2
  echo "WARN:   ${paste_cli}" >&2
  echo "WARN: and copy & paste the whole output into the form above (account id comes from the JSON)." >&2
  if [ "${pass_label}" = "Pass B" ]; then
    echo "WARN: Pass B: paste the whole handoff-paste output (JSON + External ID markers)." >&2
  fi
  echo "WARN: Please contact us at ${support} if you need assistance." >&2
}

# Upload outputs-json to Frontdoor. Never exits non-zero for upload failure.
# Args: json_string account_id [upload_url]
# Legacy name kept for callers in customer-org-setup / single-account-setup.
maybe_upload_pass_a_outputs_to_frontdoor () {
  local json="${1:-}"
  local account_id="${2:-}"
  local url="${3:-}"
  local token=""
  local out_file=""
  local err_file=""
  local http_code=""
  local pass_label=""
  local server_mode=""

  pass_label="$(frontdoor_outputs_pass_label "${json}")"

  if [ -z "${url}" ]; then
    url="${FRONDOOR_PASS_A_UPLOAD_URL:-$FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT}"
  fi

  if [ -z "${json}" ] || [ -z "${account_id}" ]; then
    _frontdoor_upload_fail_msg "${pass_label}" "${account_id}"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    _frontdoor_upload_fail_msg "${pass_label}" "${account_id}"
    return 0
  fi
  if ! token="$(frontdoor_pass_a_upload_token "${account_id}")"; then
    _frontdoor_upload_fail_msg "${pass_label}" "${account_id}"
    return 0
  fi

  # 5s was too tight: CloudShell → Pages TLS often needs >5s, and Pass B
  # upload waits on server-side CI mirror dispatch before responding.
  # Override: FRONDOOR_UPLOAD_CONNECT_TIMEOUT / FRONDOOR_UPLOAD_MAX_TIME.
  local connect_timeout="${FRONDOOR_UPLOAD_CONNECT_TIMEOUT:-10}"
  local max_time="${FRONDOOR_UPLOAD_MAX_TIME:-30}"
  [[ "${connect_timeout}" =~ ^[0-9]+$ ]] || connect_timeout=10
  [[ "${max_time}" =~ ^[0-9]+$ ]] || max_time=30
  if [ "${max_time}" -lt "${connect_timeout}" ]; then
    max_time="${connect_timeout}"
  fi

  out_file="$(mktemp)"
  err_file="$(mktemp)"
  http_code="$(
    curl -sS -o "${out_file}" -w '%{http_code}' \
      --connect-timeout "${connect_timeout}" --max-time "${max_time}" \
      -X POST "${url}" \
      -H "authorization: Bearer ${token}" \
      -H 'content-type: application/json' \
      --data-binary "${json}" \
      2>"${err_file}" || true
  )"

  if [[ "${http_code}" =~ ^2[0-9][0-9]$ ]]; then
    # Prefer server mode when present (pass_a / pass_b).
    if command -v jq >/dev/null 2>&1 && [ -s "${out_file}" ]; then
      server_mode="$(jq -r '.mode // empty' "${out_file}" 2>/dev/null || true)"
      if [ "${server_mode}" = "pass_b" ]; then
        pass_label="Pass B"
      elif [ "${server_mode}" = "pass_a" ]; then
        pass_label="Pass A"
      fi
    fi
    echo "Uploaded ${pass_label} outputs-json to AxelSpire Frontdoor (HTTP ${http_code})." >&2
    if [ "${pass_label}" = "Pass A" ]; then
      # Common after --from-handoff when Phase 5 did not actually apply.
      local role_check=""
      if command -v jq >/dev/null 2>&1; then
        role_check="$(printf '%s' "${json}" | jq -r '.phase5.deployment_role_arn // empty' 2>/dev/null || true)"
      fi
      if [ -z "${role_check}" ] || [ "${role_check}" = "null" ]; then
        if printf '%s' "${json}" | grep -q '"phase5"'; then
          echo "WARN: phase5.deployment_role_arn is empty — Frontdoor stored this as Pass A. Re-run apply --from-handoff (auto-uploads), or: frontdoor-upload." >&2
        fi
      fi
    fi
    rm -f "${out_file}" "${err_file}"
    return 0
  fi

  _frontdoor_upload_fail_msg "${pass_label}" "${account_id}"
  if [ -n "${http_code}" ] && [ "${http_code}" != "000" ]; then
    echo "WARN: Frontdoor upload HTTP ${http_code}." >&2
    if [ -s "${out_file}" ]; then
      echo "WARN: Frontdoor response: $(tr '\n' ' ' <"${out_file}" | cut -c1-300)" >&2
    fi
  elif [ -s "${err_file}" ]; then
    echo "WARN: Frontdoor upload error: $(tr '\n' ' ' <"${err_file}" | cut -c1-200)" >&2
  fi
  rm -f "${out_file}" "${err_file}"
  return 0
}
