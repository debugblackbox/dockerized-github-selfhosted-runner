# Shared Runner Core Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Extract the GitHub runner registration lifecycle out of `runner/entrypoint.sh` into a tested, bash-3.2-compatible library at `lib/runner-common.sh`, consumed by the existing Linux container without behaviour change.

**Architecture:** A pure function library — sourced, never executed, no side effects at load. All functions operate on `$RUNNER_HOME` and are safe under `set -euo pipefail`. The Linux entrypoint keeps its Docker-socket GID fix and process supervision, but delegates token fetching, stale-config recovery, configuration, and deregistration to the library. The Docker build context moves to the repo root so `COPY` can reach `lib/`.

**Tech Stack:** bash 3.2-compatible shell, `curl`, `jq`, bats-core (unit tests), shellcheck (lint), Docker Compose v2.

**This is plan 1 of 3.** It delivers working software on its own: Linux runners keep working, now on shared code. Plans 2 (macOS backend) and 3 (Windows backend) consume the contract this plan establishes and must not begin until it is merged.

## Global Constraints

- **bash 3.2 only.** macOS ships bash 3.2.57. Forbidden: `declare -A`, `${var^^}`, `${var,,}`, `mapfile`, `readarray`, `[[ -v ]]`. Use `case` instead of associative arrays and `tr '[:upper:]' '[:lower:]'` instead of `${var,,}`.
- **Must work under `set -euo pipefail`.** Every function that signals failure by return code must be called in a conditional context. Never end a function with a bare `[[ test ]] && assignment` — a false test returns non-zero and trips `errexit`.
- **No new runtime dependencies.** `curl` and `jq` only; both already in the image.
- **No test touches the GitHub API.** `curl`, `sleep`, and `config.sh` are stubbed.
- **No change to the Linux registration lifecycle or log output format** beyond what is listed below. The sequence and messages stay as they are after commit `b85e38c`. **Workspace wiping is a new, intended behaviour** shared by all three platforms: `/tmp/_work` is cleared before each registration, where previously stale build output survived a container restart.
- **`stat -c` is GNU-only.** It stays in `entrypoint.sh` (container-only). Never put `stat` in the shared library.
- **Function prefix:** public `rc_`, private `rc__` (double underscore).
- **Spec:** `docs/superpowers/specs/2026-07-30-multi-os-runners-design.md` — section 4 defines the contract.

---

## Prerequisite: install test tooling

- [ ] **Step 0: Install bats-core and shellcheck**

```bash
brew install bats-core shellcheck
```

Verify:

```bash
bats --version && shellcheck --version
```

Expected: a version line from each. If `brew` is unavailable, on Debian/Ubuntu use `sudo apt install bats shellcheck`.

### On the shellcheck steps

Every task ends with `shellcheck lib/runner-common.sh`, and each says "Expected: no output." That is
the target, **not a verified result** — shellcheck was not installed when this plan was written, so
its findings on this specific code are unconfirmed.

`lib/runner-common.sh` is a sourced library with no shebang and a top-level `return 0` in its
double-source guard. Both are idiomatic and both were verified to parse and run correctly under macOS
bash 3.2, but shellcheck may still flag them.

If shellcheck reports a finding:

1. Read it — it is usually a real bug, not noise.
2. If it is genuinely a false positive for a sourced library, add a **targeted** disable on the
   specific line with a comment explaining why:

   ```bash
   # shellcheck disable=SC2317  # sourced library: guard against double-sourcing
   ```

3. Never add a file-wide disable, and never delete the lint step to make it pass.

---

## File Structure

| File | Responsibility |
|---|---|
| `lib/runner-common.sh` | **Create.** All shared registration lifecycle functions. Sourced by the Linux entrypoint and (later) the macOS supervisor. |
| `tests/helpers/stub-bin/curl` | **Create.** Fake `curl`; emits a canned token payload, logs requested URLs. |
| `tests/helpers/stub-bin/sleep` | **Create.** Fake `sleep`; logs the requested duration instead of waiting. |
| `tests/helpers/setup.bash` | **Create.** Shared bats setup: temp `RUNNER_HOME`, stub `config.sh`, env defaults. |
| `tests/runner-common.bats` | **Create.** Unit tests for every library function. |
| `tests/entrypoint-idempotency.bats` | **Create.** Integration test: entrypoint survives repeated starts and a hard kill. |
| `runner/entrypoint.sh` | **Modify.** Source the library; delete the inlined logic it replaces. |
| `runner/Dockerfile` | **Modify.** `COPY` paths become repo-root-relative; install the library to `/usr/local/lib/`. |
| `runner/docker-compose.yml` | **Modify.** Build context becomes `..` with `dockerfile: runner/Dockerfile`. |
| `.dockerignore` | **Create** at repo root. The existing `runner/.dockerignore` stops applying once the context moves. |

---

## Task 1: Test scaffolding, `rc_require_env`, `rc_derive_urls`

**Files:**
- Create: `tests/helpers/stub-bin/curl`
- Create: `tests/helpers/stub-bin/sleep`
- Create: `tests/helpers/setup.bash`
- Create: `tests/runner-common.bats`
- Create: `lib/runner-common.sh`

**Interfaces:**
- Consumes: nothing (first task).
- Produces:
  - `rc_require_env()` → exits non-zero via `${var:?}` if `GITHUB_OWNER`, `GITHUB_PAT`, or `RUNNER_HOME` is unset/empty, or if `GITHUB_REPO` is entirely unset. Empty `GITHUB_REPO` is legal (org-level runner).
  - `rc_derive_urls()` → sets globals `RC_REGISTRATION_URL` and `RC_TOKEN_API_BASE`. Must be called before any function that talks to the API.

- [ ] **Step 1: Create the curl stub**

Create `tests/helpers/stub-bin/curl`:

```bash
#!/usr/bin/env bash
# Test stub for curl. Never makes a network call.
#   RC_STUB_CURL_LOG   — file to append requested URLs to
#   RC_STUB_CURL_FAIL  — if set, exit 22 (curl's HTTP-error code)
#   RC_STUB_CURL_BODY  — if set, emit this exact body
#   RC_STUB_CURL_TOKEN — token value to embed (default STUBTOKEN)
for arg in "$@"; do
  case "${arg}" in
    https://*) printf '%s\n' "${arg}" >> "${RC_STUB_CURL_LOG:-/dev/null}" ;;
  esac
done

if [ -n "${RC_STUB_CURL_FAIL:-}" ]; then
  exit 22
fi

if [ -n "${RC_STUB_CURL_BODY:-}" ]; then
  printf '%s\n' "${RC_STUB_CURL_BODY}"
  exit 0
fi

printf '{"token":"%s"}\n' "${RC_STUB_CURL_TOKEN:-STUBTOKEN}"
```

- [ ] **Step 2: Create the sleep stub**

Create `tests/helpers/stub-bin/sleep`:

```bash
#!/usr/bin/env bash
# Test stub for sleep. Records the duration instead of waiting.
printf '%s\n' "${1:-0}" >> "${RC_STUB_SLEEP_LOG:-/dev/null}"
```

- [ ] **Step 3: Make the stubs executable**

```bash
chmod +x tests/helpers/stub-bin/curl tests/helpers/stub-bin/sleep
```

- [ ] **Step 4: Create the shared bats setup**

Create `tests/helpers/setup.bash`:

```bash
# Shared setup for runner-common tests.
# Creates an isolated RUNNER_HOME with a stub config.sh, and puts the
# stub binaries first on PATH so no real curl/sleep is ever invoked.

rc_test_setup() {
  RC_TESTDIR="$(mktemp -d)"
  export RC_TESTDIR

  export RUNNER_HOME="${RC_TESTDIR}/actions-runner"
  mkdir -p "${RUNNER_HOME}"

  export RC_STUB_CURL_LOG="${RC_TESTDIR}/curl.log"
  export RC_STUB_SLEEP_LOG="${RC_TESTDIR}/sleep.log"
  export RC_STUB_CONFIG_LOG="${RC_TESTDIR}/config.log"

  export GITHUB_OWNER="acme"
  export GITHUB_REPO="widgets"
  export GITHUB_PAT="pat-123"

  export PATH="${BATS_TEST_DIRNAME}/helpers/stub-bin:${PATH}"

  cat > "${RUNNER_HOME}/config.sh" <<'STUB'
#!/usr/bin/env bash
# Test stub for the GitHub runner's config.sh. Reproduces the real
# "already configured" guard so idempotency can be verified.
printf '%s\n' "$*" >> "${RC_STUB_CONFIG_LOG:-/dev/null}"

if [ "${1:-}" = "remove" ]; then
  rm -f .runner .credentials .credentials_rsa .runner_migrated
  exit 0
fi

if [ -f .runner ]; then
  echo "Cannot configure the runner because it is already configured." >&2
  exit 1
fi

touch .runner .credentials
STUB
  chmod +x "${RUNNER_HOME}/config.sh"
}

rc_test_teardown() {
  if [ -n "${RC_TESTDIR:-}" ]; then
    rm -rf "${RC_TESTDIR}"
  fi
}
```

- [ ] **Step 5: Write the failing tests**

Create `tests/runner-common.bats`:

```bash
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
```

- [ ] **Step 6: Run the tests to verify they fail**

```bash
bats tests/runner-common.bats
```

Expected: every test fails — `lib/runner-common.sh` does not exist, so `source` errors with "No such file or directory".

- [ ] **Step 7: Create the library with the two functions**

Create `lib/runner-common.sh`:

```bash
# shellcheck shell=bash
# Shared registration lifecycle for GitHub Actions self-hosted runners.
#
# SOURCE this file; never execute it. Targets bash 3.2 (macOS system bash) —
# no associative arrays, no ${var^^}, no mapfile. See
# docs/superpowers/specs/2026-07-30-multi-os-runners-design.md
#
# Callers must set: GITHUB_OWNER, GITHUB_REPO, GITHUB_PAT, RUNNER_HOME
# and must call rc_derive_urls before any function that reaches the API.
#
# Public functions are rc_*; internal helpers are rc__*.

# Guard against double-sourcing.
if [ -n "${RC_COMMON_SOURCED:-}" ]; then
  return 0
fi
RC_COMMON_SOURCED=1

# Validate the environment every other function depends on. Uses ${var:?}
# so the failure message names the offending variable.
# GITHUB_REPO uses ${var?} (no colon) because an EMPTY value is legal —
# it selects an org-level runner — but an unset one is a mistake.
rc_require_env() {
  : "${GITHUB_OWNER:?GITHUB_OWNER is required (e.g. my-org or my-user)}"
  : "${GITHUB_REPO?GITHUB_REPO is required (empty string for an org-level runner)}"
  : "${GITHUB_PAT:?GITHUB_PAT (Personal Access Token) is required}"
  : "${RUNNER_HOME:?RUNNER_HOME is required (path to the actions-runner directory)}"
}

# Set RC_REGISTRATION_URL and RC_TOKEN_API_BASE from the owner/repo pair.
# Token endpoints are formed by appending /registration-token or /remove-token.
rc_derive_urls() {
  if [ -n "${GITHUB_REPO}" ]; then
    RC_REGISTRATION_URL="https://github.com/${GITHUB_OWNER}/${GITHUB_REPO}"
    RC_TOKEN_API_BASE="https://api.github.com/repos/${GITHUB_OWNER}/${GITHUB_REPO}/actions/runners"
  else
    RC_REGISTRATION_URL="https://github.com/${GITHUB_OWNER}"
    RC_TOKEN_API_BASE="https://api.github.com/orgs/${GITHUB_OWNER}/actions/runners"
  fi
}
```

- [ ] **Step 8: Run the tests to verify they pass**

```bash
bats tests/runner-common.bats
```

Expected: 8 tests, all passing.

- [ ] **Step 9: Lint the library**

```bash
shellcheck lib/runner-common.sh
```

Expected: no output (clean).

- [ ] **Step 10: Commit**

```bash
git add lib/runner-common.sh tests/ && git commit -m "feat(lib): add runner-common with env validation and URL derivation"
```

---

## Task 2: `rc_fetch_token`

**Files:**
- Modify: `lib/runner-common.sh`
- Modify: `tests/runner-common.bats`

**Interfaces:**
- Consumes: `RC_TOKEN_API_BASE` from `rc_derive_urls` (Task 1); `GITHUB_PAT`.
- Produces: `rc_fetch_token <registration|remove>` → prints the token on stdout with no trailing newline; returns `1` on API failure or a null/empty token; returns `2` on an invalid `kind` argument.

- [ ] **Step 1: Write the failing tests**

Append to `tests/runner-common.bats`:

```bash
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
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/runner-common.bats -f rc_fetch_token
```

Expected: 7 failures with `rc_fetch_token: command not found`.

- [ ] **Step 3: Implement `rc_fetch_token`**

Append to `lib/runner-common.sh`:

```bash
# Fetch a short-lived runner token from the GitHub API.
#   $1 — "registration" (to join) or "remove" (to deregister)
# Prints the token on stdout. Returns 1 on API/parse failure, 2 on bad input.
rc_fetch_token() {
  local kind="${1:-}"
  local token

  case "${kind}" in
    registration|remove) ;;
    *)
      echo "[runner] rc_fetch_token: expected 'registration' or 'remove', got '${kind}'" >&2
      return 2
      ;;
  esac

  token=$(curl -fsSL \
    -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GITHUB_PAT}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${RC_TOKEN_API_BASE}/${kind}-token" | jq -r '.token') || return 1

  if [ -z "${token}" ] || [ "${token}" = "null" ]; then
    return 1
  fi

  printf '%s' "${token}"
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats tests/runner-common.bats
```

Expected: 15 tests, all passing.

- [ ] **Step 5: Lint**

```bash
shellcheck lib/runner-common.sh
```

Expected: no output.

- [ ] **Step 6: Commit**

```bash
git add lib/runner-common.sh tests/runner-common.bats && git commit -m "feat(lib): add rc_fetch_token with input and response validation"
```

---

## Task 3: `rc_default_labels`

**Files:**
- Modify: `lib/runner-common.sh`
- Modify: `tests/runner-common.bats`

**Interfaces:**
- Consumes: nothing beyond `uname`.
- Produces: `rc_default_labels()` → prints `self-hosted,<os>,<arch>` with no trailing newline. OS is `linux`, `macOS`, or a lowercased `uname -s`. Arch is `x64`, `arm64`, `arm`, or a raw `uname -m`.

Uses `case` rather than an associative array, and `tr` rather than `${var,,}`, per the bash 3.2 constraint.

- [ ] **Step 1: Write the failing tests**

Append to `tests/runner-common.bats`:

```bash
@test "rc_default_labels starts with self-hosted and has three fields" {
  run rc_default_labels
  [ "$status" -eq 0 ]
  [[ "$output" == "self-hosted,"* ]]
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
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/runner-common.bats -f rc_default_labels
```

Expected: 5 failures with `rc_default_labels: command not found`.

- [ ] **Step 3: Implement `rc_default_labels`**

Append to `lib/runner-common.sh`:

```bash
# Print the default label set for the current host: self-hosted,<os>,<arch>
# Uses `case` and `tr` rather than associative arrays or ${var,,} so this
# runs on macOS's bash 3.2.
rc_default_labels() {
  local os
  local arch

  case "$(uname -s)" in
    Darwin) os="macOS" ;;
    Linux)  os="linux" ;;
    *)      os="$(uname -s | tr '[:upper:]' '[:lower:]')" ;;
  esac

  case "$(uname -m)" in
    x86_64|amd64)  arch="x64" ;;
    aarch64|arm64) arch="arm64" ;;
    armv7l|arm)    arch="arm" ;;
    *)             arch="$(uname -m)" ;;
  esac

  printf 'self-hosted,%s,%s' "${os}" "${arch}"
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats tests/runner-common.bats
```

Expected: 20 tests, all passing.

- [ ] **Step 5: Verify against the real host**

```bash
bash -c 'source lib/runner-common.sh && rc_default_labels && echo'
```

Expected on an Apple Silicon Mac: `self-hosted,macOS,arm64`.

- [ ] **Step 6: Commit**

```bash
git add lib/runner-common.sh tests/runner-common.bats && git commit -m "feat(lib): derive per-host runner labels from uname"
```

---

## Task 4: `rc_clear_stale_config` and `rc_deregister`

**Files:**
- Modify: `lib/runner-common.sh`
- Modify: `tests/runner-common.bats`

**Interfaces:**
- Consumes: `rc_fetch_token` (Task 2); `RUNNER_HOME`.
- Produces:
  - `rc__rm_config_files()` → deletes `.runner`, `.credentials`, `.credentials_rsa`, `.runner_migrated` from `$RUNNER_HOME`. Always returns 0.
  - `rc_clear_stale_config()` → no-op returning 0 if `$RUNNER_HOME/.runner` is absent; otherwise best-effort deregister then delete the files. Always returns 0.
  - `rc_deregister()` → unconditional best-effort deregister plus file deletion. Always returns 0.

Both must return 0 even when the runner is already gone server-side — that is the normal case after a teardown, and a non-zero return would trip `errexit` in the caller.

- [ ] **Step 1: Write the failing tests**

Append to `tests/runner-common.bats`:

```bash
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
  [[ "$output" == *"Stale local config found"* ]]
}

@test "rc_clear_stale_config still deletes files when the remove token fails" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials"
  export RC_STUB_CURL_FAIL=1
  run rc_clear_stale_config
  [ "$status" -eq 0 ]
  [ ! -f "${RUNNER_HOME}/.runner" ]
  [[ "$output" == *"could not fetch a remove token"* ]]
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
  touch "${RUNNER_HOME}/.runner" "${RUNNER_HOME}/.credentials_rsa"
  run rc_deregister
  [ "$status" -eq 0 ]
  [ ! -f "${RUNNER_HOME}/.runner" ]
  [ ! -f "${RUNNER_HOME}/.credentials_rsa" ]
}

@test "rc_deregister succeeds when the runner is already gone" {
  rc_derive_urls
  export RC_STUB_CURL_FAIL=1
  run rc_deregister
  [ "$status" -eq 0 ]
}

@test "rc_clear_stale_config leaves a reconfigurable runner home" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner"
  rc_clear_stale_config
  run env -C "${RUNNER_HOME}" ./config.sh --unattended
  [ "$status" -eq 0 ]
  [[ "$output" != *"already configured"* ]]
}
```

> Note: the last test uses `env -C`, available in coreutils 8.28+ and on macOS 13+. If it is unavailable, substitute `run bash -c "cd '${RUNNER_HOME}' && ./config.sh --unattended"`.

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/runner-common.bats -f "rc_clear_stale_config|rc_deregister"
```

Expected: 8 failures with `command not found`.

- [ ] **Step 3: Implement the three functions**

Append to `lib/runner-common.sh`:

```bash
# Delete the runner's local registration files. Always succeeds.
rc__rm_config_files() {
  rm -f "${RUNNER_HOME}/.runner" \
        "${RUNNER_HOME}/.credentials" \
        "${RUNNER_HOME}/.credentials_rsa" \
        "${RUNNER_HOME}/.runner_migrated"
  return 0
}

# Best-effort deregistration from GitHub, followed by local file removal.
# This is the SINGLE deregistration path — rc_clear_stale_config delegates
# here rather than repeating the token fetch and config.sh call.
# Always returns 0: by the time this runs the runner may already be gone
# server-side, which is the normal case and must not trip errexit.
rc_deregister() {
  local remove_token
  if remove_token=$(rc_fetch_token remove); then
    ( cd "${RUNNER_HOME}" && ./config.sh remove --token "${remove_token}" ) >/dev/null 2>&1 || true
  else
    echo "[runner] WARN: could not fetch a remove token — deleting config files directly." >&2
  fi
  rc__rm_config_files
}

# Clear leftover local config from a previous container/process life.
#
# An --ephemeral runner is single-use: it exits after one job, or when GitHub
# tears it down server-side. A restart reuses the same filesystem, so .runner
# and .credentials survive — and config.sh refuses to run when they exist
# ("Cannot configure the runner because it is already configured"). --replace
# does not help: it resolves a server-side name collision, and the local check
# happens first. So every start must begin from a clean slate.
rc_clear_stale_config() {
  if [ ! -f "${RUNNER_HOME}/.runner" ]; then
    return 0
  fi

  echo "[runner] Stale local config found — clearing it before reconfiguring …"
  rc_deregister
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats tests/runner-common.bats
```

Expected: 28 tests, all passing.

- [ ] **Step 5: Lint**

```bash
shellcheck lib/runner-common.sh
```

Expected: no output.

- [ ] **Step 6: Commit**

```bash
git add lib/runner-common.sh tests/runner-common.bats && git commit -m "feat(lib): add stale-config recovery and deregistration"
```

---

## Task 5: `rc_wipe_workspace` and `rc_backoff`

**Files:**
- Modify: `lib/runner-common.sh`
- Modify: `tests/runner-common.bats`

**Interfaces:**
- Consumes: `RUNNER_WORKDIR` (optional, falls back to the `$1` argument).
- Produces:
  - `rc_wipe_workspace [path]` → removes and recreates the work directory. Returns `1` without deleting anything if the path is empty or `/`.
  - `rc_backoff [attempt]` → sleeps `min(2^attempt, 300)` seconds. Returns 0.

`rc_backoff` must not end on a bare `[[ test ]] && assignment`; a false test would return non-zero and trip `errexit` in the caller's loop.

- [ ] **Step 1: Write the failing tests**

Append to `tests/runner-common.bats`:

```bash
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
  [[ "$output" == *"refusing"* ]]
  [ -d /etc ]
}

@test "rc_wipe_workspace refuses an empty path" {
  unset RUNNER_WORKDIR
  run rc_wipe_workspace ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"refusing"* ]]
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
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/runner-common.bats -f "rc_wipe_workspace|rc_backoff"
```

Expected: 9 failures with `command not found`.

- [ ] **Step 3: Implement both functions**

Append to `lib/runner-common.sh`:

```bash
# Remove and recreate the runner work directory, giving each job a clean
# workspace. Refuses obviously dangerous paths rather than trusting the caller.
#   $1 — path (defaults to $RUNNER_WORKDIR)
rc_wipe_workspace() {
  local workdir="${1:-${RUNNER_WORKDIR:-}}"

  if [ -z "${workdir}" ] || [ "${workdir}" = "/" ]; then
    echo "[runner] ERROR: refusing to wipe workspace path '${workdir}'" >&2
    return 1
  fi

  rm -rf "${workdir}"
  mkdir -p "${workdir}"
}

# Sleep for min(2^attempt, 300) seconds so a persistent failure (expired PAT,
# GitHub 5xx) degrades gracefully instead of hammering the API.
#   $1 — attempt number, 1-based
rc_backoff() {
  local attempt="${1:-1}"
  local exponent="${attempt}"
  local delay

  # Clamp the exponent before shifting. `1 << 63` overflows to a negative
  # value in 64-bit shell arithmetic and `1 << 64` wraps to 1 — either would
  # slip past the cap below and hand `sleep` a negative or far-too-small
  # argument. 2^9 = 512 already exceeds the 300s cap, so clamping the
  # exponent to [0, 9] cannot change any resulting delay.
  if [ "${exponent}" -lt 0 ]; then
    exponent=0
  elif [ "${exponent}" -gt 9 ]; then
    exponent=9
  fi

  delay=$(( 1 << exponent ))

  if [ "${delay}" -gt 300 ]; then
    delay=300
  fi

  echo "[runner] Backing off ${delay}s (attempt ${attempt}) …"
  sleep "${delay}"
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats tests/runner-common.bats
```

Expected: 37 tests, all passing.

- [ ] **Step 5: Lint**

```bash
shellcheck lib/runner-common.sh
```

Expected: no output.

- [ ] **Step 6: Commit**

```bash
git add lib/runner-common.sh tests/runner-common.bats && git commit -m "feat(lib): add workspace wipe and exponential backoff"
```

---

## Task 6: `rc_configure`

**Files:**
- Modify: `lib/runner-common.sh`
- Modify: `tests/runner-common.bats`

**Interfaces:**
- Consumes: `rc_fetch_token` (Task 2), `rc_default_labels` (Task 3), `RC_REGISTRATION_URL` (Task 1), `RUNNER_HOME`.
- Produces: `rc_configure <name>` → runs `config.sh --unattended --replace --ephemeral`. Returns `1` if the registration token cannot be fetched, or propagates `config.sh`'s exit code.
- Honours `RUNNER_LABELS` (absolute override), `RUNNER_GROUP` (default `Default`), `RUNNER_WORKDIR` (default `_work`).

- [ ] **Step 1: Write the failing tests**

Append to `tests/runner-common.bats`:

```bash
@test "rc_configure registers with ephemeral and replace" {
  rc_derive_urls
  run rc_configure "runner-1"
  [ "$status" -eq 0 ]
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--ephemeral"* ]]
  [[ "$output" == *"--replace"* ]]
  [[ "$output" == *"--unattended"* ]]
}

@test "rc_configure passes the runner name and URL" {
  rc_derive_urls
  rc_configure "runner-42"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--name runner-42"* ]]
  [[ "$output" == *"--url https://github.com/acme/widgets"* ]]
}

@test "rc_configure uses the fetched registration token" {
  rc_derive_urls
  export RC_STUB_CURL_TOKEN="TOK-XYZ"
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--token TOK-XYZ"* ]]
}

@test "rc_configure derives labels when RUNNER_LABELS is unset" {
  rc_derive_urls
  unset RUNNER_LABELS
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--labels self-hosted,"* ]]
}

@test "rc_configure honours an explicit RUNNER_LABELS override" {
  rc_derive_urls
  export RUNNER_LABELS="self-hosted,custom,gpu"
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--labels self-hosted,custom,gpu"* ]]
}

@test "rc_configure defaults the runner group to Default" {
  rc_derive_urls
  unset RUNNER_GROUP
  rc_configure "runner-1"
  run cat "${RC_STUB_CONFIG_LOG}"
  [[ "$output" == *"--runnergroup Default"* ]]
}

@test "rc_configure fails when no registration token is available" {
  rc_derive_urls
  export RC_STUB_CURL_FAIL=1
  run rc_configure "runner-1"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to obtain a registration token"* ]]
}

@test "rc_configure propagates a config.sh failure" {
  rc_derive_urls
  touch "${RUNNER_HOME}/.runner"
  run rc_configure "runner-1"
  [ "$status" -ne 0 ]
  [[ "$output" == *"already configured"* ]]
}
```

- [ ] **Step 2: Run the tests to verify they fail**

```bash
bats tests/runner-common.bats -f rc_configure
```

Expected: 8 failures with `rc_configure: command not found`.

- [ ] **Step 3: Implement `rc_configure`**

Append to `lib/runner-common.sh`:

```bash
# Register the runner with GitHub as a single-use (ephemeral) runner.
#   $1 — runner name as shown in the GitHub UI
# Returns 1 if no registration token can be obtained; otherwise propagates
# config.sh's exit status.
rc_configure() {
  # An explicit guard, not ${1:?...}: this function signals failure by return
  # code, and ${var:?} aborts the whole shell under `set -e` instead of
  # returning — which would kill a caller that wrapped the call in a conditional.
  if [ -z "${1:-}" ]; then
    echo "[runner] ERROR: rc_configure requires a runner name" >&2
    return 1
  fi

  local name="$1"
  local token
  local labels

  if ! token=$(rc_fetch_token registration); then
    echo "[runner] ERROR: Failed to obtain a registration token. Check GITHUB_PAT and org/repo settings." >&2
    return 1
  fi

  # RUNNER_LABELS is an absolute override, not additive — a value carried over
  # from another host will mislabel this one.
  labels="${RUNNER_LABELS:-$(rc_default_labels)}"

  echo "[runner] Configuring runner '${name}' → ${RC_REGISTRATION_URL}"
  ( cd "${RUNNER_HOME}" && ./config.sh \
      --unattended \
      --replace \
      --url "${RC_REGISTRATION_URL}" \
      --token "${token}" \
      --name "${name}" \
      --labels "${labels}" \
      --runnergroup "${RUNNER_GROUP:-Default}" \
      --work "${RUNNER_WORKDIR:-_work}" \
      --ephemeral )
}
```

- [ ] **Step 4: Run the tests to verify they pass**

```bash
bats tests/runner-common.bats
```

Expected: 45 tests, all passing.

- [ ] **Step 5: Lint and verify bash 3.2 compatibility**

```bash
shellcheck lib/runner-common.sh && /bin/bash -n lib/runner-common.sh && echo "bash 3.2 parse OK"
```

Expected: no shellcheck output, then `bash 3.2 parse OK`. `/bin/bash` on macOS *is* 3.2, so this is a real compatibility gate.

- [ ] **Step 6: Commit**

```bash
git add lib/runner-common.sh tests/runner-common.bats && git commit -m "feat(lib): add rc_configure for ephemeral registration"
```

---

## Task 7: Refactor the Linux entrypoint onto the library

**Files:**
- Modify: `runner/entrypoint.sh`
- Modify: `runner/Dockerfile:71` (the `COPY entrypoint.sh` line)
- Modify: `runner/docker-compose.yml:11-14` (the `build:` block)
- Create: `.dockerignore` (repo root)
- Create: `tests/entrypoint-idempotency.bats`

**Interfaces:**
- Consumes: every `rc_*` function from Tasks 1–6.
- Produces: no new interfaces. This task must leave observable Linux behaviour unchanged.

- [ ] **Step 1: Write the failing integration test**

Create `tests/entrypoint-idempotency.bats`:

```bash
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
```

- [ ] **Step 2: Run the test to verify it fails**

```bash
bats tests/entrypoint-idempotency.bats
```

Expected: failures — the current entrypoint inlines its logic and ignores `RC_LIB_PATH`, so it neither sources the library nor wipes the workspace.

- [ ] **Step 3: Rewrite `runner/entrypoint.sh`**

Replace the whole file with:

```bash
#!/usr/bin/env bash
set -euo pipefail

# ── Docker socket GID fix (cross-platform) ────────────────────────────────────
# When the host mounts /var/run/docker.sock, the socket's group GID differs by OS:
#   Linux         → host's docker group GID (e.g. 108, 998, 1001, …)
#   macOS/Windows → typically 0 (root) via Docker Desktop
# We detect it at runtime and update the in-container docker group GID to match,
# so the runner user can always reach the socket regardless of host OS.
#
# `stat -c` is GNU-only and stays here deliberately: this block never runs
# outside the Linux container. Never move it into the shared library.
if [ "$(id -u)" = "0" ]; then
  SOCK=/var/run/docker.sock
  if [ -S "$SOCK" ]; then
    SOCK_GID=$(stat -c '%g' "$SOCK")
    CURRENT_GID=$(getent group docker | cut -d: -f3)
    if [ "$SOCK_GID" = "0" ]; then
      # macOS / Windows Docker Desktop: socket is owned by root (GID 0).
      # We can't groupmod docker to GID 0 (already taken by root), so instead
      # we chown the socket to the docker group inside the container.
      chown root:docker "$SOCK"
      chmod 660 "$SOCK"
    elif [ "$SOCK_GID" != "$CURRENT_GID" ]; then
      # Linux: sync the docker group GID to match the host socket's GID.
      groupmod -g "$SOCK_GID" docker
    fi
    usermod -aG docker runner
  fi
  # Re-exec as the runner user now that the socket is accessible.
  # -H resets HOME to /home/runner (prevents EACCES on /root/.gitconfig).
  # -E preserves the rest of the environment (GITHUB_*, RUNNER_*, etc.).
  exec sudo -u runner -H -E "$0" "$@"
fi

# ── Shared registration lifecycle ─────────────────────────────────────────────
# RC_LIB_PATH is overridable so the test harness can point at the repo copy.
# shellcheck source=../lib/runner-common.sh
. "${RC_LIB_PATH:-/usr/local/lib/runner-common.sh}"

RUNNER_HOME="${RUNNER_HOME:-/home/runner/actions-runner}"
export RUNNER_HOME

rc_require_env
rc_derive_urls

# Give each runner a readable name: "runner-<project>-<short-id>"
# This appears in the GitHub runner dashboard. Users can override via RUNNER_NAME in .env.
RUNNER_NAME="${RUNNER_NAME:-runner-${COMPOSE_PROJECT_NAME:-dbwrap}-$(hostname | cut -c1-8)}"
RUNNER_WORKDIR="${RUNNER_WORKDIR:-/tmp/_work}"
export RUNNER_WORKDIR

# ── Start from a clean slate ──────────────────────────────────────────────────
rc_clear_stale_config
rc_wipe_workspace

# ── Register ──────────────────────────────────────────────────────────────────
rc_configure "${RUNNER_NAME}"

# ── Deregister on shutdown ────────────────────────────────────────────────────
cleanup() {
  echo "[runner] Received shutdown signal — deregistering runner …"
  rc_deregister
  echo "[runner] Done."
  exit 0
}
trap cleanup SIGTERM SIGINT

# ── Start the runner (foreground) ─────────────────────────────────────────────
echo "[runner] Starting …"
cd "${RUNNER_HOME}"
./run.sh &
RUNNER_PID=$!
# `wait` returns non-zero when interrupted by a trapped signal, and set -e would
# abort before cleanup could run — so tolerate a failure here and capture the code.
RUNNER_EXIT=0
wait "${RUNNER_PID}" || RUNNER_EXIT=$?

# The --ephemeral runner has finished (job complete, or GitHub tore it down).
# Clear local state so the container restart re-registers cleanly.
echo "[runner] run.sh exited with code ${RUNNER_EXIT} — clearing local config …"
rc_deregister
exit "${RUNNER_EXIT}"
```

- [ ] **Step 4: Run both test suites to verify they pass**

```bash
bats tests/
```

Expected: 51 tests total (45 unit + 6 integration), all passing.

- [ ] **Step 5: Lint both scripts**

```bash
shellcheck lib/runner-common.sh runner/entrypoint.sh
```

Expected: no output.

- [ ] **Step 6: Move the Docker build context to the repo root**

In `runner/docker-compose.yml`, replace the `build:` block:

```yaml
    build:
      context: ..
      dockerfile: runner/Dockerfile
```

- [ ] **Step 7: Update the Dockerfile COPY paths**

In `runner/Dockerfile`, replace the `# ── Copy entrypoint ──` block with:

```dockerfile
# ── Copy the shared library and entrypoint ────────────────────────────────────
# Paths are repo-root-relative: the build context is the repo root so that
# COPY can reach lib/. See runner/docker-compose.yml.
COPY lib/runner-common.sh /usr/local/lib/runner-common.sh
COPY runner/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
```

- [ ] **Step 8: Create the root `.dockerignore`**

`runner/.dockerignore` no longer applies once the context moves to the repo root. Create `.dockerignore`:

```gitignore
.git
.gitignore
docs
tests
LICENSE
README.md
**/.env
**/.DS_Store
```

- [ ] **Step 9: Verify the compose file still parses**

```bash
docker compose -f runner/docker-compose.yml config -q
```

Expected: no output beyond "variable is not set" warnings for unset `.env` values.

- [ ] **Step 10: Build the image**

```bash
docker compose -f runner/docker-compose.yml build
```

Expected: a successful build. If it fails with `lib/runner-common.sh: not found`, the context change in Step 6 did not apply.

- [ ] **Step 11: Confirm the library landed in the image**

```bash
docker run --rm --entrypoint sh dbwrap-gh-runner:latest -c 'test -f /usr/local/lib/runner-common.sh && echo present'
```

Expected: `present`.

- [ ] **Step 12: Commit**

```bash
git add -A && git commit -m "refactor(runner): source shared lifecycle from lib/runner-common.sh"
```

---

## Self-Review Notes

**Spec coverage.** Section 4's nine functions all have tasks: `rc_require_env`/`rc_derive_urls` (Task 1), `rc_fetch_token` (2), `rc_default_labels` (3), `rc_clear_stale_config`/`rc_deregister` (4), `rc_wipe_workspace`/`rc_backoff` (5), `rc_configure` (6). The build-context change from section 3 is Task 7. The bash 3.2 constraint is gated in Task 6 Step 5 with a real `/bin/bash -n` parse.

**Deliberately deferred to plans 2 and 3.** `rc_backoff` is implemented and tested here but has no caller until the macOS supervisor exists — it is in this plan because it belongs to the shared contract, and shipping it untested-by-a-caller is preferable to the macOS plan reaching back into the library. `RunnerCommon.psm1` is entirely plan 3.

**Known gap.** Nothing here exercises the Docker-socket GID block; it needs root and a real socket. It is untouched by this refactor, so the risk is confined to it having been broken before this plan started.
