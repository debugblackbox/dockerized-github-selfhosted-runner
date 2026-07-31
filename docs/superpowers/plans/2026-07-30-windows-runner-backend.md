# Windows Runner Backend Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Run N ephemeral GitHub Actions runners natively on Windows, managed by `.\runners.ps1 up|down|start|stop|status|logs`, supervised by Windows services, using a PowerShell port of the merged `lib/runner-common.sh` contract.

**Architecture:** Each runner gets its own copy of the GitHub runner distribution under `C:\actions-runners\runner-<n>`. A per-runner `Supervisor.ps1` runs a **loop** — clear stale state, clear workspace, register ephemerally, serve one job, deregister, back off on failure — and a Windows service keeps that one long-lived loop alive. `runners.ps1` is the operator CLI.

**Tech Stack:** PowerShell 7 (`pwsh`), Pester 6 (unit tests), PSScriptAnalyzer (lint), `New-Service`/`Set-Service`/`sc.exe` for service lifecycle.

**This is plan 3 of 3.** Plans 1 (shared bash core) and 2 (macOS backend) are merged; `main` carries 151 passing bats tests. This plan adds no bash and must not modify `lib/runner-common.sh`, `runner/`, or `macos/`.

## Global Constraints

- **PowerShell 7+ only.** Target `pwsh`, not Windows PowerShell 5.1. Scripts declare `#Requires -Version 7.0`.
- **`Set-StrictMode -Version Latest` and `$ErrorActionPreference = 'Stop'`** at the top of every script and the module. This is the PowerShell analogue of `set -euo pipefail`, and every function must behave correctly under it.
- **Functions use PowerShell Verb-Noun naming**, not the bash names. The contract mapping is documented in §"Contract mapping" below and must be kept accurate — it is the only thing tying the two implementations together.
- **No new runtime dependencies.** `Invoke-RestMethod` replaces `curl`; `ConvertFrom-Json` replaces `jq`. Neither needs installing.
- **No test contacts the GitHub API.** Mock `Invoke-RestMethod` with Pester. No test may create, start, or stop a real Windows service.
- **Do not modify `lib/runner-common.sh`, `runner/`, or `macos/`.** If the port needs something the bash contract lacks, that is an escalation, not an edit.
- **Credentials must never be written into a service definition.** See §"Lesson C1" — this is not negotiable and was a real blocking bug on macOS.
- **Every mutating cmdlet call must be checked.** `New-Service`, `Set-Service`, `Start-Service`, `Stop-Service`, and `Remove-Item` all need explicit error handling; under `$ErrorActionPreference='Stop'` an unhandled failure aborts the whole script, which is the Windows analogue of the unguarded-`tar` bug from plan 2.

## Verified tooling facts (this machine)

Established before writing this plan; do not re-derive:

| Fact | Value |
|---|---|
| Host | macOS (Darwin 24.6.0 arm64) — **not Windows** |
| `pwsh` | 7.6.4, installed from Microsoft's tarball at `$SCRATCH/pwsh/pwsh` (no sudo) |
| Pester | 6.0.1 — `Should -Be`, `Should -Throw -ExpectedMessage`, `Mock`, `Should -Invoke`, `-ParameterFilter` all verified working |
| PSScriptAnalyzer | 1.25.0 |
| Windows host | **none available**; Docker server OS is `linux`, so no Windows containers either |

## The verification boundary — read this before writing any code

**This plan cannot be integration-tested.** That is not a formality; it is the single most important fact about it.

Plan 2 (macOS) shipped ten defects found during execution. **All three blocking ones lived in the platform-integration layer** — the seam between the CLI process and the OS service manager — and the unit tests were green through every one of them:

- launchd would not execute a script under `~/Documents` (macOS TCC). Found only by a live run.
- `launchctl bootstrap` does not pass the caller's environment, so credentials never reached the job.
- `launchctl bootstrap` returns 5 on an already-loaded label, so `up` was not idempotent.

Windows has the identical seam and this plan cannot touch it. **Expect blockers on first real use.** What *is* verifiable here:

| Verifiable on this Mac | NOT verifiable — operator is first to run |
|---|---|
| PowerShell parse + PSScriptAnalyzer lint | `New-Service` / `Remove-Service` behaviour and required rights |
| Pester unit tests of every contract function, with `Invoke-RestMethod` mocked | Whether a Windows service receives `GITHUB_*` from anywhere |
| Token-fetch failure paths, label derivation, URL derivation | Service restart semantics on clean exit vs crash |
| Stale-state cleanup, workspace clearing, backoff arithmetic | `sc.exe failure` action behaviour |
| CLI argument validation and dispatch | Execution-policy blocking of `.ps1` |
| Cross-platform path logic where it can be parameterised | `MAX_PATH` limits on deep runner work directories |

§"Task 7" is therefore not a test task but an **operator verification checklist** — the Windows equivalent of what the live macOS run did, written so it can be executed by hand and its results reported back.

## Lessons carried forward from plans 1 and 2

These are constraints, not suggestions. Each is a bug that already happened once.

**Lesson C1 — the service will not inherit the operator's environment.** On macOS, `launchctl bootstrap` passed none of the shell's variables, so `GITHUB_PAT` never reached the supervisor and it crash-looped invisibly while `status` reported healthy. A Windows service is worse: it runs under its own account (LocalSystem by default) with the *machine* environment, not the installing user's. So `Supervisor.ps1` **must read credentials from a file it locates itself**, exactly as the macOS supervisor now does. Do not put credentials in the service definition, `sc.exe` arguments, or a registry `Environment` value — any of those are readable by other local accounts and would need re-running `up` on every token rotation.

**Lesson C2 — stage a self-contained runtime outside the repo.** On macOS the plist pointed at the repo and TCC denied access. On Windows the failure mode differs but the cause rhymes: a service running as LocalSystem has no reliable access to `C:\Users\<operator>\...`, and OneDrive-synced folders (Documents is often redirected) can be worse. So `up` copies the supervisor, the module, and the credentials file into `C:\actions-runners\.runtime\` and points the service there. **Consequence to document: editing the repo does not affect running services; re-run `up`.**

**Lesson C3 — the service manager will not restart a cleanly-exiting process.** `sc.exe failure` recovery actions fire on *crashes*, not on exit code 0. An ephemeral runner completing a job exits 0, so a service supervising the runner directly would stop and never return. This is why the supervised process is a long-lived **loop**. Do not "simplify" it into service-level restart.

**Lesson C4 — `up` must be idempotent.** `launchctl bootstrap` returned 5 on an already-loaded label, so re-running `up` reported every healthy runner as failed. The Windows analogue: `New-Service` fails if the service already exists, and `Start-Service` fails if it is already running. `up` must tolerate both and still converge.

**Lesson C5 — teardown must deregister before destroying local state.** `down` on macOS originally `rm -rf`'d the runner directory, taking `.runner` and `.credentials` with it, leaving orphans in GitHub with no recovery but the web UI. Deregister first, always.

**Lesson C6 — assertions must actually be able to fail.** 29 bats assertions were silent no-ops on macOS bash 3.2. The Pester analogue: a `Should` outside an `It` block, or a mocked function whose assertion is never checked, passes vacuously. Every task's tests must include a teeth-check: break the implementation, confirm the test fails, restore.

## Contract mapping

`lib/runner-common.sh` (bash, merged) → `windows/lib/RunnerCommon.psm1` (this plan). **A change to either side requires a matching change to the other; that is the standing cost of supporting Windows.**

| bash | PowerShell | Notes |
|---|---|---|
| `rc_require_env` | `Assert-RunnerEnvironment` | Throws (the PS analogue of the bash hard-exit) |
| `rc_derive_urls` | `Resolve-RunnerEndpoint` | **Returns an object**, does not set globals — idiomatic PS |
| `rc_fetch_token` | `Get-RunnerToken -Kind registration\|remove` | Throws on failure rather than returning a code |
| `rc_default_labels` | `Get-DefaultRunnerLabels` | `self-hosted,windows,<arch>` |
| `rc__rm_config_files` | `Remove-RunnerStateFile` | Private-by-convention; not exported |
| `rc_deregister` | `Unregister-Runner` | Best-effort, never throws |
| `rc_clear_stale_config` | `Clear-StaleRunnerState` | No-op when `.runner` absent |
| `rc_wipe_workspace` | `Clear-RunnerWorkspace` | Preserves `_actions` and `_tool` |
| `rc_backoff` | `Invoke-RunnerBackoff` | `min(2^attempt, 300)`, exponent clamped to `[0,9]` |
| `rc_configure` | `Register-RunnerEphemeral` | Invokes `config.cmd --ephemeral --replace` |

## Windows-specific differences from the bash implementation

Do not assume parity; these are real:

| Concern | Linux/macOS | Windows |
|---|---|---|
| Runner archive | `.tar.gz` | **`.zip`**, extracted with `Expand-Archive` |
| Config entrypoint | `config.sh` | **`config.cmd`** |
| Run entrypoint | `run.sh` | **`run.cmd`** |
| Default arch label | `arm64` / `x64` from `uname -m` | from `$env:PROCESSOR_ARCHITECTURE` (`AMD64`→`x64`, `ARM64`→`arm64`) |
| Service manager | launchd / Docker | Windows Service Control Manager |
| Durable stop | `launchctl disable` | `Set-Service -StartupType Disabled` |
| Elevation | not needed | **`New-Service` requires Administrator** — `up`/`down` must check and fail clearly |

---

## File Structure

| File | Responsibility |
|---|---|
| `windows/lib/RunnerCommon.psm1` | **Create.** The PowerShell port of the bash lifecycle contract. |
| `windows/lib/WindowsService.psm1` | **Create.** Service and path helpers: naming, staging, install/remove, durable disable. Kept separate so the contract port stays free of Windows-service concerns. |
| `windows/Supervisor.ps1` | **Create.** The per-runner loop. |
| `windows/runners.ps1` | **Create.** Operator CLI: argument parsing and dispatch only. |
| `windows/.env.example` | **Create.** Windows env template. |
| `tests/pwsh/RunnerCommon.Tests.ps1` | **Create.** Pester tests for the contract port. |
| `tests/pwsh/WindowsService.Tests.ps1` | **Create.** Pester tests for path/staging/naming logic. |
| `tests/pwsh/Supervisor.Tests.ps1` | **Create.** Pester tests for the loop. |
| `tests/pwsh/run-pwsh-tests.sh` | **Create.** Wrapper so the PowerShell suite runs from one command alongside bats. |
| `README.md` | **Modify.** Flip Windows to ✅-with-caveat and add its section plus the unverified-integration warning. |
| `.github/workflows/tests.yml` | **Modify.** Add a `windows-latest` job running Pester, and a `pwsh` job on ubuntu for the cross-platform unit tests. |

---

## Task 1: Pester scaffolding, module skeleton, environment assertion

**Files:**
- Create: `windows/lib/RunnerCommon.psm1`
- Create: `tests/pwsh/RunnerCommon.Tests.ps1`
- Create: `tests/pwsh/run-pwsh-tests.sh`

**Interfaces:**
- Produces: `Assert-RunnerEnvironment` — throws unless `GITHUB_OWNER`, `GITHUB_PAT`, and `RunnerHome` are all non-empty. `GITHUB_REPO` may be empty (org-level runner) but must be *present* as a key.
- Produces: `Resolve-RunnerEndpoint -Owner -Repo` → `[pscustomobject]` with `RegistrationUrl` and `TokenApiBase`.

**Why an object rather than globals:** the bash version sets `RC_REGISTRATION_URL`/`RC_TOKEN_API_BASE` because bash has no good alternative. PowerShell does. Returning an object makes the data flow explicit and the functions trivially testable, and avoids `Set-StrictMode` surprises from unset globals.

- [ ] **Step 1: Create the test runner wrapper**

Create `tests/pwsh/run-pwsh-tests.sh`:

```bash
#!/usr/bin/env bash
# Run the PowerShell (Pester) suite.
#
# PWSH may point at any pwsh 7+ binary. On the development Mac it is an
# unpacked tarball in the scratch dir; in CI it is the runner's own pwsh.
set -euo pipefail

PWSH="${PWSH:-pwsh}"
if ! command -v "${PWSH}" >/dev/null 2>&1 && [ ! -x "${PWSH}" ]; then
  echo "ERROR: pwsh not found. Set PWSH to a PowerShell 7+ binary." >&2
  exit 1
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

"${PWSH}" -NoProfile -Command "
\$ProgressPreference = 'SilentlyContinue'
Import-Module Pester -MinimumVersion 6.0.0
\$config = New-PesterConfiguration
\$config.Run.Path = '${HERE}'
\$config.Run.Exit = \$true
\$config.Output.Verbosity = 'Detailed'
\$config.Should.ErrorAction = 'Stop'
Invoke-Pester -Configuration \$config
"
```

`Should.ErrorAction = 'Stop'` matters: it is what makes a failed assertion abort its `It` block rather than continue. This is the Pester analogue of the bash 3.2 `[[ ]]` problem from plan 2 — set it deliberately.

- [ ] **Step 2: Make it executable**

```bash
chmod +x tests/pwsh/run-pwsh-tests.sh
```

- [ ] **Step 3: Write the failing tests**

Create `tests/pwsh/RunnerCommon.Tests.ps1`:

```powershell
#Requires -Version 7.0
Set-StrictMode -Version Latest

BeforeAll {
    $script:ModulePath = Join-Path $PSScriptRoot '..' '..' 'windows' 'lib' 'RunnerCommon.psm1'
    Import-Module $script:ModulePath -Force
}

Describe 'Assert-RunnerEnvironment' {
    It 'accepts a complete repo-level environment' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo 'widgets' -Pat 'pat-123' -RunnerHome 'C:\r\1' } |
            Should -Not -Throw
    }

    It 'accepts an empty repo for an org-level runner' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo '' -Pat 'pat-123' -RunnerHome 'C:\r\1' } |
            Should -Not -Throw
    }

    It 'throws naming GITHUB_OWNER when the owner is missing' {
        { Assert-RunnerEnvironment -Owner '' -Repo 'widgets' -Pat 'pat-123' -RunnerHome 'C:\r\1' } |
            Should -Throw -ExpectedMessage '*GITHUB_OWNER*'
    }

    It 'throws naming GITHUB_PAT when the token is missing' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo 'widgets' -Pat '' -RunnerHome 'C:\r\1' } |
            Should -Throw -ExpectedMessage '*GITHUB_PAT*'
    }

    It 'throws naming RunnerHome when it is missing' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo 'widgets' -Pat 'pat-123' -RunnerHome '' } |
            Should -Throw -ExpectedMessage '*RunnerHome*'
    }

    It 'does not leak the token into the exception message' {
        # A thrown message can reach logs and CI output. It must never carry the PAT.
        $secret = 'ghp_supersecretvalue'
        { Assert-RunnerEnvironment -Owner '' -Repo 'w' -Pat $secret -RunnerHome 'C:\r\1' } |
            Should -Throw -ExpectedMessage ('*GITHUB_OWNER*')
        $err = $null
        try { Assert-RunnerEnvironment -Owner '' -Repo 'w' -Pat $secret -RunnerHome 'C:\r\1' }
        catch { $err = $_.Exception.Message }
        $err | Should -Not -BeLike "*$secret*"
    }
}

Describe 'Resolve-RunnerEndpoint' {
    It 'builds repo-level URLs' {
        $e = Resolve-RunnerEndpoint -Owner 'acme' -Repo 'widgets'
        $e.RegistrationUrl | Should -Be 'https://github.com/acme/widgets'
        $e.TokenApiBase    | Should -Be 'https://api.github.com/repos/acme/widgets/actions/runners'
    }

    It 'builds org-level URLs when the repo is empty' {
        $e = Resolve-RunnerEndpoint -Owner 'acme' -Repo ''
        $e.RegistrationUrl | Should -Be 'https://github.com/acme'
        $e.TokenApiBase    | Should -Be 'https://api.github.com/orgs/acme/actions/runners'
    }

    It 'returns an object with exactly the two documented properties' {
        $e = Resolve-RunnerEndpoint -Owner 'acme' -Repo 'widgets'
        ($e.PSObject.Properties.Name | Sort-Object) -join ',' | Should -Be 'RegistrationUrl,TokenApiBase'
    }
}
```

- [ ] **Step 4: Run the tests to verify they fail**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: failure — `windows/lib/RunnerCommon.psm1` does not exist, so `Import-Module` throws in `BeforeAll`.

- [ ] **Step 5: Create the module with the two functions**

Create `windows/lib/RunnerCommon.psm1`:

```powershell
#Requires -Version 7.0
<#
.SYNOPSIS
    PowerShell port of the shared runner registration lifecycle.

.DESCRIPTION
    This is a hand-written port of lib/runner-common.sh, NOT shared code. The
    contract mapping is documented in
    docs/superpowers/plans/2026-07-30-windows-runner-backend.md — a change on
    either side requires a matching change on the other.

    Every function behaves correctly under Set-StrictMode -Version Latest and
    $ErrorActionPreference = 'Stop'.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-RunnerEnvironment {
    <#
    .SYNOPSIS
        Validate the settings every other function depends on.
    .DESCRIPTION
        Throws rather than returning a code — the PowerShell analogue of
        rc_require_env's ${var:?} hard exit. An empty Repo is legal and selects
        an org-level runner; a missing Owner, Pat, or RunnerHome is not.

        The exception message names the offending setting but NEVER includes the
        token value, because thrown messages reach logs and CI output.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Owner,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Repo,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Pat,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RunnerHome
    )

    if ([string]::IsNullOrWhiteSpace($Owner)) {
        throw 'GITHUB_OWNER is required (e.g. my-org or my-user).'
    }
    if ([string]::IsNullOrWhiteSpace($Pat)) {
        throw 'GITHUB_PAT (Personal Access Token) is required.'
    }
    if ([string]::IsNullOrWhiteSpace($RunnerHome)) {
        throw 'RunnerHome is required (path to the actions-runner directory).'
    }
}

function Resolve-RunnerEndpoint {
    <#
    .SYNOPSIS
        Build the registration URL and token API base for an owner/repo pair.
    .DESCRIPTION
        Returns an object rather than setting globals (which is what the bash
        version must do). Token endpoints are formed by appending
        /registration-token or /remove-token to TokenApiBase.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Owner,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Repo
    )

    if ([string]::IsNullOrWhiteSpace($Repo)) {
        return [pscustomobject]@{
            RegistrationUrl = "https://github.com/$Owner"
            TokenApiBase    = "https://api.github.com/orgs/$Owner/actions/runners"
        }
    }

    return [pscustomobject]@{
        RegistrationUrl = "https://github.com/$Owner/$Repo"
        TokenApiBase    = "https://api.github.com/repos/$Owner/$Repo/actions/runners"
    }
}

Export-ModuleMember -Function Assert-RunnerEnvironment, Resolve-RunnerEndpoint
```

- [ ] **Step 6: Run the tests to verify they pass**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: 9 tests passing.

- [ ] **Step 7: Lint**

```bash
"$SCRATCH/pwsh/pwsh" -NoProfile -Command "Invoke-ScriptAnalyzer -Path windows/ -Recurse -Severity Warning,Error | Format-Table -AutoSize"
```

Expected: no findings. If PSScriptAnalyzer reports something, read it — it is usually a real bug. Suppress only with a targeted `[Diagnostics.CodeAnalysis.SuppressMessageAttribute]` carrying a justification, never a blanket exclusion.

- [ ] **Step 8: Teeth-check**

Temporarily change `Assert-RunnerEnvironment` so the missing-owner branch throws a message without the words `GITHUB_OWNER`. Re-run; the "throws naming GITHUB_OWNER" test must fail. Restore and confirm it passes. A test that cannot fail is worthless.

- [ ] **Step 9: Commit**

```bash
git add windows/lib/RunnerCommon.psm1 tests/pwsh/ && git commit -m "feat(windows): add RunnerCommon module with env assertion and endpoint resolution"
```

---

## Task 2: `Get-RunnerToken`

**Files:**
- Modify: `windows/lib/RunnerCommon.psm1`
- Modify: `tests/pwsh/RunnerCommon.Tests.ps1`

**Interfaces:**
- Consumes: `Resolve-RunnerEndpoint` output (Task 1).
- Produces: `Get-RunnerToken -TokenApiBase <string> -Pat <string> -Kind registration|remove` → the token string. **Throws** on HTTP failure, on a null/absent token field, and on an invalid `Kind` (enforced by `ValidateSet`).

- [ ] **Step 1: Write the failing tests**

Append to `tests/pwsh/RunnerCommon.Tests.ps1`:

```powershell
Describe 'Get-RunnerToken' {
    BeforeAll {
        $script:Base = 'https://api.github.com/repos/acme/widgets/actions/runners'
    }

    It 'returns the token from a successful response' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'TOK-OK' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' | Should -Be 'TOK-OK'
    }

    It 'requests the registration-token endpoint' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' | Out-Null
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 1 -Exactly `
            -ParameterFilter { $Uri -eq "$($script:Base)/registration-token" }
    }

    It 'requests the remove-token endpoint' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'remove' | Out-Null
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 1 -Exactly `
            -ParameterFilter { $Uri -eq "$($script:Base)/remove-token" }
    }

    It 'sends the PAT as a bearer token and pins the API version' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'secret-pat' -Kind 'registration' | Out-Null
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 1 -ParameterFilter {
            $Headers['Authorization'] -eq 'Bearer secret-pat' -and
            $Headers['X-GitHub-Api-Version'] -eq '2022-11-28' -and
            $Method -eq 'Post'
        }
    }

    It 'rejects an unknown kind before making any request' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'banana' } | Should -Throw
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 0 -Exactly
    }

    It 'throws when the API call fails' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { throw 'HTTP 401' }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' } |
            Should -Throw -ExpectedMessage '*registration token*'
    }

    It 'throws when the response has no token field' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ message = 'Bad credentials' } }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' } |
            Should -Throw -ExpectedMessage '*token*'
    }

    It 'throws when the token field is null' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = $null } }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' } |
            Should -Throw -ExpectedMessage '*token*'
    }

    It 'never includes the PAT in a failure message' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { throw 'HTTP 401' }
        $secret = 'ghp_neverlogthis'
        $err = $null
        try { Get-RunnerToken -TokenApiBase $script:Base -Pat $secret -Kind 'registration' }
        catch { $err = $_.Exception.Message }
        $err | Should -Not -BeLike "*$secret*"
    }
}
```

Note `-ModuleName RunnerCommon` on every `Mock` and `Should -Invoke`: without it Pester mocks the caller's scope, not the module's, and the module keeps calling the real `Invoke-RestMethod`. That mistake produces a test that appears to pass while hitting the network.

- [ ] **Step 2: Run to verify failure**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: 9 failures — `Get-RunnerToken` is not defined.

- [ ] **Step 3: Implement `Get-RunnerToken`**

Append to `windows/lib/RunnerCommon.psm1`, before the `Export-ModuleMember` line (and add the new name to that line):

```powershell
function Get-RunnerToken {
    <#
    .SYNOPSIS
        Fetch a short-lived registration or removal token from the GitHub API.
    .DESCRIPTION
        Throws on any failure — an HTTP error, a missing token field, or a null
        token. Callers that must tolerate failure wrap this in try/catch; the
        bash version signals the same conditions with a non-zero return.

        Failure messages deliberately exclude the PAT: they reach logs and CI
        output. ValidateSet rejects a bad Kind before any request is made.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$TokenApiBase,
        [Parameter(Mandatory)][string]$Pat,
        [Parameter(Mandatory)][ValidateSet('registration', 'remove')][string]$Kind
    )

    $uri = "$TokenApiBase/$Kind-token"
    $headers = @{
        'Accept'               = 'application/vnd.github+json'
        'Authorization'        = "Bearer $Pat"
        'X-GitHub-Api-Version' = '2022-11-28'
    }

    try {
        $response = Invoke-RestMethod -Uri $uri -Method Post -Headers $headers
    }
    catch {
        # Deliberately does not interpolate $Pat or the raw exception, which can
        # echo request headers on some PowerShell versions.
        throw "Failed to obtain a $Kind token from GitHub. Check GITHUB_PAT and the org/repo settings."
    }

    $token = $null
    if ($response -and $response.PSObject.Properties.Name -contains 'token') {
        $token = $response.token
    }

    if ([string]::IsNullOrWhiteSpace($token)) {
        throw "GitHub returned no usable $Kind token."
    }

    return $token
}
```

- [ ] **Step 4: Run to verify pass**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: 18 tests passing.

- [ ] **Step 5: Lint**

```bash
"$SCRATCH/pwsh/pwsh" -NoProfile -Command "Invoke-ScriptAnalyzer -Path windows/ -Recurse -Severity Warning,Error | Format-Table -AutoSize"
```

- [ ] **Step 6: Teeth-check the mock scoping**

Remove `-ModuleName RunnerCommon` from one `Mock` and confirm that test now fails or attempts a real request (it must not silently pass). Restore it. This verifies the mocks are actually intercepting the module's calls rather than passing vacuously.

- [ ] **Step 7: Commit**

```bash
git add windows/lib/RunnerCommon.psm1 tests/pwsh/RunnerCommon.Tests.ps1 && git commit -m "feat(windows): add Get-RunnerToken with PAT-safe failure messages"
```

---

## Task 3: `Get-DefaultRunnerLabels`, `Remove-RunnerStateFile`, `Unregister-Runner`, `Clear-StaleRunnerState`

**Files:**
- Modify: `windows/lib/RunnerCommon.psm1`
- Modify: `tests/pwsh/RunnerCommon.Tests.ps1`

**Interfaces:**
- Produces `Get-DefaultRunnerLabels -Architecture <string>` → `self-hosted,windows,<arch>`; maps `AMD64`→`x64`, `ARM64`→`arm64`, anything else lowercased as-is. **Architecture is a parameter, not read from the environment**, so it is testable on any host — the caller passes `$env:PROCESSOR_ARCHITECTURE`.
- Produces `Remove-RunnerStateFile -RunnerHome <string>` → deletes `.runner`, `.runner_migrated`, and every `.credentials*` file. Never throws.
- Produces `Unregister-Runner -RunnerHome -TokenApiBase -Pat` → best-effort deregistration then file removal. **Never throws** — the runner being already gone server-side is the normal case.
- Produces `Clear-StaleRunnerState -RunnerHome -TokenApiBase -Pat` → no-op when `.runner` is absent; otherwise delegates to `Unregister-Runner`. Never throws.

**The `.credentials*` glob is deliberate.** Plan 1 shipped a bug where the code deleted `.credentials_rsa`, a filename that does not exist; the real runner writes `.credentials_rsaparams` (its plaintext RSA private key) and `.credentials_migrated`. Verified against actions-runner 2.332.0. Use a glob so it cannot drift.

**`Clear-StaleRunnerState` must delegate, not duplicate.** Plan 1's first draft duplicated the token-fetch and remove block across the two functions and it was collapsed during review. Do not reintroduce the duplication.

- [ ] **Step 1: Write the failing tests**

Append to `tests/pwsh/RunnerCommon.Tests.ps1`:

```powershell
Describe 'Get-DefaultRunnerLabels' {
    It 'maps AMD64 to x64' {
        Get-DefaultRunnerLabels -Architecture 'AMD64' | Should -Be 'self-hosted,windows,x64'
    }
    It 'maps ARM64 to arm64' {
        Get-DefaultRunnerLabels -Architecture 'ARM64' | Should -Be 'self-hosted,windows,arm64'
    }
    It 'maps x86 to x86' {
        Get-DefaultRunnerLabels -Architecture 'x86' | Should -Be 'self-hosted,windows,x86'
    }
    It 'lowercases an unrecognised architecture' {
        Get-DefaultRunnerLabels -Architecture 'IA64' | Should -Be 'self-hosted,windows,ia64'
    }
    It 'always has exactly three comma-separated fields' {
        (Get-DefaultRunnerLabels -Architecture 'AMD64').Split(',').Count | Should -Be 3
    }
}

Describe 'Remove-RunnerStateFile' {
    BeforeEach {
        $script:Home = Join-Path ([System.IO.Path]::GetTempPath()) ("rc-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Home -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Home -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'removes every runner state file including the RSA key' {
        # actions-runner 2.332.0 writes .credentials_rsaparams (a plaintext RSA
        # private key) and .credentials_migrated. There is no .credentials_rsa.
        foreach ($f in '.runner', '.runner_migrated', '.credentials', '.credentials_rsaparams', '.credentials_migrated') {
            New-Item -ItemType File -Path (Join-Path $script:Home $f) -Force | Out-Null
        }
        Remove-RunnerStateFile -RunnerHome $script:Home
        (Get-ChildItem -LiteralPath $script:Home -Force -File).Count | Should -Be 0
    }

    It 'does not throw when nothing is present' {
        { Remove-RunnerStateFile -RunnerHome $script:Home } | Should -Not -Throw
    }

    It 'does not throw when the directory does not exist' {
        { Remove-RunnerStateFile -RunnerHome (Join-Path $script:Home 'absent') } | Should -Not -Throw
    }

    It 'leaves unrelated files alone' {
        New-Item -ItemType File -Path (Join-Path $script:Home 'config.cmd') -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $script:Home '.runner') -Force | Out-Null
        Remove-RunnerStateFile -RunnerHome $script:Home
        Test-Path -LiteralPath (Join-Path $script:Home 'config.cmd') | Should -BeTrue
    }
}

Describe 'Unregister-Runner' {
    BeforeEach {
        $script:Home = Join-Path ([System.IO.Path]::GetTempPath()) ("rc-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Home -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $script:Home '.runner') -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Home -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'never throws when the token fetch fails' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { throw 'no token' }
        { Unregister-Runner -RunnerHome $script:Home -TokenApiBase 'https://x' -Pat 'p' } |
            Should -Not -Throw
    }

    It 'removes local state even when the token fetch fails' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { throw 'no token' }
        Unregister-Runner -RunnerHome $script:Home -TokenApiBase 'https://x' -Pat 'p'
        Test-Path -LiteralPath (Join-Path $script:Home '.runner') | Should -BeFalse
    }

    It 'never throws when config.cmd itself fails' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'TOK' }
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { throw 'config.cmd exploded' }
        { Unregister-Runner -RunnerHome $script:Home -TokenApiBase 'https://x' -Pat 'p' } |
            Should -Not -Throw
    }

    It 'passes the fetched token through to config.cmd remove' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'RM-TOKEN-9' }
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { }
        Unregister-Runner -RunnerHome $script:Home -TokenApiBase 'https://x' -Pat 'p'
        Should -Invoke -ModuleName RunnerCommon Invoke-RunnerConfigCommand -Times 1 -ParameterFilter {
            $Arguments -contains 'remove' -and $Arguments -contains 'RM-TOKEN-9'
        }
    }
}

Describe 'Clear-StaleRunnerState' {
    BeforeEach {
        $script:Home = Join-Path ([System.IO.Path]::GetTempPath()) ("rc-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Home -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Home -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'is a no-op when .runner is absent and makes no API call' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'TOK' }
        Clear-StaleRunnerState -RunnerHome $script:Home -TokenApiBase 'https://x' -Pat 'p'
        Should -Invoke -ModuleName RunnerCommon Get-RunnerToken -Times 0 -Exactly
    }

    It 'delegates to Unregister-Runner when .runner exists' {
        New-Item -ItemType File -Path (Join-Path $script:Home '.runner') -Force | Out-Null
        Mock -ModuleName RunnerCommon Unregister-Runner { }
        Clear-StaleRunnerState -RunnerHome $script:Home -TokenApiBase 'https://x' -Pat 'p'
        Should -Invoke -ModuleName RunnerCommon Unregister-Runner -Times 1 -Exactly
    }

    It 'leaves the runner home reconfigurable afterwards' {
        New-Item -ItemType File -Path (Join-Path $script:Home '.runner') -Force | Out-Null
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'TOK' }
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { }
        Clear-StaleRunnerState -RunnerHome $script:Home -TokenApiBase 'https://x' -Pat 'p'
        Test-Path -LiteralPath (Join-Path $script:Home '.runner') | Should -BeFalse
    }
}
```

- [ ] **Step 2: Run to verify failure**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: the new tests fail — the functions are undefined.

- [ ] **Step 3: Implement the four functions plus the config.cmd shim**

Append to `windows/lib/RunnerCommon.psm1` (and extend `Export-ModuleMember`):

```powershell
function Invoke-RunnerConfigCommand {
    <#
    .SYNOPSIS
        Run the runner distribution's config.cmd from within its own directory.
    .DESCRIPTION
        Exists as a separate seam so tests can mock the external process without
        mocking a built-in cmdlet. Throws when config.cmd reports failure; the
        callers that must tolerate that wrap it in try/catch.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunnerHome,
        [Parameter(Mandatory)][string[]]$Arguments
    )

    $exe = Join-Path $RunnerHome 'config.cmd'
    if (-not (Test-Path -LiteralPath $exe)) {
        throw "config.cmd not found in $RunnerHome"
    }

    Push-Location -LiteralPath $RunnerHome
    try {
        & $exe @Arguments
        if ($LASTEXITCODE -ne 0) {
            throw "config.cmd exited with code $LASTEXITCODE"
        }
    }
    finally {
        Pop-Location
    }
}

function Get-DefaultRunnerLabels {
    <#
    .SYNOPSIS
        Build the default label set for a Windows host: self-hosted,windows,<arch>.
    .DESCRIPTION
        Architecture is a parameter rather than being read from the environment,
        so every branch is testable on any host. Callers pass
        $env:PROCESSOR_ARCHITECTURE.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Architecture
    )

    $arch = switch ($Architecture.ToUpperInvariant()) {
        'AMD64' { 'x64' }
        'X64'   { 'x64' }
        'ARM64' { 'arm64' }
        'X86'   { 'x86' }
        default { $Architecture.ToLowerInvariant() }
    }

    return "self-hosted,windows,$arch"
}

function Remove-RunnerStateFile {
    <#
    .SYNOPSIS
        Delete the runner's local registration state. Never throws.
    .DESCRIPTION
        Uses a .credentials* glob deliberately. actions-runner 2.332.0 writes
        .credentials_rsaparams (a plaintext RSA private key) and
        .credentials_migrated; there is no .credentials_rsa. A glob cannot drift
        as the runner adds files.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunnerHome
    )

    foreach ($pattern in '.runner', '.runner_migrated', '.credentials*') {
        Get-ChildItem -LiteralPath $RunnerHome -Filter $pattern -Force -File -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
}

function Unregister-Runner {
    <#
    .SYNOPSIS
        Best-effort deregistration from GitHub, followed by local state removal.
    .DESCRIPTION
        NEVER throws. By the time this runs the runner is usually already gone
        server-side, which is the normal case rather than an error — and a throw
        here would abort the caller's teardown loop.

        This is the SINGLE deregistration path; Clear-StaleRunnerState delegates
        here rather than repeating the token fetch and config.cmd call.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunnerHome,
        [Parameter(Mandatory)][string]$TokenApiBase,
        [Parameter(Mandatory)][string]$Pat
    )

    try {
        $token = Get-RunnerToken -TokenApiBase $TokenApiBase -Pat $Pat -Kind 'remove'
        try {
            Invoke-RunnerConfigCommand -RunnerHome $RunnerHome -Arguments @('remove', '--token', $token)
        }
        catch {
            Write-Warning "config.cmd remove failed for $RunnerHome; clearing local state anyway."
        }
    }
    catch {
        Write-Warning 'Could not obtain a remove token; clearing local state directly.'
    }

    Remove-RunnerStateFile -RunnerHome $RunnerHome
}

function Clear-StaleRunnerState {
    <#
    .SYNOPSIS
        Clear leftover registration state from a previous process life.
    .DESCRIPTION
        An --ephemeral runner is single-use: it exits after one job, or when
        GitHub tears it down. A service restart reuses the same directory, so
        .runner and .credentials* survive — and config.cmd refuses to run when
        they exist ("Cannot configure the runner because it is already
        configured"). --replace does not help: it resolves a server-side name
        collision, and the local check happens first. So every start must begin
        from a clean slate.

        Never throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunnerHome,
        [Parameter(Mandatory)][string]$TokenApiBase,
        [Parameter(Mandatory)][string]$Pat
    )

    if (-not (Test-Path -LiteralPath (Join-Path $RunnerHome '.runner'))) {
        return
    }

    Write-Host '[runner] Stale local state found - clearing it before reconfiguring.'
    Unregister-Runner -RunnerHome $RunnerHome -TokenApiBase $TokenApiBase -Pat $Pat
}
```

Update the export line to:

```powershell
Export-ModuleMember -Function Assert-RunnerEnvironment, Resolve-RunnerEndpoint, Get-RunnerToken,
    Invoke-RunnerConfigCommand, Get-DefaultRunnerLabels, Remove-RunnerStateFile,
    Unregister-Runner, Clear-StaleRunnerState
```

- [ ] **Step 4: Run to verify pass**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: 34 tests passing.

- [ ] **Step 5: Lint**

```bash
"$SCRATCH/pwsh/pwsh" -NoProfile -Command "Invoke-ScriptAnalyzer -Path windows/ -Recurse -Severity Warning,Error | Format-Table -AutoSize"
```

- [ ] **Step 6: Teeth-check the delegation**

Temporarily inline the token fetch and `config.cmd remove` call inside `Clear-StaleRunnerState` instead of calling `Unregister-Runner`. The "delegates to Unregister-Runner" test must fail. Restore and confirm it passes.

- [ ] **Step 7: Commit**

```bash
git add windows/lib/RunnerCommon.psm1 tests/pwsh/RunnerCommon.Tests.ps1 && git commit -m "feat(windows): add label derivation, state cleanup, and single-path deregistration"
```

---

## Task 4: `Clear-RunnerWorkspace`, `Invoke-RunnerBackoff`, `Register-RunnerEphemeral`

**Files:**
- Modify: `windows/lib/RunnerCommon.psm1`
- Modify: `tests/pwsh/RunnerCommon.Tests.ps1`

**Interfaces:**
- Produces `Clear-RunnerWorkspace -WorkDirectory <string>` → removes everything in the work directory **except `_actions` and `_tool`**; creates it if absent; **throws** if the path is empty, a filesystem root, or contains `..`.
- Produces `Invoke-RunnerBackoff -Attempt <int> [-SleepAction <scriptblock>]` → sleeps `min(2^attempt, 300)` seconds. `SleepAction` is injectable so tests never actually wait.
- Produces `Register-RunnerEphemeral -RunnerHome -RegistrationUrl -Token -Name -Labels -Group -WorkDirectory` → invokes `config.cmd --unattended --replace --ephemeral`.

**`_actions` and `_tool` must survive.** They hold downloaded actions and the tool cache, and they live *inside* the work directory. Ephemeral runners restart after every job, so deleting them makes every job re-download everything — a fleet-wide slowdown. This was caught on Linux before merge and is a decided behaviour.

**The exponent must be clamped before shifting.** Plan 1 shipped `1 << attempt` unclamped; at attempt 63 it overflows negative and at 64 wraps to 1, so the 300s cap was bypassed entirely. Clamp to `[0,9]` — 2^9 = 512 already exceeds the cap, so clamping cannot change any legitimate delay.

- [ ] **Step 1: Write the failing tests**

Append to `tests/pwsh/RunnerCommon.Tests.ps1`:

```powershell
Describe 'Clear-RunnerWorkspace' {
    BeforeEach {
        $script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ("wk-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Work -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'creates the directory when it does not exist' {
        $fresh = Join-Path $script:Work 'brand-new'
        Clear-RunnerWorkspace -WorkDirectory $fresh
        Test-Path -LiteralPath $fresh | Should -BeTrue
    }

    It 'preserves _actions and _tool while removing everything else' {
        foreach ($d in '_actions', '_tool', '_temp', 'acme-widgets') {
            New-Item -ItemType Directory -Path (Join-Path $script:Work $d) -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path (Join-Path $script:Work $d) 'marker') -Force | Out-Null
        }
        Clear-RunnerWorkspace -WorkDirectory $script:Work
        Test-Path -LiteralPath (Join-Path $script:Work '_actions/marker') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Work '_tool/marker')    | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:Work '_temp')           | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:Work 'acme-widgets')    | Should -BeFalse
    }

    It 'removes loose files too' {
        New-Item -ItemType File -Path (Join-Path $script:Work 'stray.log') -Force | Out-Null
        Clear-RunnerWorkspace -WorkDirectory $script:Work
        Test-Path -LiteralPath (Join-Path $script:Work 'stray.log') | Should -BeFalse
    }

    It 'refuses an empty path' {
        { Clear-RunnerWorkspace -WorkDirectory '' } | Should -Throw -ExpectedMessage '*refus*'
    }

    It 'refuses a path containing ..' {
        { Clear-RunnerWorkspace -WorkDirectory (Join-Path $script:Work '..') } |
            Should -Throw -ExpectedMessage '*refus*'
    }

    It 'refuses a filesystem root' {
        $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetTempPath())
        { Clear-RunnerWorkspace -WorkDirectory $root } | Should -Throw -ExpectedMessage '*refus*'
    }
}

Describe 'Invoke-RunnerBackoff' {
    # The injected SleepAction writes to a $script:-scoped variable rather than a
    # local: a scriptblock passed as a parameter does not share the It block's
    # local scope, so `$local += $s` inside it would silently capture nothing and
    # every assertion would compare against an empty value.
    It 'computes 2 seconds for attempt 1' {
        Invoke-RunnerBackoff -Attempt 1 -SleepAction { param($s) $script:Slept = $s }
        $script:Slept | Should -Be 2
    }
    It 'computes 8 seconds for attempt 3' {
        Invoke-RunnerBackoff -Attempt 3 -SleepAction { param($s) $script:Slept = $s }
        $script:Slept | Should -Be 8
    }
    It 'caps at 300 seconds' {
        Invoke-RunnerBackoff -Attempt 20 -SleepAction { param($s) $script:Slept = $s }
        $script:Slept | Should -Be 300
    }
    It 'caps at 300 for an attempt that would overflow a shift' {
        Invoke-RunnerBackoff -Attempt 64 -SleepAction { param($s) $script:Slept = $s }
        $script:Slept | Should -Be 300
    }
    It 'treats a negative attempt as attempt 0' {
        Invoke-RunnerBackoff -Attempt -5 -SleepAction { param($s) $script:Slept = $s }
        $script:Slept | Should -Be 1
    }
}

Describe 'Register-RunnerEphemeral' {
    It 'passes unattended, replace, and ephemeral' {
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { }
        Register-RunnerEphemeral -RunnerHome 'C:\r\1' -RegistrationUrl 'https://github.com/acme/w' `
            -Token 'T' -Name 'runner-1' -Labels 'self-hosted,windows,x64' -Group 'Default' -WorkDirectory '_work'
        Should -Invoke -ModuleName RunnerCommon Invoke-RunnerConfigCommand -Times 1 -ParameterFilter {
            $Arguments -contains '--unattended' -and
            $Arguments -contains '--replace' -and
            $Arguments -contains '--ephemeral'
        }
    }

    It 'passes the name, url, token, labels, group and work directory' {
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { }
        Register-RunnerEphemeral -RunnerHome 'C:\r\1' -RegistrationUrl 'https://github.com/acme/w' `
            -Token 'TOK-1' -Name 'runner-42' -Labels 'a,b' -Group 'gpu' -WorkDirectory 'D:\work'
        Should -Invoke -ModuleName RunnerCommon Invoke-RunnerConfigCommand -Times 1 -ParameterFilter {
            $Arguments -contains 'runner-42' -and $Arguments -contains 'TOK-1' -and
            $Arguments -contains 'a,b' -and $Arguments -contains 'gpu' -and
            $Arguments -contains 'D:\work'
        }
    }

    It 'propagates a config.cmd failure' {
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { throw 'already configured' }
        { Register-RunnerEphemeral -RunnerHome 'C:\r\1' -RegistrationUrl 'https://x' -Token 'T' `
            -Name 'n' -Labels 'l' -Group 'g' -WorkDirectory 'w' } | Should -Throw
    }
}
```

Every `It` above asserts something. If you find yourself writing one that does not — a `Mock` with no matching `Should -Invoke`, or a call whose result is never compared — that is a defect, not scaffolding. Plan 2 shipped 29 assertions that were silent no-ops; do not add a Pester equivalent.

- [ ] **Step 2: Run to verify failure**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

- [ ] **Step 3: Implement the three functions**

Append to `windows/lib/RunnerCommon.psm1` (and extend the export list):

```powershell
function Clear-RunnerWorkspace {
    <#
    .SYNOPSIS
        Clear the runner work directory, preserving the action and tool caches.
    .DESCRIPTION
        _actions (downloaded action repos) and _tool (the tool cache) live inside
        the work directory but must survive: ephemeral runners restart after every
        job, so deleting them makes every job re-download its actions and
        re-install its toolchains.

        Refuses an empty path, a filesystem root, or anything containing '..'.
        This function deletes recursively, so the guard is the important part.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$WorkDirectory
    )

    if ([string]::IsNullOrWhiteSpace($WorkDirectory)) {
        throw 'Refusing to clear an empty workspace path.'
    }
    if ($WorkDirectory -match '\.\.') {
        throw "Refusing to clear a workspace path containing '..': $WorkDirectory"
    }

    $full = [System.IO.Path]::GetFullPath($WorkDirectory)
    if ($full -eq [System.IO.Path]::GetPathRoot($full)) {
        throw "Refusing to clear a filesystem root: $full"
    }

    if (-not (Test-Path -LiteralPath $full)) {
        New-Item -ItemType Directory -Path $full -Force | Out-Null
        return
    }

    $preserve = @('_actions', '_tool')
    Get-ChildItem -LiteralPath $full -Force |
        Where-Object { $preserve -notcontains $_.Name } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
}

function Invoke-RunnerBackoff {
    <#
    .SYNOPSIS
        Sleep min(2^Attempt, 300) seconds so a persistent failure degrades.
    .DESCRIPTION
        The exponent is clamped to [0,9] BEFORE shifting. An unclamped shift
        overflows: 1 shifted by 63 goes negative and by 64 wraps to 1, either of
        which slips past the cap and turns a backoff into a busy-loop. 2^9 = 512
        already exceeds the 300s cap, so clamping cannot change any real delay.

        SleepAction is injectable so tests never actually wait.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Attempt,
        [scriptblock]$SleepAction = { param($Seconds) Start-Sleep -Seconds $Seconds }
    )

    $exponent = $Attempt
    if ($exponent -lt 0) { $exponent = 0 }
    if ($exponent -gt 9) { $exponent = 9 }

    $delay = [math]::Min([math]::Pow(2, $exponent), 300)
    $delay = [int]$delay

    Write-Host "[runner] Backing off ${delay}s (attempt $Attempt)."
    & $SleepAction $delay
}

function Register-RunnerEphemeral {
    <#
    .SYNOPSIS
        Register the runner with GitHub as a single-use (ephemeral) runner.
    .DESCRIPTION
        Propagates a config.cmd failure rather than swallowing it — the caller's
        loop decides whether to back off and retry.

        Labels is an absolute value, not additive: a caller passing an operator
        override completely replaces the derived set.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunnerHome,
        [Parameter(Mandatory)][string]$RegistrationUrl,
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Labels,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][string]$WorkDirectory
    )

    Write-Host "[runner] Configuring runner '$Name' -> $RegistrationUrl"
    Invoke-RunnerConfigCommand -RunnerHome $RunnerHome -Arguments @(
        '--unattended',
        '--replace',
        '--url', $RegistrationUrl,
        '--token', $Token,
        '--name', $Name,
        '--labels', $Labels,
        '--runnergroup', $Group,
        '--work', $WorkDirectory,
        '--ephemeral'
    )
}
```

- [ ] **Step 4: Run to verify pass**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: 48 tests passing.

- [ ] **Step 5: Lint, then teeth-check the clamp**

```bash
"$SCRATCH/pwsh/pwsh" -NoProfile -Command "Invoke-ScriptAnalyzer -Path windows/ -Recurse -Severity Warning,Error | Format-Table -AutoSize"
```

Then remove the `-gt 9` clamp and confirm the "caps at 300 for an attempt that would overflow a shift" test fails. Restore and confirm it passes.

- [ ] **Step 6: Commit**

```bash
git add windows/lib/RunnerCommon.psm1 tests/pwsh/RunnerCommon.Tests.ps1 && git commit -m "feat(windows): add workspace clearing, clamped backoff, and ephemeral registration"
```

---

## Task 5: `WindowsService.psm1` — paths, staging, service lifecycle

**Files:**
- Create: `windows/lib/WindowsService.psm1`
- Create: `tests/pwsh/WindowsService.Tests.ps1`

**Interfaces:**
- `Get-RunnerRoot` → `$env:RUNNER_ROOT` or `C:\actions-runners`.
- `Get-RunnerDirectory -Number <int>` → `<root>\runner-<n>`.
- `Get-RunnerServiceName -Number <int>` → `<prefix>-<n>`, prefix from `$env:RUNNER_SERVICE_PREFIX` or `ghrunner`.
- `Get-RunnerLogPath -Number <int>` → `<root>\logs\<n>.log`.
- `Get-RunnerRuntimeDirectory` → `<root>\.runtime`.
- `Copy-RunnerRuntime -SourceDirectory <string>` → stages `Supervisor.ps1`, both modules, and `.env` into the runtime directory. See **Lesson C2**.
- `Test-Administrator` → `$true` when the session is elevated. `New-Service` requires it.
- `Install-RunnerService -Number -SupervisorPath` / `Remove-RunnerService -Number` / `Start-RunnerService -Number` / `Stop-RunnerServiceDurably -Number`.

**Why a separate module:** it keeps Windows-service concerns out of the contract port, so `RunnerCommon.psm1` stays a faithful mirror of the bash contract and can be reviewed against it line by line.

**These functions are the least testable code in the plan.** Path and naming logic is fully unit-testable on macOS; the service cmdlets are not testable at all here. Structure them so the *decisions* are in testable helpers and the untestable part is a thin call — and mark each untestable function in its help text with `.NOTES Not unit-testable off-Windows.`

- [ ] **Step 1: Write the failing tests (path and staging logic only)**

Create `tests/pwsh/WindowsService.Tests.ps1`:

```powershell
#Requires -Version 7.0
Set-StrictMode -Version Latest

BeforeAll {
    $script:ModulePath = Join-Path $PSScriptRoot '..' '..' 'windows' 'lib' 'WindowsService.psm1'
    Import-Module $script:ModulePath -Force
}

Describe 'Path and naming helpers' {
    BeforeEach {
        $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("root-" + [guid]::NewGuid())
        $env:RUNNER_ROOT = $script:Root
        $env:RUNNER_SERVICE_PREFIX = 'ghrunner-test'
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item Env:RUNNER_ROOT -ErrorAction SilentlyContinue
        Remove-Item Env:RUNNER_SERVICE_PREFIX -ErrorAction SilentlyContinue
    }

    It 'honours RUNNER_ROOT' {
        Get-RunnerRoot | Should -Be $script:Root
    }

    It 'falls back to C:\actions-runners when RUNNER_ROOT is unset' {
        Remove-Item Env:RUNNER_ROOT
        Get-RunnerRoot | Should -Be 'C:\actions-runners'
    }

    It 'builds a numbered runner directory' {
        Get-RunnerDirectory -Number 3 | Should -Be (Join-Path $script:Root 'runner-3')
    }

    It 'builds a service name from the prefix' {
        Get-RunnerServiceName -Number 2 | Should -Be 'ghrunner-test-2'
    }

    It 'falls back to the ghrunner prefix' {
        Remove-Item Env:RUNNER_SERVICE_PREFIX
        Get-RunnerServiceName -Number 2 | Should -Be 'ghrunner-2'
    }

    It 'builds a log path under the root' {
        Get-RunnerLogPath -Number 4 | Should -Be (Join-Path (Join-Path $script:Root 'logs') '4.log')
    }

    It 'builds the runtime directory under the root' {
        Get-RunnerRuntimeDirectory | Should -Be (Join-Path $script:Root '.runtime')
    }
}

Describe 'Copy-RunnerRuntime' {
    BeforeEach {
        $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("root-" + [guid]::NewGuid())
        $env:RUNNER_ROOT = $script:Root
        $script:Src = Join-Path ([System.IO.Path]::GetTempPath()) ("src-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path (Join-Path $script:Src 'lib') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:Src 'Supervisor.ps1') -Value '# supervisor'
        Set-Content -LiteralPath (Join-Path $script:Src 'lib/RunnerCommon.psm1') -Value '# rc'
        Set-Content -LiteralPath (Join-Path $script:Src 'lib/WindowsService.psm1') -Value '# ws'
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:Src -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item Env:RUNNER_ROOT -ErrorAction SilentlyContinue
    }

    It 'stages the supervisor and both modules outside the source tree' {
        # A Windows service runs under its own account and cannot rely on reading
        # the operator's profile directory, so everything it needs is copied here.
        Copy-RunnerRuntime -SourceDirectory $script:Src
        $rt = Get-RunnerRuntimeDirectory
        Test-Path -LiteralPath (Join-Path $rt 'Supervisor.ps1')           | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $rt 'lib/RunnerCommon.psm1')    | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $rt 'lib/WindowsService.psm1')  | Should -BeTrue
    }

    It 'stages .env when present' {
        Set-Content -LiteralPath (Join-Path $script:Src '.env') -Value 'GITHUB_OWNER=acme'
        Copy-RunnerRuntime -SourceDirectory $script:Src
        Test-Path -LiteralPath (Join-Path (Get-RunnerRuntimeDirectory) '.env') | Should -BeTrue
    }

    It 'succeeds when .env is absent' {
        { Copy-RunnerRuntime -SourceDirectory $script:Src } | Should -Not -Throw
    }

    It 'overwrites a previously staged copy so edits take effect on re-run' {
        Copy-RunnerRuntime -SourceDirectory $script:Src
        Set-Content -LiteralPath (Join-Path $script:Src 'Supervisor.ps1') -Value '# updated'
        Copy-RunnerRuntime -SourceDirectory $script:Src
        Get-Content -LiteralPath (Join-Path (Get-RunnerRuntimeDirectory) 'Supervisor.ps1') -Raw |
            Should -BeLike '*updated*'
    }

    It 'throws when the source is missing the supervisor' {
        Remove-Item -LiteralPath (Join-Path $script:Src 'Supervisor.ps1')
        { Copy-RunnerRuntime -SourceDirectory $script:Src } | Should -Throw -ExpectedMessage '*Supervisor.ps1*'
    }
}
```

- [ ] **Step 2: Run to verify failure, then implement**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Create `windows/lib/WindowsService.psm1`:

```powershell
#Requires -Version 7.0
<#
.SYNOPSIS
    Windows path, staging, and service-lifecycle helpers for the runner fleet.
.DESCRIPTION
    Kept separate from RunnerCommon.psm1 so the contract port stays a faithful
    mirror of lib/runner-common.sh and can be reviewed against it directly.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-RunnerRoot {
    [CmdletBinding()][OutputType([string])] param()
    if ([string]::IsNullOrWhiteSpace($env:RUNNER_ROOT)) { return 'C:\actions-runners' }
    return $env:RUNNER_ROOT
}

function Get-RunnerDirectory {
    [CmdletBinding()][OutputType([string])]
    param([Parameter(Mandatory)][int]$Number)
    return (Join-Path (Get-RunnerRoot) "runner-$Number")
}

function Get-RunnerServiceName {
    [CmdletBinding()][OutputType([string])]
    param([Parameter(Mandatory)][int]$Number)
    $prefix = if ([string]::IsNullOrWhiteSpace($env:RUNNER_SERVICE_PREFIX)) { 'ghrunner' } else { $env:RUNNER_SERVICE_PREFIX }
    return "$prefix-$Number"
}

function Get-RunnerLogPath {
    [CmdletBinding()][OutputType([string])]
    param([Parameter(Mandatory)][int]$Number)
    return (Join-Path (Join-Path (Get-RunnerRoot) 'logs') "$Number.log")
}

function Get-RunnerRuntimeDirectory {
    [CmdletBinding()][OutputType([string])] param()
    return (Join-Path (Get-RunnerRoot) '.runtime')
}

function Copy-RunnerRuntime {
    <#
    .SYNOPSIS
        Stage everything a service needs outside the source tree.
    .DESCRIPTION
        A Windows service runs under its own account (LocalSystem by default)
        and cannot rely on reading the operator's profile directory - which may
        also be OneDrive-redirected. The macOS backend hit the equivalent problem
        with TCC denying launchd access to ~/Documents. So the supervisor, both
        modules, and .env are copied into <root>\.runtime and the service points
        there.

        Consequence: editing the repo does NOT affect running services. Re-run
        'runners.ps1 up N' to re-stage.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SourceDirectory)

    $supervisor = Join-Path $SourceDirectory 'Supervisor.ps1'
    if (-not (Test-Path -LiteralPath $supervisor)) {
        throw "Supervisor.ps1 not found in $SourceDirectory"
    }

    $rt = Get-RunnerRuntimeDirectory
    New-Item -ItemType Directory -Path (Join-Path $rt 'lib') -Force | Out-Null

    Copy-Item -LiteralPath $supervisor -Destination (Join-Path $rt 'Supervisor.ps1') -Force
    foreach ($m in 'RunnerCommon.psm1', 'WindowsService.psm1') {
        Copy-Item -LiteralPath (Join-Path (Join-Path $SourceDirectory 'lib') $m) `
                  -Destination (Join-Path (Join-Path $rt 'lib') $m) -Force
    }

    $envSrc = Join-Path $SourceDirectory '.env'
    if (Test-Path -LiteralPath $envSrc) {
        $envDst = Join-Path $rt '.env'
        Copy-Item -LiteralPath $envSrc -Destination $envDst -Force
        # Restrict to Administrators and SYSTEM: this file holds the PAT.
        # .NOTES Not unit-testable off-Windows - ACL cmdlets are Windows-only.
        if ($IsWindows) {
            $acl = Get-Acl -LiteralPath $envDst
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($id in 'BUILTIN\Administrators', 'NT AUTHORITY\SYSTEM') {
                $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $id, 'FullControl', 'Allow')
                $acl.AddAccessRule($rule)
            }
            Set-Acl -LiteralPath $envDst -AclObject $acl
        }
    }
}

function Test-Administrator {
    <#
    .SYNOPSIS
        Is this session elevated? New-Service and Remove-Service require it.
    .NOTES
        Not unit-testable off-Windows; returns $false on non-Windows hosts.
    #>
    [CmdletBinding()][OutputType([bool])] param()
    if (-not $IsWindows) { return $false }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Install-RunnerService {
    <#
    .SYNOPSIS
        Create or update runner N's Windows service. Idempotent.
    .DESCRIPTION
        New-Service fails when the service already exists, so an existing service
        is removed and recreated - that is what makes 'up' re-runnable and lets a
        changed supervisor path take effect (Lesson C4).

        The service supervises a long-lived LOOP, not the runner itself, because
        Windows service recovery actions fire on crashes and not on a clean exit,
        and an ephemeral runner exits 0 after each job (Lesson C3).
    .NOTES
        Not unit-testable off-Windows.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Number,
        [Parameter(Mandatory)][string]$SupervisorPath
    )

    $name = Get-RunnerServiceName -Number $Number
    $log = Get-RunnerLogPath -Number $Number
    New-Item -ItemType Directory -Path (Split-Path -Parent $log) -Force | Out-Null

    $pwshPath = (Get-Process -Id $PID).Path
    $binary = '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" -Number {2}' -f $pwshPath, $SupervisorPath, $Number

    if (Get-Service -Name $name -ErrorAction SilentlyContinue) {
        Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
        & sc.exe delete $name | Out-Null
        Start-Sleep -Seconds 1
    }

    & sc.exe create $name binPath= $binary start= auto DisplayName= "GitHub Actions Runner $Number" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "sc.exe create failed for $name with exit code $LASTEXITCODE"
    }
}

function Start-RunnerService {
    <#
    .SYNOPSIS
        Start runner N's service, clearing any durable disable first.
    .DESCRIPTION
        Set-Service -StartupType Automatic undoes a previous durable stop; without
        it a disabled service refuses to start. Tolerates an already-running
        service so 'start' is idempotent (Lesson C4).
    .NOTES
        Not unit-testable off-Windows.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Number)

    $name = Get-RunnerServiceName -Number $Number
    Set-Service -Name $name -StartupType Automatic
    $svc = Get-Service -Name $name
    if ($svc.Status -ne 'Running') {
        Start-Service -Name $name
    }
}

function Stop-RunnerServiceDurably {
    <#
    .SYNOPSIS
        Stop runner N and keep it stopped across a reboot.
    .DESCRIPTION
        Stop-Service alone is NOT durable: a service with StartupType Automatic
        starts again at the next boot. Setting StartupType Disabled is the half
        that persists. Both are required - the exact analogue of launchctl
        bootout-versus-disable on macOS.
    .NOTES
        Not unit-testable off-Windows.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Number)

    $name = Get-RunnerServiceName -Number $Number
    if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { return }
    Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
    Set-Service -Name $name -StartupType Disabled
}

function Remove-RunnerService {
    <#
    .SYNOPSIS
        Delete runner N's service entirely.
    .NOTES
        Not unit-testable off-Windows.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Number)

    $name = Get-RunnerServiceName -Number $Number
    if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { return }
    Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
    & sc.exe delete $name | Out-Null
}

Export-ModuleMember -Function Get-RunnerRoot, Get-RunnerDirectory, Get-RunnerServiceName,
    Get-RunnerLogPath, Get-RunnerRuntimeDirectory, Copy-RunnerRuntime, Test-Administrator,
    Install-RunnerService, Start-RunnerService, Stop-RunnerServiceDurably, Remove-RunnerService
```

- [ ] **Step 3: Run tests, lint, teeth-check**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: 60 tests passing. Then lint. Then teeth-check: remove the `-Force` from `Copy-Item` for the supervisor and confirm the "overwrites a previously staged copy" test fails.

- [ ] **Step 4: Commit**

```bash
git add windows/lib/WindowsService.psm1 tests/pwsh/WindowsService.Tests.ps1 && git commit -m "feat(windows): add path, staging, and service lifecycle helpers"
```

---

## Task 6: `Supervisor.ps1` and `runners.ps1`

**Files:**
- Create: `windows/Supervisor.ps1`
- Create: `windows/runners.ps1`
- Create: `windows/.env.example`
- Create: `tests/pwsh/Supervisor.Tests.ps1`

**Interfaces:**
- `Supervisor.ps1 -Number <int> [-MaxCycles <int>] [-EnvFile <string>]` — the loop. `MaxCycles` bounds iterations for tests; `EnvFile` overrides the credentials file location.
- `runners.ps1 <up|start|stop|down|status|logs> [-Count <int>] [-Number <int>]`.

**The loop must read credentials from `EnvFile` itself (Lesson C1).** A Windows service does not receive the operator's environment. This is the bug that made every macOS runner crash-loop invisibly; do not repeat it.

- [ ] **Step 1: Create the env template**

Create `windows/.env.example`:

```dotenv
# Windows self-hosted runner fleet - copy to .env and fill in.
#
# Read by Supervisor.ps1 itself, NOT passed through the service definition:
# a Windows service runs under its own account and does not inherit the
# operator's environment. 'runners.ps1 up' stages a copy of this file into
# C:\actions-runners\.runtime\.env restricted to Administrators and SYSTEM.
#
# Required
GITHUB_OWNER=my-org
GITHUB_REPO=my-repo          # leave empty for an org-level runner
GITHUB_PAT=ghp_xxxx          # never commit this

# Optional
# RUNNER_LABELS=             # empty derives self-hosted,windows,<arch>.
                             # Setting it REPLACES the derived set, it does not add.
# RUNNER_GROUP=Default
# RUNNER_VERSION=2.332.0     # pinned; bump deliberately
# RUNNER_ROOT=               # defaults to C:\actions-runners
# RUNNER_SERVICE_PREFIX=     # defaults to ghrunner
```

- [ ] **Step 2: Write the supervisor tests**

Create `tests/pwsh/Supervisor.Tests.ps1`:

```powershell
#Requires -Version 7.0
Set-StrictMode -Version Latest

BeforeAll {
    $script:Supervisor = Join-Path $PSScriptRoot '..' '..' 'windows' 'Supervisor.ps1'
    $script:Common = Join-Path $PSScriptRoot '..' '..' 'windows' 'lib' 'RunnerCommon.psm1'
}

Describe 'Read-RunnerEnvFile' {
    BeforeEach {
        Import-Module $script:Common -Force
        $script:Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("env-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Dir -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'parses KEY=VALUE lines' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_OWNER=acme', 'GITHUB_PAT=p1')
        $h = Read-RunnerEnvFile -Path $f
        $h['GITHUB_OWNER'] | Should -Be 'acme'
        $h['GITHUB_PAT']   | Should -Be 'p1'
    }

    It 'ignores comments and blank lines' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('# a comment', '', 'GITHUB_OWNER=acme')
        (Read-RunnerEnvFile -Path $f).Keys.Count | Should -Be 1
    }

    It 'keeps an empty value, which selects an org-level runner' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_REPO=')
        $h = Read-RunnerEnvFile -Path $f
        $h.ContainsKey('GITHUB_REPO') | Should -BeTrue
        $h['GITHUB_REPO'] | Should -Be ''
    }

    It 'tolerates a value containing = signs' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_PAT=abc=def=ghi')
        (Read-RunnerEnvFile -Path $f)['GITHUB_PAT'] | Should -Be 'abc=def=ghi'
    }

    It 'strips surrounding quotes' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_OWNER="acme"')
        (Read-RunnerEnvFile -Path $f)['GITHUB_OWNER'] | Should -Be 'acme'
    }

    It 'returns an empty map when the file is absent' {
        (Read-RunnerEnvFile -Path (Join-Path $script:Dir 'nope')).Keys.Count | Should -Be 0
    }
}
```

`Read-RunnerEnvFile` goes in `RunnerCommon.psm1` (it is contract-adjacent and needs unit tests); the supervisor calls it.

- [ ] **Step 3: Implement `Read-RunnerEnvFile` in `RunnerCommon.psm1`**

```powershell
function Read-RunnerEnvFile {
    <#
    .SYNOPSIS
        Parse a KEY=VALUE credentials file into a hashtable.
    .DESCRIPTION
        The supervisor reads credentials from a file because a Windows service
        does not inherit the operator's environment - the same reason the macOS
        supervisor sources .env rather than relying on launchd.

        Returns an empty hashtable when the file is absent, so a caller can
        decide whether that is fatal.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)

    $result = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $result }

    foreach ($line in (Get-Content -LiteralPath $Path)) {
        $trimmed = $line.Trim()
        if ($trimmed -eq '' -or $trimmed.StartsWith('#')) { continue }

        $idx = $trimmed.IndexOf('=')
        if ($idx -lt 1) { continue }

        $key = $trimmed.Substring(0, $idx).Trim()
        $value = $trimmed.Substring($idx + 1).Trim()
        if ($value.Length -ge 2 -and
            (($value.StartsWith('"') -and $value.EndsWith('"')) -or
             ($value.StartsWith("'") -and $value.EndsWith("'")))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $result[$key] = $value
    }

    return $result
}
```

Add it to the export list.

- [ ] **Step 4: Implement `Supervisor.ps1`**

Create `windows/Supervisor.ps1`:

```powershell
#Requires -Version 7.0
<#
.SYNOPSIS
    Per-runner supervisor loop for the Windows backend.
.DESCRIPTION
    A Windows service keeps ONE of these alive per runner. Each iteration is a
    complete ephemeral registration cycle: clear stale state, clear the
    workspace, register, serve exactly one job, deregister. Failures back off
    exponentially so an expired PAT cannot hammer the GitHub API.

    The loop exists because Windows service recovery actions fire on crashes,
    not on a clean exit - and an ephemeral runner exits 0 after every job, so a
    service supervising the runner directly would stop and never return.

    Credentials come from the staged .env file, NOT from the environment: a
    service runs under its own account and does not inherit the operator's
    environment.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][int]$Number,
    [int]$MaxCycles = 0,
    [string]$EnvFile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'lib' 'RunnerCommon.psm1') -Force
Import-Module (Join-Path $here 'lib' 'WindowsService.psm1') -Force

if ([string]::IsNullOrWhiteSpace($EnvFile)) {
    $EnvFile = Join-Path $here '.env'
}

$settings = Read-RunnerEnvFile -Path $EnvFile
function Get-Setting {
    param([string]$Key, [string]$Default = '')
    if ($settings.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace($settings[$Key])) {
        return $settings[$Key]
    }
    $fromEnv = [Environment]::GetEnvironmentVariable($Key)
    if (-not [string]::IsNullOrWhiteSpace($fromEnv)) { return $fromEnv }
    return $Default
}

$owner = Get-Setting 'GITHUB_OWNER'
$repo  = if ($settings.ContainsKey('GITHUB_REPO')) { $settings['GITHUB_REPO'] } else { '' }
$pat   = Get-Setting 'GITHUB_PAT'

$runnerHome = Get-RunnerDirectory -Number $Number
$workDir    = Join-Path $runnerHome '_work'

Assert-RunnerEnvironment -Owner $owner -Repo $repo -Pat $pat -RunnerHome $runnerHome

$endpoint = Resolve-RunnerEndpoint -Owner $owner -Repo $repo
$labels   = Get-Setting 'RUNNER_LABELS' (Get-DefaultRunnerLabels -Architecture $env:PROCESSOR_ARCHITECTURE)
$group    = Get-Setting 'RUNNER_GROUP' 'Default'
$name     = Get-Setting 'RUNNER_NAME' ("runner-$env:COMPUTERNAME-$Number")

$cycles = 0
$failures = 0
$registered = $false

while ($true) {
    Clear-StaleRunnerState -RunnerHome $runnerHome -TokenApiBase $endpoint.TokenApiBase -Pat $pat
    Clear-RunnerWorkspace -WorkDirectory $workDir

    $ok = $false
    try {
        $token = Get-RunnerToken -TokenApiBase $endpoint.TokenApiBase -Pat $pat -Kind 'registration'
        Register-RunnerEphemeral -RunnerHome $runnerHome -RegistrationUrl $endpoint.RegistrationUrl `
            -Token $token -Name $name -Labels $labels -Group $group -WorkDirectory $workDir
        $ok = $true
    }
    catch {
        Write-Warning "[runner] Registration failed: $($_.Exception.Message)"
    }

    if ($ok) {
        $registered = $true
        $failures = 0
        Write-Host '[runner] Starting.'
        # run.cmd serves exactly one job because the runner is --ephemeral.
        # A non-zero exit is normal - GitHub tearing the runner down counts.
        Push-Location -LiteralPath $runnerHome
        try { & (Join-Path $runnerHome 'run.cmd') } catch { Write-Warning "[runner] run.cmd: $($_.Exception.Message)" }
        finally { Pop-Location }

        Unregister-Runner -RunnerHome $runnerHome -TokenApiBase $endpoint.TokenApiBase -Pat $pat
        $registered = $false
    }
    else {
        $failures++
        Invoke-RunnerBackoff -Attempt $failures
    }

    $cycles++
    if ($MaxCycles -gt 0 -and $cycles -ge $MaxCycles) { break }
}

if ($registered) {
    Unregister-Runner -RunnerHome $runnerHome -TokenApiBase $endpoint.TokenApiBase -Pat $pat
}
Write-Host "[runner] Supervisor for runner $Number exiting after $cycles cycle(s)."
```

- [ ] **Step 5: Implement `runners.ps1`**

Create `windows/runners.ps1`:

```powershell
#Requires -Version 7.0
<#
.SYNOPSIS
    Manage a fleet of native Windows GitHub Actions runners.
.DESCRIPTION
    .\runners.ps1 up -Count N    provision, install, and start N runners (declarative)
    .\runners.ps1 start          start all provisioned runners
    .\runners.ps1 stop           stop now AND stay stopped across reboot
    .\runners.ps1 down           deregister, then remove services and directories
    .\runners.ps1 status         show per-runner state
    .\runners.ps1 logs -Number N tail runner N's log

    'up' and 'down' create and delete Windows services and therefore require an
    elevated (Administrator) session.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('up', 'start', 'stop', 'down', 'status', 'logs')]
    [string]$Command,

    [int]$Count = 0,
    [int]$Number = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSCommandPath
Import-Module (Join-Path $here 'lib' 'RunnerCommon.psm1') -Force
Import-Module (Join-Path $here 'lib' 'WindowsService.psm1') -Force

$settings = Read-RunnerEnvFile -Path (Join-Path $here '.env')
foreach ($k in $settings.Keys) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($k))) {
        Set-Item -Path "Env:$k" -Value $settings[$k]
    }
}

function Assert-Elevated {
    if (-not (Test-Administrator)) {
        throw 'This command creates or deletes Windows services and must be run from an elevated (Administrator) PowerShell session.'
    }
}

function Get-ProvisionedNumbers {
    $root = Get-RunnerRoot
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    Get-ChildItem -LiteralPath $root -Directory -Filter 'runner-*' -ErrorAction SilentlyContinue |
        ForEach-Object { [int]($_.Name -replace '^runner-', '') } |
        Where-Object { $_ -gt 0 } |
        Sort-Object
}

function Install-RunnerDistribution {
    param([Parameter(Mandatory)][int]$RunnerNumber)

    $dir = Get-RunnerDirectory -Number $RunnerNumber
    if (Test-Path -LiteralPath (Join-Path $dir 'config.cmd')) {
        Write-Host "[runners] runner-$RunnerNumber already provisioned."
        return
    }

    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $version = if ([string]::IsNullOrWhiteSpace($env:RUNNER_VERSION)) { '2.332.0' } else { $env:RUNNER_VERSION }
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'x64' }
    $url = "https://github.com/actions/runner/releases/download/v$version/actions-runner-win-$arch-$version.zip"
    $zip = Join-Path $dir 'runner.zip'

    Write-Host "[runners] Downloading runner $version for runner-$RunnerNumber."
    try {
        Invoke-WebRequest -Uri $url -OutFile $zip
        Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force
    }
    catch {
        # Discard a partial install so the idempotency check above cannot later
        # report a broken directory as "already provisioned".
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Failed to provision runner-$RunnerNumber from $url : $($_.Exception.Message)"
    }
    finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path -LiteralPath (Join-Path $dir 'config.cmd'))) {
        Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        throw "Extraction did not produce config.cmd in $dir"
    }
}

function Remove-OneRunner {
    param([Parameter(Mandatory)][int]$RunnerNumber)

    # Deregister BEFORE deleting local state: config.cmd remove needs .runner
    # and .credentials*, and removing the directory first leaves an orphan in
    # GitHub recoverable only through the web UI.
    $dir = Get-RunnerDirectory -Number $RunnerNumber
    if ((Test-Path -LiteralPath (Join-Path $dir '.runner')) -and
        -not [string]::IsNullOrWhiteSpace($env:GITHUB_OWNER) -and
        -not [string]::IsNullOrWhiteSpace($env:GITHUB_PAT)) {
        $repo = if ($null -eq $env:GITHUB_REPO) { '' } else { $env:GITHUB_REPO }
        $endpoint = Resolve-RunnerEndpoint -Owner $env:GITHUB_OWNER -Repo $repo
        Unregister-Runner -RunnerHome $dir -TokenApiBase $endpoint.TokenApiBase -Pat $env:GITHUB_PAT
    }
    elseif (Test-Path -LiteralPath (Join-Path $dir '.runner')) {
        Write-Warning "No credentials available; runner-$RunnerNumber may remain registered in GitHub."
    }

    Remove-RunnerService -Number $RunnerNumber
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "[runners] Removed runner-$RunnerNumber."
}

switch ($Command) {
    'up' {
        if ($Count -lt 1) { throw "'up' requires -Count with a positive integer." }
        Assert-Elevated

        # Stage the runtime outside the repo: a service runs under its own
        # account and cannot rely on reading the operator's profile directory.
        Copy-RunnerRuntime -SourceDirectory $here
        $supervisor = Join-Path (Get-RunnerRuntimeDirectory) 'Supervisor.ps1'

        foreach ($n in (Get-ProvisionedNumbers)) {
            if ($n -gt $Count) { Remove-OneRunner -RunnerNumber $n }
        }

        $failed = 0
        for ($n = 1; $n -le $Count; $n++) {
            try {
                Install-RunnerDistribution -RunnerNumber $n
                Install-RunnerService -Number $n -SupervisorPath $supervisor
                Start-RunnerService -Number $n
                Write-Host "[runners] runner-$n started ($(Get-RunnerServiceName -Number $n))."
            }
            catch {
                Write-Warning "[runners] runner-$n failed to start: $($_.Exception.Message)"
                $failed++
            }
        }

        if ($failed -gt 0) { throw "[runners] $failed of $Count runner(s) failed to start." }
        Write-Host "[runners] $Count runner(s) up."
    }

    'start' {
        $numbers = Get-ProvisionedNumbers
        if ($numbers.Count -eq 0) { Write-Host '[runners] No runners provisioned.'; break }
        $failed = 0
        foreach ($n in $numbers) {
            try { Start-RunnerService -Number $n; Write-Host "[runners] runner-$n started." }
            catch { Write-Warning "[runners] runner-$n failed: $($_.Exception.Message)"; $failed++ }
        }
        if ($failed -gt 0) { throw "[runners] $failed runner(s) failed to start." }
    }

    'stop' {
        $numbers = Get-ProvisionedNumbers
        if ($numbers.Count -eq 0) { Write-Host '[runners] No runners to stop.'; break }
        foreach ($n in $numbers) {
            Stop-RunnerServiceDurably -Number $n
            Write-Host "[runners] runner-$n stopped and disabled across reboot."
        }
    }

    'down' {
        Assert-Elevated
        $numbers = Get-ProvisionedNumbers
        if ($numbers.Count -eq 0) { Write-Host '[runners] Nothing to tear down.'; break }
        foreach ($n in $numbers) { Remove-OneRunner -RunnerNumber $n }
        Remove-Item -LiteralPath (Get-RunnerRuntimeDirectory) -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host '[runners] Fleet removed.'
    }

    'status' {
        $numbers = Get-ProvisionedNumbers
        if ($numbers.Count -eq 0) { Write-Host '[runners] No runners provisioned.'; break }
        $numbers | ForEach-Object {
            $name = Get-RunnerServiceName -Number $_
            $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
            [pscustomobject]@{
                Runner    = "runner-$_"
                Service   = $name
                Status    = if ($svc) { $svc.Status } else { 'not installed' }
                StartType = if ($svc) { $svc.StartType } else { '-' }
            }
        } | Format-Table -AutoSize
    }

    'logs' {
        if ($Number -lt 1) { throw "'logs' requires -Number with a positive integer." }
        $log = Get-RunnerLogPath -Number $Number
        if (-not (Test-Path -LiteralPath $log)) { throw "No log at $log" }
        Get-Content -LiteralPath $log -Wait -Tail 50
    }
}
```

- [ ] **Step 6: Run tests, lint, teeth-check, commit**

```bash
PWSH="$SCRATCH/pwsh/pwsh" tests/pwsh/run-pwsh-tests.sh
```

Expected: 66 tests passing. Then:

```bash
"$SCRATCH/pwsh/pwsh" -NoProfile -Command "Invoke-ScriptAnalyzer -Path windows/ -Recurse -Severity Warning,Error | Format-Table -AutoSize"
```

Both scripts must also parse:

```bash
"$SCRATCH/pwsh/pwsh" -NoProfile -Command "foreach (\$f in 'windows/Supervisor.ps1','windows/runners.ps1') { \$null = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path \$f), [ref]\$null, [ref]\$errs); if (\$errs) { throw \"\$f : \$(\$errs[0].Message)\" } ; \"\$f parses OK\" }"
```

Teeth-check `Read-RunnerEnvFile`: make it split on `=` with `Split('=')` instead of `IndexOf`, and confirm the "tolerates a value containing = signs" test fails.

```bash
git add windows/ tests/pwsh/ && git commit -m "feat(windows): add supervisor loop and runners CLI"
```

---

## Task 7: Operator verification checklist, README, and CI

**Files:**
- Create: `windows/VERIFY.md`
- Modify: `README.md`
- Modify: `.github/workflows/tests.yml`

**This task ships no runtime code.** Its deliverable is an honest account of what has not been verified, in a form the operator can execute.

- [ ] **Step 1: Write the verification checklist**

Create `windows/VERIFY.md`:

```markdown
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
      `self-hosted`, `Windows`, and the host architecture.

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
```

- [ ] **Step 2: Update the README**

Change the Windows row of the platform table to:

```
| **Windows** | Native processes as Windows services | ⚠️ Implemented, integration unverified |
```

And add a Windows section mirroring the macOS one, with a prominent note that no Windows integration has been exercised and pointing at `windows/VERIFY.md`. Include the command table (`up -Count N`, `start`, `stop`, `down`, `status`, `logs -Number N`), the elevation requirement, the paths (`C:\actions-runners\runner-<n>`, `.runtime`, `logs`), and the same two caveats the macOS section carries — shared machine, and re-run `up` after editing since the runtime is staged.

- [ ] **Step 3: Add CI jobs**

In `.github/workflows/tests.yml`, add two jobs. The `pwsh-unit` job runs the Pester suite on ubuntu (it is cross-platform by design), and `windows-unit` runs it on `windows-latest` — which is the only place the Windows-specific branches can even be parsed on the real platform.

```yaml
  pwsh-unit:
    name: PowerShell unit tests (cross-platform)
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: Install Pester and PSScriptAnalyzer
        shell: pwsh
        run: |
          $ProgressPreference = 'SilentlyContinue'
          Install-Module Pester -MinimumVersion 6.0.0 -Scope CurrentUser -Force -SkipPublisherCheck
          Install-Module PSScriptAnalyzer -Scope CurrentUser -Force
      - name: Run Pester
        shell: pwsh
        run: |
          Import-Module Pester -MinimumVersion 6.0.0
          $c = New-PesterConfiguration
          $c.Run.Path = 'tests/pwsh'
          $c.Run.Exit = $true
          $c.Should.ErrorAction = 'Stop'
          $c.Output.Verbosity = 'Detailed'
          Invoke-Pester -Configuration $c
      - name: Lint
        shell: pwsh
        run: |
          $f = Invoke-ScriptAnalyzer -Path windows/ -Recurse -Severity Warning,Error
          if ($f) { $f | Format-Table -AutoSize | Out-String | Write-Host; throw "PSScriptAnalyzer found $($f.Count) issue(s)" }
          'clean'

  windows-unit:
    name: PowerShell unit tests (windows-latest)
    runs-on: windows-latest
    steps:
      - uses: actions/checkout@v4
      - name: Install Pester
        shell: pwsh
        run: |
          $ProgressPreference = 'SilentlyContinue'
          Install-Module Pester -MinimumVersion 6.0.0 -Scope CurrentUser -Force -SkipPublisherCheck
      - name: Run Pester
        shell: pwsh
        run: |
          Import-Module Pester -MinimumVersion 6.0.0
          $c = New-PesterConfiguration
          $c.Run.Path = 'tests/pwsh'
          $c.Run.Exit = $true
          $c.Should.ErrorAction = 'Stop'
          Invoke-Pester -Configuration $c
```

Note this is real coverage the development Mac cannot provide: `windows-latest` exercises the `$IsWindows` branches and the Windows path semantics. It still does **not** create services, so the integration gap remains.

- [ ] **Step 4: Verify the workflow parses and commit**

```bash
ruby -ryaml -e 'd=YAML.load_file(".github/workflows/tests.yml"); puts "jobs: #{d["jobs"].keys.join(", ")}"'
```

```bash
git add windows/VERIFY.md README.md .github/workflows/tests.yml && git commit -m "docs(windows): add first-run verification checklist, README, and CI jobs"
```

---

## Self-Review Notes

**Contract coverage.** All ten `rc_*` functions have a PowerShell counterpart with tests: `rc_require_env`→Task 1, `rc_derive_urls`→Task 1, `rc_fetch_token`→Task 2, `rc_default_labels`/`rc__rm_config_files`/`rc_deregister`/`rc_clear_stale_config`→Task 3, `rc_wipe_workspace`/`rc_backoff`/`rc_configure`→Task 4. The mapping table in §"Contract mapping" is the artefact tying the two implementations together and must be updated whenever either side changes.

**Every bug from plans 1 and 2 is pre-empted, not left to be rediscovered:** the `.credentials*` glob (plan 1's wrong filename), the clamped backoff exponent (plan 1's overflow), single-path deregistration (plan 1's duplication), deregister-before-delete (plan 2's orphan bug), staged runtime (plan 2's TCC bug), credentials read from a file rather than the service definition (plan 2's environment bug), and idempotent `up` (plan 2's bootstrap-exit-5 bug).

**Deliberate deviations from the bash contract**, each because PowerShell offers something better: `Resolve-RunnerEndpoint` returns an object instead of setting globals; failures throw instead of returning codes; `Get-DefaultRunnerLabels` and `Invoke-RunnerBackoff` take the architecture and the sleep action as parameters so every branch is testable off-Windows.

**The known gap, stated plainly.** No Windows service is ever created, started, or stopped by any test in this plan, on any host. `windows/VERIFY.md` exists because that gap is not closable here, and pretending otherwise would be the worst outcome. Based on plan 2's record, the operator should expect to find real defects on first run.
