# Windows backend: first-run verification

This backend was **verified end-to-end on a real Windows machine on 2026-07-31**.
Until that run, none of the scheduled-task integration had ever executed — it was
developed and unit-tested on macOS — so this checklist was written expecting to find
defects. Keep using it when bringing up a *new* machine: the layer it covers is the
seam between the CLI and the OS supervision mechanism, which is where all three
blocking macOS defects lived.

**This file is the tick-box record.** The narrative walkthrough — with the exact commands,
expected output at each step, and a symptom→cause triage table — is in the README under
[Step-by-step: first run on a Windows machine](../README.md#step-by-step-first-run-on-a-windows-machine).
Follow that; use this to record what happened.

**Do the README's Step 4 before anything creates a scheduled task.** Running
`.\Supervisor.ps1 -Number 1 -MaxCycles 1 -EnvFile .\.env` by hand exercises the whole registration
lifecycle against real GitHub without the task layer, so it splits the search space in half: if it
works and the task-based run does not, the defect is in supervision, not in the contract. Steps 1–4
need no Administrator rights.

Steps 5 onward run from an **elevated** PowerShell 7 session.

## 1. Prerequisites

- [ ] `pwsh --version` reports 7.3 or later. Windows PowerShell 5.1 is not
      supported.
- [ ] The session is elevated (`up`/`down` create and delete scheduled tasks).
- [ ] Execution policy allows the scripts, or invoke with
      `pwsh -ExecutionPolicy Bypass -File .\runners.ps1 ...`.

## 2. Bring up one runner

```powershell
cd windows
Copy-Item .env.example .env   # then fill in GITHUB_OWNER / GITHUB_REPO / GITHUB_PAT
.\runners.ps1 up -Count 1
.\runners.ps1 status
```

- [ ] `status` shows the task `Ready` or `Running`, `Enabled` = `Yes`.
- [ ] The runner appears under repo → Settings → Actions → Runners, labelled
      `self-hosted`, `windows`, and the host architecture.

**If it does not appear**, check `C:\actions-runners\logs\1.log`. The failure to
expect first, by analogy with macOS, is the task starting and dying
repeatedly because it cannot read credentials — a task running as SYSTEM does
not inherit the operator's environment. The supervisor is supposed to read
`C:\actions-runners\.runtime\.env` itself; confirm that file exists and that
SYSTEM can read it.

If the log itself is empty or missing, check `Get-ScheduledTaskInfo -TaskName
ghrunner-1` for `LastTaskResult`: a non-zero value there means the task never
got far enough to write a transcript at all (e.g. `pwsh.exe` could not be
found at the path baked into the task, or the argument string was malformed).

## 3. The things worth re-checking on a new machine

These are the machine-dependent behaviours — the ones a passing unit suite cannot
speak to, and the most likely to differ on a host with a different Windows build,
policy, or drive layout.

- [ ] **Does the task receive what it needs?** Credentials come from the
      staged `.env`, not the environment. If registration fails, this is the
      first suspect.
- [ ] **Does the task survive a clean exit?** The supervisor loops, so the
      task should stay `Running` across many jobs without re-registering as a
      new task instance. If it exits after the first job, the loop is exiting
      when it should not.
- [ ] **Is `up` idempotent?** Run `.\runners.ps1 up -Count 1` twice. The second
      run must succeed, not report a failure for a healthy runner.
- [ ] **Is `stop` durable?** Run `.\runners.ps1 stop`, confirm
      `Get-ScheduledTask -TaskName ghrunner-1` shows `State: Disabled`, reboot,
      and confirm the runner does **not** come back until
      `.\runners.ps1 start`.
- [ ] **Does `down` deregister?** Run `.\runners.ps1 down` and confirm the
      runner disappears from the GitHub UI rather than lingering as offline.
- [ ] **Does a real job run?** Trigger a workflow with
      `runs-on: [self-hosted, windows]` and confirm it completes.
- [ ] **Do the caches survive?** Run the same job twice and confirm the second
      run does not re-download actions — `_actions` and `_tool` are preserved
      across cycles by design.
- [ ] **Path length.** Deep `_work` paths can exceed `MAX_PATH` (260) unless
      long paths are enabled. If a checkout fails with a path error, enable
      long paths or move `RUNNER_ROOT` closer to the drive root.

## 4. Diagnostic commands

| Question | Command |
|---|---|
| Does the task exist, and is it enabled? | `Get-ScheduledTask -TaskName ghrunner-1` |
| Did the last run succeed? | `Get-ScheduledTaskInfo -TaskName ghrunner-1` (check `LastTaskResult`; `0` is success) |
| What did the supervisor log? | `Get-Content C:\actions-runners\logs\1.log -Tail 50 -Wait`, or `.\runners.ps1 logs -Number 1` |
| Visual inspection | Task Scheduler (`taskschd.msc`) → Task Scheduler Library → `ghrunner-1` |

## 5. Report back

Note which steps failed and paste the relevant log lines. This checklist passed in
full on 2026-07-31, so a failure is either a genuine regression or a difference in
the machine — not operator error.
