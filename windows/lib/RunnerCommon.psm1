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

Export-ModuleMember -Function Assert-RunnerEnvironment, Resolve-RunnerEndpoint, Get-RunnerToken,
    Invoke-RunnerConfigCommand, Get-DefaultRunnerLabels, Remove-RunnerStateFile,
    Unregister-Runner, Clear-StaleRunnerState
