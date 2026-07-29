#!/usr/bin/env bats

load 'helpers/setup'

setup() {
  rc_test_setup
  # shellcheck source=/dev/null
  source "${BATS_TEST_DIRNAME}/../lib/runner-common.sh"
}

teardown() {
  rc_test_teardown
}

@test "rc_require_env accepts a complete repo-level environment" {
  run rc_require_env
  [ "$status" -eq 0 ]
}

@test "rc_require_env accepts an empty GITHUB_REPO for org-level runners" {
  GITHUB_REPO=""
  run rc_require_env
  [ "$status" -eq 0 ]
}

@test "rc_require_env fails when GITHUB_PAT is missing" {
  unset GITHUB_PAT
  run rc_require_env
  [ "$status" -ne 0 ]
  [[ "$output" == *"GITHUB_PAT"* ]]
}

@test "rc_require_env fails when GITHUB_REPO is entirely unset" {
  unset GITHUB_REPO
  run rc_require_env
  [ "$status" -ne 0 ]
  [[ "$output" == *"GITHUB_REPO"* ]]
}

@test "rc_require_env fails when RUNNER_HOME is missing" {
  unset RUNNER_HOME
  run rc_require_env
  [ "$status" -ne 0 ]
  [[ "$output" == *"RUNNER_HOME"* ]]
}

@test "rc_derive_urls builds repo-level URLs" {
  rc_derive_urls
  [ "$RC_REGISTRATION_URL" = "https://github.com/acme/widgets" ]
  [ "$RC_TOKEN_API_BASE" = "https://api.github.com/repos/acme/widgets/actions/runners" ]
}

@test "rc_derive_urls builds org-level URLs when GITHUB_REPO is empty" {
  GITHUB_REPO=""
  rc_derive_urls
  [ "$RC_REGISTRATION_URL" = "https://github.com/acme" ]
  [ "$RC_TOKEN_API_BASE" = "https://api.github.com/orgs/acme/actions/runners" ]
}

@test "sourcing the library twice is a no-op" {
  source "${BATS_TEST_DIRNAME}/../lib/runner-common.sh"
  run rc_require_env
  [ "$status" -eq 0 ]
}
