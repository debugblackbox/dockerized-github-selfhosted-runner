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
  [[ "$output" == *"jq"* ]] || return 1
}

@test "mr_plist_path fails when given no runner number" {
  # Regression guard: the ${1:?} check must not be nested inside a $(...),
  # where the subshell's non-zero exit is discarded and the function returns
  # a plausible-but-wrong path like ".../LaunchAgents/.plist" with status 0.
  run mr_plist_path
  [ "$status" -ne 0 ]
  [[ "$output" != *"LaunchAgents/.plist"* ]] || return 1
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

@test "mr_render_plist writes a plist to the expected path" {
  run mr_render_plist 1 /opt/sup.sh
  [ "$status" -eq 0 ]
  [ -f "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist" ]
}

@test "mr_render_plist substitutes every placeholder" {
  mr_render_plist 2 /opt/sup.sh
  run cat "${HOME}/Library/LaunchAgents/com.ghrunner.test.2.plist"
  [[ "$output" != *"@@"* ]] || return 1
}

@test "mr_render_plist embeds the label, supervisor, and runner number" {
  mr_render_plist 2 /opt/sup.sh
  run cat "${HOME}/Library/LaunchAgents/com.ghrunner.test.2.plist"
  [[ "$output" == *"<string>com.ghrunner.test.2</string>"* ]] || return 1
  [[ "$output" == *"<string>/opt/sup.sh</string>"* ]] || return 1
  [[ "$output" == *"<string>2</string>"* ]] || return 1
}

@test "mr_render_plist embeds the log path and working directory" {
  mr_render_plist 3 /opt/sup.sh
  run cat "${HOME}/Library/LaunchAgents/com.ghrunner.test.3.plist"
  [[ "$output" == *"${HOME}/Library/Logs/ghrunner/3.log"* ]] || return 1
  [[ "$output" == *"${MR_ROOT}/runner-3"* ]] || return 1
}

@test "mr_render_plist output is valid plist XML" {
  mr_render_plist 1 /opt/sup.sh
  run plutil -lint "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist"
  [ "$status" -eq 0 ]
}

@test "mr_render_plist keeps KeepAlive unconditional" {
  mr_render_plist 1 /opt/sup.sh
  run plutil -extract KeepAlive raw -o - "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist"
  [ "$status" -eq 0 ]
  [ "$output" = "true" ]
}

@test "mr_render_plist creates the log directory" {
  mr_render_plist 1 /opt/sup.sh
  [ -d "${HOME}/Library/Logs/ghrunner" ]
}

@test "mr_render_plist fails when the template is missing" {
  MR_LIB_DIR="${MR_TESTDIR}/nowhere"
  run mr_render_plist 1 /opt/sup.sh
  [ "$status" -eq 1 ]
  [[ "$output" == *"template not found"* ]] || return 1
}

@test "mr_render_plist rejects a relative supervisor path" {
  run mr_render_plist 1 relative/sup.sh
  [ "$status" -eq 1 ]
  [[ "$output" == *"must be absolute"* ]] || return 1
}

@test "mr_render_plist survives an ampersand in an interpolated value" {
  # sed would insert the MATCHED TEXT for '&' in its replacement, silently
  # corrupting the plist. Verified: value "a&b" rendered as "a@@X@@b".
  RUNNER_SERVICE_PREFIX="com.a&b"
  run mr_render_plist 1 /opt/sup.sh
  [ "$status" -eq 0 ]
  run plutil -lint "$(mr_plist_path 1)"
  [ "$status" -eq 0 ]
  run plutil -extract Label raw -o - "$(mr_plist_path 1)"
  [ "$output" = "com.a&b.1" ]
}

@test "mr_render_plist survives a pipe in an interpolated value" {
  # '|' was the sed delimiter, so this used to be a hard sed syntax error
  # that still truncated the output file.
  MR_ROOT="${MR_TESTDIR}/we|rd"
  run mr_render_plist 1 /opt/sup.sh
  [ "$status" -eq 0 ]
  run plutil -lint "$(mr_plist_path 1)"
  [ "$status" -eq 0 ]
}

@test "mr_render_plist leaves no temp file behind" {
  mr_render_plist 1 /opt/sup.sh
  run ls "${HOME}/Library/LaunchAgents"
  [[ "$output" != *".tmp"* ]] || return 1
}

@test "mr_domain uses the current uid" {
  run mr_domain
  [ "$output" = "gui/$(id -u)" ]
}

@test "mr_bootstrap enables before bootstrapping" {
  mr_render_plist 1 /opt/sup.sh
  run mr_bootstrap 1
  [ "$status" -eq 0 ]
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  # enable must precede bootstrap: a disabled label silently refuses to load.
  [[ "$output" == *"enable gui/$(id -u)/com.ghrunner.test.1"* ]] || return 1
  [[ "$output" == *"bootstrap gui/$(id -u)"* ]] || return 1
  local enable_line bootstrap_line
  enable_line=$(grep -n 'enable ' "${MR_STUB_LAUNCHCTL_LOG}" | head -1 | cut -d: -f1)
  bootstrap_line=$(grep -n 'bootstrap ' "${MR_STUB_LAUNCHCTL_LOG}" | head -1 | cut -d: -f1)
  [ "$enable_line" -lt "$bootstrap_line" ]
}

@test "mr_bootstrap passes the plist path to bootstrap" {
  mr_render_plist 1 /opt/sup.sh
  mr_bootstrap 1
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  [[ "$output" == *"${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist"* ]] || return 1
}

@test "mr_bootout calls bootout with the label" {
  run mr_bootout 1
  [ "$status" -eq 0 ]
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  [[ "$output" == *"bootout gui/$(id -u)/com.ghrunner.test.1"* ]] || return 1
}

@test "mr_bootout succeeds when the agent was never loaded" {
  export MR_STUB_LAUNCHCTL_FAIL=1
  run mr_bootout 1
  [ "$status" -eq 0 ]
}

@test "mr_disable writes the durable disable flag AND boots out" {
  run mr_disable 1
  [ "$status" -eq 0 ]
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  # `disable` is the durable half — bootout alone is undone at next login.
  [[ "$output" == *"disable gui/$(id -u)/com.ghrunner.test.1"* ]] || return 1
  [[ "$output" == *"bootout gui/$(id -u)/com.ghrunner.test.1"* ]] || return 1
}

@test "mr_disable succeeds even when launchctl fails" {
  export MR_STUB_LAUNCHCTL_FAIL=1
  run mr_disable 1
  [ "$status" -eq 0 ]
}

@test "mr_is_loaded returns 0 when launchctl print succeeds" {
  run mr_is_loaded 1
  [ "$status" -eq 0 ]
}

@test "mr_is_loaded returns 1 when launchctl print fails" {
  export MR_STUB_LAUNCHCTL_FAIL=1
  run mr_is_loaded 1
  [ "$status" -eq 1 ]
}

@test "mr_runner_version defaults to the pinned version" {
  unset RUNNER_VERSION
  run mr_runner_version
  [ "$output" = "2.332.0" ]
}

@test "mr_runner_version honours an override" {
  export RUNNER_VERSION="2.400.0"
  run mr_runner_version
  [ "$output" = "2.400.0" ]
}

@test "mr_download_url targets macOS and the host arch" {
  run mr_download_url
  [[ "$output" == *"actions-runner-osx-"* ]] || return 1
  [[ "$output" == *".tar.gz"* ]] || return 1
  case "$(uname -m)" in
    arm64) [[ "$output" == *"osx-arm64"* ]] || return 1 ;;
    *)     [[ "$output" == *"osx-x64"*   ]] || return 1 ;;
  esac
}

@test "mr_provision installs from a local tarball without touching the network" {
  local stage="${MR_TESTDIR}/stage"
  mkdir -p "${stage}"
  printf '#!/usr/bin/env bash\necho stub-config\n' > "${stage}/config.sh"
  printf '#!/usr/bin/env bash\necho stub-run\n' > "${stage}/run.sh"
  chmod +x "${stage}/config.sh" "${stage}/run.sh"
  tar -czf "${MR_TESTDIR}/runner.tar.gz" -C "${stage}" .

  export MR_TARBALL="${MR_TESTDIR}/runner.tar.gz"
  run mr_provision 1
  [ "$status" -eq 0 ]
  [ -x "${MR_ROOT}/runner-1/config.sh" ]
  [ -x "${MR_ROOT}/runner-1/run.sh" ]
}

@test "mr_provision is idempotent when already provisioned" {
  mkdir -p "${MR_ROOT}/runner-2"
  printf '#!/usr/bin/env bash\n' > "${MR_ROOT}/runner-2/config.sh"
  chmod +x "${MR_ROOT}/runner-2/config.sh"
  # No MR_TARBALL set: if it tried to download, it would fail.
  run mr_provision 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"already provisioned"* ]] || return 1
}

@test "mr_provision fails clearly when the tarball is missing" {
  export MR_TARBALL="${MR_TESTDIR}/nope.tar.gz"
  run mr_provision 3
  [ "$status" -eq 1 ]
  [[ "$output" == *"not found"* ]] || return 1
}

@test "mr_provision fails cleanly on a corrupt tarball and leaves no partial install" {
  printf 'not a tarball' > "${MR_TESTDIR}/bad.tar.gz"
  export MR_TARBALL="${MR_TESTDIR}/bad.tar.gz"
  run mr_provision 7
  [ "$status" -eq 1 ]
  # The partial directory must be gone, or the next call's idempotency check
  # could report a broken install as "already provisioned".
  [ ! -d "${MR_ROOT}/runner-7" ]
  # bash 3.2 does not apply errexit to a failing `[[ ]]` unless it is the
  # LAST command in the function body (verified: a middle `[[ ]]` failure is
  # silently swallowed on this bash, unlike `[ ]` or a plain command) — so
  # this assertion must stay last, or it silently stops being enforced.
  [[ "$output" == *"failed to extract"* ]] || return 1
}

@test "mr_provision cleans up the partial directory before a bare caller aborts" {
  # mr_cmd_up's while loop calls `mr_provision "$n"` with no if/&&/|| guard
  # around it, so under set -e a nonzero return still aborts the caller —
  # that part is unavoidable and fine. What must NOT happen is the OLD bug:
  # an unguarded `tar` aborting mid-extraction, before cleanup ever runs,
  # leaving a partial directory that a later call's idempotency check could
  # mistake for "already provisioned".
  #
  # This must be a genuinely bare call in a real subshell, not wrapped in
  # `if`/`run`/`||` — bash's set -e exempts the entire condition of an `if`
  # (and either side of `&&`/`||`) from errexit, which would hide the very
  # abort this test exists to catch. That is also why bats' own `run` cannot
  # observe it: `run` disables errexit around the command it wraps.
  printf 'not a tarball' > "${MR_TESTDIR}/bad.tar.gz"
  run /bin/bash -euo pipefail -c "
    export MR_ROOT='${MR_ROOT}' HOME='${HOME}'
    export RUNNER_SERVICE_PREFIX='${RUNNER_SERVICE_PREFIX}'
    export MR_TARBALL='${MR_TESTDIR}/bad.tar.gz'
    . '${BATS_TEST_DIRNAME}/../macos/lib/macos-common.sh'
    mr_provision 8
  "
  [ "$status" -eq 1 ]
  [ ! -d "${MR_ROOT}/runner-8" ]
  [[ "$output" == *"failed to extract"* ]] || return 1
}

@test "mr__discard_runner_dir refuses a path outside MR_ROOT" {
  MR_ROOT="${MR_TESTDIR}/elsewhere"
  mkdir -p "${MR_TESTDIR}/actions-runners/runner-9"
  # mr_runner_dir now derives from the new MR_ROOT, so the old tree is safe.
  run mr__discard_runner_dir 9
  [ "$status" -eq 0 ]
  [ -d "${MR_TESTDIR}/actions-runners/runner-9" ]
}
