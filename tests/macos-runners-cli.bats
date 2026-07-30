#!/usr/bin/env bats

load 'helpers/macos-setup'

setup() {
  set -o pipefail
  mr_test_setup
  CLI="${BATS_TEST_DIRNAME}/../macos/runners"

  # A tiny fixture tarball so `up` never downloads anything.
  local stage="${MR_TESTDIR}/stage"
  mkdir -p "${stage}"
  printf '#!/usr/bin/env bash\ntouch .runner\n' > "${stage}/config.sh"
  printf '#!/usr/bin/env bash\necho ran\n' > "${stage}/run.sh"
  chmod +x "${stage}/config.sh" "${stage}/run.sh"
  tar -czf "${MR_TESTDIR}/runner.tar.gz" -C "${stage}" .
  export MR_TARBALL="${MR_TESTDIR}/runner.tar.gz"
}

teardown() {
  mr_test_teardown
}

@test "up provisions the requested number of runners" {
  run "${CLI}" up 2
  [ "$status" -eq 0 ]
  [ -x "${MR_ROOT}/runner-1/config.sh" ]
  [ -x "${MR_ROOT}/runner-2/config.sh" ]
}

@test "up renders a plist per runner" {
  "${CLI}" up 2
  [ -f "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist" ]
  [ -f "${HOME}/Library/LaunchAgents/com.ghrunner.test.2.plist" ]
}

@test "up bootstraps each runner" {
  "${CLI}" up 2
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  [[ "$output" == *"bootstrap gui/$(id -u)"* ]] || return 1
  [ "$(grep -c 'bootstrap ' "${MR_STUB_LAUNCHCTL_LOG}")" = "2" ]
}

@test "up is declarative and tears down runners above the new count" {
  "${CLI}" up 3
  [ -d "${MR_ROOT}/runner-3" ]
  "${CLI}" up 1
  [ -d "${MR_ROOT}/runner-1" ]
  [ ! -d "${MR_ROOT}/runner-3" ]
  [ ! -f "${HOME}/Library/LaunchAgents/com.ghrunner.test.3.plist" ]
}

@test "up rejects a non-numeric count" {
  run "${CLI}" up banana
  [ "$status" -ne 0 ]
  [[ "$output" == *"positive integer"* ]] || return 1
}

@test "up rejects a count of zero" {
  run "${CLI}" up 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"positive integer"* ]] || return 1
}

@test "up reports failures and returns non-zero without aborting mid-fleet" {
  export MR_STUB_LAUNCHCTL_FAIL=1
  run "${CLI}" up 2
  [ "$status" -ne 0 ]
  # Both runners must still have been attempted — not aborted after the first.
  [[ "$output" == *"runner-1 failed to start"* ]] || return 1
  [[ "$output" == *"runner-2 failed to start"* ]] || return 1
  [[ "$output" == *"2 of 2 runner(s) failed to start"* ]] || return 1
}

@test "up twice in a row succeeds and is idempotent" {
  run "${CLI}" up 2
  [ "$status" -eq 0 ] || return 1
  # launchctl bootstrap exits 5 on an already-loaded label, so `up` must
  # bootout first or a re-run reports every healthy runner as failed.
  run "${CLI}" up 2
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"2 runner(s) up"* ]] || return 1
}

@test "up boots out before bootstrapping so a changed plist reloads" {
  "${CLI}" up 1
  : > "${MR_STUB_LAUNCHCTL_LOG}"
  "${CLI}" up 1
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  [[ "$output" == *"bootout gui/$(id -u)/com.ghrunner.test.1"* ]] || return 1
}

@test "start reports failures without aborting mid-fleet" {
  "${CLI}" up 2
  export MR_STUB_LAUNCHCTL_FAIL=1
  run "${CLI}" start
  [ "$status" -ne 0 ] || return 1
  # Both runners attempted, not aborted after the first.
  [[ "$output" == *"runner-1"* ]] || return 1
  [[ "$output" == *"runner-2"* ]] || return 1
}

@test "stop disables every runner durably" {
  "${CLI}" up 2
  : > "${MR_STUB_LAUNCHCTL_LOG}"
  run "${CLI}" stop
  [ "$status" -eq 0 ]
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  # `disable` is what survives a reboot; bootout alone would not.
  [ "$(grep -c 'disable gui/' "${MR_STUB_LAUNCHCTL_LOG}")" = "2" ]
  [ "$(grep -c 'bootout gui/' "${MR_STUB_LAUNCHCTL_LOG}")" = "2" ]
}

@test "start re-enables every runner" {
  "${CLI}" up 2
  "${CLI}" stop
  : > "${MR_STUB_LAUNCHCTL_LOG}"
  run "${CLI}" start
  [ "$status" -eq 0 ]
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  [ "$(grep -c 'enable gui/' "${MR_STUB_LAUNCHCTL_LOG}")" = "2" ]
}

@test "down removes plists and runner directories" {
  "${CLI}" up 2
  run "${CLI}" down
  [ "$status" -eq 0 ]
  [ ! -f "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist" ]
  [ ! -d "${MR_ROOT}/runner-1" ]
  [ ! -d "${MR_ROOT}/runner-2" ]
}

@test "down deregisters before destroying local state" {
  "${CLI}" up 1
  # `up` only provisions and bootstraps — actual registration happens inside
  # the supervisor, which is not run by these CLI tests (launchctl is
  # stubbed). Simulate a completed registration cycle so the runner looks
  # live to `down`, the way it would after the real supervisor's first cycle.
  touch "${MR_ROOT}/runner-1/.runner"
  [ -f "${MR_ROOT}/runner-1/.runner" ] || return 1
  : > "${RC_STUB_CURL_LOG}"
  run "${CLI}" down
  [ "$status" -eq 0 ] || return 1
  run cat "${RC_STUB_CURL_LOG}"
  [[ "$output" == *"remove-token"* ]] || return 1
}

@test "down without credentials warns instead of silently orphaning" {
  "${CLI}" up 1
  # See above: simulate a live-looking registration since `up` itself never
  # runs config.sh.
  touch "${MR_ROOT}/runner-1/.runner"
  run env -u GITHUB_PAT -u GITHUB_OWNER \
    MR_ROOT="${MR_ROOT}" HOME="${HOME}" PATH="${PATH}" \
    RUNNER_SERVICE_PREFIX="${RUNNER_SERVICE_PREFIX}" \
    MR_STUB_LAUNCHCTL_LOG="${MR_STUB_LAUNCHCTL_LOG}" \
    "${CLI}" down
  [ "$status" -eq 0 ] || return 1
  [[ "$output" == *"may remain registered"* ]] || return 1
}

@test "status reports each runner's state" {
  "${CLI}" up 1
  run "${CLI}" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"runner-1"* ]] || return 1
  [[ "$output" == *"provisioned"* ]] || return 1
}

@test "status on an empty fleet says so instead of failing" {
  run "${CLI}" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"No runners"* ]] || return 1
}

@test "up stages a self-contained runtime outside the repo" {
  run "${CLI}" up 1
  [ "$status" -eq 0 ] || return 1
  # macOS TCC denies launchd agents access to ~/Documents, so the agent must
  # never be pointed at a script inside the repo.
  [ -x "${MR_ROOT}/.runtime/supervisor.sh" ]
  [ -f "${MR_ROOT}/.runtime/lib/macos-common.sh" ]
  [ -f "${MR_ROOT}/.runtime/lib/runner-common.sh" ]
}

@test "the rendered plist points at the staged supervisor, not the repo" {
  "${CLI}" up 1
  run cat "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist"
  [[ "$output" == *"${MR_ROOT}/.runtime/supervisor.sh"* ]] || return 1
  [[ "$output" != *"/macos/supervisor.sh"* ]] || return 1
}

@test "a staged .env is owner-readable only" {
  printf 'GITHUB_OWNER=acme\nGITHUB_REPO=w\nGITHUB_PAT=secret\n' > "${MR_TESTDIR}/dotenv"
  MR_ENV_FILE="${MR_TESTDIR}/dotenv" "${CLI}" up 1
  if [ -f "${MR_ROOT}/.runtime/.env" ]; then
    run stat -f '%Lp' "${MR_ROOT}/.runtime/.env"
    [ "$output" = "600" ]
  fi
}

@test "down removes the staged runtime so no PAT copy is left behind" {
  "${CLI}" up 1
  [ -d "${MR_ROOT}/.runtime" ]
  run "${CLI}" down
  [ "$status" -eq 0 ] || return 1
  [ ! -d "${MR_ROOT}/.runtime" ]
}

@test "an unknown subcommand prints usage and fails" {
  run "${CLI}" frobnicate
  [ "$status" -ne 0 ]
  [[ "$output" == *"Usage"* ]] || return 1
}

@test "no subcommand prints usage and fails" {
  run "${CLI}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Usage"* ]] || return 1
}
