#!/usr/bin/env bats
#
# Integration test: the entrypoint must survive repeated starts.
# The root/docker-socket block is skipped by rewriting its guard to `if false`,
# so this runs unprivileged on any host.

load 'helpers/setup'

setup() {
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
  [[ "$output" == *"Configuring runner"* ]]
  [[ "$output" != *"already configured"* ]]
}

@test "entrypoint clears local config after run.sh exits" {
  run "${RC_TESTDIR}/entrypoint.sh"
  [ ! -f "${RUNNER_HOME}/.runner" ]
}

@test "entrypoint configures cleanly three times in a row" {
  for _ in 1 2 3; do
    run "${RC_TESTDIR}/entrypoint.sh"
    [[ "$output" == *"Configuring runner"* ]]
    [[ "$output" != *"already configured"* ]]
    [ ! -f "${RUNNER_HOME}/.runner" ]
  done
}

@test "entrypoint recovers from a hard kill that left stale config" {
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials"
  run "${RC_TESTDIR}/entrypoint.sh"
  [[ "$output" == *"Stale local config found"* ]]
  [[ "$output" == *"Configuring runner"* ]]
  [[ "$output" != *"already configured"* ]]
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
