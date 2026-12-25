# Requires -Modules Pester
# =============================================================================
# SilentHostRun.Tests.ps1
#
# A whole run in which the host of the Logs queries never answers, while Azure
# Resource Manager does.
#
# WHY THIS TEST EXISTS
# --------------------
# The network wait asks the host of a lost Logs query too (Wait-RdaNetworkRecovery
# -HostUri). The failure shapes: a host that is away for good stops the run as a lost
# network does, costs every subscription ten minutes, or changes what the run
# reports. These tests prove that the run ends, that the subscriptions keep their
# other rows and are named as incomplete with exit code 4, and that the host is
# waited for once in the whole run and not once for each subscription.
#
# The real Run-AllSubscriptions.ps1 and ResourceInventory.ps1 run in a child pwsh
# against offline stand-ins, on a clock that is the sum of the pauses and checks
# (Tests/Helpers/EntryScriptRun.ps1). No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/SilentHostRun.Tests.ps1 -Output Detailed
# =============================================================================

Describe 'A run whose Logs host never answers' -Skip:([bool]$IsWindows) {

    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/EntryScriptRun.ps1')
        $script:Tool = New-RdaEntryScriptTool -TestBase (Join-Path $TestDrive 'entry')
    }

    It 'ends with exit code 0 and the counts when the host answers' {
        $Run = Invoke-RdaEntryScript -Tool $script:Tool -Entry Wrapper -Service AVD
        $Run.ExitCode | Should -Be 0 -Because $Run.Console
        $Run.Rows.AVD | Should -Be 2
        $Run.Rows.AVDUsers | Should -Be 4
        $Run.Seconds | Should -Be 0
    }

    # One whole wait takes 600 s here (the last check at 585 s and its 15 s), and the
    # query's own retries 1, 2 and 4 s. A wait that asks Azure Resource Manager only
    # takes 15 s.
    It 'ends with exit code 4, keeps the other rows and waits for the host once: <Case>' -ForEach @(
        @{ Case = 'Run-AllSubscriptions.ps1, two subscriptions'; Entry = 'Wrapper'; Pools = 2; Seconds = 600 + 7 + 15 + 7 }
        @{ Case = 'ResourceInventory.ps1, one subscription'; Entry = 'DirectOne'; Pools = 1; Seconds = 600 + 7 }
    ) {
        $Run = Invoke-RdaEntryScript -Tool $script:Tool -Entry $Entry -Service AVD -LogsHostDown
        $Run.ExitCode | Should -Be 4 -Because $Run.Console
        $Run.Rows.AVD | Should -Be $Pools
        $Run.Rows.PSObject.Properties.Name | Should -Not -Contain 'AVDUsers'
        $Run.Seconds | Should -Be $Seconds
        [regex]::Matches($Run.Console, 'does not wait for api\.loganalytics\.io again').Count | Should -BeGreaterThan 0
        $Run.Console | Should -Not -Match 'stopping safely'
        $Run.Console | Should -Match 'AVDUsers: AVD user counts: 1 of 1 host pool\(s\) not read after their retries'
    }
}
