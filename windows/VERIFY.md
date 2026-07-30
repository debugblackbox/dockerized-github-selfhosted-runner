# Windows backend: first-run verification

Everything here was developed and unit-tested on macOS. **No part of the
Windows service integration has ever executed.** The macOS backend shipped ten
defects found during development, and all three blocking ones were in exactly
this layer — the seam between the CLI and the OS service manager. Expect to find
problems here, and work through this list in order.

Run from an **elevated** PowerShell 7 session.

## 1. Prerequisites

- [ ] `pwsh --version` reports 7.x. Windows PowerShell 5.1 is not supported.
- [ ] The session is elevated (`up`/`down` create and delete services).
- [ ] Execution policy allows the scripts, or invoke with
      `pwsh -ExecutionPolicy Bypass -File .\runners.ps1 ...`.

## 2. Bring up one runner

```powershell
cd windows
Copy-Item .env.example .env   # then fill in GITHUB_OWNER / GITHUB_REPO / GITHUB_PAT
.\runners.ps1 up -Count 1
.\runners.ps1 status
```

- [ ] `status` shows the service `Running` with StartType `Automatic`.
- [ ] The runner appears under repo → Settings → Actions → Runners, labelled
      `self-hosted`, `windows`, and the host architecture.

**If it does not appear**, check `C:\actions-runners\logs\1.log`. The failure to
expect first, by analogy with macOS, is the service starting and dying
repeatedly because it cannot read credentials — a service does not inherit the
operator's environment. The supervisor is supposed to read
`C:\actions-runners\.runtime\.env` itself; confirm that file exists and that
the service account can read it.

## 3. The specific things that were never tested

- [ ] **Does the service receive what it needs?** Credentials come from the
      staged `.env`, not the environment. If registration fails, this is the
      first suspect.
- [ ] **Does the service survive a clean exit?** The supervisor loops, so the
      service should stay `Running` across many jobs. If it stops after the
      first job, the loop is exiting when it should not.
- [ ] **Is `up` idempotent?** Run `.\runners.ps1 up -Count 1` twice. The second
      run must succeed, not report a failure for a healthy runner.
- [ ] **Is `stop` durable?** Run `.\runners.ps1 stop`, confirm StartType is
      `Disabled`, reboot, and confirm the runner does **not** come back until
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

## 4. Report back

Note which steps failed and paste the relevant log lines. Each failure is a
real defect in this backend, not operator error.
