# Requires -Modules Pester
# =============================================================================
# WrapperProcessHarness.Tests.ps1
#
# The Windows gate of the tests that run Run-AllSubscriptions.ps1 as its own
# process (Tests/Helpers/WrapperProcessHarness.ps1).
#
# WHY THIS TEST EXISTS
# --------------------
# On Windows the wrapper writes to C:\InventoryReports, whatever the home, so a
# test there could mix its files with a real run's reports or remove them. A
# wrapper process test runs on Windows only with RDA_TEST_WINDOWS_WRAPPER=1 and
# no C:\InventoryReports yet; it makes that folder with a marker file and
# removes it after, and a folder without its marker is never removed. These
# tests prove that gate and that clean-up on any host, with a scratch folder in
# place of C:\InventoryReports.
#
# Run with:
#   Invoke-Pester ./Tests/WrapperProcessHarness.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Base = Join-Path $TestDrive 'roots'
    New-Item -ItemType Directory -Path $script:Base -Force | Out-Null
}

Describe 'Get-RdaWrapperProcessSkip' {

    It 'runs on a host that is not Windows, whatever the variable says' {
        Get-RdaWrapperProcessSkip -OnWindows $false -OptIn '' -WindowsRoot (Join-Path $script:Base 'any') | Should -BeNullOrEmpty
    }

    It 'skips on Windows without RDA_TEST_WINDOWS_WRAPPER=1, and names the variable (<OptIn>)' -ForEach @(@{ OptIn = '' }, @{ OptIn = '0' }, @{ OptIn = 'yes' }) {
        $Reason = Get-RdaWrapperProcessSkip -OnWindows $true -OptIn $OptIn -WindowsRoot (Join-Path $script:Base 'absent')
        $Reason | Should -MatchExactly 'RDA_TEST_WINDOWS_WRAPPER=1'
    }

    It 'skips on Windows with the variable set when the inventory root already exists' {
        $Root = Join-Path $script:Base 'existing'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        Get-RdaWrapperProcessSkip -OnWindows $true -OptIn '1' -WindowsRoot $Root | Should -MatchExactly 'already\ exists'
        Test-Path -LiteralPath $Root | Should -BeTrue
    }

    It 'runs on Windows with the variable set and no inventory root yet' {
        Get-RdaWrapperProcessSkip -OnWindows $true -OptIn '1' -WindowsRoot (Join-Path $script:Base 'not-made') | Should -BeNullOrEmpty
    }
}

Describe 'The inventory root of a wrapper process test' {

    It 'is the case home''s InventoryReports, or the Windows root on Windows' {
        $CaseHome = Join-Path $script:Base 'case'
        Get-RdaWrapperInventoryRoot -CaseHome $CaseHome -OnWindows $false | Should -Be (Join-Path $CaseHome 'InventoryReports')
        Get-RdaWrapperInventoryRoot -CaseHome $CaseHome -OnWindows $true -WindowsRoot 'C:\InventoryReports' | Should -Be 'C:\InventoryReports'
    }

    It 'is removed after the test when the test made it, and nothing beside it is' {
        $Root = Join-Path $script:Base 'made'
        $Beside = Join-Path $script:Base 'beside'
        New-Item -ItemType Directory -Path $Beside -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Beside 'report.zip') -Value 'a real report'
        $Marker = New-RdaWrapperInventoryRoot -Root $Root
        Set-Content -LiteralPath (Join-Path $Root 'written-by-the-run.json') -Value '{}'
        Remove-RdaWrapperInventoryRoot -Root $Root -Marker $Marker | Should -BeTrue
        Test-Path -LiteralPath $Root | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $Beside 'report.zip') | Should -BeTrue
    }

    It 'is not made over a folder that already exists' {
        $Root = Join-Path $script:Base 'there'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        ({ New-RdaWrapperInventoryRoot -Root $Root } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'already exists'
    }

    It 'is left as it is when it does not hold the marker this test made (<Case>)' -ForEach @(
        @{ Case = 'no marker given'; Give = 'none' }
        @{ Case = 'a marker of another folder'; Give = 'other' }
        @{ Case = 'a marker path that does not exist'; Give = 'missing' }
    ) {
        $Root = Join-Path $script:Base ('kept-' + $Give)
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Root 'report.zip') -Value 'a real report'
        $Marker = switch ($Give)
        {
            'none' { $null }
            'other' { New-RdaWrapperInventoryRoot -Root (Join-Path $script:Base ('elsewhere-' + [guid]::NewGuid().ToString('N'))) }
            'missing' { Join-Path $Root '.rda-wrapper-test-00000000000000000000000000000000' }
        }
        Remove-RdaWrapperInventoryRoot -Root $Root -Marker $Marker | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $Root 'report.zip') | Should -BeTrue
    }
}
