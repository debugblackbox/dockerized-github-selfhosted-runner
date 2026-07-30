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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called non-interactively by the runners CLI to bring a declared fleet state up; ShouldProcess/-Confirm prompts would block unattended automation and are not part of this backend contract.')]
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called non-interactively by the runners CLI to bring a declared fleet state down durably; ShouldProcess/-Confirm prompts would block unattended automation and are not part of this backend contract.')]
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
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Called non-interactively by the runners CLI to tear down a declared fleet member; ShouldProcess/-Confirm prompts would block unattended automation and are not part of this backend contract.')]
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
