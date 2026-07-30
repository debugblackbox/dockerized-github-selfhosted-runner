#!/usr/bin/env bats

load 'helpers/macos-setup'

setup() {
  set -o pipefail
  mr_test_setup
  # shellcheck source=/dev/null
  source "${BATS_TEST_DIRNAME}/../macos/lib/macos-common.sh"
}

teardown() {
  mr_test_teardown
}

@test "mr_runner_dir builds a numbered path under MR_ROOT" {
  run mr_runner_dir 3
  [ "$status" -eq 0 ]
  [ "$output" = "${MR_ROOT}/runner-3" ]
}

@test "mr_runner_dir emits no trailing newline" {
  local captured
  captured="$(mr_runner_dir 3; printf 'X')"
  [ "$captured" = "${MR_ROOT}/runner-3X" ]
}

@test "mr_label uses the configured service prefix" {
  run mr_label 2
  [ "$output" = "com.ghrunner.test.2" ]
}

@test "mr_label falls back to com.ghrunner when no prefix is set" {
  unset RUNNER_SERVICE_PREFIX
  run mr_label 2
  [ "$output" = "com.ghrunner.2" ]
}

@test "mr_plist_path lives in the user LaunchAgents directory" {
  run mr_plist_path 1
  [ "$output" = "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist" ]
}

@test "mr_log_path lives under Library/Logs/ghrunner" {
  run mr_log_path 4
  [ "$output" = "${HOME}/Library/Logs/ghrunner/4.log" ]
}

@test "mr_preflight succeeds when jq and curl are present" {
  run mr_preflight
  [ "$status" -eq 0 ]
}

@test "mr_preflight fails and names the missing tool" {
  # An empty PATH dir first means jq resolves nowhere.
  mkdir -p "${MR_TESTDIR}/empty"
  local old_path="${PATH}"
  PATH="${MR_TESTDIR}/empty"
  run mr_preflight
  # Restore PATH immediately: bats runs setup/test/teardown in one process,
  # so leaving PATH truncated here would break teardown's rm (and bats-core's
  # own internal cleanup) for the rest of this test invocation.
  PATH="${old_path}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"jq"* ]]
}

@test "mr_plist_path fails when given no runner number" {
  # Regression guard: the ${1:?} check must not be nested inside a $(...),
  # where the subshell's non-zero exit is discarded and the function returns
  # a plausible-but-wrong path like ".../LaunchAgents/.plist" with status 0.
  run mr_plist_path
  [ "$status" -ne 0 ]
  [[ "$output" != *"LaunchAgents/.plist"* ]]
}

@test "mr_label emits no trailing newline" {
  local captured
  captured="$(mr_label 2; printf 'X')"
  [ "$captured" = "com.ghrunner.test.2X" ]
}

@test "mr_plist_path emits no trailing newline" {
  local captured
  captured="$(mr_plist_path 1; printf 'X')"
  [ "$captured" = "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plistX" ]
}

@test "mr_log_path emits no trailing newline" {
  local captured
  captured="$(mr_log_path 4; printf 'X')"
  [ "$captured" = "${HOME}/Library/Logs/ghrunner/4.logX" ]
}
