# Copyright (c) 2026 Axelspire Inc. All rights reserved.
# Proprietary. Unauthorized use prohibited. support3am@axelspire.com

# bootstrap-frontdoor-upload.inc.sh — outputs-json upload to Frontdoor.
# Sourced by customer-org-setup.sh and single-account-setup.sh.
#
# Default: apply auto-uploads after writing outputs JSON. Retry with the
# `frontdoor-upload` command (or `outputs-json --frontdoor-upload`).
# Auth token = first 12 hex chars of sha256(AWS account id). Soft-fail only:
# never abort outputs-json / apply if upload fails.
#
# Pass label: Pass B when phase5.deployment_role_arn is non-empty; else Pass A.
# (Same endpoint; Frontdoor routes by JSON shape.)

FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT="${FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT:-https://axelspire.com/dashboard/api/pass-a/upload}"
# Browser form (no SSO): paste/upload outputs-json + External ID when CloudShell upload fails.
FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL_DEFAULT="${FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL_DEFAULT:-https://axelspire.com/dashboard/bootstrap-upload.html}"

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

_frontdoor_upload_fail_msg () {
  local pass_label="${1:-Pass A}"
  local form_url="${FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL:-$FRONDOOR_BOOTSTRAP_UPLOAD_FORM_URL_DEFAULT}"
  echo "WARN: Can't upload to AxelSpire Frontdoor (${pass_label})." >&2
  echo "WARN: Hand over securely to AxelSpire:" >&2
  echo "WARN:   1) the outputs-json file written above (ARN-only — safe to attach)," >&2
  if [ "${pass_label}" = "Pass B" ]; then
    echo "WARN:   2) the External ID value from workload Secrets Manager" >&2
    echo "WARN:      (/3am/license/external-id) — treat as a secret; do not put it in email/chat cleartext." >&2
    echo "WARN: Or upload both yourself (no SSO) at:" >&2
  else
    echo "WARN:   2) (Pass A only needs the JSON — External ID comes after Pass B.)" >&2
    echo "WARN: Or upload the JSON yourself (no SSO) at:" >&2
  fi
  echo "WARN:   ${form_url}" >&2
  echo "WARN: Ops fallback: paste into the Frontdoor ${pass_label} tab after receiving the hand-off." >&2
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
    _frontdoor_upload_fail_msg "${pass_label}"
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    _frontdoor_upload_fail_msg "${pass_label}"
    return 0
  fi
  if ! token="$(frontdoor_pass_a_upload_token "${account_id}")"; then
    _frontdoor_upload_fail_msg "${pass_label}"
    return 0
  fi

  out_file="$(mktemp)"
  err_file="$(mktemp)"
  http_code="$(
    curl -sS -o "${out_file}" -w '%{http_code}' \
      --connect-timeout 5 --max-time 5 \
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

  _frontdoor_upload_fail_msg "${pass_label}"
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
