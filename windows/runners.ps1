#Requires -Version 7.3
<#
.SYNOPSIS
    Manage a fleet of native Windows GitHub Actions runners.
.DESCRIPTION
    .\runners.ps1 up -Count N    provision, install, and start N runners (declarative)
    .\runners.ps1 start          start all provisioned runners
    .\runners.ps1 stop           stop now AND stay stopped across reboot
    .\runners.ps1 down           deregister, then remove scheduled tasks and directories
    .\runners.ps1 status         show per-runner state
    .\runners.ps1 logs -Number N tail runner N's log

    'up' and 'down' create and delete scheduled tasks and therefore require an
    elevated (Administrator) session.
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSAvoidUsingWriteHost', '',
    Justification = 'This is an interactive operator CLI; Write-Host is the correct way to print fleet status to the console.')]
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
Import-Module (Join-Path $here 'lib' 'WindowsSupervision.psm1') -Force

Import-RunnerEnvironment -Path (Join-Path $here '.env') | Out-Null

function Assert-Elevated {
    if (-not (Test-Administrator)) {
        throw 'This command creates or deletes scheduled tasks and must be run from an elevated (Administrator) PowerShell session.'
    }
}

function Get-ProvisionedNumbers {
    <#
    .SYNOPSIS
        The set of already-provisioned runner numbers, always as an array.
    .DESCRIPTION
        Ends in a pipeline, which PowerShell unrolls: a single match becomes a
        bare [int], and zero matches become $null. Either shape throws on
        .Count under Set-StrictMode -Version Latest, which breaks
        status/start/stop/down for exactly one runner - the first thing
        VERIFY.md tells the operator to try after 'up -Count 1'.

        Wrapping the pipeline in @(...) is NOT sufficient by itself: an array
        written to a function's output stream is enumerated one element at a
        time, so the caller's assignment re-collects it as a bare scalar for
        one element, or as $null for zero - exactly the same collapse, just
        moved one level up. The unary comma operator (',$numbers') is what
        actually prevents that enumeration and lets an array of any size,
        including zero or one, survive the function-return boundary intact.

        Filtering with -match '^runner-\d+$' before the [int] cast means a
        stray non-numeric 'runner-foo' directory is skipped rather than
        throwing and taking down every command that calls this.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseSingularNouns', '',
        Justification = 'Numbers is plural because the function returns the set of provisioned runner numbers, not a single value. The name matches the content.')]
    param()

    $root = Get-RunnerRoot
    if (-not (Test-Path -LiteralPath $root)) { return , @() }

    $numbers = @(
        Get-ChildItem -LiteralPath $root -Directory -Filter 'runner-*' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^runner-\d+$' } |
            ForEach-Object { [int]($_.Name -replace '^runner-', '') } |
            Where-Object { $_ -gt 0 } |
            Sort-Object
    )
    return , $numbers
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called non-interactively by the runners CLI to bring a declared fleet state down; ShouldProcess/-Confirm prompts would block unattended automation and are not part of this backend contract.')]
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

    Remove-RunnerTask -Number $RunnerNumber
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "[runners] Removed runner-$RunnerNumber."
}

switch ($Command) {
    'up' {
        if ($Count -lt 1) { throw "'up' requires -Count with a positive integer." }
        Assert-Elevated

        # Stage the runtime outside the repo: the task runs under its own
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
                Install-RunnerTask -Number $n -SupervisorPath $supervisor
                Start-RunnerTask -Number $n
                Write-Host "[runners] runner-$n started ($(Get-RunnerTaskName -Number $n))."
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
            try { Start-RunnerTask -Number $n; Write-Host "[runners] runner-$n started." }
            catch { Write-Warning "[runners] runner-$n failed: $($_.Exception.Message)"; $failed++ }
        }
        if ($failed -gt 0) { throw "[runners] $failed runner(s) failed to start." }
    }

    'stop' {
        $numbers = Get-ProvisionedNumbers
        if ($numbers.Count -eq 0) { Write-Host '[runners] No runners to stop.'; break }
        foreach ($n in $numbers) {
            Stop-RunnerTaskDurably -Number $n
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
        # Get-ScheduledTask/-TaskInfo are Windows-only cmdlets from the
        # ScheduledTasks module, which does not exist off-Windows at all -
        # every row is wrapped so a missing module or a missing task
        # degrades to the 'not installed' fallback instead of throwing and
        # taking down every other runner's row with it.
        $numbers = Get-ProvisionedNumbers
        if ($numbers.Count -eq 0) { Write-Host '[runners] No runners provisioned.'; break }
        $numbers | ForEach-Object {
            $name = Get-RunnerTaskName -Number $_
            $state = 'not installed'
            $enabled = '-'
            $lastResult = '-'
            try {
                $task = Get-ScheduledTask -TaskName $name -ErrorAction Stop
                $state = $task.State
                $enabled = if ($task.State -eq 'Disabled') { 'No' } else { 'Yes' }
                $info = Get-ScheduledTaskInfo -TaskName $name -ErrorAction SilentlyContinue
                if ($info) { $lastResult = $info.LastTaskResult }
            }
            catch {
                # Task not found, or ScheduledTasks unavailable entirely.
                $state = 'not installed'
                $enabled = '-'
                $lastResult = '-'
            }
            [pscustomobject]@{
                Runner     = "runner-$_"
                Task       = $name
                State      = $state
                Enabled    = $enabled
                LastResult = $lastResult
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
