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
