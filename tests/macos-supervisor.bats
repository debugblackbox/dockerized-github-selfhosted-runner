#!/usr/bin/env bats

load 'helpers/macos-setup'

setup() {
  set -o pipefail
  mr_test_setup
  RUNNER_DIR="${MR_ROOT}/runner-1"
  mr_test_make_runner_dist "${RUNNER_DIR}"
  export RUNNER_WORKDIR="${RUNNER_DIR}/_work"
  export RC_LIB_PATH="${BATS_TEST_DIRNAME}/../lib/runner-common.sh"
  export MR_LIB_PATH="${BATS_TEST_DIRNAME}/../macos/lib/macos-common.sh"
  SUP="${BATS_TEST_DIRNAME}/../macos/supervisor.sh"
}

teardown() {
  mr_test_teardown
}

@test "supervisor runs one full registration cycle" {
  MR_MAX_CYCLES=1 run "${SUP}" 1
  [ "$status" -eq 0 ]
  [[ "$output" == *"Configuring runner"* ]] || return 1
  [[ "$output" == *"served a job"* ]] || return 1
}

@test "supervisor leaves no stale config after a cycle" {
  MR_MAX_CYCLES=1 run "${SUP}" 1
  [ ! -f "${RUNNER_DIR}/.runner" ]
}

@test "supervisor repeats for the requested number of cycles" {
  MR_MAX_CYCLES=3 run "${SUP}" 1
  [ "$(printf '%s\n' "$output" | grep -c 'served a job')" = "3" ]
}

@test "supervisor recovers from stale config left by a hard kill" {
  touch "${RUNNER_DIR}/.runner" "${RUNNER_DIR}/.credentials"
  MR_MAX_CYCLES=1 run "${SUP}" 1
  [[ "$output" == *"Stale local config found"* ]] || return 1
  [[ "$output" != *"already configured"* ]] || return 1
}

@test "supervisor backs off when registration fails" {
  export RC_STUB_CURL_FAIL=1
  MR_MAX_CYCLES=2 run "${SUP}" 1
  [[ "$output" == *"Failed to obtain a registration token"* ]] || return 1
  [[ "$output" == *"Backing off"* ]] || return 1
  # The stubbed sleep records durations instead of waiting.
  [ -s "${RC_STUB_SLEEP_LOG}" ]
}

@test "supervisor backoff grows across consecutive failures" {
  export RC_STUB_CURL_FAIL=1
  MR_MAX_CYCLES=3 run "${SUP}" 1
  run cat "${RC_STUB_SLEEP_LOG}"
  # attempt 1 -> 2s, attempt 2 -> 4s, attempt 3 -> 8s
  [[ "$output" == *"2"* ]] || return 1
  [[ "$output" == *"4"* ]] || return 1
}

@test "supervisor does not back off on a successful cycle" {
  MR_MAX_CYCLES=1 run "${SUP}" 1
  [ ! -s "${RC_STUB_SLEEP_LOG}" ]
}

@test "supervisor resets the failure counter after a success" {
  # Make config.sh fail on the 1st and 3rd cycles but succeed on the 2nd, by
  # counting invocations in a file. If the counter reset works, the 3rd cycle's
  # backoff is 2s (attempt 1 again) rather than 8s (attempt 3).
  cat > "${RUNNER_DIR}/config.sh" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "remove" ]; then rm -f .runner .credentials; exit 0; fi
count=$(( $(cat "${MR_TESTDIR}/cfg-count" 2>/dev/null || echo 0) + 1 ))
printf '%s' "${count}" > "${MR_TESTDIR}/cfg-count"
case "${count}" in
  2) touch .runner .credentials; exit 0 ;;
  *) echo "stub config.sh: forced failure ${count}" >&2; exit 1 ;;
esac
STUB
  chmod +x "${RUNNER_DIR}/config.sh"

  MR_MAX_CYCLES=3 run "${SUP}" 1
  run cat "${RC_STUB_SLEEP_LOG}"
  # Two failures, each the FIRST after a reset, so both sleep 2s.
  # Without the reset the second would be 4s.
  [ "$output" = "2
2" ]
}

@test "supervisor requires a runner number" {
  run "${SUP}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"runner number"* ]] || return 1
}

@test "supervisor wipes the workspace but preserves runner caches" {
  mkdir -p "${RUNNER_WORKDIR}/_actions" "${RUNNER_WORKDIR}/_tool" "${RUNNER_WORKDIR}/stale"
  touch "${RUNNER_WORKDIR}/_actions/keep" "${RUNNER_WORKDIR}/_tool/keep" "${RUNNER_WORKDIR}/stale/gone"
  MR_MAX_CYCLES=1 run "${SUP}" 1
  [ -f "${RUNNER_WORKDIR}/_actions/keep" ]
  [ -f "${RUNNER_WORKDIR}/_tool/keep" ]
  [ ! -e "${RUNNER_WORKDIR}/stale" ]
}

@test "supervisor drains on SIGTERM instead of dying mid-job" {
  cat > "${RUNNER_DIR}/run.sh" <<'STUB'
#!/usr/bin/env bash
echo "STUB run.sh: blocking"
touch "${MR_TESTDIR}/run-started"
for _ in $(seq 1 100); do
  if [ -f "${MR_TESTDIR}/run-stop" ]; then break; fi
  /bin/sleep 0.1
done
echo "STUB run.sh: finished job"
STUB
  chmod +x "${RUNNER_DIR}/run.sh"

  "${SUP}" 1 > "${MR_TESTDIR}/sup.log" 2>&1 &
  local sup_pid=$!

  local waited=0
  while [ ! -f "${MR_TESTDIR}/run-started" ] && [ "${waited}" -lt 100 ]; do
    /bin/sleep 0.1
    waited=$(( waited + 1 ))
  done
  [ -f "${MR_TESTDIR}/run-started" ]

  kill -TERM "${sup_pid}"
  /bin/sleep 0.3
  touch "${MR_TESTDIR}/run-stop"
  wait "${sup_pid}" || true

  run cat "${MR_TESTDIR}/sup.log"
  # The job completed before the loop exited — a drain, not a kill.
  [[ "$output" == *"finished job"* ]] || return 1
  [[ "$output" == *"Shutdown requested"* ]] || return 1
  [ ! -f "${RUNNER_DIR}/.runner" ]
}

@test "supervisor reads credentials from .env because launchd passes none" {
  # launchd gives a job almost no environment. Run under `env -i` with only
  # what the plist actually supplies, and assert the supervisor still registers.
  cat > "${MR_TESTDIR}/dotenv" <<ENVFILE
GITHUB_OWNER=acme
GITHUB_REPO=widgets
GITHUB_PAT=pat-from-env-file
ENVFILE

  run env -i \
    PATH="${PATH}" \
    HOME="${HOME}" \
    MR_ROOT="${MR_ROOT}" \
    RUNNER_SERVICE_PREFIX="${RUNNER_SERVICE_PREFIX}" \
    MR_ENV_FILE="${MR_TESTDIR}/dotenv" \
    RUNNER_WORKDIR="${RUNNER_WORKDIR}" \
    RC_LIB_PATH="${RC_LIB_PATH}" \
    MR_LIB_PATH="${MR_LIB_PATH}" \
    RC_STUB_CURL_LOG="${RC_STUB_CURL_LOG}" \
    RC_STUB_SLEEP_LOG="${RC_STUB_SLEEP_LOG}" \
    RC_STUB_CONFIG_LOG="${RC_STUB_CONFIG_LOG}" \
    MR_MAX_CYCLES=1 \
    "${SUP}" 1
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"Configuring runner"* ]] || return 1
  # Proves the token came from the .env file, not the ambient environment.
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--token"* ]] || return 1
}

@test "supervisor finds runner-common in the staged layout" {
  # Staged layout: supervisor.sh and BOTH libraries under one lib/ dir.
  local stage="${MR_TESTDIR}/staged"
  mkdir -p "${stage}/lib"
  cp "${BATS_TEST_DIRNAME}/../macos/supervisor.sh" "${stage}/supervisor.sh"
  cp "${BATS_TEST_DIRNAME}/../macos/lib/macos-common.sh" "${stage}/lib/macos-common.sh"
  cp "${BATS_TEST_DIRNAME}/../lib/runner-common.sh" "${stage}/lib/runner-common.sh"
  chmod +x "${stage}/supervisor.sh"

  # No RC_LIB_PATH/MR_LIB_PATH: force the script's own resolution logic.
  run env -i PATH="${PATH}" HOME="${HOME}" MR_ROOT="${MR_ROOT}" \
    RUNNER_SERVICE_PREFIX="${RUNNER_SERVICE_PREFIX}" \
    GITHUB_OWNER=acme GITHUB_REPO=widgets GITHUB_PAT=pat-123 \
    RUNNER_WORKDIR="${RUNNER_WORKDIR}" \
    RC_STUB_CURL_LOG="${RC_STUB_CURL_LOG}" RC_STUB_SLEEP_LOG="${RC_STUB_SLEEP_LOG}" \
    RC_STUB_CONFIG_LOG="${RC_STUB_CONFIG_LOG}" \
    MR_ENV_FILE="${MR_TESTDIR}/no-such-env" \
    MR_MAX_CYCLES=1 "${stage}/supervisor.sh" 1
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"Configuring runner"* ]] || return 1
}

@test "supervisor does not deregister again after a completed cycle" {
  # Each cycle already deregisters. A second unconditional call at exit would
  # burn an extra remove-token request on every clean shutdown.
  MR_MAX_CYCLES=1 run "${SUP}" 1
  [ "$status" -eq 0 ]
  # The stub curl logs every URL it is asked for; count the remove-token calls.
  run grep -c 'remove-token' "${RC_STUB_CURL_LOG}"
  [ "$output" = "1" ]
}
