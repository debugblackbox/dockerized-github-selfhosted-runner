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
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingWriteHost', '',
    Justification = 'Write-Host is appropriate for operational logging when supervising a service loop.')]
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
