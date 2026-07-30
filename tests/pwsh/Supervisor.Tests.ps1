#Requires -Version 7.3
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

    It 'strips a trailing comment' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_PAT=ghp_abc          # never commit this')
        (Read-RunnerEnvFile -Path $f)['GITHUB_PAT'] | Should -Be 'ghp_abc'
    }

    It 'keeps a hash that is part of the value' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_PAT=abc#def')
        (Read-RunnerEnvFile -Path $f)['GITHUB_PAT'] | Should -Be 'abc#def'
    }

    It 'keeps a hash inside a quoted value' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_PAT="abc # def"')
        (Read-RunnerEnvFile -Path $f)['GITHUB_PAT'] | Should -Be 'abc # def'
    }

    It 'parses the shipped .env.example without leaking comments into values' {
        # Regression guard: .env.example is documentation that is also parsed,
        # and the two drifted silently once already.
        $example = Join-Path $PSScriptRoot '..' '..' 'windows' '.env.example'
        $h = Read-RunnerEnvFile -Path $example
        foreach ($k in $h.Keys) {
            $h[$k] | Should -Not -BeLike '*#*'
        }
    }
}

Describe 'Import-RunnerEnvironment' {
    BeforeEach {
        Import-Module $script:Common -Force
        $script:Dir = Join-Path ([System.IO.Path]::GetTempPath()) ("env-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Dir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item Env:RUNNER_ROOT -ErrorAction SilentlyContinue
    }

    It 'exports a key present only in the .env file into the process environment' {
        # Regression guard for B4: Supervisor.ps1 used to read .env into a local
        # hashtable and hand-pick only a few keys out of it, so RUNNER_ROOT never
        # reached the process environment and the supervisor looked for its
        # runner under the hardcoded default root instead of the configured one.
        Remove-Item Env:RUNNER_ROOT -ErrorAction SilentlyContinue
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('RUNNER_ROOT=D:\custom-root')
        Import-RunnerEnvironment -Path $f | Out-Null
        $env:RUNNER_ROOT | Should -Be 'D:\custom-root'
    }

    It 'does not override an already-set environment variable' {
        $env:RUNNER_ROOT = 'D:\operator-set'
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('RUNNER_ROOT=D:\from-file')
        Import-RunnerEnvironment -Path $f | Out-Null
        $env:RUNNER_ROOT | Should -Be 'D:\operator-set'
    }

    It 'returns the parsed settings hashtable' {
        $f = Join-Path $script:Dir '.env'
        Set-Content -LiteralPath $f -Value @('GITHUB_OWNER=acme')
        (Import-RunnerEnvironment -Path $f)['GITHUB_OWNER'] | Should -Be 'acme'
    }
}
