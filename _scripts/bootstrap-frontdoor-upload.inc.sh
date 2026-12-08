# Copyright (c) 2026 Axelspire Inc. All rights reserved.
# Proprietary. Unauthorized use prohibited. support3am@axelspire.com

# bootstrap-frontdoor-upload.inc.sh — optional Pass A outputs-json upload to Frontdoor.
# Sourced by customer-org-setup.sh and single-account-setup.sh.
#
# Auth token = first 12 hex chars of sha256(AWS account id). Soft-fail only:
# never abort outputs-json / apply if upload fails.

FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT="${FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT:-https://axelspire.com/dashboard/api/pass-a/upload}"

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

_frontdoor_upload_fail_msg () {
  echo "WARN: Can't upload the file to AxelSpire, copy&paste the outputs-json into the Frontdoor Pass A tab (File upload or paste)." >&2
}

# Upload Pass A JSON to Frontdoor. Never exits non-zero for upload failure.
# Args: json_string account_id [upload_url]
maybe_upload_pass_a_outputs_to_frontdoor () {
  local json="${1:-}"
  local account_id="${2:-}"
  local url="${3:-}"
  local token=""
  local out_file=""
  local err_file=""
  local http_code=""

  if [ -z "${url}" ]; then
    url="${FRONDOOR_PASS_A_UPLOAD_URL:-$FRONDOOR_PASS_A_UPLOAD_URL_DEFAULT}"
  fi

  if [ -z "${json}" ] || [ -z "${account_id}" ]; then
    _frontdoor_upload_fail_msg
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    _frontdoor_upload_fail_msg
    return 0
  fi
  if ! token="$(frontdoor_pass_a_upload_token "${account_id}")"; then
    _frontdoor_upload_fail_msg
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
    echo "Uploaded Pass A outputs-json to AxelSpire Frontdoor (HTTP ${http_code})." >&2
    rm -f "${out_file}" "${err_file}"
    return 0
  fi

  _frontdoor_upload_fail_msg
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
