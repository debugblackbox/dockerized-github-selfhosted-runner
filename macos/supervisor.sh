#!/usr/bin/env bash
#
# Per-runner supervisor loop for the macOS backend.
#
# launchd keeps ONE of these alive per runner. Each iteration performs one
# complete ephemeral registration cycle: clear stale state, wipe the workspace,
# register, serve exactly one job, deregister. Failures back off exponentially
# so an expired PAT cannot hammer the GitHub API.
#
# Usage: supervisor.sh <runner_number>
#
# Environment:
#   MR_MAX_CYCLES  bound the number of iterations (tests only; default unlimited)
#   RC_LIB_PATH    override the shared library location (tests)
#   MR_LIB_PATH    override the backend library location (tests)

set -euo pipefail

RUNNER_NUMBER="${1:-}"
if [ -z "${RUNNER_NUMBER}" ]; then
  echo "[runner] ERROR: supervisor.sh requires a runner number" >&2
  exit 1
fi

MR_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# launchd does not pass the bootstrapping shell's environment to a job, so the
# CLI's `set -a; . .env` does NOT reach us — verified: an agent's environment
# contains no GITHUB_* at all. Source it here instead. Deliberately NOT via the
# plist's EnvironmentVariables: the plist is world-readable at 0644 in
# ~/Library/LaunchAgents, and baking the PAT in would mean re-running `up` on
# every token rotation.
MR_ENV_FILE="${MR_ENV_FILE:-${MR_SELF_DIR}/.env}"
if [ -f "${MR_ENV_FILE}" ]; then
  set -a
  # shellcheck disable=SC1090  # operator-supplied path, resolved at runtime
  . "${MR_ENV_FILE}"
  set +a
fi

# Resolve the libraries in either layout: the repo (macos/lib/… and ../lib/…)
# or the staged runtime under $MR_ROOT (both in ./lib/). Staging exists because
# macOS TCC blocks launchd agents from ~/Documents — see mr_stage_runtime.
if [ -n "${MR_LIB_PATH:-}" ]; then
  MR_LIB="${MR_LIB_PATH}"
else
  MR_LIB="${MR_SELF_DIR}/lib/macos-common.sh"
fi

if [ -n "${RC_LIB_PATH:-}" ]; then
  RC_LIB="${RC_LIB_PATH}"
elif [ -f "${MR_SELF_DIR}/lib/runner-common.sh" ]; then
  RC_LIB="${MR_SELF_DIR}/lib/runner-common.sh"
else
  RC_LIB="${MR_SELF_DIR}/../lib/runner-common.sh"
fi

# shellcheck disable=SC1090  # path resolved at runtime, both layouts supported
. "${MR_LIB}"
# shellcheck disable=SC1090
. "${RC_LIB}"

mr_preflight

RUNNER_HOME="$(mr_runner_dir "${RUNNER_NUMBER}")"
export RUNNER_HOME

RUNNER_WORKDIR="${RUNNER_WORKDIR:-${RUNNER_HOME}/_work}"
export RUNNER_WORKDIR

RUNNER_NAME="${RUNNER_NAME:-runner-$(hostname -s)-${RUNNER_NUMBER}}"

# rc_require_env aborts the shell via ${var:?} rather than returning, so it is
# called bare and deliberately not wrapped in a conditional.
rc_require_env
rc_derive_urls

# ── Graceful drain ────────────────────────────────────────────────────────────
# SIGTERM sets a flag rather than exiting immediately, so an in-flight job is
# allowed to finish. launchd sends SIGTERM on bootout.
MR_STOP=0
mr_request_stop() {
  echo "[runner] Shutdown requested — will exit after the current job."
  MR_STOP=1
}
trap mr_request_stop SIGTERM SIGINT

# ── The loop ──────────────────────────────────────────────────────────────────
cycles=0
failures=0
registered=0

while true; do
  if [ "${MR_STOP}" -eq 1 ]; then
    break
  fi

  rc_clear_stale_config
  rc_wipe_workspace

  if rc_configure "${RUNNER_NAME}"; then
    registered=1
    failures=0

    echo "[runner] Starting …"
    # run.sh serves exactly one job because the runner is --ephemeral.
    # Tolerate a non-zero exit: GitHub tearing the runner down is normal.
    ( cd "${RUNNER_HOME}" && ./run.sh ) || true

    rc_deregister
    registered=0
  else
    failures=$(( failures + 1 ))
    rc_backoff "${failures}"
  fi

  cycles=$(( cycles + 1 ))
  if [ -n "${MR_MAX_CYCLES:-}" ] && [ "${cycles}" -ge "${MR_MAX_CYCLES}" ]; then
    break
  fi
done

# Only reachable if we exited while a registration was still live. The loop
# structure makes that unreachable today — each cycle deregisters before
# looping — but keeping the invariant explicit avoids leaking a live
# registration if the loop body ever grows another exit path. Skipping it when
# nothing is registered avoids a pointless remove-token API call on every
# clean shutdown.
if [ "${registered}" -eq 1 ]; then
  rc_deregister
fi
echo "[runner] Supervisor for runner ${RUNNER_NUMBER} exiting after ${cycles} cycle(s)."
