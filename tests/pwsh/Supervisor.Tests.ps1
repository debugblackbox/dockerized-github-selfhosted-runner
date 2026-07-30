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
