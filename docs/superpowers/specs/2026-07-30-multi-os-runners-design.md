# Multi-OS Self-Hosted Runners — Design

**Date:** 2026-07-30
**Status:** Approved design, not yet implemented
**Scope:** Add macOS and Windows runner fleets alongside the existing Linux/Docker fleet, keeping one consistent command surface.

---

## 1. Problem

The repo currently supports exactly one platform: Linux runners in Docker containers, scaled with
`docker compose up --scale runner=N`. We want the same operator experience — one command, N runners,
scale on demand — for macOS and Windows.

### The binding constraint

The container model does not port:

- **macOS cannot run in a container.** Apple's licence permits macOS virtualisation only on Apple
  hardware, and Docker runs a Linux VM on every host. There is no macOS base image. macOS runners
  require VMs on Apple hardware (Tart, Anka, UTM) or plain processes on a Mac.
- **Windows containers require a Windows host.** `mcr.microsoft.com/windows/servercore` images
  cannot run on a Linux or macOS Docker daemon.

So the `up N` / `stop` / `down` **interface** is portable. The **mechanism** underneath cannot be.

---

## 2. Decisions

| Question | Decision | Rationale |
|---|---|---|
| Where do runners execute? | Dedicated Mac + dedicated Windows machine, each managing only its own OS | Real macOS/Windows job execution; no cross-OS virtualisation complexity |
| macOS isolation model | **Native processes**, shared machine | Zero licensing cost, seconds to start. Tart rejected: Apple caps 2 VMs/host, ~40GB base image, boot latency, commercial licence likely applies |
| Windows isolation model | **Native processes** as Windows services | Symmetry with macOS; avoids 5–15GB images, host/image kernel version coupling, and installer failures inside Windows containers. Full MSVC/desktop tooling access |
| Runner lifecycle | **Ephemeral + wipe workspace** | Parity with Linux. Fresh registration and clean `_work` per job |
| Code organisation | **Shared bash core + per-OS supervisors** (approach B) | Linux and macOS both run bash; the registration lifecycle is literally the same code |

### Explicitly rejected

- **Approach A (three independent directories).** Would duplicate the registration lifecycle in bash
  twice, letting the idempotency bug fixed in commit `b85e38c` regress independently in the macOS copy.
- **Approach C (single polyglot CLI in Go/Python).** Adds a runtime dependency to every host, roughly
  triples the work, and still shells out to `config.sh`, `launchctl`, and `sc.exe` underneath.

### Accepted limitation

Native runners do **not** get a pristine machine per job. Homebrew packages, global npm installs,
keychain entries, and `~/Library/Caches` persist across jobs. Wiping `_work` gives a clean
*workspace*, not a clean *machine*. This is inherent to the native model and was accepted knowingly.

**Operational consequence:** these hosts accumulate state and will need periodic maintenance (disk
pressure from caches, Xcode/SDK drift). Not automated in this scope.

---

## 3. Layout

```
.
├── lib/
│   ├── runner-common.sh          # bash core: shared by Linux + macOS
│   └── RunnerCommon.psm1         # PowerShell port of the same contract
├── runner/                       # existing Linux/Docker
│   ├── Dockerfile
│   ├── docker-compose.yml
│   └── entrypoint.sh             # sources lib/runner-common.sh
├── macos/
│   ├── runners                   # CLI: up | down | start | stop | scale | status | logs
│   ├── supervisor.sh             # the per-runner loop
│   └── runner.plist.template     # launchd unit, one per runner
├── windows/
│   ├── runners.ps1               # CLI: same verbs
│   ├── Supervisor.ps1            # the per-runner loop
│   └── install-service.ps1       # service registration helper
└── .env.example                  # same format on all three hosts
```

### Required change to the Linux build

The Docker build context is currently `runner/`, so `COPY` cannot reach `lib/`. It must become:

```yaml
build:
  context: ..
  dockerfile: runner/Dockerfile
```

with `COPY runner/entrypoint.sh` and `COPY lib/runner-common.sh` in the Dockerfile, plus a
`.dockerignore` at the repo root. This is the only intrusive change to working Linux code.

---

## 4. Shared contract — `lib/runner-common.sh`

A pure function library. Sourced, never executed. No side effects at load. All functions operate on
`$RUNNER_HOME`.

| Function | Responsibility |
|---|---|
| `rc_require_env` | Validate `GITHUB_OWNER` / `GITHUB_REPO` / `GITHUB_PAT`; fail fast |
| `rc_derive_urls` | Set `REGISTRATION_URL` + `TOKEN_API`; handle repo-level vs org-level |
| `rc_fetch_token <registration\|remove>` | Echo a token; non-zero on API or parse failure |
| `rc_default_labels` | Derive `self-hosted,<os>,<arch>` from `uname` |
| `rc_clear_stale_config` | Deregister best-effort, delete `.runner` / `.credentials` / `.credentials_rsa` |
| `rc_wipe_workspace` | `rm -rf` the work dir, guarded against empty or `/` paths |
| `rc_configure <name>` | Invoke `config.sh --ephemeral --replace` with labels/group/workdir |
| `rc_deregister` | Fetch remove token, run `config.sh remove`, delete local files |
| `rc_backoff <attempt>` | Exponential sleep, capped — an expired PAT must not spin the GitHub API |

`rc_clear_stale_config` and `rc_deregister` are the logic fixed in `b85e38c`. Extracting them means
the macOS supervisor inherits the fix rather than reimplementing it.

The Docker-socket GID fix stays in `entrypoint.sh` — container-specific, meaningless on native hosts.

### Portability constraint: bash 3.2

`lib/runner-common.sh` is sourced by both the Ubuntu container (bash 5.x) and macOS natively.
**macOS ships bash 3.2.57** — Apple froze it over the GPLv3 licence change — so the shared library
must target the bash 3.2 subset.

Verified unavailable on macOS system bash:

| Construct | bash 3.2 result |
|---|---|
| `declare -A map` | `declare: -A: invalid option` |
| `${var^^}` / `${var,,}` | `bad substitution` |
| `mapfile` / `readarray` | not a builtin |
| `[[ -v var ]]` | not supported |

Verified working, and therefore permitted: `local`, `local -r`, `${var/pattern/replacement}`,
`${var:?message}`, `${var:-default}`, `$(...)`, `[[ ]]`, array `+=`.

Two consequences:

- Use a `case` statement rather than an associative array for the arch/OS label mapping.
- Lowercasing must use `tr '[:upper:]' '[:lower:]'`, not `${var,,}`.

The alternative — requiring Homebrew bash 5 on the Mac and pointing the shebang at
`/opt/homebrew/bin/bash` — was rejected: it adds a provisioning dependency for no functional gain,
since nothing here needs bash 4+ features.

**Related:** `stat -c` is GNU-only (macOS uses `stat -f`). The only `stat` call is the Docker socket
GID fix, which stays in `entrypoint.sh` and runs solely in the Linux container, so no branching is
needed. Any future shared code touching `stat` must handle both.

### PowerShell port

`RunnerCommon.psm1` mirrors the contract 1:1 (`Get-RunnerToken`, `Clear-StaleRunnerConfig`,
`Invoke-RunnerBackoff`, …). It is a **hand-written port, not shared code.**

> **Maintenance cost, stated explicitly:** any change to the bash contract requires a matching
> PowerShell change. This is the ongoing price of Windows support.

---

## 5. Supervisor loop

`--ephemeral` retires the *registration* after one job; the process exits. Something must bring it
back. On Linux that is Docker (`restart: unless-stopped`). On native hosts we supervise a **loop**
rather than respawning the runner.

### Why a loop, not service-level respawn

- **launchd** with `KeepAlive: true` does relaunch after a clean exit, but throttles anything exiting
  more than once per `ThrottleInterval` (10s default) — hard to debug.
- **Windows services treat exit code 0 as "finished normally."** `sc failure` recovery fires on
  crashes, not clean exits. An ephemeral runner completing a job exits 0, so the service would stop
  and never return. **This silently breaks the naive port.**

```
launchd agent / Windows service keeps ONE long-lived process alive
   │
   └─ supervisor loop (per runner):
        ┌──────────────────────────────────────┐
        │ rc_clear_stale_config                │
        │ rc_wipe_workspace                    │
        │ rc_fetch_token registration          │
        │ rc_configure  (--ephemeral --replace)│
        │ run.sh         ← serves ONE job      │
        │ rc_deregister                        │
        │ rc_backoff  if the cycle failed      │
        └──────────────┬───────────────────────┘
                       └──> repeat until stop flag
```

Benefits: one mental model on both platforms; re-registration is a loop iteration rather than a
process respawn; and the loop owns backoff, so an expired PAT degrades gracefully instead of
hammering the API.

---

## 6. Lifecycle management

Two independent switches on every OS. Conflating them is the usual cause of "I stopped it but it came
back after reboot":

1. **Running state** — is the process alive now?
2. **Boot policy** — will the OS start it at next boot/login?

`stop` must set both.

| Intent | Linux | macOS | Windows |
|---|---|---|---|
| Start N, persist across reboot | `docker compose up -d --scale runner=N` | `./runners up N` | `.\runners.ps1 up N` |
| Stop now **+ stay stopped across reboot** | `docker compose stop` | `./runners stop` | `.\runners.ps1 stop` |
| Start again | `docker compose start` | `./runners start` | `.\runners.ps1 start` |
| Full teardown (deregister + remove) | `docker compose down` | `./runners down` | `.\runners.ps1 down` |
| Inspect | `docker compose ps` | `./runners status` | `.\runners.ps1 status` |

**Linux** needs nothing new: `restart: unless-stopped` already remembers an explicit stop through a
daemon restart or host reboot. (`restart: always` would resurrect them — the current setting is
correct.)

**macOS** requires two calls, because `bootout` alone is not durable — a plist in
`~/Library/LaunchAgents` is re-bootstrapped at next login:

```bash
launchctl disable gui/$UID/com.ghrunner.1 && launchctl bootout gui/$UID/com.ghrunner.1
```

**Windows** likewise, since a stopped service with `StartupType Automatic` returns at boot:

```powershell
Stop-Service ghrunner-1; Set-Service ghrunner-1 -StartupType Disabled
```

### Graceful drain

`stop` signals the supervisor loop, which sets a flag and exits **after the current job completes**,
up to a timeout — so stopping mid-build does not kill a running CI job. `--force` skips the wait.

`stop` also deregisters from GitHub so offline runners do not accumulate in the Actions → Runners
list. `start` re-registers, which the loop does every cycle anyway.

### `up N` is declarative

`up 2` when three runners exist removes the third: deregister, unload plist/service, delete its
directory. Mirrors `--scale` rather than only ever adding.

### State locations

| | macOS | Windows |
|---|---|---|
| Unit | `~/Library/LaunchAgents/com.ghrunner.<n>.plist` | Service `ghrunner-<n>` |
| Runner dir | `~/actions-runners/runner-<n>/` | `C:\actions-runners\runner-<n>\` |
| Logs | `~/Library/Logs/ghrunner/<n>.log` | `C:\actions-runners\logs\<n>.log` |

Prefix configurable via `RUNNER_SERVICE_PREFIX` (default `com.ghrunner` / `ghrunner`) so two fleets
targeting different repos can coexist on one machine.

### launchd agents vs daemons

Default is a launchd **agent**, which only runs while a user is logged in. If the Mac reboots
unattended with nobody logging in, runners will not start. Headless operation requires a launchd
**daemon** in `/Library/LaunchDaemons` running as root, which changes file ownership and keychain
access for jobs. Agents are the default because jobs get a normal user environment with Homebrew and
Xcode working as expected; the daemon variant will be documented.

---

## 7. Configuration

Same `.env` format on all three hosts. Required: `GITHUB_OWNER`, `GITHUB_REPO`, `GITHUB_PAT`.

**Label hazard:** the current default is hardcoded `self-hosted,linux,arm64`. Copying an existing
`.env` to the Mac would label macOS runners `linux`, and workflows would mis-target. `rc_default_labels`
derives labels per host, but an explicit `RUNNER_LABELS` in `.env` overrides it. The Linux
`.env.example` comment must be updated to say so.

Derived defaults:

| Host | Labels |
|---|---|
| Linux container | `self-hosted,linux,<arch>` |
| macOS | `self-hosted,macOS,<arch>` |
| Windows | `self-hosted,windows,<arch>` |

---

## 8. Testing

| Platform | How it can be verified | By whom |
|---|---|---|
| Linux | Stubbed harness (`config.sh`/`run.sh`/`curl` fakes) proving idempotency across restarts and hard kills; already used for `b85e38c` | Automatable |
| macOS | Same stubbed harness for `supervisor.sh`, plus a real end-to-end run on this Mac | Automatable + real run |
| **Windows** | **Cannot be executed in this environment.** PowerShell syntax check only | **Operator must be first real runner** |

The Windows gap is real and must not be presented as verified. The stubbed-harness pattern should be
ported to Pester so the operator can run it locally before trusting the fleet.

### Tooling

Unit tests use **bats-core**; the bash library is linted with **shellcheck**. Neither is currently
installed on the development machine:

```bash
brew install bats-core shellcheck
```

External dependencies are stubbed by prepending a fixture directory to `PATH`, so `curl` and
`config.sh` are never really invoked in unit tests. No test touches the GitHub API.

The library must be sourced with `set -euo pipefail` active (the entrypoint sets it), so every
function has to behave correctly under `errexit` — in particular, functions that signal failure via
return code must be invoked in a conditional context by their callers.

---

## 9. Out of scope

- Autoscaling based on queue depth
- Tart/Anka VM backend for macOS (structure permits adding it later; not built)
- Windows container backend
- Host maintenance automation (cache pruning, SDK updates)
- Secrets management beyond a per-host `.env`

---

## 10. README changes

The full macOS/Windows howto below lands in `README.md` **when the code lands**, not before —
documenting commands that do not exist would be actively misleading.

Until then the README carries an honest platform-support table marking macOS and Windows as designed
but unimplemented, linking here.
