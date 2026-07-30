# Self-hosted GitHub Actions Runners

Ephemeral, horizontally scalable GitHub Actions runners you can bring up with a single command.

## Platform support

| Platform | Mechanism | Status |
|---|---|---|
| **Linux** | Docker containers, scaled with Compose | ✅ Available |
| **macOS** | Native processes supervised by launchd | ✅ Available |
| **Windows** | Native processes supervised by a Scheduled Task | ⚠️ Implemented, integration unverified |

macOS and Windows are specified in
[docs/superpowers/specs/2026-07-30-multi-os-runners-design.md](docs/superpowers/specs/2026-07-30-multi-os-runners-design.md).
macOS is implemented — see [macOS runners](#macos-runners) below. Windows is implemented — see
[Windows runners](#windows-runners) below — but no part of its scheduled-task integration has ever
been exercised; read [`windows/VERIFY.md`](windows/VERIFY.md) before relying on it.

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

```bash
docker compose up -d --scale runner=3
```

Three independent containers, each registering as its own runner in GitHub.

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
| Start N runners | `docker compose up -d --scale runner=N` |
| Change the count live | `docker compose up -d --scale runner=5` |
| Default count (2) | `docker compose up -d` |

Scaling is declarative — `--scale runner=1` when three are running will tear two down.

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

> [!CAUTION]
> **No part of this backend has ever executed.** It was developed and unit-tested on macOS; there
> is no Windows machine in the loop, and Docker's server here is Linux, so there is no Windows
> container path either. The macOS backend shipped ten defects found only once it ran for real,
> and all three blocking ones were in this same seam — between the CLI and the OS supervision
> mechanism. Before relying on this backend, work through **[`windows/VERIFY.md`](windows/VERIFY.md)**,
> a first-run checklist written on the assumption that it will surface real defects the same way.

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
