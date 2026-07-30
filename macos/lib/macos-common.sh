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

# Directory holding the staged copy of everything a launchd agent needs.
mr_runtime_dir() {
  printf '%s/.runtime' "${MR_ROOT}"
}

# Copy the supervisor, both libraries, and .env out of the repo into $MR_ROOT.
#
# Required because macOS TCC denies launchd agents access to ~/Documents,
# ~/Desktop and ~/Downloads unless granted Full Disk Access. A plist pointing
# at a script inside a repo under one of those directories fails with
# "Operation not permitted" and crash-loops forever. Verified: the identical
# script runs fine from ~/actions-runners and fails from ~/Documents.
#
#   $1 — absolute path to the macos/ directory in the repo
mr_stage_runtime() {
  local src="${1:?mr_stage_runtime requires the repo macos/ directory}"
  local rt
  rt="$(mr_runtime_dir)"

  mkdir -p "${rt}/lib"
  # The staged tree may hold a PAT, so keep it owner-only.
  chmod 700 "${MR_ROOT}" "${rt}" 2>/dev/null || true

  cp "${src}/supervisor.sh" "${rt}/supervisor.sh"
  cp "${src}/lib/macos-common.sh" "${rt}/lib/macos-common.sh"
  cp "${src}/../lib/runner-common.sh" "${rt}/lib/runner-common.sh"
  chmod 755 "${rt}/supervisor.sh"

  if [ -f "${src}/.env" ]; then
    cp "${src}/.env" "${rt}/.env"
    chmod 600 "${rt}/.env"
  fi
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

# Escape XML metacharacters so an interpolated value cannot break the plist.
#
# `&` MUST be replaced first: escaping `<` first would turn "a<b" into
# "a&lt;b" and the subsequent `&` pass would mangle it to "a&amp;lt;b".
# Verified on bash 3.2.57. No backslash before `&` in the replacement —
# bash parameter substitution gives it no special meaning (unlike sed).
mr__xml_escape() {
  local s="${1:-}"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  printf '%s' "${s}"
}

# Render runner N's launchd agent plist.
#   $1 — runner number
#   $2 — absolute path to supervisor.sh
# Returns 1 if the template is missing or the supervisor path is not absolute.
mr_render_plist() {
  local number="${1:?mr_render_plist requires a runner number}"
  local supervisor="${2:?mr_render_plist requires a supervisor path}"
  local template="${MR_LIB_DIR}/../runner.plist.template"
  local out log tmp line
  local e_label e_sup e_num e_dir e_root e_prefix e_path e_log

  if [ ! -f "${template}" ]; then
    echo "[runners] ERROR: plist template not found at ${template}" >&2
    return 1
  fi

  # launchd needs an absolute ProgramArguments path; a relative one renders a
  # plausible plist that only fails later, at load time.
  case "${supervisor}" in
    /*) ;;
    *)  echo "[runners] ERROR: supervisor path must be absolute: ${supervisor}" >&2; return 1 ;;
  esac

  out="$(mr_plist_path "${number}")"
  log="$(mr_log_path "${number}")"
  mkdir -p "$(dirname "${out}")" "$(dirname "${log}")"

  # Escape once, up front.
  e_label="$(mr__xml_escape "$(mr_label "${number}")")"
  e_sup="$(mr__xml_escape "${supervisor}")"
  e_num="$(mr__xml_escape "${number}")"
  e_dir="$(mr__xml_escape "$(mr_runner_dir "${number}")")"
  e_root="$(mr__xml_escape "${MR_ROOT}")"
  e_prefix="$(mr__xml_escape "${RUNNER_SERVICE_PREFIX:-com.ghrunner}")"
  e_path="$(mr__xml_escape "${PATH}")"
  e_log="$(mr__xml_escape "${log}")"

  # Substitute with bash parameter expansion rather than sed: sed treats `&`
  # in the replacement as "the matched text" and breaks outright if a value
  # contains the `|` delimiter. Render to a temp file and move it into place,
  # so a failure part-way cannot leave a truncated plist where a valid one was.
  tmp="${out}.tmp.$$"
  : > "${tmp}"
  while IFS= read -r line || [ -n "${line}" ]; do
    line="${line//@@LABEL@@/${e_label}}"
    line="${line//@@SUPERVISOR@@/${e_sup}}"
    line="${line//@@RUNNER_NUMBER@@/${e_num}}"
    line="${line//@@RUNNER_DIR@@/${e_dir}}"
    line="${line//@@MR_ROOT@@/${e_root}}"
    line="${line//@@PREFIX@@/${e_prefix}}"
    line="${line//@@PATH@@/${e_path}}"
    line="${line//@@LOG@@/${e_log}}"
    printf '%s\n' "${line}" >> "${tmp}"
  done < "${template}"

  mv "${tmp}" "${out}"
}

# The launchd domain for the current user's GUI session.
mr_domain() {
  printf 'gui/%s' "$(id -u)"
}

# Load runner N's agent and clear any durable disable flag.
#
# `enable` MUST come first: once a label has been disabled, launchd refuses to
# bootstrap it and reports success anyway, which looks like a silent no-op.
mr_bootstrap() {
  local number="${1:?mr_bootstrap requires a runner number}"
  local domain
  domain="$(mr_domain)"

  launchctl enable "${domain}/$(mr_label "${number}")" 2>/dev/null || true
  launchctl bootstrap "${domain}" "$(mr_plist_path "${number}")"
}

# Unload runner N's agent. Always returns 0 — "not loaded" is a normal state
# when stopping something that was never started.
mr_bootout() {
  local number="${1:?mr_bootout requires a runner number}"
  launchctl bootout "$(mr_domain)/$(mr_label "${number}")" 2>/dev/null || true
  return 0
}

# Stop runner N in a way that survives a reboot.
#
# `bootout` alone is NOT durable: a plist in ~/Library/LaunchAgents is
# re-bootstrapped at the next login. `disable` writes launchd's override
# database, which persists. Both are required.
mr_disable() {
  local number="${1:?mr_disable requires a runner number}"
  launchctl disable "$(mr_domain)/$(mr_label "${number}")" 2>/dev/null || true
  mr_bootout "${number}"
  return 0
}

# Is runner N's agent currently loaded?
mr_is_loaded() {
  local number="${1:?mr_is_loaded requires a runner number}"
  launchctl print "$(mr_domain)/$(mr_label "${number}")" >/dev/null 2>&1
}

# Pinned runner version. Bump deliberately — a floating "latest" makes
# fleet behaviour non-reproducible.
mr_runner_version() {
  printf '%s' "${RUNNER_VERSION:-2.332.0}"
}

# Download URL for the macOS runner tarball matching this host's architecture.
mr_download_url() {
  local arch
  case "$(uname -m)" in
    arm64|aarch64) arch="arm64" ;;
    *)             arch="x64"   ;;
  esac
  printf 'https://github.com/actions/runner/releases/download/v%s/actions-runner-osx-%s-%s.tar.gz' \
    "$(mr_runner_version)" "${arch}" "$(mr_runner_version)"
}

# Remove a partially-provisioned runner directory so a retry starts clean.
# Refuses any path that is not under MR_ROOT — this function runs `rm -rf`.
mr__discard_runner_dir() {
  local number="${1:?mr__discard_runner_dir requires a runner number}"
  local dir
  dir="$(mr_runner_dir "${number}")"
  case "${dir}" in
    "${MR_ROOT}"/runner-*) rm -rf "${dir}" ;;
    *) echo "[runners] ERROR: refusing to remove unexpected path ${dir}" >&2; return 1 ;;
  esac
  return 0
}

# Ensure runner N has its own copy of the runner distribution.
# Idempotent: returns immediately if config.sh is already present.
#   MR_TARBALL — install from this local archive instead of downloading.
# On any failure the partially-provisioned directory is discarded, so a retry
# starts clean and the idempotency check above can never see a broken install.
mr_provision() {
  local number="${1:?mr_provision requires a runner number}"
  local dir tarball url
  local downloaded=0
  dir="$(mr_runner_dir "${number}")"

  if [ -x "${dir}/config.sh" ]; then
    echo "[runners] runner-${number} already provisioned."
    return 0
  fi

  mkdir -p "${dir}"

  if [ -n "${MR_TARBALL:-}" ]; then
    if [ ! -f "${MR_TARBALL}" ]; then
      echo "[runners] ERROR: MR_TARBALL not found: ${MR_TARBALL}" >&2
      return 1
    fi
    tarball="${MR_TARBALL}"
  else
    tarball="${dir}/runner.tar.gz"
    downloaded=1
    url="$(mr_download_url)"
    echo "[runners] Downloading runner $(mr_runner_version) for runner-${number} …"
    if ! curl -fsSL "${url}" -o "${tarball}"; then
      echo "[runners] ERROR: failed to download ${url}" >&2
      rm -f "${tarball}"
      mr__discard_runner_dir "${number}"
      return 1
    fi
  fi

  echo "[runners] Extracting runner distribution into ${dir} …"
  # GUARDED deliberately. A bare `tar` under `set -e` aborts the whole caller
  # at this line, so neither the cleanup below nor the config.sh sanity check
  # would ever run — and a partial extraction that happened to include an
  # executable config.sh would make the idempotency check above report a
  # broken install as "already provisioned". Verified on bash 3.2.57.
  if ! tar -xzf "${tarball}" -C "${dir}"; then
    echo "[runners] ERROR: failed to extract ${tarball} into ${dir}" >&2
    mr__discard_runner_dir "${number}"
    return 1
  fi

  if [ "${downloaded}" -eq 1 ]; then
    rm -f "${tarball}"
  fi

  if [ ! -x "${dir}/config.sh" ]; then
    echo "[runners] ERROR: extraction did not produce an executable config.sh in ${dir}" >&2
    mr__discard_runner_dir "${number}"
    return 1
  fi
}
