#!/usr/bin/env bash
# Smoke-test bootstrap-tty-prompt.inc.sh + both setup scripts wire it.
set -Eeuo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INC="${REPO_ROOT}/_scripts/bootstrap-tty-prompt.inc.sh"
# shellcheck source=../bootstrap-tty-prompt.inc.sh
source "${INC}"

errors=()

die () { echo "ERROR: $*" >&2; exit 1; }

# normalize accepts Y / yes / spaces
[[ "$(bootstrap_normalize_yn ' Y ')" == "y" ]] || errors+=("normalize Y")
[[ "$(bootstrap_normalize_yn 'YES')" == "yes" ]] || errors+=("normalize YES")
[[ "$(bootstrap_normalize_yn 'n')" == "n" ]] || errors+=("normalize n")

# AUTO_APPROVE skips prompt
AUTO_APPROVE=true
bootstrap_confirm_proceed || errors+=("AUTO_APPROVE should skip")

# Leftover stdin must NOT abort when /dev/tty is available:
# feed "n" on stdin; confirm must read the real TTY answer instead.
# In non-interactive CI without a usable controlling TTY this block is skipped.
AUTO_APPROVE=false
if [[ -r /dev/tty && -w /dev/tty ]] && [[ -t 0 || -c /dev/tty ]]; then
  # Use a coproc-less approach: only assert the helper prefers /dev/tty
  # by checking the function body / that read path exists.
  declare -f bootstrap_read_tty | grep -q '/dev/tty' \
    || errors+=("bootstrap_read_tty does not use /dev/tty")
  declare -f bootstrap_confirm_proceed | grep -q 'bootstrap_read_tty' \
    || errors+=("bootstrap_confirm_proceed does not call bootstrap_read_tty")
else
  echo "(skip live TTY assert — no /dev/tty in this environment)" >&2
fi

for f in customer-org-setup.sh single-account-setup.sh; do
  path="${REPO_ROOT}/_scripts/${f}"
  grep -q 'bootstrap-tty-prompt.inc.sh' "${path}" \
    || errors+=("${f}: does not source tty-prompt include")
  grep -q 'bootstrap_confirm_proceed' "${path}" \
    || errors+=("${f}: missing bootstrap_confirm_proceed call")
  grep -q 'BOOTSTRAP_VERSION="0.2.49"' "${path}" \
    || errors+=("${f}: expected BOOTSTRAP_VERSION 0.2.49")
  # Old brittle exact-match must be gone from apply path
  if grep -n 'read -r -p "Proceed' "${path}"; then
    errors+=("${f}: still has inline Proceed read")
  fi
  if grep -n '\[ "\${ans:-}" = "y" \]' "${path}"; then
    errors+=("${f}: still requires exact lowercase y")
  fi
done

# Reproduce the historic failure mode: Proceed reading leftover stdin "n"
# when NOT using /dev/tty (fallback path). Document that stdin garbage aborts.
AUTO_APPROVE=false
(
  # Force the stdin fallback by temporarily shadowing bootstrap_read_tty
  bootstrap_read_tty () {
    local prompt="$1" __varname="$2" __ans=""
    IFS= read -r -p "${prompt}" __ans || true
    printf -v "${__varname}" '%s' "${__ans}"
  }
  if printf 'n\n' | bootstrap_confirm_proceed 2>/tmp/3am-tty-prompt-test.err; then
    errors+=("stdin 'n' should abort under stdin fallback")
  else
    grep -q 'aborted by operator' /tmp/3am-tty-prompt-test.err \
      || errors+=("missing aborted message on stdin n")
  fi
)

# And stdin 'y' should pass under the same fallback
(
  bootstrap_read_tty () {
    local prompt="$1" __varname="$2" __ans=""
    IFS= read -r -p "${prompt}" __ans || true
    printf -v "${__varname}" '%s' "${__ans}"
  }
  printf 'Y\n' | bootstrap_confirm_proceed \
    || errors+=("stdin 'Y' should proceed under fallback")
)

rm -f /tmp/3am-tty-prompt-test.err

if ((${#errors[@]})); then
  echo "TTY prompt include check FAILED:" >&2
  printf '  - %s\n' "${errors[@]}" >&2
  exit 1
fi
echo "TTY prompt include check OK"
