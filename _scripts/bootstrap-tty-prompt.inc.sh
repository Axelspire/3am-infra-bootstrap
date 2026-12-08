# Copyright (c) 2026 Axelspire Inc. All rights reserved.
# Proprietary. Unauthorized use prohibited. support3am@axelspire.com

# bootstrap-tty-prompt.inc.sh — operator prompts that survive tee / pipes.
# Sourced by customer-org-setup.sh and single-account-setup.sh.
#
# After init_logging's `exec > >(tee …) 2>&1`, prompts on stderr race the
# tee buffer and `read` on stdin can miss the first keypress / see leftover
# stdin. Always talk to /dev/tty when available.

# True when we can ask the operator interactively.
bootstrap_can_prompt () {
  [[ -r /dev/tty && -w /dev/tty ]] && return 0
  [[ -t 0 ]] && return 0
  return 1
}

# Read one line from the operator into the named variable.
# Args: prompt_string varname
bootstrap_read_tty () {
  local prompt="$1"
  local __varname="$2"
  local __ans=""

  if [[ -r /dev/tty && -w /dev/tty ]]; then
    # Prompt + answer on the real TTY (not tee'd stderr / piped stdin).
    printf '%s' "${prompt}" > /dev/tty
    IFS= read -r __ans < /dev/tty || true
  else
    # Fallback (CI / non-TTY); keep read -p behaviour.
    IFS= read -r -p "${prompt}" __ans || true
  fi
  printf -v "${__varname}" '%s' "${__ans}"
}

# Normalize a yes/no answer: trim + lowercase. Echoes the result.
bootstrap_normalize_yn () {
  # shellcheck disable=SC2001
  printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

# Proceed? prompt. Honours AUTO_APPROVE. Calls die on refusal.
# Requires: die(), AUTO_APPROVE
bootstrap_confirm_proceed () {
  local ans=""
  if ${AUTO_APPROVE:-false}; then
    return 0
  fi
  bootstrap_read_tty "Proceed? [y/N] " ans
  ans="$(bootstrap_normalize_yn "${ans}")"
  case "${ans}" in
    y|yes) return 0 ;;
    *) die "aborted by operator" ;;
  esac
}
