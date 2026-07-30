#Requires -Version 7.0
Set-StrictMode -Version Latest

BeforeAll {
    $script:ModulePath = Join-Path $PSScriptRoot '..' '..' 'windows' 'lib' 'RunnerCommon.psm1'
    Import-Module $script:ModulePath -Force
}

Describe 'Assert-RunnerEnvironment' {
    It 'accepts a complete repo-level environment' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo 'widgets' -Pat 'pat-123' -RunnerHome 'C:\r\1' } |
            Should -Not -Throw
    }

    It 'accepts an empty repo for an org-level runner' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo '' -Pat 'pat-123' -RunnerHome 'C:\r\1' } |
            Should -Not -Throw
    }

    It 'throws naming GITHUB_OWNER when the owner is missing' {
        { Assert-RunnerEnvironment -Owner '' -Repo 'widgets' -Pat 'pat-123' -RunnerHome 'C:\r\1' } |
            Should -Throw -ExpectedMessage '*GITHUB_OWNER*'
    }

    It 'throws naming GITHUB_PAT when the token is missing' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo 'widgets' -Pat '' -RunnerHome 'C:\r\1' } |
            Should -Throw -ExpectedMessage '*GITHUB_PAT*'
    }

    It 'throws naming RunnerHome when it is missing' {
        { Assert-RunnerEnvironment -Owner 'acme' -Repo 'widgets' -Pat 'pat-123' -RunnerHome '' } |
            Should -Throw -ExpectedMessage '*RunnerHome*'
    }

    It 'does not leak the token into the exception message' {
        # A thrown message can reach logs and CI output. It must never carry the PAT.
        $secret = 'ghp_supersecretvalue'
        { Assert-RunnerEnvironment -Owner '' -Repo 'w' -Pat $secret -RunnerHome 'C:\r\1' } |
            Should -Throw -ExpectedMessage ('*GITHUB_OWNER*')
        $err = $null
        try { Assert-RunnerEnvironment -Owner '' -Repo 'w' -Pat $secret -RunnerHome 'C:\r\1' }
        catch { $err = $_.Exception.Message }
        $err | Should -Not -BeLike "*$secret*"
    }
}

Describe 'Resolve-RunnerEndpoint' {
    It 'builds repo-level URLs' {
        $e = Resolve-RunnerEndpoint -Owner 'acme' -Repo 'widgets'
        $e.RegistrationUrl | Should -Be 'https://github.com/acme/widgets'
        $e.TokenApiBase    | Should -Be 'https://api.github.com/repos/acme/widgets/actions/runners'
    }

    It 'builds org-level URLs when the repo is empty' {
        $e = Resolve-RunnerEndpoint -Owner 'acme' -Repo ''
        $e.RegistrationUrl | Should -Be 'https://github.com/acme'
        $e.TokenApiBase    | Should -Be 'https://api.github.com/orgs/acme/actions/runners'
    }

    It 'returns an object with exactly the two documented properties' {
        $e = Resolve-RunnerEndpoint -Owner 'acme' -Repo 'widgets'
        ($e.PSObject.Properties.Name | Sort-Object) -join ',' | Should -Be 'RegistrationUrl,TokenApiBase'
    }
}

Describe 'Get-RunnerToken' {
    BeforeAll {
        $script:Base = 'https://api.github.com/repos/acme/widgets/actions/runners'
    }

    It 'returns the token from a successful response' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'TOK-OK' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' | Should -Be 'TOK-OK'
    }

    It 'requests the registration-token endpoint' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' | Out-Null
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 1 -Exactly `
            -ParameterFilter { $Uri -eq "$($script:Base)/registration-token" }
    }

    It 'requests the remove-token endpoint' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'remove' | Out-Null
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 1 -Exactly `
            -ParameterFilter { $Uri -eq "$($script:Base)/remove-token" }
    }

    It 'sends the PAT as a bearer token and pins the API version' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        Get-RunnerToken -TokenApiBase $script:Base -Pat 'secret-pat' -Kind 'registration' | Out-Null
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 1 -ParameterFilter {
            $Headers['Authorization'] -eq 'Bearer secret-pat' -and
            $Headers['X-GitHub-Api-Version'] -eq '2022-11-28' -and
            $Method -eq 'Post'
        }
    }

    It 'rejects an unknown kind before making any request' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = 'T' } }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'banana' } | Should -Throw
        Should -Invoke -ModuleName RunnerCommon Invoke-RestMethod -Times 0 -Exactly
    }

    It 'throws when the API call fails' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { throw 'HTTP 401' }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' } |
            Should -Throw -ExpectedMessage '*registration token*'
    }

    It 'throws when the response has no token field' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ message = 'Bad credentials' } }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' } |
            Should -Throw -ExpectedMessage '*token*'
    }

    It 'throws when the token field is null' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { @{ token = $null } }
        { Get-RunnerToken -TokenApiBase $script:Base -Pat 'p' -Kind 'registration' } |
            Should -Throw -ExpectedMessage '*token*'
    }

    It 'never includes the PAT in a failure message' {
        Mock -ModuleName RunnerCommon Invoke-RestMethod { throw 'HTTP 401' }
        $secret = 'ghp_neverlogthis'
        $err = $null
        try { Get-RunnerToken -TokenApiBase $script:Base -Pat $secret -Kind 'registration' }
        catch { $err = $_.Exception.Message }
        $err | Should -Not -BeLike "*$secret*"
    }
}

Describe 'Get-DefaultRunnerLabels' {
    It 'maps AMD64 to x64' {
        Get-DefaultRunnerLabels -Architecture 'AMD64' | Should -Be 'self-hosted,windows,x64'
    }
    It 'maps ARM64 to arm64' {
        Get-DefaultRunnerLabels -Architecture 'ARM64' | Should -Be 'self-hosted,windows,arm64'
    }
    It 'maps x86 to x86' {
        Get-DefaultRunnerLabels -Architecture 'x86' | Should -Be 'self-hosted,windows,x86'
    }
    It 'lowercases an unrecognised architecture' {
        Get-DefaultRunnerLabels -Architecture 'IA64' | Should -Be 'self-hosted,windows,ia64'
    }
    It 'always has exactly three comma-separated fields' {
        (Get-DefaultRunnerLabels -Architecture 'AMD64').Split(',').Count | Should -Be 3
    }
}

Describe 'Remove-RunnerStateFile' {
    BeforeEach {
        $script:RunnerHome = Join-Path ([System.IO.Path]::GetTempPath()) ("rc-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:RunnerHome -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:RunnerHome -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'removes every runner state file including the RSA key' {
        # actions-runner 2.332.0 writes .credentials_rsaparams (a plaintext RSA
        # private key) and .credentials_migrated. There is no .credentials_rsa.
        foreach ($f in '.runner', '.runner_migrated', '.credentials', '.credentials_rsaparams', '.credentials_migrated') {
            New-Item -ItemType File -Path (Join-Path $script:RunnerHome $f) -Force | Out-Null
        }
        Remove-RunnerStateFile -RunnerHome $script:RunnerHome
        (Get-ChildItem -LiteralPath $script:RunnerHome -Force -File).Count | Should -Be 0
    }

    It 'does not throw when nothing is present' {
        { Remove-RunnerStateFile -RunnerHome $script:RunnerHome } | Should -Not -Throw
    }

    It 'does not throw when the directory does not exist' {
        { Remove-RunnerStateFile -RunnerHome (Join-Path $script:RunnerHome 'absent') } | Should -Not -Throw
    }

    It 'leaves unrelated files alone' {
        New-Item -ItemType File -Path (Join-Path $script:RunnerHome 'config.cmd') -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $script:RunnerHome '.runner') -Force | Out-Null
        Remove-RunnerStateFile -RunnerHome $script:RunnerHome
        Test-Path -LiteralPath (Join-Path $script:RunnerHome 'config.cmd') | Should -BeTrue
    }
}

Describe 'Unregister-Runner' {
    BeforeEach {
        $script:RunnerHome = Join-Path ([System.IO.Path]::GetTempPath()) ("rc-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:RunnerHome -Force | Out-Null
        New-Item -ItemType File -Path (Join-Path $script:RunnerHome '.runner') -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:RunnerHome -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'never throws when the token fetch fails' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { throw 'no token' }
        { Unregister-Runner -RunnerHome $script:RunnerHome -TokenApiBase 'https://x' -Pat 'p' } |
            Should -Not -Throw
    }

    It 'removes local state even when the token fetch fails' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { throw 'no token' }
        Unregister-Runner -RunnerHome $script:RunnerHome -TokenApiBase 'https://x' -Pat 'p'
        Test-Path -LiteralPath (Join-Path $script:RunnerHome '.runner') | Should -BeFalse
    }

    It 'never throws when config.cmd itself fails' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'TOK' }
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { throw 'config.cmd exploded' }
        { Unregister-Runner -RunnerHome $script:RunnerHome -TokenApiBase 'https://x' -Pat 'p' } |
            Should -Not -Throw
    }

    It 'passes the fetched token through to config.cmd remove' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'RM-TOKEN-9' }
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { }
        Unregister-Runner -RunnerHome $script:RunnerHome -TokenApiBase 'https://x' -Pat 'p'
        Should -Invoke -ModuleName RunnerCommon Invoke-RunnerConfigCommand -Times 1 -ParameterFilter {
            $Arguments -contains 'remove' -and $Arguments -contains 'RM-TOKEN-9'
        }
    }
}

Describe 'Clear-StaleRunnerState' {
    BeforeEach {
        $script:RunnerHome = Join-Path ([System.IO.Path]::GetTempPath()) ("rc-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:RunnerHome -Force | Out-Null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:RunnerHome -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'is a no-op when .runner is absent and makes no API call' {
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'TOK' }
        Clear-StaleRunnerState -RunnerHome $script:RunnerHome -TokenApiBase 'https://x' -Pat 'p'
        Should -Invoke -ModuleName RunnerCommon Get-RunnerToken -Times 0 -Exactly
    }

    It 'delegates to Unregister-Runner when .runner exists' {
        New-Item -ItemType File -Path (Join-Path $script:RunnerHome '.runner') -Force | Out-Null
        Mock -ModuleName RunnerCommon Unregister-Runner { }
        Clear-StaleRunnerState -RunnerHome $script:RunnerHome -TokenApiBase 'https://x' -Pat 'p'
        Should -Invoke -ModuleName RunnerCommon Unregister-Runner -Times 1 -Exactly
    }

    It 'leaves the runner home reconfigurable afterwards' {
        New-Item -ItemType File -Path (Join-Path $script:RunnerHome '.runner') -Force | Out-Null
        Mock -ModuleName RunnerCommon Get-RunnerToken { 'TOK' }
        Mock -ModuleName RunnerCommon Invoke-RunnerConfigCommand { }
        Clear-StaleRunnerState -RunnerHome $script:RunnerHome -TokenApiBase 'https://x' -Pat 'p'
        Test-Path -LiteralPath (Join-Path $script:RunnerHome '.runner') | Should -BeFalse
    }
}
