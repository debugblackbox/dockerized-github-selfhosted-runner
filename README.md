# Self-hosted GitHub Actions Runners

Ephemeral, horizontally scalable GitHub Actions runners you can bring up with a single command.

## Platform support

| Platform | Mechanism | Status |
|---|---|---|
| **Linux** | Docker containers, scaled with Compose | ✅ Available |
| **macOS** | Native processes supervised by launchd | ✅ Available |
| **Windows** | Native processes supervised by a Scheduled Task | ✅ Available |

macOS and Windows are specified in
[docs/superpowers/specs/2026-07-30-multi-os-runners-design.md](docs/superpowers/specs/2026-07-30-multi-os-runners-design.md).
Both are implemented and verified on real hardware — see [macOS runners](#macos-runners) and
[Windows runners](#windows-runners) below.

> [!NOTE]
> macOS cannot run in a container (Apple licences macOS virtualisation only on Apple hardware, and
> Docker runs a Linux VM on every host), and Windows containers require a Windows host. That is why
> those platforms use native processes rather than the Docker model below.

---

## Prerequisites

| Requirement | Notes |
|---|---|
| Docker ≥ 24 | Works on any architecture (amd64, arm64, …) |
| Docker Compose v2 | Bundled with Docker Desktop; or `sudo apt install docker-compose-plugin` |
| GitHub PAT | See [PAT permissions](#pat-permissions) |

> [!IMPORTANT]
> All `docker compose` commands below must be run from the `runner/` directory, where
> `docker-compose.yml` lives. From the repo root, prefix them with `-f runner/docker-compose.yml`.

---

## Quick start

**1. Create your environment file**

```bash
cd runner && cp .env.example .env
```

Set the three required variables in `.env`:

```dotenv
GITHUB_OWNER=my-org          # your GitHub org or username
GITHUB_REPO=my-repo          # repository name, or leave blank for an org-level runner
GITHUB_PAT=ghp_xxxx...       # personal access token (never commit this)
```

> [!CAUTION]
> Never commit `.env`. It is listed in `.gitignore` and `.dockerignore`.

**2. Build the image**

```bash
docker compose build
```

Only needed once, or after changing the `Dockerfile` or `entrypoint.sh`.

**3. Start runners**

Set `RUNNER_COUNT` in `.env` (it defaults to 2), then:

```bash
docker compose up -d
```

That many independent containers, each registering as its own runner in GitHub.

For a one-off count without editing `.env`:

```bash
docker compose up -d --scale runner=3
```

**4. Verify**

```bash
docker compose logs -f
```

Then check your repo → *Settings* → *Actions* → *Runners*.

---

## Useful commands

### Scaling

| Task | Command |
|---|---|
| Start the count from `.env` | `docker compose up -d` |
| Change the persistent count | edit `RUNNER_COUNT` in `.env`, then `docker compose up -d` |
| One-off count, ignoring `.env` | `docker compose up -d --scale runner=5` |

Scaling is declarative either way — going from three to one tears two down.

`--scale` wins over `RUNNER_COUNT` when both are given, and it is not sticky: the next
`docker compose up -d` without `--scale` returns the fleet to `RUNNER_COUNT`. Use `.env` for the
size you actually want to run, and `--scale` to deviate from it temporarily.

A non-numeric `RUNNER_COUNT` fails immediately with a `strconv.Atoi` error rather than starting
zero runners, so a typo cannot silently empty the fleet.

### Lifecycle

| Task | Command |
|---|---|
| Stop, and stay stopped across reboot | `docker compose stop` |
| Start again after a stop | `docker compose start` |
| Restart in place | `docker compose restart` |
| Full teardown (deregisters runners) | `docker compose down` |

`restart: unless-stopped` means an **explicit** `stop` is remembered — containers stay down through a
Docker daemon restart or a host reboot until you `start` them again. Only `down` removes the
containers and deregisters from GitHub.

### Inspection

| Task | Command |
|---|---|
| Container status | `docker compose ps` |
| Follow all logs | `docker compose logs -f` |
| Logs for one runner | `docker compose logs -f --index 2 runner` |
| Last 50 lines | `docker compose logs --tail=50` |
| Shell into a runner | `docker compose exec --index 1 runner bash` |
| Live resource usage | `docker stats` |

### Applying code changes

`entrypoint.sh` is baked into the image at build time, so a plain `restart` will **not** pick up edits:

```bash
docker compose up -d --build --force-recreate
```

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
| Staged runtime | `~/actions-runners/.runtime/` |
| launchd agents | `~/Library/LaunchAgents/com.ghrunner.<n>.plist` |
| Logs | `~/Library/Logs/ghrunner/<n>.log` |

### Why `up` stages a copy of itself outside the repo

macOS TCC (Transparency, Consent and Control) denies launchd agents access to
`~/Documents`, `~/Desktop`, and `~/Downloads` unless the agent has been granted
Full Disk Access. If this repo lives under one of those directories, a plist
whose `ProgramArguments` points at `macos/supervisor.sh` fails immediately with
`Operation not permitted` and crash-loops forever — `launchctl`/`./runners
status` still reports it as loaded, so the failure is not obvious.

To avoid that, `up` copies `supervisor.sh`, both shared libraries, and `.env`
into `~/actions-runners/.runtime/` — which is not TCC-protected — and points
the plist there instead of into the repo.

Consequence: **after changing `macos/supervisor.sh`, the libraries, or
`.env`, re-run `./runners up N`** to re-stage. Editing the repo alone does not
affect already-running agents. `~/actions-runners/.runtime/.env` holds a copy
of the PAT at mode `600`; `./runners down` removes it.

### Two things to know

**Runners share the machine.** Unlike the Linux containers, native runners share
Homebrew, the filesystem, and the login keychain. Each job gets a clean
*workspace*, not a clean *machine*. Plan for periodic maintenance as caches and
SDKs accumulate.

**launchd agents need a logged-in user.** If this Mac reboots unattended and
nobody logs in, the runners will not start. Headless operation needs launchd
*daemons* in `/Library/LaunchDaemons` running as root, which changes file
ownership and keychain access for jobs.

---

## Windows runners

Native processes supervised by a Scheduled Task — Windows containers require a Windows Docker
host, so this backend runs the runner binary directly, supervised by a task that restarts the
supervisor loop if it dies. It is a Scheduled Task rather than a Windows service because a
`pwsh.exe` process cannot BE a service: Windows' Service Control Manager requires the started
process to call `StartServiceCtrlDispatcher` and report `SERVICE_RUNNING` within
`ServicesPipeTimeout` (~30s), which `pwsh.exe` never does — every start would fail with error 1053.
A Scheduled Task has no such contract and runs as `NT AUTHORITY\SYSTEM`, so the ACL-protected
`.env` stays readable.

> [!NOTE]
> **Verified on a real Windows machine on 2026-07-31**, using the walkthrough below. This backend
> was developed and unit-tested on macOS, so until that run no part of its scheduled-task
> integration had ever executed; earlier revisions of this section carried a warning to that
> effect. It no longer applies.

### Step-by-step: first run on a Windows machine

Follow these in order. Each step is cheap and narrows the problem before the next one gets
expensive. **Steps 1–4 need no Administrator rights and touch nothing on the machine** — do them
first, because if step 4 fails, the scheduled-task layer is not the problem.

If a step fails, jump to [Triage](#triage-symptom--likely-cause) rather than continuing.

#### Step 1 — Get PowerShell 7.3+

```powershell
pwsh --version
```

Windows PowerShell 5.1 (`powershell.exe`) is **not** supported. If `pwsh` is missing or older than
7.3:

```powershell
winget install --id Microsoft.PowerShell --source winget
```

Then close and reopen the terminal. Everything below runs in `pwsh`, not `powershell`.

#### Step 2 — Clone and run the unit tests

This validates the PowerShell port on *your* build before anything touches GitHub or the task
scheduler. No admin needed.

```powershell
git clone https://github.com/debugblackbox/dockerized-github-selfhosted-runner.git
```

```powershell
cd dockerized-github-selfhosted-runner
```

```powershell
Install-Module Pester -MinimumVersion 6.0.0 -Scope CurrentUser -Force -SkipPublisherCheck
```

```powershell
Import-Module Pester -MinimumVersion 6.0.0; $c = New-PesterConfiguration; $c.Run.Path = 'tests/pwsh'; $c.Should.ErrorAction = 'Stop'; Invoke-Pester -Configuration $c
```

**Expected:** `Tests Passed: 78, Failed: 0`.

Anything other than 78/0 is a genuine finding — the same suite passes on macOS and on
`windows-latest` in CI, so a failure here means a real platform difference. Report it and stop.

#### Step 3 — Configure credentials

```powershell
cd windows
```

```powershell
Copy-Item .env.example .env; notepad .env
```

Set `GITHUB_OWNER`, `GITHUB_REPO`, and `GITHUB_PAT`. The PAT needs *Self-hosted runners → Read &
write* (fine-grained) or `repo` scope (classic) — see [PAT permissions](#pat-permissions).

Then confirm the file parses the way the supervisor will read it:

```powershell
Import-Module .\lib\RunnerCommon.psm1 -Force; Read-RunnerEnvFile -Path .\.env
```

**Expected:** three keys with clean values, and **no `#` characters** in `GITHUB_PAT`. Trailing
comments are stripped, but eyeballing this now costs nothing and rules out a whole class of
confusing 401s later.

#### Step 4 — Run the supervisor by hand, once

**This is the most valuable step.** It exercises the entire registration lifecycle against real
GitHub *without* the scheduled task, so a failure here is a contract bug and a failure in step 5 is
a supervision bug. `-MaxCycles 1` makes the loop do exactly one cycle and exit.

You need a provisioned runner directory first, which `up` normally does. Do it manually so no task
is created:

```powershell
New-Item -ItemType Directory -Path C:\actions-runners\runner-1 -Force
```

```powershell
Invoke-WebRequest -Uri "https://github.com/actions/runner/releases/download/v2.332.0/actions-runner-win-x64-2.332.0.zip" -OutFile "$env:TEMP\runner.zip"
```

```powershell
Expand-Archive -LiteralPath "$env:TEMP\runner.zip" -DestinationPath C:\actions-runners\runner-1 -Force
```

```powershell
.\Supervisor.ps1 -Number 1 -MaxCycles 1 -EnvFile .\.env
```

**Expected:** `[runner] Configuring runner 'runner-<HOSTNAME>-1' -> https://github.com/<owner>/<repo>`,
then the runner's own `√ Connected to GitHub` and `Listening for Jobs`. It will sit there waiting
for a job; press `Ctrl+C` to stop, or queue a job at this point to watch a full cycle.

While it is listening, the runner should be visible under **repo → Settings → Actions → Runners**
with labels `self-hosted`, `Windows`, `X64`.

If this step works, the contract port, the credentials path, and GitHub registration are all
confirmed. Clean up before step 5:

```powershell
Remove-Item C:\actions-runners\runner-1 -Recurse -Force
```

#### Step 5 — Bring up the fleet (needs Administrator)

Open a **new elevated** pwsh (right-click → Run as Administrator), then:

```powershell
cd <repo>\windows; .\runners.ps1 up -Count 1
```

**Expected:** `Downloading runner…`, `Extracting…`, `runner-1 started (ghrunner-1)`, `1 runner(s) up.`

```powershell
.\runners.ps1 status
```

**Expected:** a table showing `runner-1`, task `ghrunner-1`, state `Running` or `Ready`.

```powershell
.\runners.ps1 logs -Number 1
```

**Expected:** the same `Configuring runner` / `Listening for Jobs` lines as step 4. `Ctrl+C` to stop
following.

Confirm the runner is in the GitHub UI again. **A runner that never appears while `status` says
`Running` is the signature failure to expect** — that exact shape (healthy-looking supervision, no
registration) is what happened on macOS.

#### Step 6 — Run a real job

Add a workflow to the repo:

```yaml
name: windows-smoke
on: workflow_dispatch
jobs:
  smoke:
    runs-on: [self-hosted, windows]
    steps:
      - uses: actions/checkout@v4
      - run: echo "ran on $env:COMPUTERNAME"
```

Trigger it. **Expected:** the job completes, and the supervisor log shows a *second*
`Configuring runner` line afterwards — proving the loop recycled for the next job. If no second
registration appears, the loop is exiting when it should not.

Run it a second time and compare durations: the second run should not re-download actions, because
`_actions` and `_tool` are preserved across cycles.

#### Step 7 — Idempotency

```powershell
.\runners.ps1 up -Count 1
```

**Expected:** succeeds again on an already-healthy fleet. This is the check that failed on macOS
(`launchctl bootstrap` returned 5 on a loaded label and `up` reported every healthy runner as
failed).

#### Step 8 — Durable stop, then reboot

```powershell
.\runners.ps1 stop
```

```powershell
Get-ScheduledTask -TaskName ghrunner-1 | Select-Object TaskName, State
```

**Expected:** `State: Disabled`. Now **reboot**, log back in, and check again — it must still be
`Disabled` and the runner must **not** be back in GitHub. Then:

```powershell
.\runners.ps1 start
```

**Expected:** the runner returns.

#### Step 9 — Teardown

```powershell
.\runners.ps1 down
```

**Expected:** `Removed runner-1.`, `Fleet removed.` Then confirm all four:

```powershell
Get-ScheduledTask -TaskName ghrunner-* -ErrorAction SilentlyContinue; Test-Path C:\actions-runners\.runtime; Test-Path C:\actions-runners\runner-1
```

**Expected:** no tasks, and both paths `False` — the `.runtime` copy of your PAT must be gone. The
runner should have **disappeared** from the GitHub UI, not lingered as offline.

#### Triage: symptom → likely cause

| Symptom | Most likely cause | Check |
|---|---|---|
| Step 2 fails | Real platform difference in the port | Paste the failing test names |
| Step 4: `GITHUB_PAT … is required` | `.env` not found or not parsed | Re-run the `Read-RunnerEnvFile` command from step 3 |
| Step 4: `Failed to obtain a registration token` | PAT wrong, expired, or under-scoped | The message is deliberately PAT-safe, so it cannot tell you which — re-check scopes |
| Step 4 works, step 5's runner never appears | The scheduled-task layer — credentials or paths not reaching SYSTEM | `Get-ScheduledTaskInfo -TaskName ghrunner-1` → `LastTaskResult`; then `C:\actions-runners\logs\1.log` |
| `logs -Number 1` says no log | The task never started, or the transcript could not open | `LastTaskResult` non-zero means it never ran far enough to log |
| `status` throws | A PowerShell version difference | Report the full error and `$PSVersionTable.PSVersion` |
| Job fails on checkout with a path error | `MAX_PATH` (260 chars) | Enable long paths, or set `RUNNER_ROOT` nearer the drive root |
| Second `up` reports failures | Idempotency regression | Paste the output — `up` is meant to succeed on an already-healthy fleet |

#### What to include in a bug report

The command, its full output, `$PSVersionTable.PSVersion`, and

```powershell
Get-ScheduledTaskInfo -TaskName ghrunner-1 | Format-List; Get-Content C:\actions-runners\logs\1.log -Tail 60
```

[`windows/VERIFY.md`](windows/VERIFY.md) has the tick-box version of this walkthrough, useful for
recording a first run on a new machine.

### Prerequisites

| Requirement | Notes |
|---|---|
| Windows with PowerShell 7.3+ | Windows PowerShell 5.1 is not supported |
| Elevated (Administrator) session | `up` and `down` create and delete scheduled tasks |

### Setup

```powershell
cd windows
Copy-Item .env.example .env
```

Fill in `GITHUB_OWNER`, `GITHUB_REPO`, and `GITHUB_PAT`.

### Commands

| Task | Command |
|---|---|
| Start N runners | `.\runners.ps1 up -Count 3` |
| Change the count | `.\runners.ps1 up -Count 5` |
| Stop, and stay stopped across reboot | `.\runners.ps1 stop` |
| Start again | `.\runners.ps1 start` |
| Full teardown | `.\runners.ps1 down` |
| Inspect | `.\runners.ps1 status` |
| Follow a runner's log | `.\runners.ps1 logs -Number 1` |

`up -Count N` is declarative: `up -Count 1` when three are running tears the other two down. `up`
and `down` require an elevated session because they create and delete scheduled tasks; `start`,
`stop`, `status`, and `logs` do not.

`stop` sets both switches — it stops the task now and disables it, so the runner stays down through
a reboot until you run `start`. Stopping the task alone would not survive a reboot: the task's
`AtStartup` trigger would just start it again at next boot.

### Where things live

| | Path |
|---|---|
| Runner directories | `C:\actions-runners\runner-<n>\` |
| Staged runtime | `C:\actions-runners\.runtime\` |
| Scheduled tasks | `ghrunner-<n>` |
| Logs | `C:\actions-runners\logs\<n>.log` |

(`RUNNER_ROOT` overrides the `C:\actions-runners` prefix; `RUNNER_SERVICE_PREFIX` overrides
`ghrunner`.)

### Why `up` stages a copy of itself outside the repo

The scheduled task runs as `NT AUTHORITY\SYSTEM` and cannot rely on reading the operator's profile
directory — the same class of problem the macOS backend hit when TCC denied launchd access to the
repo. So `up` copies `Supervisor.ps1`, both shared modules, and `.env` into
`C:\actions-runners\.runtime\` and points the task there instead of into the repo.

Consequence: **after changing anything under `windows/`, or `.env`, re-run
`.\runners.ps1 up -Count N`** to re-stage. Editing the repo alone does not affect already-running
tasks. `C:\actions-runners\.runtime\.env` holds a copy of the PAT, restricted to Administrators
and SYSTEM; `.\runners.ps1 down` removes it.

### Two things to know

**Runners share the machine.** Unlike the Linux containers, native runners share installed
tooling, the filesystem, and any machine-level credentials. Each job gets a clean *workspace*, not
a clean *machine*. Plan for periodic maintenance as caches and SDKs accumulate.

**None of this has been exercised end-to-end.** Every claim in this section describes what the
code is written to do, not what has been observed running. See
[`windows/VERIFY.md`](windows/VERIFY.md).

---

## Use the runners in a workflow

```yaml
jobs:
  build:
    runs-on: [self-hosted, linux]
    steps:
      - uses: actions/checkout@v4
```

Add custom labels via `RUNNER_LABELS` in `.env` to target specific hosts:

```dotenv
RUNNER_LABELS=self-hosted,linux,arm64,production
```

> [!WARNING]
> `RUNNER_LABELS` is an absolute override, not an addition. If you reuse this `.env` on a Mac or
> Windows host, the hardcoded `linux` label will mis-target your workflows.

---

## PAT permissions

| Runner scope | Classic PAT scope | Fine-grained permission |
|---|---|---|
| Repository runner | `repo` | *Self-hosted runners* → Read & write |
| Organisation runner | `admin:org` | Org-level *Self-hosted runners* → Read & write |

> [!NOTE]
> Prefer fine-grained PATs. Classic PATs with `repo` scope grant broad access — rotate them regularly.

---

## Configuration reference

| Variable | Required | Default | Description |
|---|---|---|---|
| `GITHUB_OWNER` | ✅ | — | GitHub org or user name |
| `GITHUB_REPO` | ✅ | — | Repo name (blank for an org-level runner) |
| `GITHUB_PAT` | ✅ | — | Personal access token |
| `RUNNER_LABELS` | | `self-hosted,linux,arm64` | Comma-separated labels (absolute override) |
| `RUNNER_GROUP` | | `Default` | Runner group (Teams/Enterprise only) |
| `RUNNER_WORKDIR` | | `/tmp/_work` | Job checkout directory inside the container |
| `RUNNER_NAME` | | container hostname | Displayed name in the GitHub UI |

---

## How it works

```
Container starts
     │
     ▼
Clear any stale .runner / .credentials from a previous life
     │
     ▼
Fetch a one-time registration token via GITHUB_PAT
     │
     ▼
config.sh --ephemeral   ← registers for exactly ONE job
     │
     ▼
run.sh                  ← waits for and executes one job, then exits
     │
     ▼
Deregister + clear local config
     │
     ▼
Compose restarts the container → fresh runner, clean workspace
```

**Ephemeral mode** means every job gets a pristine runner — no state leaks between builds.

The stale-config clearing step matters: `--ephemeral` runners exit after every job, and
`restart: unless-stopped` restarts the *same* container, so the previous registration's files are
still on disk. `config.sh` refuses to run when they are. Clearing them on both the startup and
shutdown paths makes the entrypoint safe to re-enter, including after a hard kill (OOM,
`docker kill`) where no cleanup ran at all.

The Docker socket (`/var/run/docker.sock`) is mounted so runners can build and push images without
Docker-in-Docker. `entrypoint.sh` reconciles the socket's group GID at runtime, so the same image
works on Linux, macOS, and Windows Docker hosts.

---

## Troubleshooting

**`Cannot configure the runner because it is already configured`**

Leftover `.runner` / `.credentials` from a previous registration. The entrypoint clears these
automatically — if you still see it, you are running an image built before that fix:

```bash
docker compose up -d --build --force-recreate
```

`--force-recreate` matters: existing containers carry the stale config on their own filesystems.

**Runner shows offline in GitHub but the container is running**

Check the logs for a token failure — an expired or under-scoped PAT is the usual cause:

```bash
docker compose logs --tail=50 | grep -i token
```

**Runners keep disappearing from the GitHub UI**

Expected for `--ephemeral` runners: each is removed after its job and re-registers under a new
registration. Only a runner that never comes back indicates a problem — collect
`_diag/Runner_*.log` from the container before it restarts.

**Jobs are not picked up**

Confirm the workflow's `runs-on` labels match `RUNNER_LABELS` exactly. A label mismatch leaves jobs
queued indefinitely with no error.
