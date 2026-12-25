# Requires -Modules Pester
# =============================================================================
# NetworkStopPartialReport.Tests.ps1
#
# How Run-AllSubscriptions.ps1 names the subscription it was collecting when
# the network wait gave up, in a sequential run and in a parallel stream.
#
# WHY THIS TEST EXISTS
# --------------------
# When the network wait gives up while a subscription is collected,
# ResourceInventory.ps1 can still write that subscription's report and return,
# or return without one. The failure shape: the two modes naming the same run
# differently (incomplete in one, Not Collected or a run with no zip in the
# other), or a kept report read as complete. These tests prove one rule in both
# modes: a run whose network wait gave up and that kept its report is
# incomplete (its report is kept and it stays on the retry list), one that kept
# none is Not Collected, the failed-run count stays as it was, and both modes
# end with the same exit code for the same case. A wait that gives up during the
# sign-in, the subscription list or the up-front checks stops the run with
# exit 1 and the network wording, with no sign-in started.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1).
# Subscriptions A, B and C: with two streams, stream 0 holds A and C and stream
# 1 holds B. The wrapper writes to C:\InventoryReports on Windows, so these tests
# do not run there.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkStopPartialReport.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('NetworkStopPartialReport_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')

    # One run in a fresh home, with sub-a stopped by the network as the scenario
    # says and two failed runs of sub-a recorded before it. Returns the run, the
    # Not Collected line, the lines that keep sub-a on the retry list as
    # incomplete, sub-a's failed-run count and whether a report of sub-a is kept.
    function script:Invoke-Case
    {
        param([hashtable]$Scenario, [int]$Streams, [string[]]$ExtraArguments = @())
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $File = Join-Path $CaseHome 'scenario.json'
        # The scenario's own keys win (a case may name its own subscriptions).
        $Body = @{ Tenant = $script:Tenant; Subscriptions = @('A', 'B', 'C' | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Sub ' + $_) } }) }
        foreach ($Key in $Scenario.Keys) { $Body[$Key] = $Scenario[$Key] }
        Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
        $Root = Join-Path $CaseHome 'InventoryReports'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $State = Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant
        Save-CompletedSubscriptionIds -Path $State -Tenant $script:Tenant -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; LastFailedAt = (Get-Date).ToString('o'); Reason = 'an earlier failure'; Attempts = 2 })
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 180 -ExtraArguments $ExtraArguments
        if (-not $Run.Ended) { throw 'The wrapper run did not end within 180 seconds.' }
        $Entry = @(Get-FailedAttempts -Path $State -Tenant $script:Tenant | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-a' })
        [pscustomobject]@{
            Run          = $Run
            NotCollected = @($Run.Text | Where-Object { ([string]$_).StartsWith('Not Collected:', [System.StringComparison]::OrdinalIgnoreCase) })
            Incomplete   = @($Run.Text | Where-Object { ([string]$_) -cmatch "It stays in the retry list.*'Sub A'" })
            Attempts     = if ($Entry.Count -eq 1) { [int]$Entry[0].Attempts } else { -1 }
            ZipOfA       = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter 'ResourcesReport_*sub-a.zip').Count
            Failed       = @($Run.Text | Where-Object { ([string]$_).StartsWith('Subscriptions Failed:', [System.StringComparison]::OrdinalIgnoreCase) })
        }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A subscription whose network wait gave up while it was collected, with its report written' -Skip:$IsWindows {

    It 'is incomplete, not Not Collected, with its count kept, in a <Mode> run (<Gap>)' -ForEach @(
        @{ Mode = 'sequential'; Streams = 1; Gap = 'a consumption gap recorded'; NoGap = $false }
        @{ Mode = 'parallel'; Streams = 2; Gap = 'a consumption gap recorded'; NoGap = $false }
        @{ Mode = 'sequential'; Streams = 1; Gap = 'no gap recorded'; NoGap = $true }
        @{ Mode = 'parallel'; Streams = 2; Gap = 'no gap recorded'; NoGap = $true }
    ) {
        $Scenario = @{ NetDownAfterZipIds = @('sub-a'); NoGapIds = @(if ($NoGap) { 'sub-a' }) }
        $Case = script:Invoke-Case -Scenario $Scenario -Streams $Streams
        $Why = [string[]]$Case.Run.Text -join "`n"
        $Case.Incomplete | Should -HaveCount 1 -Because $Why
        $Case.ZipOfA | Should -Be 1 -Because $Why
        $Case.Attempts | Should -Be 2 -Because $Why
        $Case.Failed | Should -HaveCount 0 -Because $Why
        # Sub C (after it in the same stream, or in the sequential run) is not collected; Sub A is not named there.
        $Case.NotCollected | Should -HaveCount 1 -Because $Why
        $Case.NotCollected[0] | Should -MatchExactly 'Sub\ C'
        $Case.NotCollected[0] | Should -Not -MatchExactly 'Sub\ A'
        $Case.Run.ExitCode | Should -Be 2 -Because $Why
    }
}

Describe 'A subscription the network stopped before it wrote a report, and whose run returned' -Skip:$IsWindows {

    It 'is Not Collected, with its count kept and no count or report of its own, in a <Mode> run' -ForEach @(
        @{ Mode = 'sequential'; Streams = 1 }
        @{ Mode = 'parallel'; Streams = 2 }
    ) {
        $Case = script:Invoke-Case -Scenario @{ NetDownNoZipIds = @('sub-a') } -Streams $Streams
        $Why = [string[]]$Case.Run.Text -join "`n"
        $Case.NotCollected | Should -HaveCount 1 -Because $Why
        $Case.NotCollected[0] | Should -MatchExactly 'Sub\ A'
        $Case.NotCollected[0] | Should -MatchExactly 'Sub\ C'
        $Case.Attempts | Should -Be 2 -Because $Why
        $Case.Failed | Should -HaveCount 0 -Because $Why
        $Case.ZipOfA | Should -Be 0
        # Not named as a run that left no report zip.
        @($Case.Run.Text | Where-Object { $_ -cmatch 'Sub A' -and [regex]::IsMatch([string]$_, 'no (report )?zip', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }) | Should -HaveCount 0 -Because $Why
        $Case.Run.ExitCode | Should -Be 2 -Because $Why
    }
}

Describe 'The last subscription, whose network wait gave up while it was collected, with its report written and no gap recorded' -Skip:$IsWindows {

    It 'ends with exit 3, names it under Stopped By Network and never says clean run, in a <Mode> run' -ForEach @(
        @{ Mode = 'sequential'; Streams = 1; OnlyC = $false }
        @{ Mode = 'parallel'; Streams = 2; OnlyC = $false }
        @{ Mode = 'parallel run of one subscription (collected in the wrapper''s own process)'; Streams = 2; OnlyC = $true }
    ) {
        # Sub C is the last subscription of the run (and of stream 0), so no later
        # subscription is Not Collected, and its phases record no gap.
        $Scenario = @{ NetDownAfterZipIds = @('sub-c'); NoGapIds = @('sub-c') }
        if ($OnlyC) { $Scenario['Subscriptions'] = @([pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C' }) }
        $Case = script:Invoke-Case -Scenario $Scenario -Streams $Streams
        $Why = [string[]]$Case.Run.Text -join "`n"
        $Case.NotCollected | Should -HaveCount 0 -Because $Why
        $Case.Failed | Should -HaveCount 0 -Because $Why
        $Stopped = @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Stopped By Network:', [System.StringComparison]::OrdinalIgnoreCase) })
        $Stopped | Should -HaveCount 1 -Because $Why
        $Stopped[0] | Should -MatchExactly 'Sub\ C'
        # The network was lost while the subscription was collected, not after its report was written.
        $Stopped[0].Contains('Azure could not be reached for 10 minutes while they were collected; their reports are kept but incomplete', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Stopped[0]
        @($Case.Run.Text | Where-Object { ([string]$_).Contains('clean run', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_) -cmatch '^Exit code 3: .*Stopped By Network' }) | Should -HaveCount 1 -Because $Why
        $Case.Run.ExitCode | Should -Be 3 -Because $Why
    }
}

Describe 'The time Azure could not be reached, in the lines at the end of a run the network stopped' -Skip:$IsWindows {

    # The wait gives up after 1 minute 45 seconds when a proxy asks for a sign-in (HTTP 407), else after 10 minutes.
    It '<Says> in a <Mode> run stopped by <Cause>' -ForEach @(
        @{ Says = 'names 10 minutes'; Cause = 'a lost network'; Proxy = $false; Mode = 'sequential'; Streams = 1; Left = '2 (Sub B, Sub C)'; Time = ' for 10 minutes' }
        @{ Says = 'names 10 minutes'; Cause = 'a lost network'; Proxy = $false; Mode = 'parallel'; Streams = 2; Left = '1 (Sub C)'; Time = ' for 10 minutes' }
        @{ Says = 'names no time'; Cause = 'a proxy that asks for a sign-in'; Proxy = $true; Mode = 'sequential'; Streams = 1; Left = '2 (Sub B, Sub C)'; Time = '' }
        @{ Says = 'names no time'; Cause = 'a proxy that asks for a sign-in'; Proxy = $true; Mode = 'parallel'; Streams = 2; Left = '1 (Sub C)'; Time = '' }
    ) {
        $Case = script:Invoke-Case -Scenario @{ NetDownAfterZipIds = @('sub-a'); ProxySignIn = $Proxy } -Streams $Streams
        $Why = [string[]]$Case.Run.Text -join "`n"
        $Case.Run.Text | Should -Contain ('Not Collected:           {0} - Azure could not be reached{1}, so the run stopped before it collected them; no failed run is counted for them' -f $Left, $Time) -Because $Why
        $Case.Run.Text | Should -Contain ('Stopped By Network:      1 (Sub A) - Azure could not be reached{0} while they were collected; their reports are kept but incomplete; they stay on the retry list and no failed run is counted for them' -f $Time) -Because $Why
        $Case.Run.ExitCode | Should -Be 2 -Because $Why
    }
}

Describe 'A run whose network wait gave up during the up-front role checks' -Skip:$IsWindows {

    It 'stops with exit 1 and the network wording before it collects, and takes no failed run, in a run of three subscriptions' {
        # Three subscriptions, so the checks run in parallel runspaces.
        $Case = script:Invoke-Case -Scenario @{ UpFrontNetDown = $true } -Streams 1
        $Why = [string[]]$Case.Run.Text -join "`n"
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Processing subscription:', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0 -Because $Why
        # The earlier failed runs of Sub A stay as they were: no role-check run is counted.
        $Case.Attempts | Should -Be 2 -Because $Why
        $Case.Run.ExitCode | Should -Be 1 -Because $Why
    }

    It 'stops with exit 1 and the network wording before it collects when the wait gave up during the up-front usage checks' {
        $Case = script:Invoke-Case -Scenario @{ UsageCheckNetDown = $true } -Streams 1
        $Why = [string[]]$Case.Run.Text -join "`n"
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Processing subscription:', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0 -Because $Why
        $Case.Attempts | Should -Be 2 -Because $Why
        $Case.Run.ExitCode | Should -Be 1 -Because $Why
    }

    It 'stops a -PreflightOnly run with exit 1 and the network wording, not an access verdict' {
        $Case = script:Invoke-Case -Scenario @{ UpFrontNetDown = $true } -Streams 1 -ExtraArguments @('-PreflightOnly')
        $Why = [string[]]$Case.Run.Text -join "`n"
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Preflight failed: Azure could not be reached.', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        $Case.Run.ExitCode | Should -Be 1 -Because $Why
    }
}

Describe 'A run whose network wait gave up during the sign-in or the subscription list' -Skip:$IsWindows {

    It 'stops with exit 1 and the network wording, with no sign-in started, when the wait gave up during the token check (<Mode>)' -ForEach @(
        @{ Mode = 'a run'; Extra = @(); Failed = $null }
        @{ Mode = 'a -PreflightOnly run'; Extra = @('-PreflightOnly'); Failed = 'Preflight failed: Azure could not be reached for the sign-in.' }
    ) {
        $Case = script:Invoke-Case -Scenario @{ TokenNetDown = $true } -Streams 1 -ExtraArguments $Extra
        $Why = [string[]]$Case.Run.Text -join "`n"
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        # The stand-in's Connect-AzAccount throws 'stand-in: no sign-in expected'.
        ([string[]]$Case.Run.Text -join "`n").Contains('no sign-in expected', [System.StringComparison]::Ordinal) | Should -BeFalse -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_).Contains('Authentication failed', [System.StringComparison]::Ordinal) }) | Should -HaveCount 0 -Because $Why
        if ($Failed) { @($Case.Run.Text | Where-Object { ([string]$_).StartsWith($Failed, [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why }
        $Case.Attempts | Should -Be 2 -Because $Why
        $Case.Run.ExitCode | Should -Be 1 -Because $Why
    }

    It 'stops with exit 1 and the network wording when the wait gave up during the subscription list (<Mode>)' -ForEach @(
        @{ Mode = 'a run'; Extra = @(); Failed = $null }
        @{ Mode = 'a -PreflightOnly run'; Extra = @('-PreflightOnly'); Failed = 'Preflight failed: Azure could not be reached for the subscription list.' }
    ) {
        $Case = script:Invoke-Case -Scenario @{ ListNetDown = $true } -Streams 1 -ExtraArguments $Extra
        $Why = [string[]]$Case.Run.Text -join "`n"
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('ERROR: Get-AzSubscription returned no subscriptions', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0 -Because $Why
        if ($Failed) { @($Case.Run.Text | Where-Object { ([string]$_).StartsWith($Failed, [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why }
        $Case.Attempts | Should -Be 2 -Because $Why
        $Case.Run.ExitCode | Should -Be 1 -Because $Why
    }
}

Describe 'A subscription whose network wait gave up after a collector read only part of its rows (the AVD user counts)' -Skip:$IsWindows {

    # The stand-in leaves the entry ResourceInventory.ps1 adds for a collector that wrote rows and named pools it
    # could not read (Incomplete), then the network wait gives up. What the wrapper does with both is read here,
    # from its own exit code and lines; the entry a run of AVDUsers.ps1 leaves is held in Tests/AvdServiceRoute.Tests.ps1.
    BeforeAll {
        # The line the wrapper prints for that entry (a stream puts its own name before it). A run that prints it
        # had the entry, marked as a collector that read only part of its rows.
        $script:EntryLine = 'AVDUsers incomplete: AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed). It stays in the retry list'
    }

    It 'ends with exit 5 when the stop leaves no subscription the run did not reach, naming Stopped By Network and the failed collectors, in a <Mode>' -ForEach @(
        @{ Mode = 'sequential run stopped on its last subscription'; Streams = 1; Id = 'sub-c'; OnlyC = $false }
        @{ Mode = 'parallel run stopped on the last subscription of stream 0'; Streams = 2; Id = 'sub-c'; OnlyC = $false }
        @{ Mode = 'parallel run stopped on the one subscription of stream 1'; Streams = 2; Id = 'sub-b'; OnlyC = $false }
        @{ Mode = 'parallel run of one subscription (collected in the wrapper''s own process)'; Streams = 2; Id = 'sub-c'; OnlyC = $true }
    ) {
        $Scenario = @{ NetDownAfterZipIds = @($Id); NoGapIds = @($Id); CollectorIncompleteIds = @($Id) }
        if ($OnlyC) { $Scenario['Subscriptions'] = @([pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C' }) }
        $Case = script:Invoke-Case -Scenario $Scenario -Streams $Streams
        $Why = [string[]]$Case.Run.Text -join "`n"
        $Case.NotCollected | Should -HaveCount 0 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_).StartsWith('Stopped By Network:', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_).Contains($script:EntryLine, [System.StringComparison]::Ordinal) }) | Should -HaveCount 1 -Because $Why
        # The banner line itself: the exit code line names the banner too, so a line that only holds its words is not it.
        @($Case.Run.Text | Where-Object { ([string]$_) -ceq '=================== FAILED (collectors) ===================' }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_) -cmatch '^Exit code 5: ' }) | Should -HaveCount 1 -Because $Why
        $Case.Run.ExitCode | Should -Be 5 -Because $Why
    }

    It 'ends with exit 2 and names each subscription it did not reach under Not Collected, in a <Mode> run' -ForEach @(
        @{ Mode = 'sequential'; Streams = 1; Names = 'Sub B, Sub C' }
        @{ Mode = 'parallel'; Streams = 2; Names = 'Sub C' }
    ) {
        $Scenario = @{ NetDownAfterZipIds = @('sub-a'); NoGapIds = @('sub-a'); CollectorIncompleteIds = @('sub-a') }
        $Case = script:Invoke-Case -Scenario $Scenario -Streams $Streams
        $Why = [string[]]$Case.Run.Text -join "`n"
        $Case.NotCollected | Should -HaveCount 1 -Because $Why
        $Case.NotCollected[0] | Should -MatchExactly ('^Not Collected:\s+\d+ \(' + [regex]::Escape($Names) + '\) ') -Because $Why
        # The run had the collector's entry as well: its line, the banner, and the line that says which exit code wins.
        @($Case.Run.Text | Where-Object { ([string]$_).Contains($script:EntryLine, [System.StringComparison]::Ordinal) }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_) -ceq '=================== FAILED (collectors) ===================' }) | Should -HaveCount 1 -Because $Why
        @($Case.Run.Text | Where-Object { ([string]$_) -cmatch '^Exit code 2 takes priority over exit code 5' }) | Should -HaveCount 1 -Because $Why
        $Case.Run.ExitCode | Should -Be 2 -Because $Why
    }
}
