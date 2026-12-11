# Requires -Modules Pester
# =============================================================================
# WrapperProcessHarness.Tests.ps1
#
# The Windows gate of the tests that run Run-AllSubscriptions.ps1 as its own
# process (Tests/Helpers/WrapperProcessHarness.ps1), and the stand-in's record
# of its calls.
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
# Every call of the stand-in ResourceInventory.ps1 adds its subscription id to
# <case home>/called.txt, and tests read that list. Each stream of a parallel
# run is a process of its own, and two streams start their first subscription
# at almost the same moment. An append that shares the file can lose one of
# two such lines, with no error, so a test that reads the list after a run with
# two streams could fail with no fault in the tool. One test here runs the
# stand-in in two processes at the same moment, 300 times, and finds every call.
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

Describe 'The stand-in''s record of its calls' {

    It 'loses no call when two processes record 300 times each, every call set for the same moment in both' {
        # Each stream of a parallel run is a process of its own, and the stand-in ResourceInventory.ps1 of each adds
        # its subscription id to <case home>/called.txt. Two streams start their first subscription at almost the
        # same moment. Here two processes run the stand-in itself, 300 times each, every call set for the same
        # moment in both: twice in each of 150 case folders. The id is in NetDownNoZipIds: the stand-in records
        # the call, lets the network wait give
        # up (a stand-in of its own here) and returns. The test needs the lock of that record to hold on its host:
        # on Windows; on Linux and macOS when .NET's file locking is on (the default) and the file system has locks.
        $Rounds = 300
        $TickMs = 30
        $Base = Join-Path $TestDrive ('record-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Tool = New-RdaWrapperProcessTool -TestBase (Join-Path $Base 'tool')
        $StandIn = Join-Path (Split-Path -Parent $Tool.Wrapper) 'ResourceInventory.ps1'
        $Cases = Join-Path $Base 'cases'
        $Folders = @(0..(($Rounds / 2) - 1) | ForEach-Object { Join-Path $Cases ('{0:d4}' -f $_) })
        foreach ($Folder in $Folders) { New-Item -ItemType Directory -Path $Folder -Force | Out-Null }
        $Scenario = Join-Path $Base 'scenario.json'
        # Every call has an id of its own (the process and the round), so each line of a record can be told apart:
        # one line lost and another written twice is not the multiset of lines it should be.
        $CallIds = @(foreach ($Round in 0..($Rounds - 1)) { foreach ($Id in 'sub-a', 'sub-b') { '{0}-{1}' -f $Id, $Round } })
        Set-Content -LiteralPath $Scenario -Value (([pscustomobject]@{ Tenant = 't'; Subscriptions = @(); NetDownNoZipIds = $CallIds } | ConvertTo-Json -Compress)) -Encoding utf8
        # One process: it says when it is ready, waits for the start time both get, then makes one call a round
        # at the round's own moment (it sleeps until 10 ms before it, then spins).
        $Child = Join-Path $Base 'record-child.ps1'
        @'
param([string]$StandIn, [string]$Cases, [string]$Id, [int]$Rounds, [int]$TickMs)
$ErrorActionPreference = 'Stop'
function Wait-RdaNetworkRecovery { }
Set-Content -LiteralPath (Join-Path $Cases ('ready-' + $Id)) -Value 'ready'
$Go = Join-Path $Cases 'go'
$GoDeadline = [DateTime]::UtcNow.AddSeconds(90)
while (-not (Test-Path -LiteralPath $Go))
{
    if ([DateTime]::UtcNow -gt $GoDeadline) { throw 'no start time came within 90 seconds' }
    Start-Sleep -Milliseconds 20
}
$StartTicks = [long]((Get-Content -LiteralPath $Go -Raw).Trim())
for ($Round = 0; $Round -lt $Rounds; $Round++)
{
    $env:RDA_STANDIN_HOME = Join-Path $Cases ('{0:d4}' -f ($Round -shr 1))
    $At = $StartTicks + ([long]$Round * $TickMs * 10000)
    $Left = [int](($At - [DateTime]::UtcNow.Ticks) / 10000)
    if ($Left -gt 15) { [System.Threading.Thread]::Sleep($Left - 10) }
    while ([DateTime]::UtcNow.Ticks -lt $At) { }
    & $StandIn -SubscriptionID ('{0}-{1}' -f $Id, $Round)
}
'@ | Set-Content -LiteralPath $Child -Encoding utf8
        $Processes = @(foreach ($Id in 'sub-a', 'sub-b')
            {
                $Info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
                foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Child, '-StandIn', $StandIn, '-Cases', $Cases, '-Id', $Id, '-Rounds', [string]$Rounds, '-TickMs', [string]$TickMs)) { $Info.ArgumentList.Add($Arg) }
                $Info.UseShellExecute = $false
                $Info.RedirectStandardOutput = $true
                $Info.RedirectStandardError = $true
                $Info.Environment['RDA_STANDIN_AZURE'] = $Scenario
                $Info.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
                $Process = [System.Diagnostics.Process]::Start($Info)
                [pscustomobject]@{ Id = $Id; Process = $Process; Out = $Process.StandardOutput.ReadToEndAsync(); Err = $Process.StandardError.ReadToEndAsync() }
            })
        try
        {
            $Deadline = [DateTime]::UtcNow.AddSeconds(60)
            while (@('sub-a', 'sub-b' | Where-Object { -not (Test-Path -LiteralPath (Join-Path $Cases ('ready-' + $_))) }).Count -gt 0 -and [DateTime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 50 }
            @('sub-a', 'sub-b' | Where-Object { -not (Test-Path -LiteralPath (Join-Path $Cases ('ready-' + $_))) }) | Should -BeNullOrEmpty -Because 'both processes say they are ready within 60 seconds'
            # The start time, one second on, in a file that is whole when it gets its name.
            Set-Content -LiteralPath (Join-Path $Cases 'go.tmp') -Value ([string][DateTime]::UtcNow.AddSeconds(1).Ticks)
            Move-Item -LiteralPath (Join-Path $Cases 'go.tmp') -Destination (Join-Path $Cases 'go')
            foreach ($P in $Processes)
            {
                $P.Process.WaitForExit(120000) | Should -BeTrue -Because ('the process of {0} ends within two minutes' -f $P.Id)
                $P.Process.ExitCode | Should -Be 0 -Because ('every call of {0} is recorded without an error: {1}' -f $P.Id, ([string]$P.Err.Result + [string]$P.Out.Result))
            }
        }
        finally
        {
            foreach ($P in $Processes) { if (-not $P.Process.HasExited) { $P.Process.Kill($true) } }
        }

        $NotWhole = @(foreach ($Folder in $Folders)
            {
                $File = Join-Path $Folder 'called.txt'
                $Got = @(@(if (Test-Path -LiteralPath $File) { Get-Content -LiteralPath $File }) | Sort-Object)
                $Index = [int](Split-Path -Leaf $Folder)
                $Want = @(foreach ($Round in (2 * $Index), (2 * $Index + 1)) { foreach ($Id in 'sub-a', 'sub-b') { '{0}-{1}' -f $Id, $Round } }) | Sort-Object
                if (($Got -join ',') -cne ($Want -join ',')) { '{0}: [{1}]' -f (Split-Path -Leaf $Folder), ($Got -join ',') }
            })
        $NotWhole | Should -BeNullOrEmpty -Because ('each of the {0} folders holds the four calls of both processes in its two rounds, each once; {1} do not' -f $Folders.Count, $NotWhole.Count)
    }
}
