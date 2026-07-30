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
