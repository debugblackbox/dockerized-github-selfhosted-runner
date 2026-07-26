#!/usr/bin/env bash
set -euo pipefail

# ── Docker socket GID fix (cross-platform) ────────────────────────────────────
# When the host mounts /var/run/docker.sock, the socket's group GID differs by OS:
#   Linux         → host's docker group GID (e.g. 108, 998, 1001, …)
#   macOS/Windows → typically 0 (root) via Docker Desktop
# We detect it at runtime and update the in-container docker group GID to match,
# so the runner user can always reach the socket regardless of host OS.
if [ "$(id -u)" = "0" ]; then
  SOCK=/var/run/docker.sock
  if [ -S "$SOCK" ]; then
    SOCK_GID=$(stat -c '%g' "$SOCK")
    CURRENT_GID=$(getent group docker | cut -d: -f3)
    if [ "$SOCK_GID" = "0" ]; then
      # macOS / Windows Docker Desktop: socket is owned by root (GID 0).
      # We can't groupmod docker to GID 0 (already taken by root), so instead
      # we chown the socket to the docker group inside the container.
      chown root:docker "$SOCK"
      chmod 660 "$SOCK"
    elif [ "$SOCK_GID" != "$CURRENT_GID" ]; then
      # Linux: sync the docker group GID to match the host socket's GID.
      groupmod -g "$SOCK_GID" docker
    fi
    usermod -aG docker runner
  fi
  # Re-exec as the runner user now that the socket is accessible.
  # -H resets HOME to /home/runner (prevents EACCES on /root/.gitconfig).
  # -E preserves the rest of the environment (GITHUB_*, RUNNER_*, etc.).
  exec sudo -u runner -H -E "$0" "$@"
fi

# ── Required environment variables ────────────────────────────────────────────
: "${GITHUB_OWNER:?GITHUB_OWNER is required (e.g. my-org or my-user)}"
: "${GITHUB_REPO?GITHUB_REPO is required (leave empty string for org-level runner)}"
: "${GITHUB_PAT:?GITHUB_PAT (Personal Access Token) is required}"

# Give each runner a readable name: "runner-<project>-<short-id>"
# This appears in the GitHub runner dashboard. Users can override via RUNNER_NAME in .env.
RUNNER_NAME="${RUNNER_NAME:-runner-${COMPOSE_PROJECT_NAME:-dbwrap}-$(hostname | cut -c1-8)}"
RUNNER_LABELS="${RUNNER_LABELS:-self-hosted,linux,arm64}"
RUNNER_GROUP="${RUNNER_GROUP:-Default}"
RUNNER_WORKDIR="${RUNNER_WORKDIR:-/tmp/_work}"

# ── Derive the registration URL & token endpoint ──────────────────────────────
if [[ -n "${GITHUB_REPO}" ]]; then
  REGISTRATION_URL="https://github.com/${GITHUB_OWNER}/${GITHUB_REPO}"
  TOKEN_API="https://api.github.com/repos/${GITHUB_OWNER}/${GITHUB_REPO}/actions/runners/registration-token"
else
  # Org-level runner
  REGISTRATION_URL="https://github.com/${GITHUB_OWNER}"
  TOKEN_API="https://api.github.com/orgs/${GITHUB_OWNER}/actions/runners/registration-token"
fi

# Fetch a short-lived runner token from the GitHub API.
#   $1 — "registration" (to join) or "remove" (to deregister)
# Echoes the token on stdout; returns non-zero if the API call or parse fails.
fetch_token() {
  local kind="$1" api token
  api="${TOKEN_API/registration-token/${kind}-token}"
  token=$(curl -fsSL \
    -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GITHUB_PAT}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${api}" | jq -r '.token') || return 1
  [[ -n "${token}" && "${token}" != "null" ]] || return 1
  printf '%s' "${token}"
}

# ── Clear stale local config from a previous container life ───────────────────
# An --ephemeral runner is single-use: it exits after one job, or when GitHub
# tears it down server-side. With `restart: unless-stopped` Docker restarts the
# SAME container, so .runner / .credentials from the previous registration are
# still on disk — and config.sh refuses to run when they are ("Cannot configure
# the runner because it is already configured"). --replace does not help: it
# only resolves a server-side name collision, and the local check happens first.
# So every start must begin from a clean slate.
if [[ -f .runner ]]; then
  echo "[runner] Stale local config found — clearing it before reconfiguring …"
  if REMOVE_TOKEN=$(fetch_token remove); then
    # Best effort: the server-side runner is usually already gone (that is why
    # we restarted), in which case remove fails but still deletes local files.
    ./config.sh remove --token "${REMOVE_TOKEN}" || true
  else
    echo "[runner] WARN: could not fetch a remove token — deleting config files directly." >&2
  fi
  rm -f .runner .credentials .credentials_rsa .runner_migrated
fi

echo "[runner] Fetching registration token from ${TOKEN_API} …"
if ! REG_TOKEN=$(fetch_token registration); then
  echo "[runner] ERROR: Failed to obtain a registration token. Check GITHUB_PAT and org/repo settings." >&2
  exit 1
fi

# ── Configure the runner ──────────────────────────────────────────────────────
echo "[runner] Configuring runner '${RUNNER_NAME}' → ${REGISTRATION_URL}"
./config.sh \
  --unattended \
  --replace \
  --url "${REGISTRATION_URL}" \
  --token "${REG_TOKEN}" \
  --name "${RUNNER_NAME}" \
  --labels "${RUNNER_LABELS}" \
  --runnergroup "${RUNNER_GROUP}" \
  --work "${RUNNER_WORKDIR}" \
  --ephemeral

# ── Deregister and clear local config ────────────────────────────────────────
# Runs both on SIGTERM/SIGINT and after run.sh exits by itself, so the next
# container start always finds a clean slate. Never fails the script: by the
# time we get here the runner may already be gone from GitHub's side.
deregister() {
  local remove_token
  if remove_token=$(fetch_token remove); then
    ./config.sh remove --token "${remove_token}" >/dev/null 2>&1 || true
  fi
  rm -f .runner .credentials .credentials_rsa .runner_migrated
}

cleanup() {
  echo "[runner] Received shutdown signal — deregistering runner …"
  deregister
  echo "[runner] Done."
  exit 0
}

trap cleanup SIGTERM SIGINT

# ── Start the runner (foreground) ─────────────────────────────────────────────
echo "[runner] Starting …"
./run.sh &
RUNNER_PID=$!
# `wait` returns non-zero when interrupted by a trapped signal, and set -e would
# abort before cleanup could run — so tolerate a failure here and capture the code.
RUNNER_EXIT=0
wait "${RUNNER_PID}" || RUNNER_EXIT=$?

# The --ephemeral runner has finished (job complete, or GitHub tore it down).
# Clear local state so the container restart re-registers cleanly.
echo "[runner] run.sh exited with code ${RUNNER_EXIT} — clearing local config …"
deregister
exit "${RUNNER_EXIT}"
