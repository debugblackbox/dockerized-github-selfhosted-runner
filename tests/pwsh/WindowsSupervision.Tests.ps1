#Requires -Version 7.3
Set-StrictMode -Version Latest

BeforeAll {
    $script:ModulePath = Join-Path $PSScriptRoot '..' '..' 'windows' 'lib' 'WindowsSupervision.psm1'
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

    It 'builds a task name from the prefix' {
        Get-RunnerTaskName -Number 2 | Should -Be 'ghrunner-test-2'
    }

    It 'falls back to the ghrunner prefix' {
        Remove-Item Env:RUNNER_SERVICE_PREFIX
        Get-RunnerTaskName -Number 2 | Should -Be 'ghrunner-2'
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
        Set-Content -LiteralPath (Join-Path $script:Src 'lib/WindowsSupervision.psm1') -Value '# ws'
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:Src -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item Env:RUNNER_ROOT -ErrorAction SilentlyContinue
    }

    It 'stages the supervisor and both modules outside the source tree' {
        # A scheduled task runs under its own account and cannot rely on reading
        # the operator's profile directory, so everything it needs is copied here.
        Copy-RunnerRuntime -SourceDirectory $script:Src
        $rt = Get-RunnerRuntimeDirectory
        Test-Path -LiteralPath (Join-Path $rt 'Supervisor.ps1')             | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $rt 'lib/RunnerCommon.psm1')      | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $rt 'lib/WindowsSupervision.psm1') | Should -BeTrue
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
