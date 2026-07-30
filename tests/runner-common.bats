#!/usr/bin/env bats

load 'helpers/setup'

setup() {
  set -o pipefail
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
  [[ "$output" == *"GITHUB_PAT"* ]] || return 1
}

@test "rc_require_env fails when GITHUB_REPO is entirely unset" {
  unset GITHUB_REPO
  run rc_require_env
  [ "$status" -ne 0 ]
  [[ "$output" == *"GITHUB_REPO"* ]] || return 1
}

@test "rc_require_env fails when RUNNER_HOME is missing" {
  unset RUNNER_HOME
  run rc_require_env
  [ "$status" -ne 0 ]
  [[ "$output" == *"RUNNER_HOME"* ]] || return 1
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
  # Override a function, re-source, and assert the override SURVIVED —
  # which is only true if the guard made the second source return early.
  rc_require_env() { return 42; }
  source "${BATS_TEST_DIRNAME}/../lib/runner-common.sh"
  run rc_require_env
  [ "$status" -eq 42 ]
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
  [[ "$output" == *"/actions/runners/registration-token"* ]] || return 1
}

@test "rc_fetch_token hits the remove-token endpoint" {
  rc_derive_urls
  rc_fetch_token remove
  run cat "${RC_STUB_CURL_LOG}"
  [[ "$output" == *"/actions/runners/remove-token"* ]] || return 1
}

@test "rc_fetch_token rejects an unknown kind" {
  rc_derive_urls
  run rc_fetch_token banana
  [ "$status" -eq 2 ]
  [[ "$output" == *"banana"* ]] || return 1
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

@test "rc_default_labels starts with self-hosted and has three fields" {
  run rc_default_labels
  [ "$status" -eq 0 ]
  [[ "$output" == "self-hosted,"* ]] || return 1
  [ "$(echo "$output" | tr ',' '\n' | wc -l | tr -d ' ')" = "3" ]
}

@test "rc_default_labels maps Darwin to macOS" {
  uname() { [ "${1:-}" = "-s" ] && echo Darwin || echo arm64; }
  run rc_default_labels
  [ "$output" = "self-hosted,macOS,arm64" ]
}

@test "rc_default_labels maps Linux and x86_64 to linux and x64" {
  uname() { [ "${1:-}" = "-s" ] && echo Linux || echo x86_64; }
  run rc_default_labels
  [ "$output" = "self-hosted,linux,x64" ]
}

@test "rc_default_labels maps aarch64 to arm64" {
  uname() { [ "${1:-}" = "-s" ] && echo Linux || echo aarch64; }
  run rc_default_labels
  [ "$output" = "self-hosted,linux,arm64" ]
}

@test "rc_default_labels lowercases an unrecognised OS" {
  uname() { [ "${1:-}" = "-s" ] && echo FreeBSD || echo amd64; }
  run rc_default_labels
  [ "$output" = "self-hosted,freebsd,x64" ]
}

@test "rc_default_labels emits no trailing newline" {
  uname() { [ "${1:-}" = "-s" ] && echo Darwin || echo arm64; }
  # `run` strips trailing newlines, so capture directly and append a sentinel:
  # a stray newline from the function would show up before the X.
  local captured
  captured="$(rc_default_labels; printf 'X')"
  [ "$captured" = "self-hosted,macOS,arm64X" ]
}

@test "rc_default_labels maps armv7l to arm" {
  uname() { [ "${1:-}" = "-s" ] && echo Linux || echo armv7l; }
  run rc_default_labels
  [ "$output" = "self-hosted,linux,arm" ]
}

@test "rc_default_labels passes an unrecognised arch through unchanged" {
  uname() { [ "${1:-}" = "-s" ] && echo Linux || echo riscv64; }
  run rc_default_labels
  [ "$output" = "self-hosted,linux,riscv64" ]
}

@test "rc_clear_stale_config is a no-op when no .runner exists" {
  rc_derive_urls
  run rc_clear_stale_config
  [ "$status" -eq 0 ]
  [ ! -f "${RC_STUB_CURL_LOG}" ]
}

@test "rc_clear_stale_config removes stale config files" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials"
  run rc_clear_stale_config
  [ "$status" -eq 0 ]
  [ ! -f "${RUNNER_HOME}/.runner" ]
  [ ! -f "${RUNNER_HOME}/.credentials" ]
}

@test "rc_clear_stale_config announces what it is doing" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner"
  run rc_clear_stale_config
  [[ "$output" == *"Stale local config found"* ]] || return 1
}

@test "rc_clear_stale_config still deletes files when the remove token fails" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials"
  export RC_STUB_CURL_FAIL=1
  run rc_clear_stale_config
  [ "$status" -eq 0 ]
  [ ! -f "${RUNNER_HOME}/.runner" ]
  [[ "$output" == *"could not fetch a remove token"* ]] || return 1
}

@test "rc_clear_stale_config succeeds when config.sh remove fails" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner"
  cat > "${RUNNER_HOME}/config.sh" <<'BROKEN'
#!/usr/bin/env bash
echo "runner not found" >&2
exit 1
BROKEN
  chmod +x "${RUNNER_HOME}/config.sh"
  run rc_clear_stale_config
  [ "$status" -eq 0 ]
  [ ! -f "${RUNNER_HOME}/.runner" ]
}

@test "rc_deregister removes config files unconditionally" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials_rsaparams"
  run rc_deregister
  [ "$status" -eq 0 ]
  [ ! -f "${RUNNER_HOME}/.runner" ]
  [ ! -f "${RUNNER_HOME}/.credentials_rsaparams" ]
}

@test "rc__rm_config_files removes every runner state file" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner" \
        "${RUNNER_HOME}/.runner_migrated" \
        "${RUNNER_HOME}/.credentials" \
        "${RUNNER_HOME}/.credentials_rsaparams" \
        "${RUNNER_HOME}/.credentials_migrated"
  rc__rm_config_files
  [ ! -f "${RUNNER_HOME}/.runner" ]
  [ ! -f "${RUNNER_HOME}/.runner_migrated" ]
  [ ! -f "${RUNNER_HOME}/.credentials" ]
  [ ! -f "${RUNNER_HOME}/.credentials_rsaparams" ]
  [ ! -f "${RUNNER_HOME}/.credentials_migrated" ]
}

@test "rc_deregister succeeds when the runner is already gone" {
  rc_derive_urls
  export RC_STUB_CURL_FAIL=1
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials"
  run rc_deregister
  [ "$status" -eq 0 ]
  # Proves the remove-token fetch was genuinely attempted and failed,
  # rather than the function short-circuiting.
  [[ "$output" == *"could not fetch a remove token"* ]] || return 1
  # Proves cleanup still ran despite the failed fetch.
  [ ! -f "${RUNNER_HOME}/.runner" ]
  [ ! -f "${RUNNER_HOME}/.credentials" ]
}

@test "rc_clear_stale_config leaves a reconfigurable runner home" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner"
  rc_clear_stale_config
  run env -C "${RUNNER_HOME}" ./config.sh --unattended
  [ "$status" -eq 0 ]
  [[ "$output" != *"already configured"* ]] || return 1
}

@test "rc_deregister passes the fetched remove token to config.sh" {
  rc_derive_urls
  export RC_STUB_CURL_TOKEN="RM-TOKEN-9"
  touch "${RUNNER_HOME}/.runner"
  rc_deregister
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"remove --token RM-TOKEN-9"* ]] || return 1
}

@test "rc_wipe_workspace recreates the directory empty" {
  export RUNNER_WORKDIR="${RC_TESTDIR}/_work"
  mkdir -p "${RUNNER_WORKDIR}/leftover"
  touch "${RUNNER_WORKDIR}/leftover/artifact.txt"
  run rc_wipe_workspace
  [ "$status" -eq 0 ]
  [ -d "${RUNNER_WORKDIR}" ]
  [ ! -e "${RUNNER_WORKDIR}/leftover" ]
}

@test "rc_wipe_workspace creates the directory when absent" {
  export RUNNER_WORKDIR="${RC_TESTDIR}/brand-new"
  run rc_wipe_workspace
  [ "$status" -eq 0 ]
  [ -d "${RC_TESTDIR}/brand-new" ]
}

@test "rc_wipe_workspace accepts an explicit path argument" {
  local target="${RC_TESTDIR}/explicit"
  mkdir -p "${target}/junk"
  run rc_wipe_workspace "${target}"
  [ "$status" -eq 0 ]
  [ ! -e "${target}/junk" ]
}

@test "rc_wipe_workspace refuses the root directory" {
  run rc_wipe_workspace "/"
  [ "$status" -eq 1 ]
  [[ "$output" == *"refusing"* ]] || return 1
  [ -d /etc ]
}

@test "rc_wipe_workspace refuses an empty path" {
  unset RUNNER_WORKDIR
  run rc_wipe_workspace ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"refusing"* ]] || return 1
}

@test "rc_wipe_workspace refuses a path containing .." {
  run rc_wipe_workspace "${RC_TESTDIR}/_work/../escape"
  [ "$status" -eq 1 ]
  [[ "$output" == *"refusing"* ]] || return 1
}

@test "rc_wipe_workspace preserves _actions and _tool while removing other entries" {
  export RUNNER_WORKDIR="${RC_TESTDIR}/_work"
  mkdir -p "${RUNNER_WORKDIR}/_actions/some-action"
  mkdir -p "${RUNNER_WORKDIR}/_tool/node/18"
  mkdir -p "${RUNNER_WORKDIR}/my-repo"
  mkdir -p "${RUNNER_WORKDIR}/_temp"
  touch "${RUNNER_WORKDIR}/_actions/some-action/action.yml"
  touch "${RUNNER_WORKDIR}/_tool/node/18/node"
  touch "${RUNNER_WORKDIR}/my-repo/file.txt"
  touch "${RUNNER_WORKDIR}/_temp/scratch.txt"

  run rc_wipe_workspace
  [ "$status" -eq 0 ]
  [ -f "${RUNNER_WORKDIR}/_actions/some-action/action.yml" ]
  [ -f "${RUNNER_WORKDIR}/_tool/node/18/node" ]
  [ ! -e "${RUNNER_WORKDIR}/my-repo" ]
  [ ! -e "${RUNNER_WORKDIR}/_temp" ]
}

@test "rc_backoff sleeps 2 seconds on attempt 1" {
  run rc_backoff 1
  [ "$status" -eq 0 ]
  run cat "${RC_STUB_SLEEP_LOG}"
  [ "$output" = "2" ]
}

@test "rc_backoff grows exponentially" {
  rc_backoff 3
  run cat "${RC_STUB_SLEEP_LOG}"
  [ "$output" = "8" ]
}

@test "rc_backoff caps at 300 seconds" {
  rc_backoff 20
  run cat "${RC_STUB_SLEEP_LOG}"
  [ "$output" = "300" ]
}

@test "rc_backoff defaults to attempt 1" {
  rc_backoff
  run cat "${RC_STUB_SLEEP_LOG}"
  [ "$output" = "2" ]
}

@test "rc_backoff caps at 300 when the exponent would overflow" {
  rc_backoff 63
  run cat "${RC_STUB_SLEEP_LOG}"
  [ "$output" = "300" ]
}

@test "rc_backoff caps at 300 when the exponent would wrap to a small value" {
  rc_backoff 64
  run cat "${RC_STUB_SLEEP_LOG}"
  [ "$output" = "300" ]
}

@test "rc_backoff treats a negative attempt as attempt 0" {
  run rc_backoff -1
  [ "$status" -eq 0 ]
  run cat "${RC_STUB_SLEEP_LOG}"
  [ "$output" = "1" ]
}

@test "rc_backoff reports the caller's attempt number, not the clamped one" {
  run rc_backoff 64
  [[ "$output" == *"(attempt 64)"* ]] || return 1
  [[ "$output" == *"Backing off 300s"* ]] || return 1
}

@test "rc_configure registers with ephemeral and replace" {
  rc_derive_urls
  run rc_configure "runner-1"
  [ "$status" -eq 0 ]
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--ephemeral"* ]] || return 1
  [[ "$output" == *"--replace"* ]] || return 1
  [[ "$output" == *"--unattended"* ]] || return 1
}

@test "rc_configure passes the runner name and URL" {
  rc_derive_urls
  rc_configure "runner-42"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--name runner-42"* ]] || return 1
  [[ "$output" == *"--url https://github.com/acme/widgets"* ]] || return 1
}

@test "rc_configure uses the fetched registration token" {
  rc_derive_urls
  export RC_STUB_CURL_TOKEN="TOK-XYZ"
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--token TOK-XYZ"* ]] || return 1
}

@test "rc_configure derives labels when RUNNER_LABELS is unset" {
  rc_derive_urls
  unset RUNNER_LABELS
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--labels self-hosted,"* ]] || return 1
}

@test "rc_configure honours an explicit RUNNER_LABELS override" {
  rc_derive_urls
  export RUNNER_LABELS="self-hosted,custom,gpu"
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  # Anchored on the next flag so an appended derived label would fail.
  [[ "$output" == *"--labels self-hosted,custom,gpu --runnergroup"* ]] || return 1
}

@test "rc_configure defaults the runner group to Default" {
  rc_derive_urls
  unset RUNNER_GROUP
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--runnergroup Default"* ]] || return 1
}

@test "rc_configure fails when no registration token is available" {
  rc_derive_urls
  export RC_STUB_CURL_FAIL=1
  run rc_configure "runner-1"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to obtain a registration token"* ]] || return 1
}

@test "rc_configure propagates a config.sh failure" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner"
  run rc_configure "runner-1"
  [ "$status" -ne 0 ]
  [[ "$output" == *"already configured"* ]] || return 1
}

@test "rc_configure returns 1 when called without a runner name" {
  rc_derive_urls
  run rc_configure
  [ "$status" -eq 1 ]
  [[ "$output" == *"requires a runner name"* ]] || return 1
}

@test "rc_configure honours an explicit RUNNER_GROUP" {
  rc_derive_urls
  export RUNNER_GROUP="gpu-pool"
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--runnergroup gpu-pool"* ]] || return 1
}

@test "rc_configure honours an explicit RUNNER_WORKDIR" {
  rc_derive_urls
  export RUNNER_WORKDIR="/tmp/custom-work"
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--work /tmp/custom-work"* ]] || return 1
}

@test "rc_configure missing name is catchable in a conditional" {
  rc_derive_urls
  # Deliberately NOT using bats' `run`: it executes in a subshell, which would
  # absorb a shell-aborting ${1:?} and report it as an ordinary non-zero exit.
  # A direct conditional call is what proves the failure is catchable.
  local reached
  if rc_configure; then
    reached="then"
  else
    reached="else"
  fi
  [ "$reached" = "else" ]
}
