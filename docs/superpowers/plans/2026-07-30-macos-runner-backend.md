# macOS Runner Backend Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run N ephemeral GitHub Actions runners natively on a Mac, managed by `./runners up|down|start|stop|status`, supervised by launchd, reusing the merged `lib/runner-common.sh` contract.

**Architecture:** Each runner is a numbered directory under `~/actions-runners/runner-<n>` holding its own copy of the GitHub runner distribution. A per-runner `supervisor.sh` runs a **loop** — clear stale config, wipe workspace, register ephemerally, serve one job, deregister, back off on failure — and launchd keeps that single long-lived loop alive. The `runners` CLI generates one launchd plist per runner and drives `bootstrap`/`bootout` plus `enable`/`disable` so a stop survives a reboot.

**Tech Stack:** bash 3.2-compatible shell (macOS system bash), `launchctl` (modern `gui/<uid>` domain syntax), `curl`, `jq`, bats-core, shellcheck.

**This is plan 2 of 3.** Plan 1 (`2026-07-30-shared-runner-core.md`) is merged — `lib/runner-common.sh` exists with 68 passing tests. Plan 3 is the Windows backend and must not begin until this merges.

## Global Constraints

- **bash 3.2 only, everywhere in this plan.** macOS ships bash 3.2.57 and every script here runs on it natively. Forbidden: `declare -A`, `${var^^}`, `${var,,}`, `mapfile`, `readarray`, `[[ -v ]]`. Use `case` instead of associative arrays and `tr '[:upper:]' '[:lower:]'` instead of `${var,,}`.
- **Must work under `set -euo pipefail`.** Never end a function with a bare `[[ test ]] && assignment` — a false test returns non-zero and trips `errexit`.
- **`rc_require_env` aborts the shell** via `${var:?}` rather than returning. Call it bare, never inside `if`/`||`/`&&`.
- **`stat -c` is GNU-only.** macOS uses `stat -f`. Never copy the container's `stat -c` usage.
- **No new runtime dependencies.** `curl` and `jq` only. `jq` must be verified present, not assumed.
- **No test contacts the GitHub API.** `curl` and `sleep` are stubbed via `PATH` using the existing `tests/helpers/stub-bin/` fixtures.
- **Do not modify `lib/runner-common.sh`.** It is merged and consumed by the Linux container. If this plan needs a library change, that is a finding to escalate, not an edit to make.
- **`launchctl` must use the modern domain syntax** (`bootstrap`/`bootout`/`enable`/`disable` with `gui/<uid>`), never deprecated `load`/`unload`.
- **Function prefix:** `mr_` for macOS-backend functions, to avoid collision with the library's `rc_`.
- **Never nest a `${1:?...}` guard inside a `$(...)`.** Bind the argument to a `local` first. Inside a command substitution the guard's non-zero exit is discarded when the substitution sits in another command's argument list, so the function returns status 0 with a garbage-but-plausible value. This was a real bug in this plan's own `mr_plist_path`, verified on bash 3.2.57 and fixed; do not reintroduce the shape anywhere.
- **`${1:?message}` in the `mr_*` path accessors is intentional, and settled — do not re-litigate it per task.** Plan 1 established that a function advertising a *return-code* contract must not use `${var:?}`, because it aborts the shell instead of returning. That rule does not bind here: `mr_runner_dir`, `mr_label`, `mr_plist_path`, `mr_log_path`, and the launchd wrappers are pure accessors with no return-code contract, and a missing argument is a programming error that should fail loudly and immediately rather than silently yield an empty path — an empty path fed to `rm -rf` is exactly the disaster to avoid. The convention is: `${var:?}` where there is no return-code contract and a bad argument is a caller bug; explicit `if` + `return 1` where the function documents return codes (`mr_preflight`, `mr_render_plist`, `mr_provision`, and every `mr_cmd_*`).
- **Never install a launchd agent during automated tests** outside a uniquely-named test label that the test also removes. A leaked agent auto-starts at the user's next login.
- **Spec:** `docs/superpowers/specs/2026-07-30-multi-os-runners-design.md` — sections 5 (supervisor loop) and 6 (lifecycle) govern.

## Verified host facts (this machine)

Established before writing this plan; do not re-derive:

| Fact | Value |
|---|---|
| Host | Apple M4, `Darwin 24.6.0 arm64` |
| System bash | 3.2.57 at `/bin/bash` |
| User uid | `501` → launchd domain `gui/501` |
| `~/Library/LaunchAgents` | exists |
| Existing `ghrunner` agents | none |
| `runner/.env` | does not exist — **no PAT available** |

**Testing boundary, and it is a real one:** with no PAT, nothing in this plan can perform a live GitHub registration. Every task is verified with stubs plus **real launchd agents running a stubbed runner** — which genuinely exercises plist generation, bootstrap/bootout, enable/disable persistence, and the loop. The single live-registration step is documented in Task 7 as a manual operator procedure, explicitly not automated.

---

## File Structure

| File | Responsibility |
|---|---|
| `macos/lib/macos-common.sh` | **Create.** Backend-only helpers: paths, plist rendering, launchd wrappers, runner-dir provisioning. Sourced by both the CLI and the supervisor. |
| `macos/supervisor.sh` | **Create.** The per-runner loop. One responsibility: run one registration cycle, repeat, back off on failure, drain on signal. |
| `macos/runners` | **Create.** The CLI. Argument parsing and subcommand dispatch only; all real work delegates to `macos-common.sh`. |
| `macos/runner.plist.template` | **Create.** launchd agent template with `@@`-delimited placeholders. |
| `macos/.env.example` | **Create.** macOS-specific env template. |
| `tests/helpers/macos-setup.bash` | **Create.** bats setup for the backend: sandboxed `MR_ROOT`, fake runner distribution, stubbed `launchctl`. |
| `tests/macos-common.bats` | **Create.** Unit tests for `macos-common.sh`. |
| `tests/macos-supervisor.bats` | **Create.** Loop tests: one cycle, repeat, backoff, drain-on-signal. |
| `tests/macos-runners-cli.bats` | **Create.** CLI tests: up/down/start/stop/status/scale-down. |
| `tests/macos-launchd-integration.bats` | **Create.** Real `launchctl` against a uniquely-labelled throwaway agent. |
| `README.md` | **Modify.** Flip macOS from 🚧 to ✅ and add its howto. |

---

## Task 1: Backend paths and `jq`/bash preflight

**Files:**
- Create: `macos/lib/macos-common.sh`
- Create: `tests/helpers/macos-setup.bash`
- Create: `tests/macos-common.bats`

**Interfaces:**
- Consumes: nothing from plan 1 yet.
- Produces:
  - `MR_ROOT` — root for runner dirs, defaults to `$HOME/actions-runners`, overridable by the env var of the same name.
  - `mr_runner_dir <n>` → prints `$MR_ROOT/runner-<n>`, no trailing newline.
  - `mr_label <n>` → prints `<prefix>.<n>` where prefix is `${RUNNER_SERVICE_PREFIX:-com.ghrunner}`.
  - `mr_plist_path <n>` → prints `$HOME/Library/LaunchAgents/<label>.plist`.
  - `mr_log_path <n>` → prints `$HOME/Library/Logs/ghrunner/<n>.log`.
  - `mr_preflight` → returns 0 if `jq` and `curl` are on `PATH`; returns 1 with a message naming the missing tool.

- [ ] **Step 1: Create the bats setup helper**

Create `tests/helpers/macos-setup.bash`:

```bash
# Shared setup for the macOS backend tests.
#
# Everything is sandboxed under a temp MR_ROOT and a temp HOME so no test can
# touch the real ~/actions-runners or ~/Library/LaunchAgents. launchctl is
# stubbed by default; only tests/macos-launchd-integration.bats uses the real one.

mr_test_setup() {
  MR_TESTDIR="$(mktemp -d)"
  export MR_TESTDIR

  export MR_ROOT="${MR_TESTDIR}/actions-runners"
  export HOME="${MR_TESTDIR}/home"
  mkdir -p "${HOME}/Library/LaunchAgents" "${HOME}/Library/Logs" "${MR_ROOT}"

  export RUNNER_SERVICE_PREFIX="com.ghrunner.test"

  export GITHUB_OWNER="acme"
  export GITHUB_REPO="widgets"
  export GITHUB_PAT="pat-123"

  export MR_STUB_LAUNCHCTL_LOG="${MR_TESTDIR}/launchctl.log"
  export RC_STUB_CURL_LOG="${MR_TESTDIR}/curl.log"
  export RC_STUB_SLEEP_LOG="${MR_TESTDIR}/sleep.log"
  export RC_STUB_CONFIG_LOG="${MR_TESTDIR}/config.log"

  # Stub launchd + the shared curl/sleep stubs from plan 1.
  mkdir -p "${MR_TESTDIR}/stub-bin"
  cat > "${MR_TESTDIR}/stub-bin/launchctl" <<'STUB'
#!/usr/bin/env bash
# Test stub for launchctl. Records the subcommand and arguments; never touches
# the real launchd. MR_STUB_LAUNCHCTL_FAIL makes it exit non-zero.
printf '%s\n' "$*" >> "${MR_STUB_LAUNCHCTL_LOG:-/dev/null}"
if [ -n "${MR_STUB_LAUNCHCTL_FAIL:-}" ]; then
  echo "stub launchctl: forced failure" >&2
  exit 1
fi
exit 0
STUB
  chmod +x "${MR_TESTDIR}/stub-bin/launchctl"

  export PATH="${MR_TESTDIR}/stub-bin:${BATS_TEST_DIRNAME}/helpers/stub-bin:${PATH}"
}

# Create a fake GitHub runner distribution inside a runner dir, so the
# supervisor has a config.sh and run.sh to drive.
mr_test_make_runner_dist() {
  local dir="$1"
  mkdir -p "${dir}"

  cat > "${dir}/config.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${RC_STUB_CONFIG_LOG:-/dev/null}"
if [ "${1:-}" = "remove" ]; then
  rm -f .runner .credentials
  exit 0
fi
if [ -f .runner ]; then
  echo "Cannot configure the runner because it is already configured." >&2
  exit 1
fi
touch .runner .credentials
STUB

  cat > "${dir}/run.sh" <<'STUB'
#!/usr/bin/env bash
echo "STUB run.sh: served a job"
exit 0
STUB

  chmod +x "${dir}/config.sh" "${dir}/run.sh"
}

mr_test_teardown() {
  if [ -n "${MR_TESTDIR:-}" ]; then
    rm -rf "${MR_TESTDIR}"
  fi
}
```

- [ ] **Step 2: Write the failing tests**

Create `tests/macos-common.bats`:

```bash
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
  PATH="${MR_TESTDIR}/empty"
  run mr_preflight
  [ "$status" -eq 1 ]
  [[ "$output" == *"jq"* ]]
}
```

- [ ] **Step 3: Run the tests to verify they fail**

```bash
bats tests/macos-common.bats
```

Expected: every test fails — `macos/lib/macos-common.sh` does not exist, so `source` errors with "No such file or directory".

- [ ] **Step 4: Create the backend helper library**

Create `macos/lib/macos-common.sh`:

```bash
# shellcheck shell=bash
# macOS runner backend helpers.
#
# SOURCE this file; never execute it. Targets bash 3.2 (macOS system bash) —
# no associative arrays, no ${var^^}, no mapfile.
#
# Public functions are mr_*. The shared registration lifecycle lives in
# lib/runner-common.sh (rc_*) and is NOT duplicated here.

if [ -n "${MR_COMMON_SOURCED:-}" ]; then
  return 0
fi
MR_COMMON_SOURCED=1

# Root directory holding one subdirectory per runner. Overridable for tests.
MR_ROOT="${MR_ROOT:-${HOME}/actions-runners}"

# Absolute path to runner N's own copy of the runner distribution.
mr_runner_dir() {
  printf '%s/runner-%s' "${MR_ROOT}" "${1:?mr_runner_dir requires a runner number}"
}

# launchd label for runner N. The prefix is configurable so two fleets
# targeting different repos can coexist on one machine.
mr_label() {
  printf '%s.%s' "${RUNNER_SERVICE_PREFIX:-com.ghrunner}" "${1:?mr_label requires a runner number}"
}

# Path to runner N's launchd agent plist.
#
# The argument is bound to a local BEFORE use. Writing the guard inline as
# "$(mr_label "${1:?...}")" silently defeats it: the ${1:?} fires inside the
# command-substitution subshell, whose non-zero exit is discarded because it
# sits in a printf argument — the function then returns status 0 and a
# plausible-looking ".../LaunchAgents/.plist". Verified on bash 3.2.57.
mr_plist_path() {
  local number="${1:?mr_plist_path requires a runner number}"
  printf '%s/Library/LaunchAgents/%s.plist' "${HOME}" "$(mr_label "${number}")"
}

# Path to runner N's combined stdout/stderr log.
mr_log_path() {
  printf '%s/Library/Logs/ghrunner/%s.log' "${HOME}" "${1:?mr_log_path requires a runner number}"
}

# Verify the tools the shared library needs are actually installed. jq in
# particular is not present on a stock macOS.
mr_preflight() {
  local tool
  for tool in curl jq; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
      echo "[runners] ERROR: '${tool}' not found on PATH. Install it (brew install ${tool})." >&2
      return 1
    fi
  done
  return 0
}
```

- [ ] **Step 5: Run the tests to verify they pass**

```bash
bats tests/macos-common.bats
```

Expected: 8 tests, all passing.

- [ ] **Step 6: Lint and gate on bash 3.2**

```bash
shellcheck macos/lib/macos-common.sh && /bin/bash -n macos/lib/macos-common.sh && echo "bash 3.2 parse OK"
```

Expected: no shellcheck output, then `bash 3.2 parse OK`. `/bin/bash` on macOS **is** 3.2.57, so this is a real gate.

- [ ] **Step 7: Commit**

```bash
git add macos/lib/macos-common.sh tests/helpers/macos-setup.bash tests/macos-common.bats && git commit -m "feat(macos): add backend path helpers and tool preflight"
```

---

## Task 2: launchd plist rendering

**Files:**
- Create: `macos/runner.plist.template`
- Modify: `macos/lib/macos-common.sh`
- Modify: `tests/macos-common.bats`

**Interfaces:**
- Consumes: `mr_label`, `mr_log_path`, `mr_runner_dir` (Task 1).
- Produces: `mr_render_plist <n> <supervisor_path>` → writes runner N's plist to `mr_plist_path <n>` and returns 0. Returns 1 if the template is missing.

**Why a template with `@@` delimiters:** plist content is XML, so `sed` substitution needs delimiters that cannot appear in a path. `@@NAME@@` is unambiguous and greppable.

**Deliberately NOT using `KeepAlive: true` alone:** the supervisor is a long-lived loop, so launchd only has to keep one process alive. `RunAtLoad` plus `KeepAlive` with `SuccessfulExit: false` would stop restarting after a clean exit; plain `KeepAlive: true` restarts unconditionally, which is what a supervisor loop wants if it ever crashes.

- [ ] **Step 1: Create the plist template**

Create `macos/runner.plist.template`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>@@LABEL@@</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>@@SUPERVISOR@@</string>
        <string>@@RUNNER_NUMBER@@</string>
    </array>

    <key>WorkingDirectory</key>
    <string>@@RUNNER_DIR@@</string>

    <key>EnvironmentVariables</key>
    <dict>
        <key>MR_ROOT</key>
        <string>@@MR_ROOT@@</string>
        <key>RUNNER_SERVICE_PREFIX</key>
        <string>@@PREFIX@@</string>
        <key>PATH</key>
        <string>@@PATH@@</string>
    </dict>

    <!-- The supervised process is a long-lived supervisor LOOP, not the runner
         itself. launchd therefore only needs to keep one process alive, and
         KeepAlive is unconditional so a genuine crash is restarted. Restart
         churn is bounded by ThrottleInterval. -->
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>10</integer>

    <key>StandardOutPath</key>
    <string>@@LOG@@</string>
    <key>StandardErrorPath</key>
    <string>@@LOG@@</string>

    <key>ProcessType</key>
    <string>Standard</string>
</dict>
</plist>
```

- [ ] **Step 2: Write the failing tests**

Append to `tests/macos-common.bats`:

```bash
@test "mr_render_plist writes a plist to the expected path" {
  run mr_render_plist 1 /opt/sup.sh
  [ "$status" -eq 0 ]
  [ -f "${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist" ]
}

@test "mr_render_plist substitutes every placeholder" {
  mr_render_plist 2 /opt/sup.sh
  run cat "${HOME}/Library/LaunchAgents/com.ghrunner.test.2.plist"
  [[ "$output" != *"@@"* ]]
}

@test "mr_render_plist embeds the label, supervisor, and runner number" {
  mr_render_plist 2 /opt/sup.sh
  run cat "${HOME}/Library/LaunchAgents/com.ghrunner.test.2.plist"
  [[ "$output" == *"<string>com.ghrunner.test.2</string>"* ]]
  [[ "$output" == *"<string>/opt/sup.sh</string>"* ]]
  [[ "$output" == *"<string>2</string>"* ]]
}

@test "mr_render_plist embeds the log path and working directory" {
  mr_render_plist 3 /opt/sup.sh
  run cat "${HOME}/Library/LaunchAgents/com.ghrunner.test.3.plist"
  [[ "$output" == *"${HOME}/Library/Logs/ghrunner/3.log"* ]]
  [[ "$output" == *"${MR_ROOT}/runner-3"* ]]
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
```

`plutil` ships with macOS — using it means the test verifies real plist validity, not just string presence.

- [ ] **Step 3: Run the tests to verify they fail**

```bash
bats tests/macos-common.bats -f mr_render_plist
```

Expected: 7 failures with `mr_render_plist: command not found`.

- [ ] **Step 4: Implement `mr_render_plist`**

Append to `macos/lib/macos-common.sh`:

```bash
# Directory containing this library, used to locate the plist template.
# BASH_SOURCE is available in bash 3.2.
MR_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Render runner N's launchd agent plist.
#   $1 — runner number
#   $2 — absolute path to supervisor.sh
# Returns 1 if the template is missing.
mr_render_plist() {
  local number="${1:?mr_render_plist requires a runner number}"
  local supervisor="${2:?mr_render_plist requires a supervisor path}"
  local template="${MR_LIB_DIR}/../runner.plist.template"
  local out
  local log

  if [ ! -f "${template}" ]; then
    echo "[runners] ERROR: plist template not found at ${template}" >&2
    return 1
  fi

  out="$(mr_plist_path "${number}")"
  log="$(mr_log_path "${number}")"

  mkdir -p "$(dirname "${out}")" "$(dirname "${log}")"

  # DO NOT use sed here. Verified on bash 3.2.57:
  #   value "a&b" -> sed emits "a@@X@@b"  (& means "the matched text")
  #   value "a|b" -> sed: bad flag in substitute command  (delimiter collision)
  # and because `> "${out}"` truncates before sed runs, the hard-error case
  # destroys a previously-valid plist. Bash pattern substitution treats both
  # characters literally. Render to a temp file and move it into place so a
  # partial failure cannot leave a truncated plist.
  tmp="${out}.tmp.$$"
  : > "${tmp}"
  while IFS= read -r line || [ -n "${line}" ]; do
    line="${line//@@LABEL@@/${e_label}}"
    line="${line//@@SUPERVISOR@@/${e_sup}}"
    line="${line//@@RUNNER_NUMBER@@/${e_num}}"
    line="${line//@@RUNNER_DIR@@/${e_dir}}"
    line="${line//@@MR_ROOT@@/${e_root}}"
    line="${line//@@PREFIX@@/${e_prefix}}"
    line="${line//@@PATH@@/${e_path}}"
    line="${line//@@LOG@@/${e_log}}"
    printf '%s\n' "${line}" >> "${tmp}"
  done < "${template}"

  mv "${tmp}" "${out}"
}
```

The `e_*` values are produced by escaping each interpolation once, up front, with:

```bash
# Escape XML metacharacters so an interpolated value cannot break the plist.
# `&` MUST go first: escaping `<` first turns "a<b" into "a&lt;b", and the
# later `&` pass would mangle that to "a&amp;lt;b". Verified on bash 3.2.57.
# No backslash before `&` in the replacement — bash gives it no special
# meaning, unlike sed.
mr__xml_escape() {
  local s="${1:-}"
  s="${s//&/&amp;}"
  s="${s//</&lt;}"
  s="${s//>/&gt;}"
  printf '%s' "${s}"
}
```

`mr_render_plist` also rejects a non-absolute supervisor path, since launchd
needs an absolute `ProgramArguments` entry and a relative one renders a
plausible plist that only fails later, at load time:

```bash
  case "${supervisor}" in
    /*) ;;
    *)  echo "[runners] ERROR: supervisor path must be absolute: ${supervisor}" >&2; return 1 ;;
  esac
```

- [ ] **Step 5: Run the tests to verify they pass**

```bash
bats tests/macos-common.bats
```

Expected: 15 tests, all passing.

- [ ] **Step 6: Lint and gate**

```bash
shellcheck macos/lib/macos-common.sh && /bin/bash -n macos/lib/macos-common.sh && echo "bash 3.2 parse OK"
```

- [ ] **Step 7: Commit**

```bash
git add macos/ tests/macos-common.bats && git commit -m "feat(macos): render per-runner launchd agent plists"
```

---

## Task 3: launchd wrappers with durable enable/disable

**Files:**
- Modify: `macos/lib/macos-common.sh`
- Modify: `tests/macos-common.bats`

**Interfaces:**
- Consumes: `mr_label`, `mr_plist_path` (Tasks 1-2).
- Produces:
  - `mr_domain` → prints `gui/<uid>` using `id -u`.
  - `mr_bootstrap <n>` → `launchctl enable` then `bootstrap`. Returns 0 on success.
  - `mr_bootout <n>` → `launchctl bootout`, tolerating "not loaded". Always returns 0.
  - `mr_disable <n>` → `launchctl disable` then `bootout`. Always returns 0.
  - `mr_is_loaded <n>` → returns 0 if `launchctl print` finds the label, 1 otherwise.

**The critical behaviour this task encodes:** `bootout` alone is **not durable**. A plist in `~/Library/LaunchAgents` is re-bootstrapped at the next login regardless. Only `launchctl disable` writes to launchd's override database and survives a reboot. So `stop` must call both, and `start` must call `enable` before `bootstrap` or a previously-disabled label silently refuses to load.

- [ ] **Step 1: Write the failing tests**

Append to `tests/macos-common.bats`:

```bash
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
  [[ "$output" == *"enable gui/$(id -u)/com.ghrunner.test.1"* ]]
  [[ "$output" == *"bootstrap gui/$(id -u)"* ]]
  local enable_line bootstrap_line
  enable_line=$(grep -n 'enable ' "${MR_STUB_LAUNCHCTL_LOG}" | head -1 | cut -d: -f1)
  bootstrap_line=$(grep -n 'bootstrap ' "${MR_STUB_LAUNCHCTL_LOG}" | head -1 | cut -d: -f1)
  [ "$enable_line" -lt "$bootstrap_line" ]
}

@test "mr_bootstrap passes the plist path to bootstrap" {
  mr_render_plist 1 /opt/sup.sh
  mr_bootstrap 1
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  [[ "$output" == *"${HOME}/Library/LaunchAgents/com.ghrunner.test.1.plist"* ]]
}

@test "mr_bootout calls bootout with the label" {
  run mr_bootout 1
  [ "$status" -eq 0 ]
  run cat "${MR_STUB_LAUNCHCTL_LOG}"
  [[ "$output" == *"bootout gui/$(id -u)/com.ghrunner.test.1"* ]]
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
  [[ "$output" == *"disable gui/$(id -u)/com.ghrunner.test.1"* ]]
  [[ "$output" == *"bootout gui/$(id -u)/com.ghrunner.test.1"* ]]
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
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/macos-common.bats -f "mr_domain|mr_bootstrap|mr_bootout|mr_disable|mr_is_loaded"
```

Expected: 9 failures with `command not found`.

- [ ] **Step 3: Implement the launchd wrappers**

Append to `macos/lib/macos-common.sh`:

```bash
# The launchd domain for the current user's GUI session.
mr_domain() {
  printf 'gui/%s' "$(id -u)"
}

# Load runner N's agent and clear any durable disable flag.
#
# `enable` MUST come first: once a label has been disabled, launchd refuses to
# bootstrap it and reports success anyway, which looks like a silent no-op.
mr_bootstrap() {
  local number="${1:?mr_bootstrap requires a runner number}"
  local domain
  domain="$(mr_domain)"

  launchctl enable "${domain}/$(mr_label "${number}")" 2>/dev/null || true
  launchctl bootstrap "${domain}" "$(mr_plist_path "${number}")"
}

# Unload runner N's agent. Always returns 0 — "not loaded" is a normal state
# when stopping something that was never started.
mr_bootout() {
  local number="${1:?mr_bootout requires a runner number}"
  launchctl bootout "$(mr_domain)/$(mr_label "${number}")" 2>/dev/null || true
  return 0
}

# Stop runner N in a way that survives a reboot.
#
# `bootout` alone is NOT durable: a plist in ~/Library/LaunchAgents is
# re-bootstrapped at the next login. `disable` writes launchd's override
# database, which persists. Both are required.
mr_disable() {
  local number="${1:?mr_disable requires a runner number}"
  launchctl disable "$(mr_domain)/$(mr_label "${number}")" 2>/dev/null || true
  mr_bootout "${number}"
  return 0
}

# Is runner N's agent currently loaded?
mr_is_loaded() {
  local number="${1:?mr_is_loaded requires a runner number}"
  launchctl print "$(mr_domain)/$(mr_label "${number}")" >/dev/null 2>&1
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats tests/macos-common.bats
```

Expected: 24 tests, all passing.

- [ ] **Step 5: Lint and gate**

```bash
shellcheck macos/lib/macos-common.sh && /bin/bash -n macos/lib/macos-common.sh && echo "bash 3.2 parse OK"
```

- [ ] **Step 6: Commit**

```bash
git add macos/lib/macos-common.sh tests/macos-common.bats && git commit -m "feat(macos): add launchd wrappers with durable enable/disable"
```

---

## Task 4: The supervisor loop

**Files:**
- Create: `macos/supervisor.sh`
- Create: `tests/macos-supervisor.bats`

**Interfaces:**
- Consumes: `lib/runner-common.sh` (`rc_require_env`, `rc_derive_urls`, `rc_clear_stale_config`, `rc_wipe_workspace`, `rc_configure`, `rc_deregister`, `rc_backoff`, `rc_default_labels`); `macos/lib/macos-common.sh` (`mr_runner_dir`).
- Produces: `macos/supervisor.sh <runner_number>` — a long-lived loop. Honours `MR_MAX_CYCLES` (default unlimited) to bound iterations for testing, and `RC_LIB_PATH` / `MR_LIB_PATH` overrides so tests can point at the repo copies.

**Why a loop rather than launchd respawn:** `--ephemeral` retires the registration after one job and the runner process exits. Supervising a loop means launchd only keeps one long-lived process alive — which is what launchd is good at — and the loop owns backoff, so an expired PAT degrades gracefully instead of hammering the API at whatever rate the service manager allows. It also sidesteps launchd's `ThrottleInterval` in the hot path.

- [ ] **Step 1: Write the failing tests**

Create `tests/macos-supervisor.bats`:

```bash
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
  [[ "$output" == *"Configuring runner"* ]]
  [[ "$output" == *"served a job"* ]]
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
  [[ "$output" == *"Stale local config found"* ]]
  [[ "$output" != *"already configured"* ]]
}

@test "supervisor backs off when registration fails" {
  export RC_STUB_CURL_FAIL=1
  MR_MAX_CYCLES=2 run "${SUP}" 1
  [[ "$output" == *"Failed to obtain a registration token"* ]]
  [[ "$output" == *"Backing off"* ]]
  # The stubbed sleep records durations instead of waiting.
  [ -s "${RC_STUB_SLEEP_LOG}" ]
}

@test "supervisor backoff grows across consecutive failures" {
  export RC_STUB_CURL_FAIL=1
  MR_MAX_CYCLES=3 run "${SUP}" 1
  run cat "${RC_STUB_SLEEP_LOG}"
  # attempt 1 -> 2s, attempt 2 -> 4s, attempt 3 -> 8s
  [[ "$output" == *"2"* ]]
  [[ "$output" == *"4"* ]]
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
  [[ "$output" == *"runner number"* ]]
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
  [[ "$output" == *"finished job"* ]]
  [[ "$output" == *"Shutdown requested"* ]]
  [ ! -f "${RUNNER_DIR}/.runner" ]
}
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/macos-supervisor.bats
```

Expected: all fail — `macos/supervisor.sh` does not exist.

- [ ] **Step 3: Implement the supervisor**

Create `macos/supervisor.sh`:

```bash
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

# shellcheck source=lib/macos-common.sh
. "${MR_LIB_PATH:-${MR_SELF_DIR}/lib/macos-common.sh}"
# shellcheck source=../lib/runner-common.sh
. "${RC_LIB_PATH:-${MR_SELF_DIR}/../lib/runner-common.sh}"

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

while true; do
  if [ "${MR_STOP}" -eq 1 ]; then
    break
  fi

  rc_clear_stale_config
  rc_wipe_workspace

  if rc_configure "${RUNNER_NAME}"; then
    failures=0

    echo "[runner] Starting …"
    # run.sh serves exactly one job because the runner is --ephemeral.
    # Tolerate a non-zero exit: GitHub tearing the runner down is normal.
    ( cd "${RUNNER_HOME}" && ./run.sh ) || true

    rc_deregister
  else
    failures=$(( failures + 1 ))
    rc_backoff "${failures}"
  fi

  cycles=$(( cycles + 1 ))
  if [ -n "${MR_MAX_CYCLES:-}" ] && [ "${cycles}" -ge "${MR_MAX_CYCLES}" ]; then
    break
  fi
done

rc_deregister
echo "[runner] Supervisor for runner ${RUNNER_NUMBER} exiting after ${cycles} cycle(s)."
```

- [ ] **Step 4: Make it executable and run the tests**

```bash
chmod +x macos/supervisor.sh && bats tests/macos-supervisor.bats
```

Expected: 10 tests, all passing.

- [ ] **Step 5: Lint and gate**

```bash
shellcheck macos/supervisor.sh && /bin/bash -n macos/supervisor.sh && echo "bash 3.2 parse OK"
```

- [ ] **Step 6: Commit**

```bash
git add macos/supervisor.sh tests/macos-supervisor.bats && git commit -m "feat(macos): add per-runner supervisor loop with drain and backoff"
```

---

## Task 5: Runner directory provisioning

**Files:**
- Modify: `macos/lib/macos-common.sh`
- Modify: `tests/macos-common.bats`

**Interfaces:**
- Consumes: `mr_runner_dir` (Task 1).
- Produces:
  - `mr_runner_version` → prints the pinned runner version, `${RUNNER_VERSION:-2.332.0}`.
  - `mr_download_url` → prints the macOS tarball URL for the current arch (`arm64` or `x64`).
  - `mr_provision <n>` → ensures `mr_runner_dir <n>` contains a runner distribution. Returns 0 immediately if `config.sh` is already present (idempotent). Honours `MR_TARBALL` to install from a local file instead of downloading, which is how tests avoid the network.

**Why `MR_TARBALL`:** downloading a ~200 MB tarball in tests is unacceptable, and the constraint says no test contacts the network. `MR_TARBALL` lets the test hand `mr_provision` a tiny fixture archive containing stub `config.sh`/`run.sh`, exercising the extraction path for real.

- [ ] **Step 1: Write the failing tests**

Append to `tests/macos-common.bats`:

```bash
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
  [[ "$output" == *"actions-runner-osx-"* ]]
  [[ "$output" == *".tar.gz"* ]]
  case "$(uname -m)" in
    arm64) [[ "$output" == *"osx-arm64"* ]] ;;
    *)     [[ "$output" == *"osx-x64"*   ]] ;;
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
  [[ "$output" == *"already provisioned"* ]]
}

@test "mr_provision fails clearly when the tarball is missing" {
  export MR_TARBALL="${MR_TESTDIR}/nope.tar.gz"
  run mr_provision 3
  [ "$status" -eq 1 ]
  [[ "$output" == *"not found"* ]]
}
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/macos-common.bats -f "mr_runner_version|mr_download_url|mr_provision"
```

Expected: 6 failures with `command not found`.

- [ ] **Step 3: Implement provisioning**

Append to `macos/lib/macos-common.sh`:

```bash
# Pinned runner version. Bump deliberately — a floating "latest" makes
# fleet behaviour non-reproducible.
mr_runner_version() {
  printf '%s' "${RUNNER_VERSION:-2.332.0}"
}

# Download URL for the macOS runner tarball matching this host's architecture.
mr_download_url() {
  local arch
  case "$(uname -m)" in
    arm64|aarch64) arch="arm64" ;;
    *)             arch="x64"   ;;
  esac
  printf 'https://github.com/actions/runner/releases/download/v%s/actions-runner-osx-%s-%s.tar.gz' \
    "$(mr_runner_version)" "${arch}" "$(mr_runner_version)"
}

# Ensure runner N has its own copy of the runner distribution.
# Idempotent: returns immediately if config.sh is already present.
#   MR_TARBALL — install from this local archive instead of downloading.
mr_provision() {
  local number="${1:?mr_provision requires a runner number}"
  local dir
  local tarball
  dir="$(mr_runner_dir "${number}")"

  if [ -x "${dir}/config.sh" ]; then
    echo "[runners] runner-${number} already provisioned."
    return 0
  fi

  mkdir -p "${dir}"

  if [ -n "${MR_TARBALL:-}" ]; then
    if [ ! -f "${MR_TARBALL}" ]; then
      echo "[runners] ERROR: MR_TARBALL not found: ${MR_TARBALL}" >&2
      return 1
    fi
    tarball="${MR_TARBALL}"
  else
    tarball="${dir}/runner.tar.gz"
    echo "[runners] Downloading runner $(mr_runner_version) for runner-${number} …"
    if ! curl -fsSL "$(mr_download_url)" -o "${tarball}"; then
      echo "[runners] ERROR: failed to download $(mr_download_url)" >&2
      return 1
    fi
  fi

  echo "[runners] Extracting runner distribution into ${dir} …"
  tar -xzf "${tarball}" -C "${dir}"

  if [ -z "${MR_TARBALL:-}" ]; then
    rm -f "${tarball}"
  fi

  if [ ! -x "${dir}/config.sh" ]; then
    echo "[runners] ERROR: extraction did not produce an executable config.sh in ${dir}" >&2
    return 1
  fi
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats tests/macos-common.bats
```

Expected: 30 tests, all passing.

- [ ] **Step 5: Lint and gate**

```bash
shellcheck macos/lib/macos-common.sh && /bin/bash -n macos/lib/macos-common.sh && echo "bash 3.2 parse OK"
```

- [ ] **Step 6: Commit**

```bash
git add macos/lib/macos-common.sh tests/macos-common.bats && git commit -m "feat(macos): provision per-runner distributions idempotently"
```

---

## Task 6: The `runners` CLI

**Files:**
- Create: `macos/runners`
- Create: `macos/.env.example`
- Create: `tests/macos-runners-cli.bats`

**Interfaces:**
- Consumes: everything from `macos/lib/macos-common.sh` (Tasks 1-3, 5).
- Produces: `macos/runners <up N|down|start|stop|status|logs N>`.

**Semantics, matching the spec's lifecycle table:**

| Command | Effect |
|---|---|
| `up N` | Declarative. Provision, render plists, bootstrap runners 1..N; tear down any runner numbered above N. |
| `stop` | `mr_disable` every runner — stops now **and** survives reboot. Deregisters. |
| `start` | `mr_bootstrap` every provisioned runner, clearing the disable flag. |
| `down` | Stop, deregister, remove plists and runner directories. |
| `status` | Per-runner: provisioned?, loaded?, plist present? |
| `logs N` | `tail -f` runner N's log. |

- [ ] **Step 1: Create the env template**

Create `macos/.env.example`:

```dotenv
# macOS self-hosted runner fleet — copy to .env and fill in.
#
# Required
GITHUB_OWNER=my-org          # GitHub org or username
GITHUB_REPO=my-repo          # repository name, or leave blank for an org-level runner
GITHUB_PAT=ghp_xxxx          # personal access token (never commit this)

# Optional
# RUNNER_LABELS=             # leave empty to derive self-hosted,macOS,<arch> from the host.
                             # Setting this REPLACES the derived set, it does not add to it.
# RUNNER_GROUP=Default
# RUNNER_VERSION=2.332.0     # pinned; bump deliberately
# MR_ROOT=                   # defaults to ~/actions-runners
# RUNNER_SERVICE_PREFIX=     # defaults to com.ghrunner; change to run two fleets on one Mac
```

- [ ] **Step 2: Write the failing tests**

Create `tests/macos-runners-cli.bats`:

```bash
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
  [[ "$output" == *"bootstrap gui/$(id -u)"* ]]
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
  [[ "$output" == *"positive integer"* ]]
}

@test "up rejects a count of zero" {
  run "${CLI}" up 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"positive integer"* ]]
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

@test "status reports each runner's state" {
  "${CLI}" up 1
  run "${CLI}" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"runner-1"* ]]
  [[ "$output" == *"provisioned"* ]]
}

@test "status on an empty fleet says so instead of failing" {
  run "${CLI}" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"No runners"* ]]
}

@test "an unknown subcommand prints usage and fails" {
  run "${CLI}" frobnicate
  [ "$status" -ne 0 ]
  [[ "$output" == *"Usage"* ]]
}

@test "no subcommand prints usage and fails" {
  run "${CLI}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Usage"* ]]
}
```

- [ ] **Step 3: Run the tests to verify they fail**

```bash
bats tests/macos-runners-cli.bats
```

Expected: all fail — `macos/runners` does not exist.

- [ ] **Step 4: Implement the CLI**

Create `macos/runners`:

```bash
#!/usr/bin/env bash
#
# Manage a fleet of native macOS GitHub Actions runners.
#
#   ./runners up N      provision, install, and start N runners (declarative)
#   ./runners stop      stop now AND stay stopped across reboot
#   ./runners start     start again after a stop
#   ./runners down      stop, deregister, and remove everything
#   ./runners status    show per-runner state
#   ./runners logs N    follow runner N's log
#
# Reads .env from this directory if present.

set -euo pipefail

MR_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/macos-common.sh
. "${MR_LIB_PATH:-${MR_SELF_DIR}/lib/macos-common.sh}"

if [ -f "${MR_SELF_DIR}/.env" ]; then
  # shellcheck disable=SC1091  # operator-supplied, path known only at runtime
  set -a; . "${MR_SELF_DIR}/.env"; set +a
fi

mr_usage() {
  cat >&2 <<'USAGE'
Usage: runners <command> [args]

  up N       Provision, install, and start N runners. Declarative — runners
             numbered above N are torn down.
  start      Start all provisioned runners (clears the disable flag).
  stop       Stop all runners now, and keep them stopped across reboot.
  down       Stop, deregister, and remove all plists and runner directories.
  status     Show each runner's provisioned / loaded state.
  logs N     Follow runner N's log.
USAGE
}

# Highest runner number currently provisioned, or 0 when the fleet is empty.
mr_max_provisioned() {
  local dir
  local n
  local max=0
  for dir in "${MR_ROOT}"/runner-*; do
    [ -d "${dir}" ] || continue
    n="${dir##*/runner-}"
    case "${n}" in
      ''|*[!0-9]*) continue ;;
    esac
    if [ "${n}" -gt "${max}" ]; then
      max="${n}"
    fi
  done
  printf '%s' "${max}"
}

# Remove one runner entirely: disable, delete plist, delete directory.
mr_remove_runner() {
  local number="$1"
  mr_disable "${number}"
  rm -f "$(mr_plist_path "${number}")"
  rm -rf "$(mr_runner_dir "${number}")"
  echo "[runners] Removed runner-${number}."
}

mr_cmd_up() {
  local count="${1:-}"
  case "${count}" in
    ''|*[!0-9]*) echo "[runners] ERROR: 'up' requires a positive integer count." >&2; return 1 ;;
  esac
  if [ "${count}" -lt 1 ]; then
    echo "[runners] ERROR: 'up' requires a positive integer count." >&2
    return 1
  fi

  mr_preflight

  local existing
  existing="$(mr_max_provisioned)"

  # Declarative: shed anything above the requested count first.
  local n="${count}"
  while [ "${n}" -lt "${existing}" ]; do
    n=$(( n + 1 ))
    mr_remove_runner "${n}"
  done

  n=1
  while [ "${n}" -le "${count}" ]; do
    mr_provision "${n}"
    mr_render_plist "${n}" "${MR_SELF_DIR}/supervisor.sh"
    mr_bootstrap "${n}"
    echo "[runners] runner-${n} started ($(mr_label "${n}"))."
    n=$(( n + 1 ))
  done

  echo "[runners] ${count} runner(s) up."
}

mr_cmd_stop() {
  local max
  max="$(mr_max_provisioned)"
  if [ "${max}" -eq 0 ]; then
    echo "[runners] No runners to stop."
    return 0
  fi
  local n=1
  while [ "${n}" -le "${max}" ]; do
    if [ -d "$(mr_runner_dir "${n}")" ]; then
      mr_disable "${n}"
      echo "[runners] runner-${n} stopped and disabled across reboot."
    fi
    n=$(( n + 1 ))
  done
}

mr_cmd_start() {
  local max
  max="$(mr_max_provisioned)"
  if [ "${max}" -eq 0 ]; then
    echo "[runners] No runners provisioned. Run 'runners up N' first."
    return 0
  fi
  local n=1
  while [ "${n}" -le "${max}" ]; do
    if [ -f "$(mr_plist_path "${n}")" ]; then
      mr_bootstrap "${n}"
      echo "[runners] runner-${n} started."
    fi
    n=$(( n + 1 ))
  done
}

mr_cmd_down() {
  local max
  max="$(mr_max_provisioned)"
  if [ "${max}" -eq 0 ]; then
    echo "[runners] Nothing to tear down."
    return 0
  fi
  local n=1
  while [ "${n}" -le "${max}" ]; do
    if [ -d "$(mr_runner_dir "${n}")" ] || [ -f "$(mr_plist_path "${n}")" ]; then
      mr_remove_runner "${n}"
    fi
    n=$(( n + 1 ))
  done
  echo "[runners] Fleet removed."
}

mr_cmd_status() {
  local max
  max="$(mr_max_provisioned)"
  if [ "${max}" -eq 0 ]; then
    echo "[runners] No runners provisioned."
    return 0
  fi

  printf '%-12s %-14s %-10s %s\n' "RUNNER" "STATE" "LOADED" "LABEL"
  local n=1
  local state
  local loaded
  while [ "${n}" -le "${max}" ]; do
    if [ -d "$(mr_runner_dir "${n}")" ]; then
      if [ -x "$(mr_runner_dir "${n}")/config.sh" ]; then
        state="provisioned"
      else
        state="incomplete"
      fi
      if mr_is_loaded "${n}"; then
        loaded="yes"
      else
        loaded="no"
      fi
      printf '%-12s %-14s %-10s %s\n' "runner-${n}" "${state}" "${loaded}" "$(mr_label "${n}")"
    fi
    n=$(( n + 1 ))
  done
}

mr_cmd_logs() {
  local number="${1:-}"
  case "${number}" in
    ''|*[!0-9]*) echo "[runners] ERROR: 'logs' requires a runner number." >&2; return 1 ;;
  esac
  local log
  log="$(mr_log_path "${number}")"
  if [ ! -f "${log}" ]; then
    echo "[runners] ERROR: no log at ${log}" >&2
    return 1
  fi
  tail -f "${log}"
}

case "${1:-}" in
  up)     shift; mr_cmd_up "${1:-}" ;;
  start)  mr_cmd_start ;;
  stop)   mr_cmd_stop ;;
  down)   mr_cmd_down ;;
  status) mr_cmd_status ;;
  logs)   shift; mr_cmd_logs "${1:-}" ;;
  *)      mr_usage; exit 1 ;;
esac
```

- [ ] **Step 5: Make it executable and run the tests**

```bash
chmod +x macos/runners && bats tests/macos-runners-cli.bats
```

Expected: 13 tests, all passing.

- [ ] **Step 6: Lint and gate**

```bash
shellcheck macos/runners && /bin/bash -n macos/runners && echo "bash 3.2 parse OK"
```

- [ ] **Step 7: Commit**

```bash
git add macos/runners macos/.env.example tests/macos-runners-cli.bats && git commit -m "feat(macos): add runners CLI with declarative up and durable stop"
```

---

## Task 7: Real launchd integration test, and the README

**Files:**
- Create: `tests/macos-launchd-integration.bats`
- Modify: `README.md`

**Interfaces:**
- Consumes: the whole backend.
- Produces: no new interfaces.

**This is the task that proves the design works.** Every prior test stubs `launchctl`. This one uses the **real** `launchctl` against a uniquely-labelled throwaway agent that runs a trivial script, verifying that a rendered plist is actually loadable, that `disable` genuinely persists in launchd's override database, and that `enable` clears it. Without this, "launchd integration works" is an untested claim.

**Safety requirements, non-negotiable:**
- The label must be unique per run and obviously disposable.
- `teardown` must `bootout`, `enable` (to clear any override this test wrote), and delete the plist — even if the test fails.
- The agent's program must be a trivial script inside the temp dir, never a real supervisor.

- [ ] **Step 1: Write the integration test**

Create `tests/macos-launchd-integration.bats`:

```bash
#!/usr/bin/env bats
#
# Uses the REAL launchctl. Every other test stubs it.
#
# Scope: prove a rendered plist is loadable, and that `disable` persists in
# launchd's override database while `enable` clears it — the mechanism the
# `stop`/`start` commands depend on for surviving a reboot.
#
# Safety: a unique disposable label, a trivial program, and a teardown that
# boots out, re-enables, and deletes the plist even on failure. A leaked agent
# would auto-start at the user's next login.

setup() {
  set -o pipefail

  command -v launchctl >/dev/null || skip "launchctl unavailable"
  [ "$(uname -s)" = "Darwin" ] || skip "macOS only"

  LD_TESTDIR="$(mktemp -d)"
  LD_LABEL="com.ghrunner.itest.$$"
  LD_PLIST="${HOME}/Library/LaunchAgents/${LD_LABEL}.plist"
  LD_DOMAIN="gui/$(id -u)"
  LD_MARKER="${LD_TESTDIR}/ran"

  mkdir -p "${HOME}/Library/LaunchAgents"

  cat > "${LD_TESTDIR}/prog.sh" <<PROG
#!/bin/bash
touch "${LD_MARKER}"
# Stay alive briefly so the agent is observably loaded, then exit cleanly.
/bin/sleep 5
PROG
  chmod +x "${LD_TESTDIR}/prog.sh"

  cat > "${LD_PLIST}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${LD_LABEL}</string>
    <key>ProgramArguments</key>
    <array><string>/bin/bash</string><string>${LD_TESTDIR}/prog.sh</string></array>
    <key>RunAtLoad</key><true/>
    <key>StandardOutPath</key><string>${LD_TESTDIR}/out.log</string>
    <key>StandardErrorPath</key><string>${LD_TESTDIR}/out.log</string>
</dict>
</plist>
PLIST
}

teardown() {
  if [ -n "${LD_LABEL:-}" ]; then
    launchctl bootout "${LD_DOMAIN}/${LD_LABEL}" >/dev/null 2>&1 || true
    # Clear any override this test wrote, so nothing persists for the user.
    launchctl enable "${LD_DOMAIN}/${LD_LABEL}" >/dev/null 2>&1 || true
  fi
  rm -f "${LD_PLIST:-}"
  rm -rf "${LD_TESTDIR:-}"
}

@test "a generated plist passes plutil validation" {
  run plutil -lint "${LD_PLIST}"
  [ "$status" -eq 0 ]
}

@test "real launchctl can bootstrap and run the agent" {
  run launchctl bootstrap "${LD_DOMAIN}" "${LD_PLIST}"
  [ "$status" -eq 0 ]

  local waited=0
  while [ ! -f "${LD_MARKER}" ] && [ "${waited}" -lt 50 ]; do
    /bin/sleep 0.2
    waited=$(( waited + 1 ))
  done
  [ -f "${LD_MARKER}" ]

  run launchctl print "${LD_DOMAIN}/${LD_LABEL}"
  [ "$status" -eq 0 ]
}

@test "disable persists in launchd's override database and enable clears it" {
  launchctl bootstrap "${LD_DOMAIN}" "${LD_PLIST}" >/dev/null 2>&1 || true

  run launchctl disable "${LD_DOMAIN}/${LD_LABEL}"
  [ "$status" -eq 0 ]

  # print-disabled reads the persisted override database — this is exactly
  # what makes `runners stop` survive a reboot.
  #
  # Format verified on this macOS (Darwin 24.6.0): entries render as
  #   "com.example.label" => disabled
  #   "com.example.label" => enabled
  # NOT "=> true". Asserting the wrong token would make this test vacuous.
  run launchctl print-disabled "${LD_DOMAIN}"
  [ "$status" -eq 0 ]
  [[ "$output" == *"\"${LD_LABEL}\" => disabled"* ]]

  run launchctl enable "${LD_DOMAIN}/${LD_LABEL}"
  [ "$status" -eq 0 ]

  # Assert the POSITIVE post-state. Checking merely "not disabled" would pass
  # even if the label vanished from the database for an unrelated reason.
  run launchctl print-disabled "${LD_DOMAIN}"
  [[ "$output" == *"\"${LD_LABEL}\" => enabled"* ]]
}

@test "bootout on a never-loaded label fails, which is why wrappers tolerate it" {
  launchctl bootout "${LD_DOMAIN}/${LD_LABEL}" >/dev/null 2>&1 || true
  run launchctl bootout "${LD_DOMAIN}/com.ghrunner.itest.definitely-absent"
  [ "$status" -ne 0 ]
}
```

- [ ] **Step 2: Run the integration test**

```bash
bats tests/macos-launchd-integration.bats
```

Expected: 4 tests passing on macOS.

If the `print-disabled` assertion fails, the output format differs on this macOS version. **Report the actual output rather than loosening the assertion until it passes** — the format is the evidence that `disable` persists.

- [ ] **Step 3: Verify no agent leaked**

```bash
launchctl list | grep -i ghrunner || echo "no ghrunner agents present"
launchctl print-disabled "gui/$(id -u)" | grep -i ghrunner || echo "no ghrunner overrides present"
ls ~/Library/LaunchAgents | grep -i ghrunner || echo "no ghrunner plists present"
```

Expected: all three report nothing present. A leak here would auto-start at the user's next login.

- [ ] **Step 4: Run the whole suite**

```bash
bats tests/
```

Expected: 68 (plan 1) + 30 + 11 + 13 + 4 = **126 tests**, all passing. Report the actual count — trust the count you observe over this figure.

- [ ] **Step 5: Update the README**

In `README.md`, change the macOS row of the platform-support table from

```
| **macOS** | Native processes supervised by launchd | 🚧 Designed, not implemented |
```

to

```
| **macOS** | Native processes supervised by launchd | ✅ Available |
```

Then add this section immediately after the Linux "Useful commands" section:

```markdown
---

## macOS runners

Native processes supervised by launchd — macOS cannot run in a container, so
there is no Docker involved on this platform.

### Prerequisites

| Requirement | Notes |
|---|---|
| macOS on Apple Silicon or Intel | Runner arch is detected automatically |
| `jq` | `brew install jq` — not present on a stock macOS |
| Xcode Command Line Tools | Needed by most CI jobs |

### Setup

```bash
cd macos && cp .env.example .env
```

Fill in `GITHUB_OWNER`, `GITHUB_REPO`, and `GITHUB_PAT`.

### Commands

| Task | Command |
|---|---|
| Start N runners | `./runners up 3` |
| Change the count | `./runners up 5` |
| Stop, and stay stopped across reboot | `./runners stop` |
| Start again | `./runners start` |
| Full teardown | `./runners down` |
| Inspect | `./runners status` |
| Follow a runner's log | `./runners logs 1` |

`up N` is declarative: `up 1` when three are running tears the other two down.

`stop` sets **both** switches — it stops the processes now and writes launchd's
durable disable flag, so the runners stay down through a reboot until you run
`start`. Stopping `launchctl bootout` alone would not survive a login.

### Where things live

| | Path |
|---|---|
| Runner directories | `~/actions-runners/runner-<n>/` |
| launchd agents | `~/Library/LaunchAgents/com.ghrunner.<n>.plist` |
| Logs | `~/Library/Logs/ghrunner/<n>.log` |

### Two things to know

**Runners share the machine.** Unlike the Linux containers, native runners share
Homebrew, the filesystem, and the login keychain. Each job gets a clean
*workspace*, not a clean *machine*. Plan for periodic maintenance as caches and
SDKs accumulate.

**launchd agents need a logged-in user.** If this Mac reboots unattended and
nobody logs in, the runners will not start. Headless operation needs launchd
*daemons* in `/Library/LaunchDaemons` running as root, which changes file
ownership and keychain access for jobs.
```

- [ ] **Step 6: Commit**

```bash
git add tests/macos-launchd-integration.bats README.md && git commit -m "test(macos): verify real launchd integration; document the backend"
```

---

## Manual step: live registration (operator, not automated)

Deliberately not a task. There is no PAT on the development machine, and this plan must not put one there.

To verify against real GitHub, the operator runs:

```bash
cd macos && cp .env.example .env
```

Fill in a PAT with *Self-hosted runners → Read & write*, then:

```bash
./runners up 1 && ./runners status && ./runners logs 1
```

Expect in the log: `Fetching registration token`, `Configuring runner`, then `Listening for Jobs`. The runner should appear under repo → Settings → Actions → Runners labelled `self-hosted`, `macOS`, `arm64`.

Then confirm the durable stop:

```bash
./runners stop && launchctl print-disabled "gui/$(id -u)" | grep ghrunner
```

The label should be listed as disabled. Reboot, log in, and confirm it does **not** come back until `./runners start`.

Finally: `./runners down` and confirm the runner disappears from the GitHub dashboard.

---

## Self-Review Notes

**Spec coverage.** Section 5 (supervisor loop, launchd throttling, exit-code-0 rationale) → Task 4. Section 6 (lifecycle table, the two switches, graceful drain, declarative `up`, state locations, agents-vs-daemons) → Tasks 3, 6, 7. Section 7 (config, the `RUNNER_LABELS` absolute-override hazard) → Task 6's `.env.example` and the README. Section 4's bash 3.2 constraint is gated with a real `/bin/bash -n` in every task.

**Deliberate omissions.** No Tart/VM backend (spec section 9 puts it out of scope). No autoscaling. No host-maintenance automation — flagged in the README instead.

**Known gap, stated rather than hidden.** No task performs a live GitHub registration; the machine has no PAT and this plan must not add one. Everything else is verified, including real launchd behaviour. The live path is the manual procedure above, and until an operator runs it, "a macOS runner successfully registers with GitHub" remains unverified.

**Library boundary.** No task modifies `lib/runner-common.sh`. If the supervisor needs something the contract does not offer, that is an escalation, not an edit — the Linux container depends on that file.
