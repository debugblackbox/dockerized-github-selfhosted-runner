# shellcheck shell=bash
# macOS runner backend helpers.
#
# SOURCE this file; never execute it. Targets bash 3.2 (macOS system bash) —
# no associative arrays, no ${var^^}, no mapfile.
#
# Public functions are mr_*. The shared registration lifecycle lives in
# lib/runner-common.sh (rc_*) and is NOT duplicated here.

if [ -n "${MR_COMMON_SOURCED:-}" ]; then
  return 0
fi
MR_COMMON_SOURCED=1

# Root directory holding one subdirectory per runner. Overridable for tests.
MR_ROOT="${MR_ROOT:-${HOME}/actions-runners}"

# Absolute path to runner N's own copy of the runner distribution.
mr_runner_dir() {
  printf '%s/runner-%s' "${MR_ROOT}" "${1:?mr_runner_dir requires a runner number}"
}

# launchd label for runner N. The prefix is configurable so two fleets
# targeting different repos can coexist on one machine.
mr_label() {
  printf '%s.%s' "${RUNNER_SERVICE_PREFIX:-com.ghrunner}" "${1:?mr_label requires a runner number}"
}

# Path to runner N's launchd agent plist.
mr_plist_path() {
  local number="${1:?mr_plist_path requires a runner number}"
  printf '%s/Library/LaunchAgents/%s.plist' "${HOME}" "$(mr_label "${number}")"
}

# Path to runner N's combined stdout/stderr log.
mr_log_path() {
  printf '%s/Library/Logs/ghrunner/%s.log' "${HOME}" "${1:?mr_log_path requires a runner number}"
}

# Verify the tools the shared library needs are actually installed. jq in
# particular is not present on a stock macOS.
mr_preflight() {
  local tool
  # Check jq first deliberately: it is the one absent from stock macOS, so it is
  # the more useful thing to name when both are missing.
  for tool in jq curl; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      echo "[runners] ERROR: '${tool}' not found on PATH. Install it (brew install ${tool})." >&2
      return 1
    fi
  done
  return 0
}

# Directory containing this library, used to locate the plist template.
# BASH_SOURCE is available in bash 3.2.
MR_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Render runner N's launchd agent plist.
#   $1 — runner number
#   $2 — absolute path to supervisor.sh
# Returns 1 if the template is missing.
mr_render_plist() {
  local number="${1:?mr_render_plist requires a runner number}"
  local supervisor="${2:?mr_render_plist requires a supervisor path}"
  local template="${MR_LIB_DIR}/../runner.plist.template"
  local out
  local log

  if [ ! -f "${template}" ]; then
    echo "[runners] ERROR: plist template not found at ${template}" >&2
    return 1
  fi

  out="$(mr_plist_path "${number}")"
  log="$(mr_log_path "${number}")"

  mkdir -p "$(dirname "${out}")" "$(dirname "${log}")"

  # `sed` with @@ delimiters: paths contain / so a / delimiter would break,
  # and @@ cannot appear in plist XML we generate.
  sed \
    -e "s|@@LABEL@@|$(mr_label "${number}")|g" \
    -e "s|@@SUPERVISOR@@|${supervisor}|g" \
    -e "s|@@RUNNER_NUMBER@@|${number}|g" \
    -e "s|@@RUNNER_DIR@@|$(mr_runner_dir "${number}")|g" \
    -e "s|@@MR_ROOT@@|${MR_ROOT}|g" \
    -e "s|@@PREFIX@@|${RUNNER_SERVICE_PREFIX:-com.ghrunner}|g" \
    -e "s|@@PATH@@|${PATH}|g" \
    -e "s|@@LOG@@|${log}|g" \
    "${template}" > "${out}"
}
