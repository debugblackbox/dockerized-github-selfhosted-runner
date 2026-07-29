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

@test "rc_fetch_token returns the registration token" {
  rc_derive_urls
  run rc_fetch_token registration
  [ "$status" -eq 0 ]
  [ "$output" = "STUBTOKEN" ]
}

@test "rc_fetch_token hits the registration-token endpoint" {
  rc_derive_urls
  rc_fetch_token registration
  run cat "${RC_STUB_CURL_LOG}"
  [[ "$output" == *"/actions/runners/registration-token"* ]]
}

@test "rc_fetch_token hits the remove-token endpoint" {
  rc_derive_urls
  rc_fetch_token remove
  run cat "${RC_STUB_CURL_LOG}"
  [[ "$output" == *"/actions/runners/remove-token"* ]]
}

@test "rc_fetch_token rejects an unknown kind" {
  rc_derive_urls
  run rc_fetch_token banana
  [ "$status" -eq 2 ]
  [[ "$output" == *"banana"* ]]
}

@test "rc_fetch_token fails when curl fails" {
  rc_derive_urls
  export RC_STUB_CURL_FAIL=1
  run rc_fetch_token registration
  [ "$status" -eq 1 ]
}

@test "rc_fetch_token fails when the API returns a null token" {
  rc_derive_urls
  export RC_STUB_CURL_BODY='{"token":null}'
  run rc_fetch_token registration
  [ "$status" -eq 1 ]
}

@test "rc_fetch_token fails when the response has no token field" {
  rc_derive_urls
  export RC_STUB_CURL_BODY='{"message":"Bad credentials"}'
  run rc_fetch_token registration
  [ "$status" -eq 1 ]
}

@test "rc_fetch_token emits the token with no trailing newline" {
  rc_derive_urls
  # `run` strips trailing newlines, so capture directly and append a sentinel:
  # a stray newline from the function would show up before the X.
  local captured
  captured="$(rc_fetch_token registration; printf 'X')"
  [ "$captured" = "STUBTOKENX" ]
}
