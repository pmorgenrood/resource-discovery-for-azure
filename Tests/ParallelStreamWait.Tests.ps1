# Parallel-streams wait tests
#
# The parallel wrapper waits for its stream jobs and then reads each stream's
# summary. These tests hold one stream's job in a state other than Running once
# the other stream has finished:
#   - Blocked: the stream's run shows a prompt (three in a row). The wrapper's
#     Receive-Job answers each one (this process is non-interactive, so each
#     Read-Host fails), and the stream goes on. The wrapper must wait for it and
#     collect every subscription.
#   - Worker gone: the stream's worker process is killed, as by the out-of-memory
#     killer. PowerShell keeps that job Running for about 60 seconds and then
#     fails it. The run must end and report the stream as failed.
# And one stream whose network wait gives up (Azure could not be reached for
# 10 minutes) while it collects a subscription: that run is the network's, not
# the subscription's, so its count of failed runs must not go up; three outages
# at the same subscription would otherwise reach the retry limit. The run
# names that subscription, and the ones the stream did not reach, under Not
# Collected (as a sequential run does), not as failed.
# And one stream that gave up a call which still waits, and then cannot write
# its summary: its worker must still end its own process, so the run ends.
#
# Every run is Run-AllSubscriptions.ps1 itself, started as its own pwsh process
# (stdin closed) from a copy of the tool whose ResourceInventory.ps1 is a
# stand-in. Azure is a set of stand-in Az modules and an az.ps1, found first on
# the module path and PATH of that process. The process's home is a scratch
# folder, so the run writes its inventory root under it. On Windows the wrapper
# writes to C:\InventoryReports instead, so these tests run there only with
# RDA_TEST_WINDOWS_WRAPPER=1 and no C:\InventoryReports yet: each test makes that
# folder and removes it after (Tests/Helpers/WrapperProcessHarness.ps1).
#
# Run with: Invoke-Pester ./Tests/ParallelStreamWait.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('ParallelStreamWait_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'

    # The tool copy with its stand-in ResourceInventory.ps1, and stand-in Azure
    # (Tests/Helpers/WrapperProcessHarness.ps1).
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    # The resume state the network test seeds and reads.
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')

    # A fresh home (its InventoryReports folder is the run's inventory root) and
    # scenario for each test: subscriptions A, B and C, so stream 0 holds A and C
    # and stream 1 holds B.
    function script:New-Case
    {
        param([string[]]$PromptIds = @(), [string[]]$DieIds = @(), [string[]]$NetDownIds = @(), [string[]]$StuckIds = @(), [string[]]$SummaryBlockedIds = @())
        $script:CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:CaseHome -Force | Out-Null
        # The run's inventory root (C:\InventoryReports on Windows), made here and
        # removed after the test only when this test made it.
        $script:Root = Get-RdaWrapperInventoryRoot -CaseHome $script:CaseHome
        $script:Marker = New-RdaWrapperInventoryRoot -Root $script:Root
        $script:Scenario = Join-Path $script:CaseHome 'scenario.json'
        $ScenarioJson = [pscustomobject]@{
            Tenant        = $script:Tenant
            Subscriptions = @('A', 'B', 'C' | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Sub ' + $_) } })
            PromptIds     = @($PromptIds)
            DieIds        = @($DieIds)
            NetDownIds    = @($NetDownIds)
            StuckIds      = @($StuckIds)
            SummaryBlockedIds = @($SummaryBlockedIds)
        } | ConvertTo-Json -Depth 4
        Set-Content -LiteralPath $script:Scenario -Value ([string]$ScenarioJson) -Encoding utf8
    }

    # One run of the wrapper as its own process, stdin closed. A run that has not
    # ended after $TimeoutSeconds is stopped and the test fails.
    function script:Invoke-Wrapper
    {
        param([int]$TimeoutSeconds = 180)
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $script:CaseHome -Scenario $script:Scenario -Tenant $script:Tenant -Streams 2 -TimeoutSeconds $TimeoutSeconds
        if (-not $Run.Ended) { throw ('The wrapper run did not end within {0} seconds.' -f [string]($TimeoutSeconds)) }
        return $Run
    }

    # The ids of the subscriptions a run started to collect, sorted.
    function script:Get-Collected
    {
        param($Run)
        @($Run.Text | ForEach-Object { if ($_ -match '^\[stream-\d+\] processing \(\d+ of \d+\): .+ \((sub-[a-z]+)\)$') { $Matches[1] } } | Sort-Object)
    }
    function script:Get-NoSummaryLines { param($Run) @($Run.Text | Where-Object { $_ -like '`[stream-*`] WARNING: no summary file at *' }) }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

# On Windows only with RDA_TEST_WINDOWS_WRAPPER=1 (Get-RdaWrapperProcessSkip).
Describe 'The parallel wrapper waits for every stream job to finish' {
    BeforeEach {
        $script:Marker = $null
        $script:Skip = Get-RdaWrapperProcessSkip
    }

    AfterEach {
        if ($script:Marker) { $null = Remove-RdaWrapperInventoryRoot -Root $script:Root -Marker $script:Marker }
    }

    It 'waits for a stream whose job is Blocked on a prompt, and collects every subscription' {
        if ($script:Skip) { Set-ItResult -Skipped -Because $script:Skip; return }
        script:New-Case -PromptIds 'sub-a'
        $Run = script:Invoke-Wrapper
        script:Get-Collected $Run | Should -Be @('sub-a', 'sub-b', 'sub-c')
        script:Get-NoSummaryLines $Run | Should -BeNullOrEmpty
        # Each prompt was shown by the wrapper's Receive-Job and failed there.
        @(Get-Content -LiteralPath (Join-Path $script:CaseHome 'answered-sub-a')) | Should -HaveCount 3
        @($Run.Text | Where-Object { $_ -like 'Subscriptions Failed:*' }) | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $script:Root -Recurse -File -Filter 'ResourcesReport_*.zip') | Should -HaveCount 3
        $Run.ExitCode | Should -Be 0
    }

    It 'ends when a stream''s worker process dies, and reports that stream as failed' {
        if ($script:Skip) { Set-ItResult -Skipped -Because $script:Skip; return }
        script:New-Case -DieIds 'sub-a'
        # PowerShell fails the job about 60 seconds after its worker died.
        $Run = script:Invoke-Wrapper -TimeoutSeconds 180
        script:Get-Collected $Run | Should -Be @('sub-a', 'sub-b')
        script:Get-NoSummaryLines $Run | Should -HaveCount 1
        script:Get-NoSummaryLines $Run | Should -BeLike '`[stream-0`] WARNING: no summary file at *'
        # The job line names the stream, as the [stream-N] lines around it do.
        @($Run.Text | Where-Object { $_ -like '`[stream-*`] job ended in state *' }) | Should -Be @('[stream-0] job ended in state Failed')
        # A stream with no summary is named as not confirmed, not as failed (#66).
        @($Run.Text | Where-Object { $_ -like 'Stream Summary Missing:*stream-0 (2 subscription(s) not confirmed;*' }) | Should -HaveCount 1
        # Then each of its subscriptions by name and id, and none of the other stream's.
        $Why = [string[]]$Run.Text -join "`n"
        $At = [array]::FindIndex([string[]]$Run.Text, [Predicate[string]] { param($Line) $Line -like 'Stream Summary Missing:*' })
        @($Run.Text[($At + 1)..($At + 2)]) | Should -Be @('    - Sub A (sub-a)', '    - Sub C (sub-c)') -Because $Why
        $Run.Text[$At + 3] | Should -BeLike 'Resume State:*' -Because $Why
        # RunSummary.log in the consolidated zip names them too, as not confirmed and not as failed.
        $Zip = @(Get-ChildItem -LiteralPath $script:Root -File -Filter 'AllSubscriptions_*.zip')
        $Zip | Should -HaveCount 1 -Because $Why
        Expand-Archive -LiteralPath $Zip[0].FullName -DestinationPath (Join-Path $script:CaseHome 'opened')
        $Log = @(Get-Content -LiteralPath (Join-Path $script:CaseHome 'opened/RunSummary.log'))
        $Log | Should -Contain '  Not confirmed : 2 (their stream left no summary that could be read; look for their reports in this zip)' -Because ($Log -join "`n")
        $Log | Should -Contain '  Failed    : 0'
        $From = [array]::IndexOf([string[]]$Log, 'Not confirmed (detail):')
        @($Log[($From + 1)..($Log.Count - 1)]) | Should -Be @('  - Sub A (sub-a)', '  - Sub C (sub-c)') -Because ($Log -join "`n")
        # The exit code and the retry list.
        $Run.ExitCode | Should -Be 2
        @(Get-FailedAttempts -Path (Get-ResumeStatePath -InventoryRoot $script:Root -Tenant $script:Tenant) -Tenant $script:Tenant | ForEach-Object { [string]$_.Id } | Sort-Object) | Should -Be @('sub-a', 'sub-c')
    }

    It 'does not count the current subscription when the network budget ends' {
        if ($script:Skip) { Set-ItResult -Skipped -Because $script:Skip; return }
        script:New-Case -NetDownIds 'sub-a'
        # Two failed runs of sub-a before this run.
        $State = Get-ResumeStatePath -InventoryRoot $script:Root -Tenant $script:Tenant
        Save-CompletedSubscriptionIds -Path $State -Tenant $script:Tenant -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; LastFailedAt = (Get-Date).ToString('o'); Reason = 'an earlier failure'; Attempts = 2 })
        $Run = script:Invoke-Wrapper
        $Entry = @(Get-FailedAttempts -Path $State -Tenant $script:Tenant | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-a' })
        $Entry | Should -HaveCount 1 -Because ([string[]]$Run.Text -join "`n")
        [int]$Entry[0].Attempts | Should -Be 2
        # Sub A (stopped while collected) and Sub C (after it in the same
        # stream) are named as not collected, as in a sequential run, not as
        # failed.
        @($Run.Text | Where-Object { ([string]$_).StartsWith('Subscriptions Failed:', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0 -Because ([string[]]$Run.Text -join "`n")
        $NotCollected = @($Run.Text | Where-Object { ([string]$_).StartsWith('Not Collected:', [System.StringComparison]::OrdinalIgnoreCase) })
        $NotCollected | Should -HaveCount 1 -Because ([string[]]$Run.Text -join "`n")
        $NotCollected[0] | Should -MatchExactly 'Sub\ A'
        $NotCollected[0] | Should -MatchExactly 'Sub\ C'
    }

    It 'ends when a stream with a given-up call still waiting cannot write its summary' {
        if ($script:Skip) { Set-ItResult -Skipped -Because $script:Skip; return }
        # Stream 1 holds sub-b alone.
        script:New-Case -StuckIds 'sub-b' -SummaryBlockedIds 'sub-b'
        $Run = script:Invoke-Wrapper -TimeoutSeconds 240
        $Why = [string[]]$Run.Text -join "`n"
        @($Run.Text | Where-Object { ([string]$_).StartsWith('[stream-1] FATAL: could not write stream summary to ', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        script:Get-NoSummaryLines $Run | Should -MatchExactly '^\[stream-1\] WARNING: no summary file at '
        @($Run.Text | Where-Object { ([string]$_) -cmatch '^Stream Summary Missing:.*stream-1 \(1 subscription\(s\) not confirmed;' }) | Should -HaveCount 1 -Because $Why
        # The worker ends its own process (Exit-RdaProcess), so PowerShell reads its job
        # as one whose process ended abnormally: Failed. A plain exit ends only the
        # worker's script, and its job is then Completed.
        @($Run.Text | Where-Object { ([string]$_) -ceq '[stream-1] job ended in state Failed' }) | Should -HaveCount 1 -Because $Why
        # And the worker process is gone once the run has ended.
        $WorkerPid = [int](Get-Content -LiteralPath (Join-Path $script:CaseHome 'stuck-sub-b.pid'))
        for ($I = 0; $I -lt 60 -and $null -ne (Get-Process -Id $WorkerPid -ErrorAction SilentlyContinue); $I++) { Start-Sleep -Milliseconds 500 }
        Get-Process -Id $WorkerPid -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the stream worker that holds the stuck call must end its own process'
    }
}
