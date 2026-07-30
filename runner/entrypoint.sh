#!/usr/bin/env bash
set -euo pipefail

# ── Docker socket GID fix (cross-platform) ────────────────────────────────────
# When the host mounts /var/run/docker.sock, the socket's group GID differs by OS:
#   Linux         → host's docker group GID (e.g. 108, 998, 1001, …)
#   macOS/Windows → typically 0 (root) via Docker Desktop
# We detect it at runtime and update the in-container docker group GID to match,
# so the runner user can always reach the socket regardless of host OS.
#
# `stat -c` is GNU-only and stays here deliberately: this block never runs
# outside the Linux container. Never move it into the shared library.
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

# ── Shared registration lifecycle ─────────────────────────────────────────────
# RC_LIB_PATH is overridable so the test harness can point at the repo copy.
# shellcheck source=../lib/runner-common.sh
. "${RC_LIB_PATH:-/usr/local/lib/runner-common.sh}"

RUNNER_HOME="${RUNNER_HOME:-/home/runner/actions-runner}"
export RUNNER_HOME

rc_require_env
rc_derive_urls

# Give each runner a readable name: "runner-<project>-<short-id>"
# This appears in the GitHub runner dashboard. Users can override via RUNNER_NAME in .env.
RUNNER_NAME="${RUNNER_NAME:-runner-${COMPOSE_PROJECT_NAME:-dbwrap}-$(hostname | cut -c1-8)}"
RUNNER_WORKDIR="${RUNNER_WORKDIR:-/tmp/_work}"
export RUNNER_WORKDIR

# ── Start from a clean slate ──────────────────────────────────────────────────
rc_clear_stale_config
# shellcheck disable=SC2119  # intentionally called with no argument so it falls
# back to $RUNNER_WORKDIR; the function's $1 is not the script's $1.
rc_wipe_workspace

# ── Register ──────────────────────────────────────────────────────────────────
rc_configure "${RUNNER_NAME}"

# ── Deregister on shutdown ────────────────────────────────────────────────────
# shellcheck disable=SC2329,SC2317  # invoked indirectly via `trap` below;
# both IDs are listed because shellcheck 0.9.x reports this class as SC2317
# while 0.11.x reports SC2329 — an unused disable is silently ignored, so
# listing both keeps the file clean across versions. shellcheck's
# reachability analysis misses trap-registered handlers when an unconditional
# `exit` appears later in the script (a known false positive for this rule).
cleanup() {
  echo "[runner] Received shutdown signal — deregistering runner …"
  rc_deregister
  echo "[runner] Done."
  exit 0
}
trap cleanup SIGTERM SIGINT

# ── Start the runner (foreground) ─────────────────────────────────────────────
echo "[runner] Starting …"
cd "${RUNNER_HOME}"
./run.sh &
RUNNER_PID=$!
# `wait` returns non-zero when interrupted by a trapped signal, and set -e would
# abort before cleanup could run — so tolerate a failure here and capture the code.
RUNNER_EXIT=0
wait "${RUNNER_PID}" || RUNNER_EXIT=$?

# The --ephemeral runner has finished (job complete, or GitHub tore it down).
# Clear local state so the container restart re-registers cleanly.
echo "[runner] run.sh exited with code ${RUNNER_EXIT} — clearing local config …"
rc_deregister
exit "${RUNNER_EXIT}"
