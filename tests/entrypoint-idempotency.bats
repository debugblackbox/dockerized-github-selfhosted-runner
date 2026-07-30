#!/usr/bin/env bats
#
# Integration test: the entrypoint must survive repeated starts.
# The root/docker-socket block is skipped by rewriting its guard to `if false`,
# so this runs unprivileged on any host.

load 'helpers/setup'

setup() {
  set -o pipefail
  rc_test_setup

  # Stub run.sh: exits non-zero, mimicking a server-side teardown.
  cat > "${RUNNER_HOME}/run.sh" <<'STUB'
#!/usr/bin/env bash
echo "STUB run.sh: listening, then torn down"
exit 1
STUB
  chmod +x "${RUNNER_HOME}/run.sh"

  # Neutralise the root re-exec block and install the entrypoint under test.
  sed 's|^if \[ "$(id -u)" = "0" \]; then|if false; then|' \
    "${BATS_TEST_DIRNAME}/../runner/entrypoint.sh" > "${RC_TESTDIR}/entrypoint.sh"
  chmod +x "${RC_TESTDIR}/entrypoint.sh"

  export RC_LIB_PATH="${BATS_TEST_DIRNAME}/../lib/runner-common.sh"
  export RUNNER_WORKDIR="${RC_TESTDIR}/_work"
}

teardown() {
  rc_test_teardown
}

@test "entrypoint configures the runner on a clean start" {
  run "${RC_TESTDIR}/entrypoint.sh"
  [[ "$output" == *"Configuring runner"* ]] || return 1
  [[ "$output" != *"already configured"* ]] || return 1
}

@test "entrypoint clears local config after run.sh exits" {
  run "${RC_TESTDIR}/entrypoint.sh"
  [ ! -f "${RUNNER_HOME}/.runner" ]
}

@test "entrypoint configures cleanly three times in a row" {
  for _ in 1 2 3; do
    run "${RC_TESTDIR}/entrypoint.sh"
    [[ "$output" == *"Configuring runner"* ]] || return 1
    [[ "$output" != *"already configured"* ]] || return 1
    [ ! -f "${RUNNER_HOME}/.runner" ]
  done
}

@test "entrypoint recovers from a hard kill that left stale config" {
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials"
  run "${RC_TESTDIR}/entrypoint.sh"
  [[ "$output" == *"Stale local config found"* ]] || return 1
  [[ "$output" == *"Configuring runner"* ]] || return 1
  [[ "$output" != *"already configured"* ]] || return 1
}

@test "entrypoint wipes the workspace between runs" {
  mkdir -p "${RUNNER_WORKDIR}/stale"
  touch "${RUNNER_WORKDIR}/stale/artifact.txt"
  run "${RC_TESTDIR}/entrypoint.sh"
  [ ! -e "${RUNNER_WORKDIR}/stale" ]
}

@test "entrypoint propagates run.sh's exit code" {
  run "${RC_TESTDIR}/entrypoint.sh"
  [ "$status" -eq 1 ]
}

@test "entrypoint deregisters on SIGTERM" {
  # A run.sh that blocks, so the entrypoint is still waiting when we signal it.
  # Self-limiting (max ~10s) so a failed assertion cannot leak a stuck process,
  # and it polls with /bin/sleep to bypass the stubbed `sleep` on PATH.
  cat > "${RUNNER_HOME}/run.sh" <<'STUB'
#!/usr/bin/env bash
echo "STUB run.sh: blocking until told to stop"
touch "${RC_TESTDIR}/run-started"
for _ in $(seq 1 100); do
  if [ -f "${RC_TESTDIR}/run-stop" ]; then break; fi
  /bin/sleep 0.1
done
STUB
  chmod +x "${RUNNER_HOME}/run.sh"

  "${RC_TESTDIR}/entrypoint.sh" > "${RC_TESTDIR}/sigterm.log" 2>&1 &
  local ep_pid=$!

  # Wait for run.sh to actually be running before signalling.
  local waited=0
  while [ ! -f "${RC_TESTDIR}/run-started" ] && [ "${waited}" -lt 100 ]; do
    /bin/sleep 0.1
    waited=$(( waited + 1 ))
  done
  [ -f "${RC_TESTDIR}/run-started" ]

  kill -TERM "${ep_pid}"
  wait "${ep_pid}" || true
  touch "${RC_TESTDIR}/run-stop"

  run cat "${RC_TESTDIR}/sigterm.log"
  [[ "$output" == *"Received shutdown signal"* ]] || return 1
  [[ "$output" == *"Done."* ]] || return 1
  [ ! -f "${RUNNER_HOME}/.runner" ]
}
