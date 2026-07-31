#Requires -Version 7.3
<#
.SYNOPSIS
    Windows path, staging, and scheduled-task supervision helpers for the
    runner fleet.
.DESCRIPTION
    Kept separate from RunnerCommon.psm1 so the contract port stays a faithful
    mirror of lib/runner-common.sh and can be reviewed against it directly.

    Supervision is done via Scheduled Tasks, NOT Windows services. A pwsh.exe
    process cannot be a Windows service: SCM starts the ImagePath process and
    waits for it to call StartServiceCtrlDispatcher and report SERVICE_RUNNING
    within ServicesPipeTimeout (~30s), which pwsh.exe never does - every start
    would fail with error 1053, and Stop-Service would have no control handler
    to talk to. A scheduled task has no such contract, runs as SYSTEM so the
    ACL-protected .env stays readable, and restarts the supervisor if it dies.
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

function Get-RunnerTaskName {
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
        Stage everything the scheduled task needs outside the source tree.
    .DESCRIPTION
        The task runs as SYSTEM and cannot rely on reading the operator's
        profile directory - which may also be OneDrive-redirected. The macOS
        backend hit the equivalent problem with TCC denying launchd access to
        ~/Documents. So the supervisor, both modules, and .env are copied into
        <root>\.runtime and the task points there.

        Consequence: editing the repo does NOT affect running tasks. Re-run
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
    foreach ($m in 'RunnerCommon.psm1', 'WindowsSupervision.psm1') {
        Copy-Item -LiteralPath (Join-Path (Join-Path $SourceDirectory 'lib') $m) `
                  -Destination (Join-Path (Join-Path $rt 'lib') $m) -Force
    }

    $envSrc = Join-Path $SourceDirectory '.env'
    if (Test-Path -LiteralPath $envSrc) {
        $envDst = Join-Path $rt '.env'
        Copy-Item -LiteralPath $envSrc -Destination $envDst -Force
        # Restrict to Administrators and SYSTEM: this file holds the PAT.
        # Well-known SIDs are used instead of the English account names
        # 'BUILTIN\Administrators' / 'NT AUTHORITY\SYSTEM', which fail to
        # translate on a localized Windows and would abort 'up' from inside
        # Set-Acl.
        # .NOTES Not unit-testable off-Windows - ACL cmdlets are Windows-only.
        if ($IsWindows) {
            $acl = Get-Acl -LiteralPath $envDst
            $acl.SetAccessRuleProtection($true, $false)
            $sidTypes = [Security.Principal.WellKnownSidType]::BuiltinAdministratorsSid,
                        [Security.Principal.WellKnownSidType]::LocalSystemSid
            foreach ($sidType in $sidTypes) {
                $sid = [Security.Principal.SecurityIdentifier]::new($sidType, $null)
                $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $sid, 'FullControl', 'Allow')
                $acl.AddAccessRule($rule)
            }
            Set-Acl -LiteralPath $envDst -AclObject $acl
        }
    }
}

function Test-Administrator {
    <#
    .SYNOPSIS
        Is this session elevated? Registering and unregistering scheduled
        tasks under SYSTEM requires it.
    .NOTES
        Not unit-testable off-Windows; returns $false on non-Windows hosts.
    #>
    [CmdletBinding()][OutputType([bool])] param()
    if (-not $IsWindows) { return $false }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Install-RunnerTask {
    <#
    .SYNOPSIS
        Create or replace runner N's scheduled task. Idempotent.
    .DESCRIPTION
        A scheduled task, not a Windows service: SCM requires the started process
        to call StartServiceCtrlDispatcher and report SERVICE_RUNNING within
        ServicesPipeTimeout, which pwsh.exe never does - every start would fail
        with error 1053. A scheduled task has no such contract, runs as SYSTEM so
        the ACL-protected .env stays readable, and restarts the supervisor if it
        dies.

        Registered with -Force so re-running 'up' replaces an existing task
        rather than failing, and so a changed supervisor path takes effect.
    .NOTES
        Not unit-testable off-Windows: ScheduledTasks cmdlets are Windows-only.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Number,
        [Parameter(Mandatory)][string]$SupervisorPath
    )

    $name = Get-RunnerTaskName -Number $Number
    $log = Get-RunnerLogPath -Number $Number
    New-Item -ItemType Directory -Path (Split-Path -Parent $log) -Force | Out-Null

    $pwshPath = Join-Path $PSHOME 'pwsh.exe'
    $argument = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Number {1}' -f $SupervisorPath, $Number

    $action = New-ScheduledTaskAction -Execute $pwshPath -Argument $argument
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet `
        -MultipleInstances IgnoreNew `
        -RestartCount 999 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable

    Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null
}

function Start-RunnerTask {
    <#
    .SYNOPSIS
        Enable and start runner N's task. Tolerates an already-running task.
    .DESCRIPTION
        Enable-ScheduledTask first: a task left disabled by a durable stop
        refuses to start otherwise. Starting an already-running task is a no-op
        under -MultipleInstances IgnoreNew, which is what makes 'up' re-runnable.
    .NOTES
        Not unit-testable off-Windows.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called non-interactively by the runners CLI to bring a declared fleet state up; ShouldProcess/-Confirm prompts would block unattended automation and are not part of this backend contract.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Number)

    $name = Get-RunnerTaskName -Number $Number
    Enable-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue | Out-Null
    Start-ScheduledTask -TaskName $name
}

function Stop-RunnerTaskDurably {
    <#
    .SYNOPSIS
        Stop runner N and keep it stopped across a reboot.
    .DESCRIPTION
        Stop-ScheduledTask alone is NOT durable - the AtStartup trigger fires
        again at next boot. Disable-ScheduledTask is the half that persists.
        Both are required, exactly as launchctl needs bootout AND disable.
    .NOTES
        Not unit-testable off-Windows.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called non-interactively by the runners CLI to bring a declared fleet state down durably; ShouldProcess/-Confirm prompts would block unattended automation and are not part of this backend contract.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Number)

    $name = Get-RunnerTaskName -Number $Number
    if (-not (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)) { return }
    Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    Disable-ScheduledTask -TaskName $name | Out-Null
}

function Remove-RunnerTask {
    <#
    .SYNOPSIS
        Delete runner N's scheduled task entirely.
    .NOTES
        Not unit-testable off-Windows.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called non-interactively by the runners CLI to tear down a declared fleet member; ShouldProcess/-Confirm prompts would block unattended automation and are not part of this backend contract.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$Number)

    $name = Get-RunnerTaskName -Number $Number
    if (-not (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)) { return }
    Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $name -Confirm:$false
}

Export-ModuleMember -Function Get-RunnerRoot, Get-RunnerDirectory, Get-RunnerTaskName,
    Get-RunnerLogPath, Get-RunnerRuntimeDirectory, Copy-RunnerRuntime, Test-Administrator,
    Install-RunnerTask, Start-RunnerTask, Stop-RunnerTaskDurably, Remove-RunnerTask
