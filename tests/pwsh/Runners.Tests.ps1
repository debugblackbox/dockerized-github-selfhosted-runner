#Requires -Version 7.3
Set-StrictMode -Version Latest

BeforeAll {
    $script:RunnersPath = Join-Path $PSScriptRoot '..' '..' 'windows' 'runners.ps1'
}

Describe 'Get-ProvisionedNumbers' {
    BeforeEach {
        $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("prov-" + [guid]::NewGuid())
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $env:RUNNER_ROOT = $script:Root

        # Dot-source so Get-ProvisionedNumbers (and the modules it depends on)
        # land in this test's own scope rather than a child scope that would
        # discard them. -Command 'status' is the least side-effectful verb:
        # with the fixture empty at this point it just prints
        # "No runners provisioned." and exits the switch.
        . $script:RunnersPath -Command 'status' *>$null
    }
    AfterEach {
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item Env:RUNNER_ROOT -ErrorAction SilentlyContinue
    }

    It 'returns an array - not a bare int - for exactly one provisioned runner' {
        # B3 regression guard. Get-ProvisionedNumbers used to end in a bare
        # pipeline: PowerShell unrolls a single match to a scalar [int] and
        # zero matches to $null, either of which throws on .Count under
        # Set-StrictMode -Version Latest. That broke status/start/stop/down
        # for exactly one runner - the first thing VERIFY.md tells the
        # operator to try after 'up -Count 1'.
        #
        # Wrapping the pipeline in @(...) alone is NOT sufficient: an array
        # written to a function's output stream is enumerated one element at
        # a time, so the caller's assignment re-collects a single element as
        # a bare scalar again - the same collapse, one level up. The fix also
        # needs the unary comma operator (',$numbers') on the return
        # statement to stop that enumeration.
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'runner-1') -Force | Out-Null
        $numbers = Get-ProvisionedNumbers
        { $numbers.Count } | Should -Not -Throw
        $numbers.Count | Should -Be 1
        $numbers[0] | Should -Be 1
    }

    It 'returns an array for zero provisioned runners' {
        $numbers = Get-ProvisionedNumbers
        { $numbers.Count } | Should -Not -Throw
        $numbers.Count | Should -Be 0
    }

    It 'returns an array for two or more provisioned runners' {
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'runner-1') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'runner-2') -Force | Out-Null
        (Get-ProvisionedNumbers).Count | Should -Be 2
    }

    It 'ignores a stray non-numeric runner directory instead of throwing (N13)' {
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'runner-1') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'runner-foo') -Force | Out-Null
        { Get-ProvisionedNumbers } | Should -Not -Throw
        (Get-ProvisionedNumbers).Count | Should -Be 1
    }
}
