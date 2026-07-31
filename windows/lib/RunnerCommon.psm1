#Requires -Version 7.3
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSReviewUnusedParameter', 'Repo',
        Justification = 'Repo must be present as a key per the contract (GITHUB_REPO may be empty for an org-level runner); its presence, not its content, is what this function enforces.')]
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

    if (-not $response) {
        throw "GitHub returned no usable $Kind token."
    }

    $token = $response.token

    if ([string]::IsNullOrWhiteSpace($token)) {
        throw "GitHub returned no usable $Kind token."
    }

    return $token
}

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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseSingularNouns', '',
        Justification = 'Labels is plural because the function returns a comma-separated label string, which represents multiple labels. The name matches the content.')]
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'This is a cleanup function that never throws and is called non-interactively. ShouldProcess would break the no-throw contract and make cleanup error-prone.')]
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingWriteHost', '',
        Justification = 'Write-Host is appropriate for operational logging when starting up a service.')]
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

function Clear-RunnerWorkspace {
    <#
    .SYNOPSIS
        Clear the runner work directory, preserving the action and tool caches.
    .DESCRIPTION
        _actions (downloaded action repos) and _tool (the tool cache) live inside
        the work directory but must survive: ephemeral runners restart after every
        job, so deleting them makes every job re-download its actions and
        re-install its toolchains.

        Refuses an empty path, a relative path, a filesystem root, or anything
        containing '..'. This function deletes recursively, so the guard is
        the important part. The rootedness check is the PowerShell analogue of
        the bash guard's '/*/*' clause in rc_wipe_workspace: a relative path
        would resolve against whatever the current directory happens to be at
        the time, which is not a promise this function can make.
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
    if (-not [System.IO.Path]::IsPathRooted($WorkDirectory)) {
        throw "Refusing to clear a relative workspace path: $WorkDirectory"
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingWriteHost', '',
        Justification = 'Write-Host is appropriate for operational logging when starting up a service.')]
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSAvoidUsingWriteHost', '',
        Justification = 'Write-Host is appropriate for operational logging when starting up a service.')]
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

function Read-RunnerEnvFile {
    <#
    .SYNOPSIS
        Parse a KEY=VALUE credentials file into a hashtable.
    .DESCRIPTION
        The supervisor reads credentials from a file because a Windows service
        does not inherit the operator's environment - the same reason the macOS
        supervisor sources .env rather than relying on launchd.

        A trailing ' # comment' is stripped from an unquoted value, mirroring
        what 'set -a; . .env' does in bash: a '#' preceded by whitespace ends
        the value. A quoted value keeps everything between the quotes verbatim
        - including a '#' - because the quotes already delimit it explicitly.
        This runs BEFORE surrounding quotes are stripped, since stripping the
        quotes first would make a quoted value indistinguishable from an
        unquoted one.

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

        $isQuoted = $value.Length -ge 2 -and
            (($value.StartsWith('"') -and $value.EndsWith('"')) -or
             ($value.StartsWith("'") -and $value.EndsWith("'")))

        if (-not $isQuoted) {
            $hashIdx = -1
            for ($i = 1; $i -lt $value.Length; $i++) {
                if ($value[$i] -eq '#' -and [char]::IsWhiteSpace($value[$i - 1])) {
                    $hashIdx = $i
                    break
                }
            }
            if ($hashIdx -ge 0) {
                $value = $value.Substring(0, $hashIdx).TrimEnd()
            }
        }

        if ($isQuoted) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $result[$key] = $value
    }

    return $result
}

function Import-RunnerEnvironment {
    <#
    .SYNOPSIS
        Read a .env file and export any keys not already set into the process
        environment.
    .DESCRIPTION
        Extracted so both runners.ps1 and Supervisor.ps1 share one exporter
        instead of each keeping its own copy of the loop. Supervisor.ps1 used
        to read .env into a local hashtable and hand-pick only the
        GITHUB_*/RUNNER_LABELS/RUNNER_GROUP/RUNNER_NAME keys out of it, so
        RUNNER_ROOT (and any future RUNNER_* the modules read) never reached
        the process environment - the supervisor then looked for its runner
        under the hardcoded default root instead of the operator's configured
        one.

        An existing environment variable is never overwritten: an operator's
        explicit environment takes precedence over the file, matching
        runners.ps1's existing behaviour.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Path)

    $settings = Read-RunnerEnvFile -Path $Path
    foreach ($k in $settings.Keys) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($k))) {
            Set-Item -Path "Env:$k" -Value $settings[$k]
        }
    }
    return $settings
}

Export-ModuleMember -Function Assert-RunnerEnvironment, Resolve-RunnerEndpoint, Get-RunnerToken,
    Invoke-RunnerConfigCommand, Get-DefaultRunnerLabels, Remove-RunnerStateFile,
    Unregister-Runner, Clear-StaleRunnerState, Clear-RunnerWorkspace, Invoke-RunnerBackoff,
    Register-RunnerEphemeral, Read-RunnerEnvFile, Import-RunnerEnvironment
