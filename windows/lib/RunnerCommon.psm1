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

Export-ModuleMember -Function Assert-RunnerEnvironment, Resolve-RunnerEndpoint
