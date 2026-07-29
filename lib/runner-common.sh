# shellcheck shell=bash
# Shared registration lifecycle for GitHub Actions self-hosted runners.
#
# SOURCE this file; never execute it. Targets bash 3.2 (macOS system bash) —
# no associative arrays, no ${var^^}, no mapfile. See
# docs/superpowers/specs/2026-07-30-multi-os-runners-design.md
#
# Callers must set: GITHUB_OWNER, GITHUB_REPO, GITHUB_PAT, RUNNER_HOME
# and must call rc_derive_urls before any function that reaches the API.
#
# Public functions are rc_*; internal helpers are rc__*.

# Guard against double-sourcing.
if [ -n "${RC_COMMON_SOURCED:-}" ]; then
  return 0
fi
RC_COMMON_SOURCED=1

# Validate the environment every other function depends on. Uses ${var:?}
# so the failure message names the offending variable.
# GITHUB_REPO uses ${var?} (no colon) because an EMPTY value is legal —
# it selects an org-level runner — but an unset one is a mistake.
rc_require_env() {
  : "${GITHUB_OWNER:?GITHUB_OWNER is required (e.g. my-org or my-user)}"
  : "${GITHUB_REPO?GITHUB_REPO is required (empty string for an org-level runner)}"
  : "${GITHUB_PAT:?GITHUB_PAT (Personal Access Token) is required}"
  : "${RUNNER_HOME:?RUNNER_HOME is required (path to the actions-runner directory)}"
}

# Set RC_REGISTRATION_URL and RC_TOKEN_API_BASE from the owner/repo pair.
# Token endpoints are formed by appending /registration-token or /remove-token.
# shellcheck disable=SC2034  # sourced library: these globals are consumed by
# functions added in later tasks (rc_fetch_token, rc_configure, ...) and by
# the bats tests, none of which shellcheck sees when linting this file alone.
rc_derive_urls() {
  if [ -n "${GITHUB_REPO}" ]; then
    RC_REGISTRATION_URL="https://github.com/${GITHUB_OWNER}/${GITHUB_REPO}"
    RC_TOKEN_API_BASE="https://api.github.com/repos/${GITHUB_OWNER}/${GITHUB_REPO}/actions/runners"
  else
    RC_REGISTRATION_URL="https://github.com/${GITHUB_OWNER}"
    RC_TOKEN_API_BASE="https://api.github.com/orgs/${GITHUB_OWNER}/actions/runners"
  fi
}

# Fetch a short-lived runner token from the GitHub API.
#   $1 — "registration" (to join) or "remove" (to deregister)
# Prints the token on stdout. Returns 1 on API/parse failure, 2 on bad input.
rc_fetch_token() {
  local kind="${1:-}"
  local token

  case "${kind}" in
    registration|remove) ;;
    *)
      echo "[runner] rc_fetch_token: expected 'registration' or 'remove', got '${kind}'" >&2
      return 2
      ;;
  esac

  # Failure detection relies on pipefail: curl's exit code must propagate through jq.
  # Do not split this into two steps; that would lose curl-failure detection.
  token=$(curl -fsSL \
    -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GITHUB_PAT}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${RC_TOKEN_API_BASE}/${kind}-token" | jq -r '.token') || return 1

  if [ -z "${token}" ] || [ "${token}" = "null" ]; then
    return 1
  fi

  printf '%s' "${token}"
}

# Print the default label set for the current host: self-hosted,<os>,<arch>
# Uses `case` and `tr` rather than associative arrays or ${var,,} so this
# runs on macOS's bash 3.2.
rc_default_labels() {
  local os
  local arch

  case "$(uname -s)" in
    Darwin) os="macOS" ;;
    Linux)  os="linux" ;;
    *)      os="$(uname -s | tr '[:upper:]' '[:lower:]')" ;;
  esac

  case "$(uname -m)" in
    x86_64|amd64)  arch="x64" ;;
    aarch64|arm64) arch="arm64" ;;
    armv7l|arm)    arch="arm" ;;
    *)             arch="$(uname -m)" ;;
  esac

  printf 'self-hosted,%s,%s' "${os}" "${arch}"
}

# Delete the runner's local registration files. Always succeeds.
rc__rm_config_files() {
  # Filenames verified against actions-runner 2.332.0: the runner writes
  # .credentials_rsaparams (its plaintext RSA private key) and
  # .credentials_migrated. There is no .credentials_rsa. The glob covers all
  # current and future .credentials* variants so this cannot drift again.
  rm -f "${RUNNER_HOME}"/.runner \
        "${RUNNER_HOME}"/.runner_migrated \
        "${RUNNER_HOME}"/.credentials*
  return 0
}

# Best-effort deregistration from GitHub, followed by local file removal.
# This is the SINGLE deregistration path — rc_clear_stale_config delegates
# here rather than repeating the token fetch and config.sh call.
# Always returns 0: by the time this runs the runner may already be gone
# server-side, which is the normal case and must not trip errexit.
rc_deregister() {
  local remove_token
  if remove_token=$(rc_fetch_token remove); then
    ( cd "${RUNNER_HOME}" && ./config.sh remove --token "${remove_token}" ) >/dev/null || true
  else
    echo "[runner] WARN: could not fetch a remove token — deleting config files directly." >&2
  fi
  rc__rm_config_files
}

# Clear leftover local config from a previous container/process life.
#
# An --ephemeral runner is single-use: it exits after one job, or when GitHub
# tears it down server-side. A restart reuses the same filesystem, so .runner
# and .credentials survive — and config.sh refuses to run when they exist
# ("Cannot configure the runner because it is already configured"). --replace
# does not help: it resolves a server-side name collision, and the local check
# happens first. So every start must begin from a clean slate.
rc_clear_stale_config() {
  if [ ! -f "${RUNNER_HOME}/.runner" ]; then
    return 0
  fi

  echo "[runner] Stale local config found — clearing it before reconfiguring …"
  rc_deregister
}

# Clear the runner work directory so each job starts from a clean workspace,
# while preserving the runner's own caches.
#
# _actions (downloaded action repos) and _tool (RUNNER_TOOL_CACHE) live inside
# the work directory but must survive: ephemeral runners restart after every
# job, so deleting them would make every job re-download its actions and
# re-install its toolchains.
#
#   $1 — absolute path (defaults to $RUNNER_WORKDIR)
#
# Refuses anything that is not a plausible absolute work directory. This runs
# `rm -rf` on a caller-supplied path, so the guard is the important part.
rc_wipe_workspace() {
  local workdir="${1:-${RUNNER_WORKDIR:-}}"
  local entry

  case "${workdir}" in
    ""|"/")   echo "[runner] ERROR: refusing to wipe workspace path '${workdir}'" >&2; return 1 ;;
    *..*)     echo "[runner] ERROR: refusing workspace path containing '..': '${workdir}'" >&2; return 1 ;;
    /*/*)     ;;
    *)        echo "[runner] ERROR: workspace path must be absolute with at least two components: '${workdir}'" >&2; return 1 ;;
  esac

  mkdir -p "${workdir}"

  echo "[runner] Clearing workspace ${workdir} (preserving _actions and _tool) …"
  for entry in "${workdir}"/* "${workdir}"/.[!.]*; do
    [ -e "${entry}" ] || continue
    case "${entry##*/}" in
      _actions|_tool) continue ;;
    esac
    rm -rf "${entry}"
  done
}

# Sleep for min(2^attempt, 300) seconds so a persistent failure (expired PAT,
# GitHub 5xx) degrades gracefully instead of hammering the API.
#   $1 — attempt number, 1-based
rc_backoff() {
  local attempt="${1:-1}"
  local exponent="${attempt}"
  local delay

  # Clamp the exponent before shifting. `1 << 63` overflows to a negative
  # value in 64-bit shell arithmetic and `1 << 64` wraps to 1 — either would
  # slip past the cap below and hand `sleep` a negative or far-too-small
  # argument. 2^9 = 512 already exceeds the 300s cap, so clamping the
  # exponent to [0, 9] cannot change any resulting delay.
  if [ "${exponent}" -lt 0 ]; then
    exponent=0
  elif [ "${exponent}" -gt 9 ]; then
    exponent=9
  fi

  delay=$(( 1 << exponent ))

  if [ "${delay}" -gt 300 ]; then
    delay=300
  fi

  echo "[runner] Backing off ${delay}s (attempt ${attempt}) …"
  sleep "${delay}"
}

# Register the runner with GitHub as a single-use (ephemeral) runner.
#   $1 — runner name as shown in the GitHub UI
# Returns 1 if no runner name is given, or if no registration token can be
# obtained; otherwise propagates config.sh's exit status.
rc_configure() {
  if [ -z "${1:-}" ]; then
    echo "[runner] ERROR: rc_configure requires a runner name" >&2
    return 1
  fi

  local name="$1"
  local token
  local labels

  echo "[runner] Fetching registration token from ${RC_TOKEN_API_BASE}/registration-token …"
  if ! token=$(rc_fetch_token registration); then
    echo "[runner] ERROR: Failed to obtain a registration token. Check GITHUB_PAT and org/repo settings." >&2
    return 1
  fi

  # RUNNER_LABELS is an absolute override, not additive — a value carried over
  # from another host will mislabel this one.
  labels="${RUNNER_LABELS:-$(rc_default_labels)}"

  echo "[runner] Configuring runner '${name}' → ${RC_REGISTRATION_URL}"
  ( cd "${RUNNER_HOME}" && ./config.sh \
      --unattended \
      --replace \
      --url "${RC_REGISTRATION_URL}" \
      --token "${token}" \
      --name "${name}" \
      --labels "${labels}" \
      --runnergroup "${RUNNER_GROUP:-Default}" \
      --work "${RUNNER_WORKDIR:-_work}" \
      --ephemeral )
}
