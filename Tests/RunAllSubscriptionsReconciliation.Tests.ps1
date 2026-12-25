# Run-AllSubscriptions.ps1 Reconciliation Logic Tests
#
# Unit-tests small, self-contained functions in Run-AllSubscriptions.ps1 in
# isolation, without running the wrapper itself (which requires a live Azure
# session, a tenant, and spins up real -Resume state / background jobs).
#
#   - Get-StreamResumeStateFiles: discovers every per-stream resume-state
#     file on disk for a tenant (fixes the "orphaned resume files when
#     -ParallelStreams shrinks across -Resume" bug: iterating 0..StreamCount-1
#     missed files left behind by an earlier, larger-StreamCount run).
#   - Merge-FailedAttempts: reconciles FailedAttempts entries gathered from
#     multiple streams against the unified CompletedIds list, keeping the
#     MOST RECENT LastFailedAt when the same sub Id appears more than once
#     (fixes the "stale failure metadata won reconciliation" bug: the old
#     inline code sorted by Attempts count instead of LastFailedAt recency).
#   - Get-WrapperExitCode: decides the wrapper's machine-facing exit code
#     (0/3/4/5) from two independent health signals - auth-skip (Metrics
#     and/or Consumption skipped for lack of a usable Azure token) and
#     collector failures (a Services/*/*.ps1 collector threw). Guards
#     against one problem masking the other in the exit code when both occur
#     in the same run.
#
# Run with: Invoke-Pester ./Tests/RunAllSubscriptionsReconciliation.Tests.ps1 -Output Detailed
#
# The functions under test used to be defined inline in Run-AllSubscriptions.ps1,
# whose body executes side-effecting code immediately after its param() block
# (pre-flight checks, tenant resolution, az/Az PowerShell auth) - so this test
# had to AST-parse the script and dot-source only the target functions. They
# now live in Functions/RunAllSubscriptions.Functions.ps1, a definitions-only
# file with NO top-level side effects, so we can dot-source it wholesale here.
# The same file is dot-sourced at runtime by both Run-AllSubscriptions.ps1 and
# its stream worker, so this test exercises the exact code that ships.

# The resume-state reads lifted from the wrapper read $ResumeScope through dynamic scope.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'ResumeScope', Justification = 'The dot-sourced state reads use it through dynamic scope.')]
param()

BeforeAll {
    $script:FunctionsPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1'
    if (-not (Test-Path $script:FunctionsPath))
    {
        throw "Could not find shared functions file at $script:FunctionsPath"
    }
    . $script:FunctionsPath

    # Resolve-AccessPreflight (tested below) lives in Common.Functions.ps1,
    # which the wrapper also dot-sources.
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')

    # Guard: the functions under test must be defined by the shared file. If a
    # future change renames or removes one, fail loudly here rather than with a
    # confusing "command not found" mid-test.
    $TargetFunctions = @('Get-StreamResumeStateFiles', 'Merge-FailedAttempts', 'Get-WrapperExitCode', 'Add-FailedAttempt', 'Remove-FailedAttempt')
    foreach ($Fn in $TargetFunctions)
    {
        if (-not (Get-Command $Fn -CommandType Function -ErrorAction SilentlyContinue))
        {
            throw "Expected function '$Fn' to be defined by $script:FunctionsPath, but it was not. Has it been renamed or removed?"
        }
    }

    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestRoot = Join-Path $TmpBase ("RunAllSubsReconTest_" + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestRoot -Force | Out-Null
}

AfterAll {
    if ($script:TestRoot -and (Test-Path $script:TestRoot))
    {
        Remove-Item -Path $script:TestRoot -Recurse -Force
    }
}

Describe 'Get-StreamResumeStateFiles' {
    BeforeEach {
        # Isolate each test in its own subdirectory so file listings never
        # bleed between tests.
        $script:CaseDir = Join-Path $script:TestRoot ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:CaseDir -Force | Out-Null
    }

    AfterEach {
        if (Test-Path $script:CaseDir) { Remove-Item -Path $script:CaseDir -Recurse -Force }
    }

    It 'Finds every per-stream resume file for the tenant, including stream numbers beyond the current run''s StreamCount' {
        $Tenant = 'tenant-abc'
        # Simulate an earlier run that used -ParallelStreams 4 (streams 0-3),
        # then a later run using -ParallelStreams 2. All four files must still
        # be discovered so their data is not silently dropped/orphaned.
        0..3 | ForEach-Object {
            Set-Content -Path (Join-Path $script:CaseDir (".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-$_.json")) -Value '{}'
        }
        $Files = Get-StreamResumeStateFiles -InventoryRoot $script:CaseDir -Tenant $Tenant
        $Files.Count | Should -Be 4 -Because 'all four per-stream files (0-3) must be discovered regardless of the current run''s -ParallelStreams value'
    }

    It 'Does not return resume files belonging to a different tenant' {
        $Tenant = 'tenant-abc'
        Set-Content -Path (Join-Path $script:CaseDir ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-0.json") -Value '{}'
        Set-Content -Path (Join-Path $script:CaseDir ".resume-state-other-tenant-stream-0.json") -Value '{}'
        $Files = Get-StreamResumeStateFiles -InventoryRoot $script:CaseDir -Tenant $Tenant
        $Files.Count | Should -Be 1
        $Files[0].Name | Should -Be ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-0.json"
    }

    It 'Does not return the unified (non-stream) resume-state file' {
        $Tenant = 'tenant-abc'
        Set-Content -Path (Join-Path $script:CaseDir ".resume-state-$Tenant.json") -Value '{}'
        Set-Content -Path (Join-Path $script:CaseDir ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-0.json") -Value '{}'
        $Files = Get-StreamResumeStateFiles -InventoryRoot $script:CaseDir -Tenant $Tenant
        $Files.Count | Should -Be 1
        $Files[0].Name | Should -Be ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-0.json"
    }

    It 'Returns an empty array (not $null / an error) when no per-stream files exist' {
        $Files = @(Get-StreamResumeStateFiles -InventoryRoot $script:CaseDir -Tenant 'tenant-with-no-files')
        $Files.Count | Should -Be 0
    }
}

Describe 'Merge-FailedAttempts' {
    It 'Keeps the entry with the MOST RECENT LastFailedAt when the same sub Id fails in multiple streams (regression guard for the stale-failure-wins bug)' {
        # This is the exact shape of the original bug: a sub with a HIGH
        # Attempts count but an OLD LastFailedAt must NOT beat a sub entry
        # with a LOW Attempts count but a NEWER LastFailedAt. Recency must
        # win, not attempt count.
        $Stale = [pscustomobject]@{ Id = 'sub-1'; Name = 'Sub One'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'stale-old-failure'; Attempts = 5 }
        $Fresh = [pscustomobject]@{ Id = 'sub-1'; Name = 'Sub One'; LastFailedAt = '2026-06-01T00:00:00Z'; Reason = 'fresh-new-failure'; Attempts = 1 }

        $Result = Merge-FailedAttempts -ExistingFailedAttempts @($Stale) -StreamFailedAttempts @($Fresh) -CompletedIds @()

        $Result.Count | Should -Be 1
        $Result[0].Reason | Should -Be 'fresh-new-failure' -Because 'the most recent LastFailedAt must win regardless of Attempts count'
    }

    It 'Drops a failed attempt entirely once its sub Id appears in CompletedIds' {
        $Failure = [pscustomobject]@{ Id = 'sub-2'; Name = 'Sub Two'; LastFailedAt = '2026-06-01T00:00:00Z'; Reason = 'transient'; Attempts = 1 }
        $Result = Merge-FailedAttempts -ExistingFailedAttempts @($Failure) -StreamFailedAttempts @() -CompletedIds @('sub-2')
        $Result.Count | Should -Be 0 -Because 'a sub that later completed successfully must not remain in FailedAttempts'
    }

    It 'Drops a failed attempt from CompletedIds even when there are zero new stream failures (pure prune path)' {
        $StaleFailure = [pscustomobject]@{ Id = 'sub-3'; Name = 'Sub Three'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'old'; Attempts = 2 }
        $StillFailing = [pscustomobject]@{ Id = 'sub-4'; Name = 'Sub Four'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'old'; Attempts = 2 }
        $Result = Merge-FailedAttempts -ExistingFailedAttempts @($StaleFailure, $StillFailing) -StreamFailedAttempts @() -CompletedIds @('sub-3')
        $Result.Count | Should -Be 1
        $Result[0].Id | Should -Be 'sub-4' -Because 'only the completed sub should be pruned; the still-failing sub must remain'
    }

    It 'Preserves failures for subs not present in CompletedIds and not touched by any stream' {
        $Untouched = [pscustomobject]@{ Id = 'sub-5'; Name = 'Sub Five'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'unrelated'; Attempts = 1 }
        $NewFailure = [pscustomobject]@{ Id = 'sub-6'; Name = 'Sub Six'; LastFailedAt = '2026-06-01T00:00:00Z'; Reason = 'new'; Attempts = 1 }
        $Result = Merge-FailedAttempts -ExistingFailedAttempts @($Untouched) -StreamFailedAttempts @($NewFailure) -CompletedIds @()
        $Result.Count | Should -Be 2
        ($Result | Where-Object { $_.Id -eq 'sub-5' }) | Should -Not -BeNullOrEmpty
        ($Result | Where-Object { $_.Id -eq 'sub-6' }) | Should -Not -BeNullOrEmpty
    }

    It 'Returns an empty array when there are no existing failures and no stream failures' {
        $Result = @(Merge-FailedAttempts -ExistingFailedAttempts @() -StreamFailedAttempts @() -CompletedIds @())
        $Result.Count | Should -Be 0
    }
}

Describe 'Get-WrapperExitCode' {
    It 'Returns 0 when neither auth-skip nor collector failures occurred' {
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false | Should -Be 0
    }

    It 'Returns 3 when only auth-skip occurred' {
        Get-WrapperExitCode -AuthSkipped $true -CollectorsFailed $false | Should -Be 3
    }

    It 'Returns 4 when only collector failures occurred' {
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $true | Should -Be 4
    }

    It 'Returns 5 when BOTH auth-skip and collector failures occurred (regression guard for the masking bug)' {
        # This is the exact case the fix addresses: a plain if/elseif chain
        # ordered by which code was added first would let 3 mask 4 (or vice
        # versa) and silently drop one signal from the exit code. Both
        # problems occurring together must be distinctly detectable by
        # anything that only checks the exit code.
        Get-WrapperExitCode -AuthSkipped $true -CollectorsFailed $true | Should -Be 5 -Because 'neither failure signal may be silently dropped when both occur in the same run'
    }

    It 'Returns 2 when a subscription failed, whatever else happened (a failed run is never reported as clean)' -ForEach @(
        @{ Auth = $false; Collectors = $false }
        @{ Auth = $true; Collectors = $false }
        @{ Auth = $false; Collectors = $true }
        @{ Auth = $true; Collectors = $true }
    ) {
        Get-WrapperExitCode -AuthSkipped $Auth -CollectorsFailed $Collectors -SubscriptionsFailed $true | Should -Be 2
    }

    It 'Is 2 when the wrapper lists a failed subscription' {
        $Text = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Text | Should -Match '\$WrapperExitCode = Get-WrapperExitCode [^\r\n]*-SubscriptionsFailed \(\$SubscriptionsFailed'
    }

    It 'Get-WrapperExitCodeSummary says what exit <Code> means (auth <Auth>, collectors <Collectors>, failed <Failed>, zip <Zip>)' -ForEach @(
        @{ Auth = $false; Collectors = $false; Failed = $false; Zip = $true; Code = 0; First = 'Exit code 0: clean run, no failures of any kind.'; Also = $null }
        @{ Auth = $true; Collectors = $false; Failed = $false; Zip = $true; Code = 3; First = 'Exit code 3: Metrics and/or Consumption were skipped for a sign-in problem (see FAILED (auth)); the rest of the report was made.'; Also = $null }
        @{ Auth = $false; Collectors = $true; Failed = $false; Zip = $true; Code = 4; First = 'Exit code 4: one or more collectors failed (see FAILED (collectors)); the rest of the report was made.'; Also = $null }
        @{ Auth = $true; Collectors = $true; Failed = $false; Zip = $true; Code = 5; First = 'Exit code 5: Metrics and/or Consumption were skipped for a sign-in problem and one or more collectors failed (see FAILED (auth) and FAILED (collectors)); the rest of the report was made.'; Also = $null }
        @{ Auth = $false; Collectors = $false; Failed = $true; Zip = $true; Code = 2; First = 'Exit code 2: one or more subscriptions failed (see Subscriptions Failed); the consolidated zip holds the reports of the subscriptions that worked.'; Also = $null }
        @{ Auth = $false; Collectors = $false; Failed = $true; Zip = $false; Code = 2; First = 'Exit code 2: one or more subscriptions failed (see Subscriptions Failed); no consolidated zip was made.'; Also = $null }
        @{ Auth = $true; Collectors = $false; Failed = $true; Zip = $true; Code = 2; First = 'Exit code 2: one or more subscriptions failed (see Subscriptions Failed); the consolidated zip holds the reports of the subscriptions that worked.'; Also = 'Exit code 2 takes priority over exit code 3, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem.' }
        @{ Auth = $false; Collectors = $true; Failed = $true; Zip = $true; Code = 2; First = 'Exit code 2: one or more subscriptions failed (see Subscriptions Failed); the consolidated zip holds the reports of the subscriptions that worked.'; Also = 'Exit code 2 takes priority over exit code 4, which this run also has: one or more collectors failed.' }
        @{ Auth = $true; Collectors = $true; Failed = $true; Zip = $false; Code = 2; First = 'Exit code 2: one or more subscriptions failed (see Subscriptions Failed); no consolidated zip was made.'; Also = 'Exit code 2 takes priority over exit code 5, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem and one or more collectors failed.' }
    ) {
        Get-WrapperExitCode -AuthSkipped $Auth -CollectorsFailed $Collectors -SubscriptionsFailed $Failed | Should -Be $Code
        $Lines = @(Get-WrapperExitCodeSummary -AuthSkipped $Auth -CollectorsFailed $Collectors -SubscriptionsFailed $Failed -ReportMade $Zip)
        $Lines[0] | Should -BeExactly $First
        if ($null -eq $Also) { $Lines.Count | Should -Be 1 } else { $Lines.Count | Should -Be 2; $Lines[1] | Should -BeExactly $Also }
    }

    It 'Get-WrapperExitCodeSummary keeps exit 0 for a run that skipped subscriptions as not readable, but does not call it clean: it says how many (<Count>)' -ForEach @(
        @{ Count = 1 }
        @{ Count = 3 }
        @{ Count = 12 }
    ) {
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false | Should -Be 0
        $Lines = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -NotReadableSkipped $Count)
        $Lines.Count | Should -Be 1
        $Lines[0] | Should -BeExactly ('Exit code 0: completed; {0} subscription(s) skipped as not readable (listed above).' -f $Count)
        $Lines[0] | Should -Not -Match 'clean'
    }

    It 'Get-WrapperExitCodeSummary says clean run when no subscription was skipped as not readable, and a skip changes the lines of no other exit code' {
        $Clean = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -NotReadableSkipped 0)
        $Clean.Count | Should -Be 1
        $Clean[0] | Should -BeExactly 'Exit code 0: clean run, no failures of any kind.'
        foreach ($Case in @(
                @{ AuthSkipped = $true; CollectorsFailed = $false }
                @{ AuthSkipped = $false; CollectorsFailed = $true }
                @{ AuthSkipped = $true; CollectorsFailed = $true }
                @{ AuthSkipped = $false; CollectorsFailed = $false; SubscriptionsFailed = $true }
                @{ AuthSkipped = $false; CollectorsFailed = $false; OtherReasons = @('a per-stream resume state file is kept (named above)') }
                @{ AuthSkipped = $false; CollectorsFailed = $false; NetworkStopped = $true }
            ))
        {
            $Without = @(Get-WrapperExitCodeSummary @Case)
            $Without[0] | Should -Not -Match '^Exit code 0'
            (@(Get-WrapperExitCodeSummary @Case -NotReadableSkipped 3) -join "`n") | Should -BeExactly ($Without -join "`n")
        }
    }

    It 'Is given by the wrapper the count of the subscriptions the end of the run lists as not readable' {
        $Text = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Text | Should -MatchExactly ([regex]::Escape('$NotReadableSkippedCount = @(if ($null -ne $AccessDecision) { @($AccessDecision.Inaccessible) | Where-Object { $null -ne $_ } }).Count'))
        $Text | Should -MatchExactly '\$ExitCodeLines = @\(Get-WrapperExitCodeSummary [^\r\n]*-NotReadableSkipped \$NotReadableSkippedCount -NetworkStopped \(\$NetworkStopKept\.Count -gt 0\)\)'
        # The list at the end of the run counts the same entries.
        $Common = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1') -Raw
        $Common | Should -MatchExactly ([regex]::Escape('$Skipped = @(if ($null -ne $Decision) { @($Decision.Inaccessible) | Where-Object { $null -ne $_ } })'))
        $Text | Should -MatchExactly ([regex]::Escape('Write-SkippedSubscriptionSummary -Decision $AccessDecision '))
    }

    It 'Get-WrapperExitCodeSummary names a stream summary that could not be read, not as failed subscriptions (zip <Zip>)' -ForEach @(
        @{ Zip = $true; Tail = 'check the consolidated zip for their reports' }
        @{ Zip = $false; Tail = 'no consolidated zip was made' }
    ) {
        $Streams = @([pscustomobject]@{ StreamId = 1; SubCount = 3 })
        $Lines = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $true -UnreadableStreams $Streams -ReportMade $Zip)
        $Lines | Should -Be @(
            ('Exit code 2: the summary of stream 1 could not be read; its 3 subscription(s) are not confirmed; {0}.' -f $Tail)
            'Exit code 2 takes priority over exit code 4, which this run also has: one or more collectors failed.'
        )
        $Both = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -SubscriptionsFailed $true -UnreadableStreams $Streams -ReportMade $Zip)
        $Both.Count | Should -Be 2
        $Both[0] | Should -Match '^Exit code 2: one or more subscriptions failed \(see Subscriptions Failed\)'
        $Both[1] | Should -Match '^Exit code 2: the summary of stream 1 could not be read'
    }

    It 'Get-WrapperExitCodeSummary gives exit 2 with one line for each other cause the wrapper names, and none for a blank one' {
        $Lines = @(Get-WrapperExitCodeSummary -AuthSkipped $true -CollectorsFailed $false -OtherReasons @('the resume state could not be saved (see the FAILED banner above)', '', 'a per-stream resume state file is kept (named above)'))
        $Lines | Should -Be @(
            'Exit code 2: the resume state could not be saved (see the FAILED banner above).'
            'Exit code 2: a per-stream resume state file is kept (named above).'
            'Exit code 2 takes priority over exit code 3, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem.'
        )
    }

    It 'Get-WrapperExitCodeSummary says a stream summary that is missing is missing, not that it could not be read (zip <Zip>)' -ForEach @(
        @{ Zip = $true; Tail = 'check the consolidated zip for their reports' }
        @{ Zip = $false; Tail = 'no consolidated zip was made' }
    ) {
        $Streams = @(
            [pscustomobject]@{ StreamId = 0; SubCount = 2; Reason = 'Missing' }
            [pscustomobject]@{ StreamId = 1; SubCount = 3; Reason = 'Unreadable' }
        )
        $Lines = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -UnreadableStreams $Streams -ReportMade $Zip)
        $Lines | Should -Be @(
            ('Exit code 2: the summary of stream 0 is missing; its 2 subscription(s) are not confirmed; {0}.' -f $Tail)
            ('Exit code 2: the summary of stream 1 could not be read; its 3 subscription(s) are not confirmed; {0}.' -f $Tail)
        )
    }

    It 'Names each subscription a stream with no readable summary had to collect in this run, by name and id' {
        $Unreadable = @([pscustomobject]@{ StreamId = 0; SubCount = 1; Reason = 'Missing' }, [pscustomobject]@{ StreamId = 2; SubCount = 2; Reason = 'Unreadable' })
        $Streams = @(
            # Sub A of stream 0 was completed before this run, so the stream had only Sub D to collect.
            [pscustomobject]@{ StreamId = 0; ExpectedIds = @('id-d'); Subs = @([pscustomobject]@{ Id = 'id-a'; Name = 'Sub A' }, [pscustomobject]@{ Id = 'id-d'; Name = 'Sub D' }) }
            [pscustomobject]@{ StreamId = 1; ExpectedIds = @('id-b'); Subs = @([pscustomobject]@{ Id = 'id-b'; Name = 'Sub B' }) }
            [pscustomobject]@{ StreamId = 2; ExpectedIds = @('id-c', 'id-e'); Subs = @([pscustomobject]@{ Id = 'id-c'; Name = 'Sub C' }, [pscustomobject]@{ Id = 'id-e'; Name = 'Sub E' }) }
        )
        $Subs = @(Get-UnconfirmedStreamSubscription -UnreadableStreams $Unreadable -StreamSummaries $Streams)
        @($Subs | ForEach-Object { '{0} {1} {2}' -f $_.StreamId, $_.Name, $_.Id }) | Should -Be @('0 Sub D id-d', '2 Sub C id-c', '2 Sub E id-e')
        @(Get-UnconfirmedStreamSubscription -UnreadableStreams @() -StreamSummaries $Streams).Count | Should -Be 0
        @(Write-UnreadableStreamSummary -UnreadableStreams $Unreadable -Unconfirmed $Subs -ZipText 'check the consolidated zip' 6>&1 | ForEach-Object { [string]$_ }) | Should -Be @(
            'Stream Summary Missing:    stream-0 (1 subscription(s) not confirmed; check the consolidated zip)'
            '    - Sub D (id-d)'
            'Stream Summary Unreadable: stream-2 (2 subscription(s) not confirmed; check the consolidated zip)'
            '    - Sub C (id-c)'
            '    - Sub E (id-e)'
        )
    }

    It 'Names them at each stop that comes before the summary too' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Calls = { param($Name) @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq $Name }, $true)) }
        $Gap = @(& $Calls 'Get-WrapperExitCodeSummary' | Where-Object { $_.Extent.Text -match '-VerificationGap \$true' })
        $Gap.Count | Should -Be 2
        $Named = @(& $Calls 'Write-UnreadableStreamSummary')
        $Named.Count | Should -Be 3
        $Common = '-UnreadableStreams $UnreadableStreamSummaries -Unconfirmed $UnconfirmedSubs -ZipText '
        foreach ($Index in 0, 1)
        {
            $Named[$Index].Extent.Text | Should -BeExactly ("Write-UnreadableStreamSummary $Common'no consolidated zip was made'")
            $Gap[$Index].Extent.StartLineNumber - $Named[$Index].Extent.StartLineNumber | Should -BeIn (1..12)
        }
        $Named[2].Extent.Text | Should -BeExactly ("Write-UnreadableStreamSummary $Common" + '$UnreadableZipText')
    }

    It 'Get-WrapperExitCodeSummary describes the verification-gap stop (auth <Auth>, collectors <Collectors>, failed <Failed>)' -ForEach @(
        @{ Auth = $false; Collectors = $false; Failed = $false; Also = @() }
        @{ Auth = $true; Collectors = $false; Failed = $false; Also = @('Exit code 2 takes priority over exit code 3, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem.') }
        @{ Auth = $true; Collectors = $true; Failed = $true; Also = @('Exit code 2: one or more subscriptions failed (see Subscriptions Failed); no consolidated zip was made.', 'Exit code 2 takes priority over exit code 5, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem and one or more collectors failed.') }
    ) {
        $Lines = @(Get-WrapperExitCodeSummary -AuthSkipped $Auth -CollectorsFailed $Collectors -SubscriptionsFailed $Failed -VerificationGap $true -ReportMade $false)
        $Lines | Should -Be (@('Exit code 2: a report is missing (verification gap, see Per-subscription output verification failed); no consolidated zip was made.') + $Also)
    }

    It 'Get-WrapperExitCode and its summary give 3 (5 with a collector failure) for a kept report the network stop left incomplete' {
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false -NetworkStopped $true | Should -Be 3
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $true -NetworkStopped $true | Should -Be 5
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false -NetworkStopped $true -SubscriptionsFailed $true | Should -Be 2
        @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -NetworkStopped $true) | Should -Be @(
            'Exit code 3: Azure could not be reached for the whole network wait while one or more subscriptions were collected; their reports are kept but incomplete (see Stopped By Network); the rest of the report was made.'
        )
        @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -NetworkStopped $true -OtherReasons @('a subscription was not collected because Azure could not be reached (see Not Collected)')) | Should -Be @(
            'Exit code 2: a subscription was not collected because Azure could not be reached (see Not Collected).'
            'Exit code 2 takes priority over exit code 3, which this run also has: Azure could not be reached for the whole network wait while one or more subscriptions were collected; their reports are kept but incomplete.'
        )
    }

    It 'Is 3 when the wrapper lists a kept report the network stop left incomplete' {
        $Text = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Text | Should -MatchExactly '\$WrapperExitCode = Get-WrapperExitCode [^\r\n]*-NetworkStopped \(\$NetworkStopKept\.Count -gt 0\)'
        $Text | Should -MatchExactly '\$ExitCodeLines = @\(Get-WrapperExitCodeSummary [^\r\n]*-NetworkStopped \(\$NetworkStopKept\.Count -gt 0\)\)'
    }

    It 'Get-WrapperExitCode and its summary give 1 in place of 0 and 3-5 for a per-stream state file the merge could not move aside, and 2 keeps its code and lines' {
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false -StateFileNotMoved $true | Should -Be 1
        Get-WrapperExitCode -AuthSkipped $true -CollectorsFailed $true -StateFileNotMoved $true | Should -Be 1
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false -NetworkStopped $true -StateFileNotMoved $true | Should -Be 1
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false -SubscriptionsFailed $true -StateFileNotMoved $true | Should -Be 2
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false -ReportsMissing $true -StateFileNotMoved $true | Should -Be 2
        @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -StateFileNotMoved $true -NotReadableSkipped 2) | Should -Be @(
            'Exit code 1: a per-stream state file could not be moved aside (see the ERROR above); the rest of the run went as usual.'
        )
        @(Get-WrapperExitCodeSummary -AuthSkipped $true -CollectorsFailed $true -StateFileNotMoved $true) | Should -Be @(
            'Exit code 1: a per-stream state file could not be moved aside (see the ERROR above); the rest of the run went as usual.'
            'Exit code 1 takes priority over exit code 5, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem and one or more collectors failed.'
        )
        foreach ($Case in @(
                @{ AuthSkipped = $true; CollectorsFailed = $false; SubscriptionsFailed = $true }
                @{ AuthSkipped = $false; CollectorsFailed = $true; OtherReasons = @('a per-stream resume state file is kept (named above)') }
                @{ AuthSkipped = $false; CollectorsFailed = $false; VerificationGap = $true; ReportMade = $false }
            ))
        {
            (@(Get-WrapperExitCodeSummary @Case -StateFileNotMoved $true) -join "`n") | Should -BeExactly (@(Get-WrapperExitCodeSummary @Case) -join "`n")
        }
    }

    It 'Is 1 when the wrapper names a per-stream state file the merge could not move aside, for the exit code and both times for its lines' {
        $Text = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Text | Should -MatchExactly '\$WrapperExitCode = Get-WrapperExitCode [^\r\n]* -StateFileNotMoved \(\$StreamStateNotMoved\.Count -gt 0\)'
        ([regex]::Matches($Text, '\$ExitCodeLines = @\(Get-WrapperExitCodeSummary [^\r\n]* -StateFileNotMoved \(\$StreamStateNotMoved\.Count -gt 0\) ')).Count | Should -Be 2
    }

    # That the wrapper passes its failed subscriptions in is tested by running
    # it, in Tests/ExitCodeCarryOver.Tests.ps1: sequential, one subscription
    # with -ParallelStreams, a failed subscription in a stream, and a stream
    # summary the wrapper cannot read.
}

Describe 'Resolve-StreamSummary (the one reader of a stream summary)' {
    # The summaries are JSON text, parsed as the wrapper parses the file, so
    # the values have the types ConvertFrom-Json gives them.
    BeforeAll {
        $script:GoodRow = '{"Id":"sub-a","Name":"Sub A","Count":3,"Zip":"/reports/a/ResourcesReport_a.zip"}'
        $script:SummaryRunId = '11111111-2222-3333-4444-555555555555'
        # The summary names this run (as the worker writes it) unless the
        # case names its own RunId.
        function script:Read-Case
        {
            param([string]$Json, [string[]]$Expected = @('sub-a'))
            if ($Json -like '{*' -and $Json -notlike '*"RunId"*') { $Json = '{"RunId":"' + $script:SummaryRunId + '",' + $Json.Substring(1) }
            Resolve-StreamSummary -Summary ($Json | ConvertFrom-Json) -RunId $script:SummaryRunId -StreamId '0' -ExpectedIds $Expected
        }
    }

    It 'accepts a good summary and gives back its values with their types' {
        $Json = '{"StreamId":"0","Status":"partial-failure","ResourceCounts":[' + $script:GoodRow + '],"Failed":[{"Id":"sub-b","Name":"Sub B","Reason":"it failed"}],"ConsumptionRecords":7,"ConsumptionFailedSubs":[{"Id":"(auth)","Name":"(all subscriptions)","Message":"m","SubscriptionId":"sub-a"},{"Id":"sub-b","Name":"Sub B","Message":"m","SubscriptionId":""}],"MetricsFailedSubs":[{"Id":"sub-a","Name":"Sub A","Message":"m"}],"CollectorFailures":[{"Id":"sub-a","Module":"VM","Message":"m"}]}'
        $Read = Read-Case -Json $Json -Expected @('sub-a', 'sub-b')
        $Read.Accepted | Should -BeTrue -Because $Read.Reason
        $Read.Status | Should -Be 'partial-failure'
        @($Read.ResourceCounts).Count | Should -Be 1
        $Read.ResourceCounts[0].Count | Should -BeOfType [int]
        $Read.ResourceCounts[0].Count | Should -Be 3
        $Read.ResourceCounts[0].Zip | Should -Be '/reports/a/ResourcesReport_a.zip'
        $Read.Failed[0].Reason | Should -Be 'it failed'
        $Read.ConsumptionRecords | Should -BeOfType [int]
        $Read.ConsumptionRecords | Should -Be 7
        @($Read.ConsumptionFailedSubs).Count | Should -Be 2
        $Read.ConsumptionFailedSubs[0].SubscriptionId | Should -Be 'sub-a'
        @($Read.MetricsFailedSubs).Count | Should -Be 1
        @($Read.CollectorFailures).Count | Should -Be 1
    }

    It 'accepts a summary whose lists and record count are absent, when the stream ran nothing' {
        $Read = Read-Case -Json '{"StreamId":"0","Status":"ok"}' -Expected @()
        $Read.Accepted | Should -BeTrue -Because $Read.Reason
        @($Read.ResourceCounts).Count | Should -Be 0
        $Read.ConsumptionRecords | Should -BeNullOrEmpty
    }

    It 'does not confirm a summary whose <Case>' -ForEach @(
        @{ Case = 'success row has no Count'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Name":"Sub A","Zip":"/r/a.zip"}]}'; Reason = 'success row' }
        @{ Case = 'success row Count is text'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":"abc"}]}'; Reason = 'success row' }
        @{ Case = 'success row Count is below 0'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":-1}]}'; Reason = 'success row' }
        @{ Case = 'success row Count is not a whole number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1.5}]}'; Reason = 'success row' }
        @{ Case = 'success row Count is too big'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":3000000000}]}'; Reason = 'success row' }
        @{ Case = 'success row has no Id'; Json = '{"StreamId":"0","ResourceCounts":[{"Name":"Sub A","Count":1}],"Failed":[{"Id":"sub-a","Name":"Sub A","Reason":"r"}]}'; Reason = 'success row' }
        @{ Case = 'success row Id is a number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":5,"Count":1}],"Failed":[{"Id":"sub-a","Name":"Sub A","Reason":"r"}]}'; Reason = 'success row' }
        @{ Case = 'success row Name is a number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Name":5,"Count":1}]}'; Reason = 'success row' }
        @{ Case = 'success row Zip is a number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1,"Zip":5}]}'; Reason = 'success row' }
        @{ Case = 'success row is not an object'; Json = '{"StreamId":"0","ResourceCounts":["sub-a"],"Failed":[{"Id":"sub-a","Name":"Sub A","Reason":"r"}]}'; Reason = 'success row' }
        @{ Case = 'ResourceCounts is one object, not a list'; Json = '{"StreamId":"0","ResourceCounts":{"Id":"sub-a","Count":1}}'; Reason = 'ResourceCounts is not a list' }
        @{ Case = 'failed row has no Reason'; Json = '{"StreamId":"0","Failed":[{"Id":"sub-a","Name":"Sub A"}]}'; Reason = 'failed row' }
        @{ Case = 'failed row Reason is a number'; Json = '{"StreamId":"0","Failed":[{"Id":"sub-a","Name":"Sub A","Reason":5}]}'; Reason = 'failed row' }
        @{ Case = 'failed row has no Id'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"Failed":[{"Name":"Sub X","Reason":"r"}]}'; Reason = 'failed row' }
        @{ Case = 'Failed is text, not a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"Failed":"none"}'; Reason = 'Failed is not a list' }
        @{ Case = 'ConsumptionRecords is text'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionRecords":"abc"}'; Reason = 'ConsumptionRecords' }
        @{ Case = 'ConsumptionRecords is below 0'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionRecords":-1}'; Reason = 'ConsumptionRecords' }
        @{ Case = 'ConsumptionRecords is not a whole number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionRecords":1.5}'; Reason = 'ConsumptionRecords' }
        @{ Case = 'ConsumptionFailedSubs is one object, not a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":{"Id":"sub-a"}}'; Reason = 'ConsumptionFailedSubs is not a list' }
        @{ Case = 'MetricsFailedSubs is text, not a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"MetricsFailedSubs":"sub-a"}'; Reason = 'MetricsFailedSubs is not a list' }
        @{ Case = 'CollectorFailures is a number, not a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"CollectorFailures":3}'; Reason = 'CollectorFailures is not a list' }
        @{ Case = 'CollectorFailures row has no Id'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"CollectorFailures":[{"Module":"VM","Message":"m"}]}'; Reason = 'CollectorFailures row' }
        @{ Case = 'MetricsFailedSubs row Message is a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"MetricsFailedSubs":[{"Id":"sub-a","Message":["m"]}]}'; Reason = 'MetricsFailedSubs row' }
        @{ Case = 'ConsumptionFailedSubs row is text'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":["sub-a"]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'sign-in row has no SubscriptionId'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":[{"Id":"(auth)","Name":"(all subscriptions)","Message":"m"}]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'sign-in row SubscriptionId is empty'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":[{"Id":"(auth)","Name":"(all subscriptions)","Message":"m","SubscriptionId":""}]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'sign-in row SubscriptionId is null'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":[{"Id":"(auth)","Name":"(all subscriptions)","Message":"m","SubscriptionId":null}]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'sign-in row SubscriptionId is a number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":[{"Id":"(auth)","Name":"(all subscriptions)","Message":"m","SubscriptionId":5}]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'sign-in row SubscriptionId is a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":[{"Id":"(auth)","Name":"(all subscriptions)","Message":"m","SubscriptionId":["a","b"]}]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'sign-in row SubscriptionId is an object'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":[{"Id":"(auth)","Name":"(all subscriptions)","Message":"m","SubscriptionId":{"a":1}}]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'other ConsumptionFailedSubs row SubscriptionId is a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"ConsumptionFailedSubs":[{"Id":"sub-a","Name":"Sub A","Message":"m","SubscriptionId":["a"]}]}'; Reason = 'ConsumptionFailedSubs row' }
        @{ Case = 'MetricsFailedSubs row SubscriptionId is a number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"MetricsFailedSubs":[{"Id":"sub-a","Message":"m","SubscriptionId":5}]}'; Reason = 'MetricsFailedSubs row' }
        @{ Case = 'CollectorFailures row SubscriptionId is an object'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"CollectorFailures":[{"Id":"sub-a","Module":"VM","Message":"m","SubscriptionId":{"a":1}}]}'; Reason = 'CollectorFailures row' }
        @{ Case = 'Status is a number'; Json = '{"StreamId":"0","Status":1,"ResourceCounts":[{"Id":"sub-a","Count":1}]}'; Reason = 'Status is not text' }
        @{ Case = 'StreamId names another stream'; Json = '{"StreamId":"1","ResourceCounts":[{"Id":"sub-a","Count":1}]}'; Reason = 'names stream' }
        @{ Case = 'StreamId is missing'; Json = '{"ResourceCounts":[{"Id":"sub-a","Count":1}]}'; Reason = 'names stream' }
        @{ Case = 'rows miss a subscription the stream ran'; Json = '{"StreamId":"0","ResourceCounts":[],"Failed":[]}'; Reason = 'no row for 1 of the 1' }
        # One outcome row per subscription the stream ran: a second row
        # would count its resources and zip twice, and a row for another
        # subscription would add counts and a zip the stream did not make.
        @{ Case = 'success rows name one subscription twice'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1,"Zip":"/r/a.zip"},{"Id":"sub-a","Count":1,"Zip":"/r/a.zip"}]}'; Reason = 'more than one row for 1 of the 1' }
        @{ Case = 'a success row and a failed row name one subscription'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"Failed":[{"Id":"sub-a","Name":"Sub A","Reason":"r"}]}'; Reason = 'more than one row for 1 of the 1' }
        @{ Case = 'success rows name one subscription twice, in another case'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1},{"Id":"SUB-A","Count":1}]}'; Reason = 'more than one row for 1 of the 1' }
        @{ Case = 'a success row names a subscription the stream did not run'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1},{"Id":"sub-x","Count":5,"Zip":"/r/x.zip"}]}'; Reason = '1 row(s) for a subscription the stream did not run' }
        @{ Case = 'a failed row names a subscription the stream did not run'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"Failed":[{"Id":"sub-x","Name":"Sub X","Reason":"r"}]}'; Reason = '1 row(s) for a subscription the stream did not run' }
        @{ Case = 'text is a list'; Json = '[]'; Reason = 'not a JSON object' }
        @{ Case = 'RunId names another run'; Json = '{"RunId":"99999999-2222-3333-4444-555555555555","StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}]}'; Reason = 'it is not from this run' }
        @{ Case = 'RunId is missing'; Json = '{"RunId":null,"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}]}'; Reason = 'it is not from this run' }
        @{ Case = 'RunId is a number'; Json = '{"RunId":5,"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}]}'; Reason = 'it is not from this run' }
    ) {
        $Read = Read-Case -Json $Json
        $Read.Accepted | Should -BeFalse
        $Read.Reason | Should -Match ([regex]::Escape($Reason))
    }

    It 'does not confirm a summary with no RunId, as an older worker or another tool writes it' {
        $Read = Resolve-StreamSummary -Summary ('{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}]}' | ConvertFrom-Json) -RunId $script:SummaryRunId -StreamId '0' -ExpectedIds @('sub-a')
        $Read.Accepted | Should -BeFalse
        $Read.Reason | Should -Be 'it is not from this run'
    }

    It 'never throws on a bad value' {
        { Read-Case -Json '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":{"a":1},"Zip":{"b":2}}],"ConsumptionRecords":[1,2]}' } | Should -Not -Throw
    }

    It 'refuses a RunReports row that is not that subscription''s own success report' -ForEach @(
        @{ Case = 'an id the stream did not run'; Rows = '{"Id":"sub-x","Zip":"a/a.zip"}'; Reason = 'for a subscription the stream did not run' }
        @{ Case = 'the same id twice'; Rows = '{"Id":"sub-a","Zip":"a/a.zip"},{"Id":"sub-a","Zip":"other/b.zip"}'; Reason = 'more than one RunReports row' }
        @{ Case = 'a zip the success row does not name'; Rows = '{"Id":"sub-a","Zip":"other/b.zip"}'; Reason = 'not the one the success row names' }
    ) {
        $Json = '{"RunId":"' + $script:SummaryRunId + '","StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1,"Zip":"/inv/a/a.zip"}],"RunReports":[' + $Rows + ']}'
        $Read = Resolve-StreamSummary -Summary ($Json | ConvertFrom-Json) -RunId $script:SummaryRunId -StreamId '0' -ExpectedIds @('sub-a') -InventoryRoot '/inv'
        $Read.Accepted | Should -BeFalse -Because $Case
        $Read.Reason | Should -Match ([regex]::Escape($Reason))
    }

    It 'refuses a summary in which two subscriptions name one zip (<Case>)' -ForEach @(
        @{ Case = 'the same path'; ZipB = 'a/a.zip'; FullB = '/inv/a/a.zip' }
        @{ Case = 'the same path spelled another way'; ZipB = 'a/./a.zip'; FullB = '/inv/a/../a/a.zip' }
    ) {
        # One zip holds one subscription's report: accepted, one zip would stand in for both.
        $Json = '{"RunId":"' + $script:SummaryRunId + '","StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1,"Zip":"/inv/a/a.zip"},{"Id":"sub-b","Count":1,"Zip":"' + $FullB + '"}],"RunReports":[{"Id":"sub-a","Zip":"a/a.zip"},{"Id":"sub-b","Zip":"' + $ZipB + '"}]}'
        $Read = Resolve-StreamSummary -Summary ($Json | ConvertFrom-Json) -RunId $script:SummaryRunId -StreamId '0' -ExpectedIds @('sub-a', 'sub-b') -InventoryRoot '/inv'
        $Read.Accepted | Should -BeFalse -Because $Case
        $Read.Reason | Should -Match 'name a zip another subscription'
        # The same two success rows with no RunReports are refused too.
        $Json = '{"RunId":"' + $script:SummaryRunId + '","StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1,"Zip":"/inv/a/a.zip"},{"Id":"sub-b","Count":1,"Zip":"' + $FullB + '"}]}'
        $Read = Resolve-StreamSummary -Summary ($Json | ConvertFrom-Json) -RunId $script:SummaryRunId -StreamId '0' -ExpectedIds @('sub-a', 'sub-b') -InventoryRoot '/inv'
        $Read.Accepted | Should -BeFalse -Because $Case
    }

    It 'Get-RepeatReportZipClaims names every subscription whose zip another subscription''s row also names, whatever the row order' {
        # Success rows of two streams, a record row, a carried report: every claim on a shared zip is a gap,
        # the first one too, since nothing tells whose report the zip holds.
        $Rows = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'A'; Zip = '/inv/a/a.zip' }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'B'; Zip = '/inv/a/./a.zip' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'C'; Zip = '/inv/c/c.zip'; FromRecord = $true }
            [pscustomobject]@{ Id = 'sub-d'; Name = 'D'; Zip = '/inv/c/c.zip' }
            [pscustomobject]@{ Id = 'sub-e'; Name = 'E'; Zip = '' }
            [pscustomobject]@{ Id = 'sub-f'; Name = 'F'; Zip = $null }
            [pscustomobject]@{ Id = 'sub-a'; Name = 'A'; Zip = '/inv/a/a.zip' }
        )
        $Repeat = @(Get-RepeatReportZipClaims -Rows $Rows -InventoryRoot '/inv')
        @($Repeat | ForEach-Object { $_.Id }) | Should -Be @('sub-a', 'sub-b', 'sub-c', 'sub-d')
        @($Repeat | Where-Object { $_.RepeatClaim -and [string]::IsNullOrEmpty($_.Zip) }).Count | Should -Be 4
        # The same rows in the reverse order name the same subscriptions.
        [array]::Reverse($Rows)
        @(Get-RepeatReportZipClaims -Rows $Rows -InventoryRoot '/inv' | ForEach-Object { $_.Id } | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c', 'sub-d')
        # A relative path is taken under the inventory folder.
        @(Get-RepeatReportZipClaims -Rows @([pscustomobject]@{ Id = 'sub-a'; Zip = '/inv/a/a.zip' }, [pscustomobject]@{ Id = 'sub-b'; Zip = 'a/a.zip' }) -InventoryRoot '/inv').Count | Should -Be 2
        # One subscription's rows on one zip are no shared zip.
        @(Get-RepeatReportZipClaims -Rows @([pscustomobject]@{ Id = 'sub-a'; Zip = '/inv/a/a.zip' }, [pscustomobject]@{ Id = 'sub-a'; Zip = 'a/a.zip' }) -InventoryRoot '/inv').Count | Should -Be 0
    }

    It 'has the output check count a second claim on one zip as a gap, across streams, record rows and carried reports' {
        # Read from the wrapper's syntax tree, not its spelling: which variables each call is given.
        # The behaviour is in the ExitCodeCarryOver cases; this pins the wiring they run through.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Calls = { param([string]$Name) @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq $Name }, $true)) }
        $ArgVars = {
            param($Call, [string]$Param)
            $E = $Call.CommandElements
            for ($I = 0; $I -lt $E.Count - 1; $I++)
            {
                if ($E[$I] -is [System.Management.Automation.Language.CommandParameterAst] -and $E[$I].ParameterName -eq $Param)
                {
                    return @($E[$I + 1].FindAll({ param($N) $N -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.VariablePath.UserPath })
                }
            }
            @()
        }
        $Repeat = @(& $Calls 'Get-RepeatReportZipClaims')
        @($Repeat | Where-Object { $V = & $ArgVars $_ 'Rows'; $V -contains 'VerifyRows' -and $V -contains 'CarriedReports' }).Count | Should -Be 1
        $Carry = @(& $Calls 'Get-ResumeCarriedReports')
        $Carry.Count | Should -Be 1
        & $ArgVars $Carry[0] 'ClaimedZips' | Should -Be @('ClaimedByThisRun')
    }

    It 'accepts a RunReports row whose zip is the success row''s zip under the inventory folder' {
        $Json = '{"RunId":"' + $script:SummaryRunId + '","StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1,"Zip":"/inv/a/a.zip"}],"RunReports":[{"Id":"sub-a","Zip":"a/a.zip"}]}'
        $Read = Resolve-StreamSummary -Summary ($Json | ConvertFrom-Json) -RunId $script:SummaryRunId -StreamId '0' -ExpectedIds @('sub-a') -InventoryRoot '/inv'
        $Read.Accepted | Should -BeTrue -Because $Read.Reason
    }

    It 'has the wrapper pass the inventory folder to the summary check' {
        $Wrapper = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper | Should -Match 'Resolve-StreamSummary[^\r\n]*-InventoryRoot \$InventoryRoot'
    }

    It 'Get-RunReportZipItems takes only a .zip in a report folder: not a state file, a consolidated zip at the top of the inventory folder, or a file that is not a zip' {
        $Root = Join-Path $script:TestRoot ('zipitems_' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path (Join-Path $Root 'ResourcesReport_a') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Root 'ResourcesReport_a/ResourcesReport_a.zip') -Value 'zip'
        Set-Content -LiteralPath (Join-Path $Root 'ResourcesReport_a/notes.txt') -Value 'x'
        Set-Content -LiteralPath (Join-Path $Root 'AllSubscriptions_ResourcesReport_old.zip') -Value 'zip'
        Set-Content -LiteralPath (Join-Path $Root '.resume-state-x.json') -Value '{}'
        $Records = @('ResourcesReport_a/ResourcesReport_a.zip', 'AllSubscriptions_ResourcesReport_old.zip', '.resume-state-x.json', 'ResourcesReport_a/notes.txt' | ForEach-Object { [pscustomobject]@{ Id = 'sub-a'; Zip = $_ } })
        $Items = @(Get-RunReportZipItems -InventoryRoot $Root -Reports $Records)
        $Items.Count | Should -Be 1
        $Items[0].Name | Should -Be 'ResourcesReport_a.zip'
    }

    It 'Get-RunReportZipItems takes the report zips of this run''s records, not every zip written in the folder, and the README says so' {
        $Root = Join-Path $script:TestRoot ('zipitems_own_' + [guid]::NewGuid().ToString().Substring(0, 6))
        foreach ($Name in 'ResourcesReport_own', 'ResourcesReport_other')
        {
            New-Item -ItemType Directory -Path (Join-Path $Root $Name) -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $Root "$Name/$Name.zip") -Value 'zip'
        }
        # Both zips are written while the run goes on; only one is in its records.
        $Items = @(Get-RunReportZipItems -InventoryRoot $Root -Reports @([pscustomobject]@{ Id = 'sub-a'; Zip = 'ResourcesReport_own/ResourcesReport_own.zip' }))
        @($Items | ForEach-Object { $_.Name }) | Should -Be @('ResourcesReport_own.zip')
        $Readme = @(Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md'))
        $Lines = @($Readme | Where-Object { $_.Contains('bundles the per-subscription ZIPs into a single `AllSubscriptions_ResourcesReport_<timestamp>.zip`') })
        $Lines.Count | Should -Be 1
        $Lines[0].Contains("The zip takes only the report zips in this run's own records") | Should -BeTrue -Because $Lines[0]
        $Lines[0].Contains('the ones it carries from that run') | Should -BeTrue -Because $Lines[0]
        $Lines[0] | Should -Not -Match 'since the run started|every per-subscription report zip written|mix its reports'
        # The rule that keeps two runs of one tenant apart is the run lock, with its own section.
        $Lines[0].Contains("A second run for the same tenant in the same folder stops on the tenant's run lock (see [One run at a time for each tenant](#one-run-at-a-time-for-each-tenant))") | Should -BeTrue -Because $Lines[0]
        $Readme | Should -Contain '#### One run at a time for each tenant'
    }

    It 'Get-UnconfirmedReportRows makes a row for each completed id with a report zip record, there or not; a second record for the same id is no second row, and no subscription whose zip another names keeps it' {
        $Root = Join-Path $script:TestRoot ('unconf_' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path (Join-Path $Root 'ResourcesReport_a') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Root 'ResourcesReport_a/ResourcesReport_a.zip') -Value 'zip'
        $Records = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'A'; Zip = 'ResourcesReport_a/ResourcesReport_a.zip' }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'B'; Zip = 'ResourcesReport_a/ResourcesReport_a.zip' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'C'; Zip = 'ResourcesReport_c/ResourcesReport_c.zip' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'C'; Zip = 'ResourcesReport_d/ResourcesReport_d.zip' }
            [pscustomobject]@{ Id = 'sub-x'; Name = 'X'; Zip = 'ResourcesReport_x/ResourcesReport_x.zip' }
            [pscustomobject]@{ Id = 'sub-s'; Name = 'S'; Zip = 'ResourcesReport_s/ResourcesReport_s.zip' }
        )
        $Rows = @(Get-UnconfirmedReportRows -Records $Records -CompletedIds @('sub-a', 'sub-b', 'sub-c', 'sub-s') -SuccessIds @('sub-s') -InventoryRoot $Root)
        @($Rows | ForEach-Object { $_.Id }) | Should -Be @('sub-a', 'sub-b', 'sub-c')
        # Sub A and Sub B name one zip: neither keeps it, whichever comes first.
        $Rows[0].Zip | Should -BeNullOrEmpty
        $Rows[1].Zip | Should -BeNullOrEmpty
        $Rows[2].Zip | Should -Be ([System.IO.Path]::GetFullPath((Join-Path $Root 'ResourcesReport_c/ResourcesReport_c.zip')))
        $Reversed = @(Get-UnconfirmedReportRows -Records @($Records[1], $Records[0]) -CompletedIds @('sub-a', 'sub-b') -InventoryRoot $Root)
        @($Reversed | Where-Object { -not [string]::IsNullOrEmpty($_.Zip) }).Count | Should -Be 0
    }

    It 'Get-UnconfirmedReportRows marks a record row that has no zip because its zip is shared, so the output check names that cause' {
        # The output check prints a RepeatClaim row as "its zip is one another subscription's report
        # also names", ahead of the "summary could not be read" line of a plain record row.
        $Root = Join-Path $script:TestRoot ('unconfmark_' + [guid]::NewGuid().ToString().Substring(0, 6))
        $Records = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'A'; Zip = 'ResourcesReport_a/ResourcesReport_a.zip' }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'B'; Zip = 'ResourcesReport_a/ResourcesReport_a.zip' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'C'; Zip = 'ResourcesReport_c/ResourcesReport_c.zip' }
        )
        $Rows = @(Get-UnconfirmedReportRows -Records $Records -CompletedIds @('sub-a', 'sub-b', 'sub-c') -InventoryRoot $Root)
        @($Rows | Where-Object { $null -ne $_.PSObject.Properties['RepeatClaim'] -and $_.RepeatClaim } | ForEach-Object { $_.Id }) | Should -Be @('sub-a', 'sub-b')
        $Rows[2].PSObject.Properties['RepeatClaim'] | Should -BeNullOrEmpty
        # The output check's loop over the missing-zip rows, read from the wrapper's syntax tree:
        # its if/elseif clauses test RepeatClaim first, then FromRecord, each with its own line.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Loops = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.ForEachStatementAst] -and $N.Variable.VariablePath.UserPath -eq 'S' -and $N.Condition.Extent.Text -eq '$MissingZipSubs' }, $true))
        $Loops.Count | Should -Be 1 -Because 'the output check has one loop over the missing-zip rows'
        $Ifs = @($Loops[0].Body.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] })
        $Ifs.Count | Should -Be 1 -Because 'the loop body picks each row''s line with one if/elseif'
        # The property each clause tests: $S.PSObject.Properties['<name>'].
        $Keys = @(foreach ($Clause in $Ifs[0].Clauses)
            {
                $Index = @($Clause.Item1.FindAll({ param($N) $N -is [System.Management.Automation.Language.IndexExpressionAst] -and $N.Target -is [System.Management.Automation.Language.MemberExpressionAst] -and $N.Target.Member.Extent.Text -eq 'Properties' }, $true))
                $Index.Count | Should -Be 1 -Because $Clause.Item1.Extent.Text
                $Index[0].Index.Value
            })
        $Keys | Should -Be @('RepeatClaim', 'FromRecord') -Because 'the RepeatClaim clause is tested first'
        $Ifs[0].Clauses[0].Item2.Extent.Text | Should -Match ([regex]::Escape("its zip is one another subscription's report also names"))
        $Ifs[0].Clauses[1].Item2.Extent.Text | Should -Match ([regex]::Escape('report recorded by a stream whose summary could not be read'))
    }

    It 'Test-ReportZipRecordPath splits on the platform''s own separators: a backslash on Unix is part of one file name, both slashes split on Windows' {
        # The Windows cases pass that platform's separators, so they run anywhere.
        $Windows = [char[]]@('\', '/')
        Test-ReportZipRecordPath -Path 'folder\report.zip' -Separators $Windows | Should -BeTrue
        Test-ReportZipRecordPath -Path 'folder/report.zip' -Separators $Windows | Should -BeTrue
        Test-ReportZipRecordPath -Path 'report.zip' -Separators $Windows | Should -BeFalse
        $Unix = [char[]]@('/')
        Test-ReportZipRecordPath -Path 'folder/report.zip' -Separators $Unix | Should -BeTrue
        Test-ReportZipRecordPath -Path 'folder\report.zip' -Separators $Unix | Should -BeFalse
        # The default is the platform this runs on.
        Test-ReportZipRecordPath -Path 'folder\report.zip' | Should -Be ([System.IO.Path]::DirectorySeparatorChar -eq '\')
        Test-ReportZipRecordPath -Path 'folder/report.zip' | Should -BeTrue
    }

    It 'Get-RunReportZipItems refuses a record whose backslash is no separator here: on Unix a file named folder\report.zip at the top of the inventory folder is not a report zip' -Skip:([System.IO.Path]::DirectorySeparatorChar -eq '\') {
        $Root = Join-Path $script:TestRoot ('zipitems_bs_' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        [System.IO.File]::WriteAllText(($Root + '/folder\report.zip'), 'zip')
        # Join-Path turns that backslash into a slash, so a record that names a
        # file the file system calls one name must not be read as folder/report.zip.
        New-Item -ItemType Directory -Path (Join-Path $Root 'folder') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Root 'folder/report.zip') -Value 'zip'
        $Items = @(Get-RunReportZipItems -InventoryRoot $Root -Reports @([pscustomobject]@{ Id = 'sub-a'; Zip = 'folder\report.zip' }))
        $Items.Count | Should -Be 0
    }

    It 'gives back the checked RunReports and FailedStep, and the wrapper reads RunReports from them only' {
        $Json = '{"StreamId":"0","Status":"ok","ResourceCounts":[' + $script:GoodRow + '],"RunReports":[{"Id":"sub-a","Name":"Sub A","Zip":"ResourcesReport_a/ResourcesReport_a.zip","Obfuscated":true}]}'
        $Read = Read-Case -Json $Json
        $Read.Accepted | Should -BeTrue -Because $Read.Reason
        @($Read.RunReports).Count | Should -Be 1
        $Read.RunReports[0].Id | Should -Be 'sub-a'
        $Read.RunReports[0].Zip | Should -Be 'ResourcesReport_a/ResourcesReport_a.zip'
        $Read.RunReports[0].Obfuscated | Should -BeTrue
        $Read.FailedStep | Should -Be ''
        $Started = Read-Case -Json '{"StreamId":"0","Status":"failed-to-start","FailedStep":"autosave","Failed":[{"Id":"sub-a","Name":"Sub A","Reason":"r"}]}'
        $Started.Accepted | Should -BeTrue -Because $Started.Reason
        $Started.FailedStep | Should -Be 'autosave'
        # The wrapper reads RunReports from the checked values only, and no
        # FailedStep: whichever step stopped a stream, the stream reached none of
        # its subscriptions, so none of them is counted.
        $Wrapper = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper | Should -Not -Match ([regex]::Escape('$StreamSummary.FailedStep'))
        $Wrapper | Should -Not -Match ([regex]::Escape('$StreamSummary.RunReports'))
        $Wrapper | Should -Not -Match ([regex]::Escape('.FailedStep'))
        $Wrapper | Should -Match ([regex]::Escape('$Read.RunReports'))
    }

    It 'does not confirm a summary whose <Case>' -ForEach @(
        @{ Case = 'RunReports is one object, not a list'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":{"Id":"sub-a","Zip":"a/a.zip"}}'; Reason = 'RunReports is not a list' }
        @{ Case = 'RunReports row has no Id'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":[{"Zip":"a/a.zip"}]}'; Reason = 'RunReports row' }
        @{ Case = 'RunReports row Zip is rooted'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":[{"Id":"sub-a","Zip":"/other/tenant/b.zip"}]}'; Reason = 'RunReports row' }
        @{ Case = 'RunReports row Zip goes up a folder'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":[{"Id":"sub-a","Zip":"../b/b.zip"}]}'; Reason = 'RunReports row' }
        @{ Case = 'RunReports row Zip is a file in the inventory folder itself'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":[{"Id":"sub-a","Zip":"AllSubscriptions_ResourcesReport_old.zip"}]}'; Reason = 'RunReports row' }
        @{ Case = 'RunReports row Zip is not a .zip file'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":[{"Id":"sub-a","Zip":"a/.resume-state-x.json"}]}'; Reason = 'RunReports row' }
        @{ Case = 'RunReports row Zip is a number'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":[{"Id":"sub-a","Zip":5}]}'; Reason = 'RunReports row' }
        @{ Case = 'RunReports row Obfuscated is text'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":[{"Id":"sub-a","Zip":"a/a.zip","Obfuscated":"yes"}]}'; Reason = 'RunReports row' }
        @{ Case = 'RunReports row is text'; Json = '{"StreamId":"0","ResourceCounts":[{"Id":"sub-a","Count":1}],"RunReports":["a/a.zip"]}'; Reason = 'RunReports row' }
        @{ Case = 'FailedStep is another step'; Json = '{"StreamId":"0","Failed":[{"Id":"sub-a","Name":"Sub A","Reason":"r"}],"FailedStep":"login"}'; Reason = 'FailedStep' }
        @{ Case = 'FailedStep is a number'; Json = '{"StreamId":"0","Failed":[{"Id":"sub-a","Name":"Sub A","Reason":"r"}],"FailedStep":1}'; Reason = 'FailedStep' }
    ) {
        $Read = Read-Case -Json $Json
        $Read.Accepted | Should -BeFalse
        $Read.Reason | Should -Match ([regex]::Escape($Reason))
    }
}

Describe 'Resume state messages whose error text holds braces' {
    # The error text goes in as a value, not into the format string, so
    # braces in it (a path, or the bad JSON) cannot break the message.
    It 'Save-CompletedSubscriptionIds warns and does not throw when the write fails under a folder named with braces' {
        Mock Write-Host -MockWith { }
        $Path = Join-Path $script:TestRoot 'gone-{folder}/state.json'
        { Save-CompletedSubscriptionIds -Path $Path -Tenant 't' -Ids @('a') -ErrorAction SilentlyContinue } | Should -Not -Throw
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like ('WARNING: Failed to persist resume state to {0}: *gone-{{folder}}*' -f $Path) }
    }

    It 'Get-CompletedSubscriptionIds starts fresh and does not throw on a resume state file whose bad JSON holds braces' {
        Mock Write-Host -MockWith { }
        $Path = Join-Path $script:TestRoot 'bad-braces.json'
        Set-Content -LiteralPath $Path -Value '{"TenantID": {x}' -Encoding utf8
        { $script:Ids = Get-CompletedSubscriptionIds -Path $Path -Tenant 't' } | Should -Not -Throw
        @($script:Ids).Count | Should -Be 0
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like ('Could not read resume state file ({0}); starting fresh. *' -f $Path) }
    }
}

Describe 'A resume state file that is there but cannot be read' -Skip:$IsWindows {
    # Mode 000, as when the file is locked or has no access. A read that fails
    # is not a bad file: it may hold done subscriptions and failures still to
    # retry, so the run stops with the real reason, before any write over it.
    BeforeEach {
        $script:LockDir = Join-Path $script:TestRoot ('lock_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:LockDir -Force | Out-Null
        $script:LockPath = Join-Path $script:LockDir 'state.json'
        Save-CompletedSubscriptionIds -Path $script:LockPath -Tenant 't' -Ids @('done-1') -FailedAttempts @([pscustomobject]@{ Id = 'failed-1'; Name = 'F'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'r'; Attempts = 1 })
        $script:LockBefore = Get-Content -LiteralPath $script:LockPath -Raw
        [System.IO.File]::SetUnixFileMode($script:LockPath, [System.IO.UnixFileMode]::None)
        Mock Write-Host -MockWith { }
        Mock Exit-Wrapper -MockWith { throw ('stand-in exit {0}' -f $Code) }
    }

    AfterEach {
        [System.IO.File]::SetUnixFileMode($script:LockPath, [System.IO.UnixFileMode]'UserRead, UserWrite')
    }

    It '<Name> stops with exit 1 and names the read failure, not a different tenant' -ForEach @(
        @{ Name = 'Get-CompletedSubscriptionIds' }
        @{ Name = 'Get-FailedAttempts' }
    ) {
        { & $Name -Path $script:LockPath -Tenant 't' } | Should -Throw 'stand-in exit 1'
        Should -Invoke Exit-Wrapper -Times 1 -Exactly -ParameterFilter { $Code -eq 1 }
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like ('ERROR: The resume state file {0} exists but could not be read: *denied*' -f $script:LockPath) }
        Should -Invoke Write-Host -Times 0 -Exactly -ParameterFilter { ([string]$Object) -like '*different tenant*' }
        Should -Invoke Write-Host -Times 0 -Exactly -ParameterFilter { ([string]$Object) -like '*starting fresh*' }
    }

    It 'once it can be read again, the saved completions and failures are all there' {
        { Get-CompletedSubscriptionIds -Path $script:LockPath -Tenant 't' } | Should -Throw 'stand-in exit 1'
        [System.IO.File]::SetUnixFileMode($script:LockPath, [System.IO.UnixFileMode]'UserRead, UserWrite')
        Get-Content -LiteralPath $script:LockPath -Raw | Should -Be $script:LockBefore
        @(Get-CompletedSubscriptionIds -Path $script:LockPath -Tenant 't') | Should -Be @('done-1')
        @(Get-FailedAttempts -Path $script:LockPath -Tenant 't').Id | Should -Be @('failed-1')
    }
}

Describe 'Save-CompletedSubscriptionIds keeps the old state when its write fails' {
    BeforeEach {
        $script:KeepDir = Join-Path $script:TestRoot ('keep_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:KeepDir -Force | Out-Null
        $script:KeepPath = Join-Path $script:KeepDir 'state.json'
        Save-CompletedSubscriptionIds -Path $script:KeepPath -Tenant 't' -Ids @('done-1') -FailedAttempts @([pscustomobject]@{ Id = 'failed-1'; Name = 'F'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'r'; Attempts = 1 })
        $script:KeepBefore = Get-Content -LiteralPath $script:KeepPath -Raw
    }

    It 'a write that stops part-way (a full disk) leaves the old state, warns, and leaks no error' {
        # The write leaves a cut temp file and a non-terminating error, as
        # Set-Content does when the disk fills.
        Mock Write-RdaTextFile -MockWith {
            [System.IO.File]::WriteAllText([string]$Path, '{"TenantID": "t", "Compl')
            throw 'stand-in: no space left on the disk'
        }
        Mock Write-Host -MockWith { }
        $Out = @(Save-CompletedSubscriptionIds -Path $script:KeepPath -Tenant 't' -Ids @('done-1', 'done-2') 2>&1)
        @($Out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 0
        Get-Content -LiteralPath $script:KeepPath -Raw | Should -Be $script:KeepBefore
        @(Get-CompletedSubscriptionIds -Path $script:KeepPath -Tenant 't') | Should -Be @('done-1')
        @(Get-FailedAttempts -Path $script:KeepPath -Tenant 't').Id | Should -Be @('failed-1')
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like '*WARNING: Failed to persist resume state to *no space left on the disk*' }
        Test-Path -LiteralPath "$script:KeepPath.tmp" | Should -BeFalse
    }

    It 'a temp path that cannot be written (a folder is there) leaves the old state, warns about the write, and leaks no error' {
        New-Item -ItemType Directory -Path "$script:KeepPath.tmp" -Force | Out-Null
        Mock Write-Host -MockWith { }
        $Out = @(Save-CompletedSubscriptionIds -Path $script:KeepPath -Tenant 't' -Ids @('done-1', 'done-2') 2>&1)
        @($Out | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 0
        Get-Content -LiteralPath $script:KeepPath -Raw | Should -Be $script:KeepBefore
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like ('WARNING: Failed to persist resume state to {0}: *' -f $script:KeepPath) }
    }

    It 'a folder with files at the temp path leaves the old state and the folder, warns, and does not throw' {
        # Remove-Item on a folder with children and no -Recurse asks to
        # confirm; in a run with no console that is a terminating error.
        New-Item -ItemType Directory -Path "$script:KeepPath.tmp" -Force | Out-Null
        Set-Content -LiteralPath (Join-Path "$script:KeepPath.tmp" 'keep.txt') -Value 'x'
        Mock Write-Host -MockWith { }
        { $script:Out = @(Save-CompletedSubscriptionIds -Path $script:KeepPath -Tenant 't' -Ids @('done-1', 'done-2') -PassThru 2>&1) } | Should -Not -Throw
        $script:Out[-1] | Should -BeFalse
        Get-Content -LiteralPath $script:KeepPath -Raw | Should -Be $script:KeepBefore
        Test-Path -LiteralPath (Join-Path "$script:KeepPath.tmp" 'keep.txt') -PathType Leaf | Should -BeTrue -Because 'only a temp file is removed, never a folder'
    }
}

Describe 'A resume state warning that cannot be written' {
    # Both state writes run inside a subscription's try, after its success
    # row is added. When the inventory folder is gone the console or
    # transcript can be gone too, so the warning itself can fail to write;
    # that must not reach the subscription's catch and list it as failed.
    It 'Save-CompletedSubscriptionIds does not throw when its warning cannot be written' {
        Mock Write-Host -MockWith { throw 'stand-in: the console cannot be written' }
        $Path = Join-Path $script:TestRoot 'gone-sequential/state.json'
        { Save-CompletedSubscriptionIds -Path $Path -Tenant 't' -Ids @('a') } | Should -Not -Throw
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like 'WARNING: Failed to persist resume state to *' }
        Test-Path -LiteralPath "$Path.tmp" | Should -BeFalse
    }

    It 'Write-StreamState does not throw when its warning cannot be written' {
        # The worker's line prefix, which Write-Stream reads from its caller.
        Set-Variable -Name Tag -Value '[stream-0]'
        Mock Write-RdaTextFile -MockWith { throw 'stand-in: the folder is gone' }
        Mock Write-Host -MockWith { throw 'stand-in: the console cannot be written' }
        $Path = Join-Path $script:TestRoot 'gone-stream/state.json'
        { Write-StreamState -Path $Path -Completed @('a') -FailedAttempts @() } | Should -Not -Throw
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like '`[stream-0`] WARNING: failed to persist stream state to *' }
    }

    It 'Write-StreamState warns and does not fail when its folder is gone' {
        # No Set-Content mock: the real write into a missing folder must
        # reach the catch, so the warning is printed and no error leaks out.
        Set-Variable -Name Tag -Value '[stream-0]'
        Mock Write-Host -MockWith { }
        $Path = Join-Path $script:TestRoot 'gone-stream-real/state.json'
        { $script:StreamWriteOut = @(Write-StreamState -Path $Path -Completed @('a') -FailedAttempts @() 2>&1) } | Should -Not -Throw
        @($script:StreamWriteOut | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] }).Count | Should -Be 0
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like '`[stream-0`] WARNING: failed to persist stream state to *' }
        Test-Path -LiteralPath $Path | Should -BeFalse
    }

    It 'Read-StreamState starts fresh and does not throw when its warning cannot be written' {
        # It runs at stream start; a warning that cannot be written must not
        # end the stream before its loop.
        Set-Variable -Name Tag -Value '[stream-0]'
        Mock Write-Host -MockWith { throw 'stand-in: the console cannot be written' }
        $Path = Join-Path $script:TestRoot 'bad-stream-state.json'
        Set-Content -LiteralPath $Path -Value '{"Completed": [' -Encoding utf8
        { $script:StreamRead = Read-StreamState -Path $Path } | Should -Not -Throw
        @($script:StreamRead.Completed).Count | Should -Be 0
        @($script:StreamRead.Failed).Count | Should -Be 0
        Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { ([string]$Object) -like '`[stream-0`] WARNING: could not read stream state at *' }
    }
}

Describe 'A stream resume state holds no [null] failure' {
    # A worker's first success runs Remove-FailedAttempt on an empty list,
    # and assigning the empty result sets $null. A [null] in the file then
    # read back as one failure: the next run's start counted a failure for
    # every stream file of a stream where every subscription worked.
    BeforeAll {
        $script:NullDir = Join-Path $script:TestRoot ('nullstream_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path $script:NullDir -Force | Out-Null
    }

    It 'Write-StreamState writes [] after the last failure was cleared, as a worker passes it' {
        Set-Variable -Name Tag -Value '[stream-0]'
        $Path = Join-Path $script:NullDir 'cleared.json'
        $FailedAttempts = @()
        $FailedAttempts = Remove-FailedAttempt -Existing $FailedAttempts -Id 'sub-a'
        Write-StreamState -Path $Path -Completed @('sub-a') -FailedAttempts $FailedAttempts
        $Obj = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        @($Obj.FailedAttempts | Where-Object { $null -eq $_ }).Count | Should -Be 0 -Because (Get-Content -LiteralPath $Path -Raw)
        @((Read-StreamState -Path $Path).Failed).Count | Should -Be 0
    }

    It 'Read-StreamState reads [null] in a file an earlier worker wrote as no failure' {
        $Path = Join-Path $script:NullDir 'older.json'
        Set-Content -LiteralPath $Path -Value '{"Tenant":"t","StreamId":"0","Completed":["sub-a"],"FailedAttempts":[null]}' -Encoding utf8
        $Read = Read-StreamState -Path $Path
        @($Read.Failed).Count | Should -Be 0
        @($Read.Completed) | Should -Be @('sub-a')
    }

    It 'Write-StreamState keeps a real failure and drops only the [null]' {
        Set-Variable -Name Tag -Value '[stream-0]'
        $Path = Join-Path $script:NullDir 'mixed.json'
        $Failure = [pscustomobject]@{ Id = 'sub-b'; Name = 'B'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'r'; Attempts = 1 }
        Write-StreamState -Path $Path -Completed @() -FailedAttempts @($null, $Failure)
        @((Read-StreamState -Path $Path).Failed).Id | Should -Be @('sub-b')
        @((Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json).FailedAttempts).Count | Should -Be 1
    }
}

Describe 'Add-FailedAttempt / Remove-FailedAttempt single-element handling' {
    # Regression: -Existing was typed [System.Collections.IEnumerable], but when
    # the list holds exactly one prior failure PowerShell collapses it to a lone
    # PSCustomObject at the call site (e.g. $FailedAttempts = Add-FailedAttempt ...).
    # A PSCustomObject is not IEnumerable, so the second failure threw:
    # "Cannot process argument transformation on parameter 'Existing'".
    # The parameter is now [object] and normalized with @(...) internally.

    It 'Add-FailedAttempt accepts a single (scalar) prior entry without throwing' {
        $First = Add-FailedAttempt -Existing @() -Id 'sub-1' -Name 'Sub One' -Reason 'first failure'
        # $First is now a single PSCustomObject (one-element result collapsed).
        $First -is [System.Collections.IEnumerable] -and -not ($First -is [string]) | Should -BeFalse -Because 'a one-element result collapses to a scalar PSCustomObject - the exact shape that triggered the bug'

        { Add-FailedAttempt -Existing $First -Id 'sub-2' -Name 'Sub Two' -Reason 'second failure' } | Should -Not -Throw

        $Second = Add-FailedAttempt -Existing $First -Id 'sub-2' -Name 'Sub Two' -Reason 'second failure'
        @($Second).Count | Should -Be 2 -Because 'both failures must be retained'
    }

    It 'Add-FailedAttempt increments Attempts when the same sub fails again (scalar input)' {
        $First = Add-FailedAttempt -Existing @() -Id 'sub-1' -Name 'Sub One' -Reason 'first'
        $Second = Add-FailedAttempt -Existing $First -Id 'sub-1' -Name 'Sub One' -Reason 'again'
        @($Second).Count | Should -Be 1 -Because 'the same sub Id must not be duplicated'
        @($Second)[0].Attempts | Should -Be 2
    }

    It 'Remove-FailedAttempt accepts a single (scalar) entry without throwing' {
        $Only = Add-FailedAttempt -Existing @() -Id 'sub-1' -Name 'Sub One' -Reason 'failure'
        { Remove-FailedAttempt -Existing $Only -Id 'sub-1' } | Should -Not -Throw
        @(Remove-FailedAttempt -Existing $Only -Id 'sub-1').Count | Should -Be 0 -Because 'removing the only entry yields an empty list'
    }

    It 'Add-FailedAttempt handles a null existing list' {
        { Add-FailedAttempt -Existing $null -Id 'sub-1' -Name 'Sub One' -Reason 'failure' } | Should -Not -Throw
        @(Add-FailedAttempt -Existing $null -Id 'sub-1' -Name 'Sub One' -Reason 'failure').Count | Should -Be 1
    }
}

Describe 'Merge-FailedAttempts single-element handling' {
    # Same bug class as Add-/Remove-FailedAttempt: params were typed
    # [System.Collections.IEnumerable]. A single existing failure and/or a single
    # stream failure arrive as scalar PSCustomObjects (not IEnumerable). Params
    # are now [object]; every use is @()-wrapped internally.

    It 'Accepts single (scalar) existing and stream failures without throwing' {
        $ExistingScalar = [pscustomobject]@{ Id = 'sub-1'; Name = 'Sub One'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'old'; Attempts = 1 }
        $StreamScalar = [pscustomobject]@{ Id = 'sub-2'; Name = 'Sub Two'; LastFailedAt = '2026-06-01T00:00:00Z'; Reason = 'new'; Attempts = 1 }

        { Merge-FailedAttempts -ExistingFailedAttempts $ExistingScalar -StreamFailedAttempts $StreamScalar -CompletedIds @() } | Should -Not -Throw

        $Result = Merge-FailedAttempts -ExistingFailedAttempts $ExistingScalar -StreamFailedAttempts $StreamScalar -CompletedIds @()
        @($Result).Count | Should -Be 2 -Because 'both distinct failures must be retained'
    }

    It 'Accepts a scalar CompletedId and prunes the matching failure (no stream failures)' {
        $ExistingScalar = [pscustomobject]@{ Id = 'sub-3'; Name = 'Sub Three'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'x'; Attempts = 1 }
        { Merge-FailedAttempts -ExistingFailedAttempts $ExistingScalar -StreamFailedAttempts @() -CompletedIds 'sub-3' } | Should -Not -Throw
        @(Merge-FailedAttempts -ExistingFailedAttempts $ExistingScalar -StreamFailedAttempts @() -CompletedIds 'sub-3').Count | Should -Be 0 -Because 'the completed sub must be pruned'
    }
}

Describe 'Consumption check is not part of the wrapper functions file' {
    # The up-front consumption check is the consumption data check in
    # Functions/Common.Functions.ps1 (tested in ConsumptionDataCheck.Tests.ps1),
    # shared by Run-AllSubscriptions.ps1 and direct runs of ResourceInventory.ps1.
    # The earlier first-subscription gate treated "no error" as access confirmed
    # and continued on transient errors; it must not come back beside the new check.

    It 'no longer defines the first-subscription consumption gate' {
        Get-Command 'Get-ConsumptionAccessOutcome' -CommandType Function -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        Get-Command 'Test-ConsumptionAccess' -CommandType Function -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}

Describe 'Interrupted-parallel-run stream-state fold-in' {
    # Reproduces the exact startup fold-in Run-AllSubscriptions.ps1 performs when
    # -Resume/-ResumeFailedOnly runs after a PARALLEL run was killed before its
    # end-of-run merge: discover per-stream files, read their Completed /
    # FailedAttempts (the same keys Write-StreamState persists), union the
    # completed ids, and reconcile failures via Merge-FailedAttempts. Guards the
    # "-ResumeFailedOnly wrongly reports Nothing to retry" bug at the helper level
    # (the wrapper body itself needs a live Azure session to run end to end).
    BeforeEach {
        $script:F2Dir = Join-Path $script:TestRoot ("f2_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:F2Dir -Force | Out-Null
    }

    AfterEach {
        if (Test-Path $script:F2Dir) { Remove-Item -Path $script:F2Dir -Recurse -Force }
    }

    It 'recovers a failure that lives only in an unmerged per-stream file' {
        $Tenant = 'tenant-f2a'
        @{ Tenant = $Tenant; StreamId = 0; Completed = @('sub-ok'); FailedAttempts = @() } |
            ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $script:F2Dir ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-0.json")
        @{ Tenant = $Tenant; StreamId = 1; Completed = @(); FailedAttempts = @(
                [pscustomobject]@{ Id = 'sub-fail'; Name = 'Sub Fail'; LastFailedAt = '2026-06-01T00:00:00Z'; Reason = 'throttled'; Attempts = 1 }
            )
        } | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $script:F2Dir ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-1.json")

        $StrandedCompleted = @()
        $StrandedFailed = @()
        foreach ($StreamFile in Get-StreamResumeStateFiles -InventoryRoot $script:F2Dir -Tenant $Tenant)
        {
            $Obj = Get-Content -Path $StreamFile.FullName -Raw | ConvertFrom-Json
            if ($null -ne $Obj.Completed) { $StrandedCompleted += @($Obj.Completed) }
            if ($null -ne $Obj.FailedAttempts) { $StrandedFailed += @($Obj.FailedAttempts) }
        }
        $CompletedIds = @($StrandedCompleted | Sort-Object -Unique)
        $Failed = Merge-FailedAttempts -ExistingFailedAttempts @() -StreamFailedAttempts $StrandedFailed -CompletedIds $CompletedIds

        @($Failed).Count | Should -Be 1 -Because 'the failure stranded in the per-stream file must be recovered, not reported as Nothing to retry'
        $Failed[0].Id | Should -Be 'sub-fail'
        $CompletedIds | Should -Contain 'sub-ok' -Because 'completed ids from a per-stream file are folded in too'
    }

    It 'prunes a stranded failure when the same sub completed in another stream' {
        $Tenant = 'tenant-f2b'
        @{ Tenant = $Tenant; StreamId = 0; Completed = @('sub-x'); FailedAttempts = @() } |
            ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $script:F2Dir ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-0.json")
        @{ Tenant = $Tenant; StreamId = 1; Completed = @(); FailedAttempts = @(
                [pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-05-01T00:00:00Z'; Reason = 'transient'; Attempts = 1 }
            )
        } | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $script:F2Dir ".resume-state-$([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())-stream-1.json")

        $StrandedCompleted = @()
        $StrandedFailed = @()
        foreach ($StreamFile in Get-StreamResumeStateFiles -InventoryRoot $script:F2Dir -Tenant $Tenant)
        {
            $Obj = Get-Content -Path $StreamFile.FullName -Raw | ConvertFrom-Json
            if ($null -ne $Obj.Completed) { $StrandedCompleted += @($Obj.Completed) }
            if ($null -ne $Obj.FailedAttempts) { $StrandedFailed += @($Obj.FailedAttempts) }
        }
        $CompletedIds = @($StrandedCompleted | Sort-Object -Unique)
        $Failed = Merge-FailedAttempts -ExistingFailedAttempts @() -StreamFailedAttempts $StrandedFailed -CompletedIds $CompletedIds

        @($Failed).Count | Should -Be 0 -Because 'a sub that completed in one stream must not be retried just because another stream logged an earlier failure'
    }
}

Describe 'Resolve-AccessPreflight (up-front access gate decision)' {
    # Pure decision function behind the wrapper's up-front access gate. Given the
    # per-sub role check records (State in Readable/NoAccess/Disagree/Unknown),
    # it decides which subs the run skips, and that the run must STOP when none
    # is readable. 'Readable' means the identity CAN read the sub.
    It 'does not block when every subscription is readable (all Readable)' {
        $Probed = @(
            [pscustomobject]@{ Id = 's1'; Name = 'One'; State = 'Readable' }
            [pscustomobject]@{ Id = 's2'; Name = 'Two'; State = 'Readable' }
        )
        $D = Resolve-AccessPreflight -Probed $Probed
        $D.ShouldBlock | Should -BeFalse
        @($D.Inaccessible).Count | Should -Be 0
    }

    It 'skips a NoAccess subscription and does not block while another is readable' {
        $Probed = @(
            [pscustomobject]@{ Id = 's1'; Name = 'One'; State = 'Readable' }
            [pscustomobject]@{ Id = 's2'; Name = 'Two'; State = 'NoAccess' }
        )
        $D = Resolve-AccessPreflight -Probed $Probed
        $D.ShouldBlock | Should -BeFalse -Because 'the run skips the unreadable sub and collects the readable one'
        @($D.Inaccessible).Count | Should -Be 1
        $D.InaccessibleIds | Should -Contain 's2'
        $D.ReadableCount | Should -Be 1
    }

    It 'blocks when no checked subscription is readable' {
        $Probed = @(
            [pscustomobject]@{ Id = 's1'; Name = 'One'; State = 'NoAccess' }
            [pscustomobject]@{ Id = 's2'; Name = 'Two'; State = 'Disagree' }
        )
        $D = Resolve-AccessPreflight -Probed $Probed
        $D.ShouldBlock | Should -BeTrue -Because 'with nothing readable the run stops with exit 1'
        $D.ReadableCount | Should -Be 0
    }

    It 'treats a persistent Unknown as inaccessible (never silently skipped)' {
        $Probed = @([pscustomobject]@{ Id = 's1'; Name = 'One'; State = 'Unknown' })
        $D = Resolve-AccessPreflight -Probed $Probed
        $D.ShouldBlock | Should -BeTrue
        $D.InaccessibleIds | Should -Contain 's1'
    }

    It 'does not block while one subscription is readable, and reports every inaccessible sub to skip' {
        $Probed = @(
            [pscustomobject]@{ Id = 's1'; Name = 'One'; State = 'Readable' }
            [pscustomobject]@{ Id = 's2'; Name = 'Two'; State = 'NoAccess' }
            [pscustomobject]@{ Id = 's3'; Name = 'Three'; State = 'Unknown' }
        )
        $D = Resolve-AccessPreflight -Probed $Probed
        $D.ShouldBlock | Should -BeFalse -Because 'the run proceeds with the accessible subs'
        @($D.Inaccessible).Count | Should -Be 2
        $D.InaccessibleIds | Should -Contain 's2'
        $D.InaccessibleIds | Should -Contain 's3'
    }

    It 'returns a clean no-block result for an empty probe set' {
        $D = Resolve-AccessPreflight -Probed @()
        $D.ShouldBlock | Should -BeFalse
        @($D.Inaccessible).Count | Should -Be 0
        @($D.InaccessibleIds).Count | Should -Be 0
    }
}

Describe 'Get-RunSummaryLogContent run-level shareable log' {

    # The 'Which flag to use' guide: one line per way on, with the command the
    # wrapper prints and this run's switches; only when the run is not complete.
    Context 'Which flag to use' {
        BeforeAll {
            $script:GuideHead = 'Which flag to use (this run is not complete):'
            $script:Settings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $true -SkipMetrics $true -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -SubscriptionID ''
            function script:Get-Guide { param([string[]]$Lines) $At = [array]::IndexOf($Lines, $script:GuideHead); if ($At -lt 0) { return @() } ; @($Lines[($At + 1)..($At + 5)]) }
            $script:Expected = @(
                '  Run stopped part way, or not everything done: ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Resume -Obfuscate -SkipMetrics (it continues the unfinished run at any age; the same command without -Resume continues it only while it is newer than -ResumeMaxAgeDays)'
                '  Retry only the subscriptions on the retry list (failed or incomplete; those past the retry limit only with -RetryLimitReached): ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -ResumeFailedOnly -Obfuscate -SkipMetrics (its zip holds only the reports it collects; a later -Resume builds the full zip)'
                '  Past the retry limit (3 failed runs in a row): ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Resume -RetryLimitReached -Obfuscate -SkipMetrics (keeps what the unfinished run completed, with its reports)'
                '  Start over: ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Fresh -Obfuscate -SkipMetrics (collects everything this run covers again; slow when it covers many subscriptions)'
                '  Settings: a run that continues this one must use the settings of the unfinished run (-Obfuscate -SkipMetrics); the commands above carry them. To change them, start over with -Fresh.'
            )
        }

        # A collector failure alone keeps no resume state (the run ends clean), so
        # there is no run to continue: no guide, in either mode.
        It 'is left out of a run whose only problem is a collector failure (<Mode>)' -ForEach @(@{ Mode = 'plain'; Obf = $false }, @{ Mode = 'obfuscated'; Obf = $true }) {
            $Lines = @(Get-RunSummaryLogContent -Obfuscated:$Obf -CollectorFailures @([pscustomobject]@{ Id = 'sub-x'; Module = 'Foundry'; Message = 'm' }) -CommandSettings $script:Settings)
            ($Lines -join "`n") | Should -Match 'Collector failures\s+:\s+1'
            $Lines | Should -Not -Contain $script:GuideHead
        }

        It 'is left out of a clean run' {
            $Lines = @(Get-RunSummaryLogContent -Visible 3 -Eligible 3 -Processed 3 -CommandSettings $script:Settings)
            $Lines | Should -Not -Contain $script:GuideHead
            ($Lines -join "`n") | Should -Not -Match 'Which flag to use'
        }

        It 'is shown when <Case>, with one line per way on and the run''s switches' -ForEach @(
            @{ Case = 'a subscription failed'; Extra = @{ FailedSubscriptions = @('Sub A') } }
            @{ Case = 'a subscription is past the retry limit'; Extra = @{ RetryLimited = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; Attempts = 3; Reason = 'r' }) } }
            @{ Case = 'metrics are incomplete'; Extra = @{ MetricsFailedSubs = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; Message = 'm'; Complete = $false }) } }
            @{ Case = 'metrics were skipped for the sign-in'; Extra = @{ MetricsFailedSubs = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; Message = 'm' }) } }
            @{ Case = 'a report is missing'; Extra = @{ MissingReportCount = 1 } }
            @{ Case = 'a missing report took it to the retry limit'; Extra = @{ RetryLimited = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; Attempts = 3; Reason = 'r' }); MissingReports = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X' }); MissingReportCount = 1 } }
            @{ Case = 'consumption failed'; Extra = @{ ConsumptionFailedSubs = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; Message = 'm' }) } }
            @{ Case = 'the wrapper says work is left (retry list, not reached, or zip owed)'; Extra = @{ WorkLeft = $true } }
        ) {
            $Lines = @(Get-RunSummaryLogContent -Visible 3 -Eligible 3 -Processed 3 -CommandSettings $script:Settings @Extra)
            script:Get-Guide $Lines | Should -Be $script:Expected
        }

        It 'carries -Obfuscate in an obfuscated log and leaks no name or id' {
            $Lines = @(Get-RunSummaryLogContent -Obfuscated -FailedSubscriptions @([pscustomobject]@{ Name = 'Contoso-Prod-Sub'; Id = '11111111-1111-1111-1111-111111111111' }) -CommandSettings $script:Settings)
            script:Get-Guide $Lines | Should -Be $script:Expected
            ($Lines -join "`n") | Should -Not -Match 'Contoso|11111111-1111-1111-1111-111111111111'
        }

        It 'reads right for a -SubscriptionID run (scope-neutral lines, the subscription as a placeholder) and names no switch for a run with none' {
            $One = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $true -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -SubscriptionID '12345678-1234-1234-1234-123456789012'
            $Lines = @(Get-RunSummaryLogContent -Obfuscated -FailedSubscriptions @('Sub A') -CommandSettings $One)
            $Guide = @(script:Get-Guide $Lines)
            $Guide | Should -HaveCount 5
            $Guide | ForEach-Object { $_ | Should -Not -Match 'every subscription|completed subscriptions|some subscriptions' }
            $Guide[0] | Should -BeLike '  Run stopped part way, or not everything done: ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -SubscriptionID <subscription id> -Resume -Obfuscate (*'
            $Guide[2] | Should -BeLike '*./Run-AllSubscriptions.ps1 -TenantID <tenant id> -SubscriptionID <subscription id> -Resume -RetryLimitReached -Obfuscate (*'
            ($Lines -join "`n") | Should -Not -Match '12345678-1234-1234-1234-123456789012'
            $None = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -SubscriptionID ''
            (script:Get-Guide @(Get-RunSummaryLogContent -FailedSubscriptions @('Sub A') -CommandSettings $None))[4] | Should -BeLike '*(none of -Obfuscate, -SkipMetrics, -SkipConsumption, -IncludeDisabled, -IncludeNetworkResources)*'
        }
    }

    BeforeAll {
        # Representative health collections carrying REAL-looking names/ids/messages,
        # so the obfuscated-mode leak guard is exercised against concrete strings.
        $script:Failed = @([pscustomobject]@{ Name = 'Contoso-Prod-Sub'; Id = '11111111-1111-1111-1111-111111111111' })
        $script:NoAccess = @([pscustomobject]@{ Name = 'Fabrikam-Locked'; Id = '22222222-2222-2222-2222-222222222222' })
        $script:CollectorFails = @([pscustomobject]@{ Id = '33333333-3333-3333-3333-333333333333'; Module = 'StreamAnalytics'; Message = 'threw on Contoso-Prod-Sub resource' })
        $script:MetricsSkips = @([pscustomobject]@{ Name = 'Fabrikam-Locked'; Id = '22222222-2222-2222-2222-222222222222'; Message = 'no usable token' })
    }

    It 'obfuscated run emits counts only - no names, ids, or raw messages' {
        $Lines = Get-RunSummaryLogContent -Obfuscated `
            -Visible 5 -Excluded 1 -Eligible 4 -Processed 3 -Skipped 0 `
            -FailedSubscriptions $script:Failed -EmptyNoAccess $script:NoAccess `
            -CollectorFailures $script:CollectorFails -MetricsFailedSubs $script:MetricsSkips
        $Text = ($Lines -join "`n")

        # No identifiers of any kind leak into an obfuscated bundle.
        $Text | Should -Not -Match 'Contoso'
        $Text | Should -Not -Match 'Fabrikam'
        $Text | Should -Not -Match 'StreamAnalytics'
        $Text | Should -Not -Match '11111111-1111-1111-1111-111111111111'
        $Text | Should -Not -Match '22222222-2222-2222-2222-222222222222'
        $Text | Should -Not -Match '33333333-3333-3333-3333-333333333333'
        $Text | Should -Not -Match 'no usable token'
        # But the counts ARE present.
        $Text | Should -Match 'Failed subscriptions\s+:\s+1'
        $Text | Should -Match 'Collector failures\s+:\s+1'
        $Text | Should -Match 'Metrics auth-skipped subs\s+:\s+1'
    }

    It 'obfuscated run names by token the subscriptions with metrics off, not listed, not confirmed and without a report, with the reason of the last' {
        $A = '11111111-1111-1111-1111-111111111111'; $B = '22222222-2222-2222-2222-222222222222'; $C = '33333333-3333-3333-3333-333333333333'
        $Tokens = @{ $A = 'prod_aaaa0000-0000-4000-8000-000000000001'; $B = 'prod_bbbb0000-0000-4000-8000-000000000002' }
        $Visible = @(@{ Id = $A; Name = 'Contoso-Prod-Sub'; State = 'Warned' }, @{ Id = $B; Name = 'Fabrikam-Locked'; State = 'Enabled' }, @{ Id = $C; Name = 'Tailspin'; State = 'Enabled' } | ForEach-Object { [pscustomobject]$_ })
        $Coverage = Get-RunReportCoverage -Visible $Visible -RunIds @($B, $C) -FailedAttempts @([pscustomobject]@{ Id = $B; Name = 'Fabrikam-Locked'; Attempts = 1; Reason = 'refused for Fabrikam-Locked' })
        $CoverageLines = @(Get-RunReportCoverageLines -Coverage $Coverage -Obfuscated -Tokens $Tokens)
        $CoverageLines[1..4] | Should -Be @(
            '3 subscription(s) without a report in this zip:'
            '  - prod_bbbb0000-0000-4000-8000-000000000002: collection failed (its reason is in the logs of the run, on the machine that ran it)'
            '  - prod_aaaa0000-0000-4000-8000-000000000001: not enabled or excluded (state: Warned)'
            '  - 1 not collected'
        )
        $Lines = @(Get-RunSummaryLogContent -Obfuscated -Tokens $Tokens -Visible 3 -Eligible 2 -Processed 2 -CoverageLines $CoverageLines `
                -MetricsOffSubs @($Visible[1], $Visible[0]) -RetryNotListed @($Visible[0]) -UnconfirmedSubs @($Visible[2], $Visible[1]))
        $Lines[2] | Should -BeExactly '(counts and tokens only) so this log is safe to share.'
        $Lines[-9..-1] | Should -Be @(
            'Metrics turned off subscriptions (their reports have no metrics; the others keep theirs):'
            '  - prod_aaaa0000-0000-4000-8000-000000000001'
            '  - prod_bbbb0000-0000-4000-8000-000000000002'
            ''
            'Not Listed (by token):'
            '  - prod_aaaa0000-0000-4000-8000-000000000001'
            ''
            'Not confirmed (by token):'
            '  - prod_bbbb0000-0000-4000-8000-000000000002'
        ) -Because ($Lines -join "`n")
        ($Lines -join "`n") | Should -Not -Match 'Contoso|Fabrikam|Tailspin|1111-1111|2222-2222|3333-3333'
        # Without tokens the log says what it says for a caller that has none: counts.
        @(Get-RunReportCoverageLines -Coverage $Coverage -Obfuscated)[2..4] | Should -Be @('  - 1 collection failed', '  - 1 not collected', '  - 1 not enabled or excluded')
        @(Get-RunSummaryLogContent -Obfuscated -MetricsOffSubs @($Visible[1]))[2] | Should -BeExactly '(counts only) so this log is safe to share.'
    }

    It 'names the subscriptions whose report record says it has no Marketplace usage, collected or carried, each once' {
        $Record = { param($Id, $More = @{}) [pscustomobject](@{ Id = $Id; Name = 'x'; Zip = "$Id/r.zip"; Obfuscated = $false } + $More) }
        $Sub = { param($Id, $Name) [pscustomobject]@{ Id = $Id; Name = $Name } }
        $Reports = @((& $Record 'sub-a' @{ NoMarketplace = $true }), (& $Record 'sub-b' @{ NoMarketplace = $true }), (& $Record 'sub-c'), (& $Record 'sub-d' @{ NoMarketplace = $true }), (& $Record 'sub-e' @{ NoMarketplace = $true }), (& $Record 'sub-e'), (& $Record 'sub-f' @{ NoMarketplace = 'yes' }))
        $Found = @(Get-NoMarketplaceSubscriptions -Subscriptions @((& $Sub 'sub-b' 'Tailspin'), $null, (& $Sub 'sub-a' 'Contoso'), (& $Sub 'sub-c' 'Fabrikam'), (& $Sub 'sub-e' 'Again'), (& $Sub 'sub-b' 'Tailspin')) -Reports $Reports)
        @($Found | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id }) | Should -Be @('Contoso (sub-a)', 'Tailspin (sub-b)') -Because 'sub-c has no such field, sub-d is not in the zip, and the last record of sub-e has none'
        @(Get-NoMarketplaceSubscriptions) | Should -BeNullOrEmpty
        # Tokens in a masked run, no name and no id.
        $Lines = @(Get-RunSummaryLogContent -Obfuscated -Tokens @{ 'sub-a' = 'prod_aaaa0000-0000-4000-8000-000000000001' } -NoMarketplaceSubs $Found)
        $Lines | Should -Contain '  Marketplace not included subs : 2'
        $Lines[-2..-1] | Should -Be @('Marketplace not included subscriptions (Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports):', '  - prod_aaaa0000-0000-4000-8000-000000000001')
        ($Lines -join "`n") | Should -Not -Match 'Contoso|Tailspin|sub-[ab]'
    }

    It 'non-obfuscated run includes per-subscription detail' {
        $Lines = Get-RunSummaryLogContent `
            -Visible 5 -Excluded 1 -Eligible 4 -Processed 3 -Skipped 0 `
            -FailedSubscriptions $script:Failed -EmptyNoAccess $script:NoAccess `
            -CollectorFailures $script:CollectorFails -MetricsFailedSubs $script:MetricsSkips
        $Text = ($Lines -join "`n")

        $Text | Should -Match 'Contoso-Prod-Sub'
        $Text | Should -Match 'Fabrikam-Locked'
        $Text | Should -Match 'StreamAnalytics'
        $Text | Should -Match 'no usable token'
    }

    It 'non-obfuscated run prints a failed subscription given as text as given, and one given as an object by name and id' {
        # The wrapper passes text for a stream it could not read and objects
        # with Name and Id for a subscription that failed.
        $Lines = Get-RunSummaryLogContent `
            -Visible 3 -Excluded 0 -Eligible 3 -Processed 3 -Skipped 0 `
            -FailedSubscriptions @([pscustomobject]@{ Name = 'Contoso-Prod-Sub'; Id = '11111111-1111-1111-1111-111111111111' }, 'stream-0 (corrupt summary)')
        $Detail = @($Lines | Where-Object { $_ -like '  - *' })
        $Detail | Should -Be @('  - Contoso-Prod-Sub (11111111-1111-1111-1111-111111111111)', '  - stream-0 (corrupt summary)')
    }

    It 'obfuscated run prints no failed subscription given as text' {
        $Text = (Get-RunSummaryLogContent -Obfuscated -Visible 1 -Excluded 0 -Eligible 1 -Processed 1 -Skipped 0 `
                -FailedSubscriptions @('Contoso-Prod-Sub (stream-0: boom)')) -join "`n"
        $Text | Should -Not -Match 'Contoso'
        $Text | Should -Match 'Failed subscriptions\s+:\s+1'
    }

    It 'names each failed subscription from the lines of text the wrapper collects' {
        # Run-AllSubscriptions.ps1 collects each failure as text: the subscription
        # name, '<name> (stream-N: <reason>)' from a stream, or 'stream-N (no summary)'.
        $Failed = @('Contoso-Prod-Sub', 'Fabrikam-Dev (stream-1: Script exited with code 1)', 'stream-0 (no summary)')
        $Lines = @(Get-RunSummaryLogContent -Visible 3 -Eligible 3 -Processed 3 -FailedSubscriptions $Failed)
        $Start = [array]::IndexOf($Lines, 'Failed subscriptions (detail):')
        $Start | Should -BeGreaterOrEqual 0
        $Lines[($Start + 1)..($Start + 3)] | Should -Be @('  - Contoso-Prod-Sub', '  - Fabrikam-Dev (stream-1: Script exited with code 1)', '  - stream-0 (no summary)')
        $Lines | Should -Not -Contain '  -  ()'
    }

    It 'counts the subscriptions whose report is missing, and names them only in a non-obfuscated run' {
        $Missing = @([pscustomobject]@{ Name = 'Contoso-Prod-Sub'; Id = '12345678-1234-1234-1234-123456789012' })
        $Clear = @(Get-RunSummaryLogContent -MissingReportCount 2 -MissingReports $Missing)
        $Clear | Should -Contain '  Report missing      : 2 (completed, but their report zip is not in this zip; the next run collects them)'
        $Clear | Should -Contain '  - Contoso-Prod-Sub (12345678-1234-1234-1234-123456789012)'
        $Obf = (Get-RunSummaryLogContent -Obfuscated -MissingReportCount 2 -MissingReports $Missing) -join "`n"
        $Obf | Should -Match 'Report missing\s+: 2'
        $Obf | Should -Not -Match 'Contoso'
        $Obf | Should -Not -Match '12345678-1234-1234-1234-123456789012'
        (Get-RunSummaryLogContent) -join "`n" | Should -Not -Match 'Report missing'
    }

    It 'names a missing report that took its subscription to the retry limit apart, with -RetryLimitReached, and not as collected by the next run' {
        $Missing = @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a' }, [pscustomobject]@{ Name = 'Sub B'; Id = 'sub-b' })
        $Limited = @([pscustomobject]@{ Name = 'Sub B'; Id = 'sub-b'; Attempts = 3; Reason = 'its report zip was not written' })
        $Clear = @(Get-RunSummaryLogContent -MissingReportCount 2 -MissingReports $Missing -RetryLimited $Limited)
        $Clear | Should -Contain '  Report missing      : 1 (completed, but their report zip is not in this zip; the next run collects them)'
        $Clear | Should -Contain '  Report missing, retry limit reached : 1 (not in this zip; a run that continues this one does not collect these without -RetryLimitReached; to try them again, see Which flag to use below)'
        # That guide names the -RetryLimitReached command.
        @($Clear | Where-Object { $_ -like '  Past the retry limit (3 failed runs in a row): ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Resume -RetryLimitReached *' }) | Should -HaveCount 1
        $At = [array]::IndexOf($Clear, 'Report missing (detail; not in this zip, the next run collects them):')
        $Clear[$At + 1] | Should -Be '  - Sub A (sub-a)'
        $Clear[$At + 2] | Should -Be '' -Because 'Sub B is not among those the next run collects'
        $Limit = [array]::IndexOf($Clear, 'Report missing, retry limit reached (detail; not in this zip; to try them again, see Which flag to use above):')
        $Clear[$Limit + 1] | Should -Be '  - Sub B (sub-b)'
        $Only = @(Get-RunSummaryLogContent -MissingReportCount 1 -MissingReports @($Missing[1]) -RetryLimited $Limited)
        ($Only -join "`n") | Should -Not -Match 'the next run collects them'
    }

    It 'the zip coverage has no earlier-report-not-carried reason: a run with a report it could not carry stops before the coverage is made' {
        (Get-Command Get-RunReportCoverage).Parameters.ContainsKey('Uncarried') | Should -BeFalse
        (Get-Content -LiteralPath $script:FunctionsPath -Raw) | Should -Not -Match 'earlier report not carried'
    }

    It 'gives a missing report that took its subscription to the retry limit the retry-limit reason in the zip coverage' {
        $Visible = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; State = 'Enabled' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B'; State = 'Enabled' })
        $Limited = @([pscustomobject]@{ Name = 'Sub B'; Id = 'sub-b'; Attempts = 3; Reason = 'its report zip was not written' })
        $Missing = @([pscustomobject]@{ Name = 'Sub A'; Id = 'sub-a' }, [pscustomobject]@{ Name = 'Sub B'; Id = 'sub-b' })
        $C = Get-RunReportCoverage -Visible $Visible -RunIds @('sub-a', 'sub-b') -MissingReports $Missing -MissingReportCount 2 -RetryLimited $Limited -FailedAttempts $Limited
        @($C.WithoutReport | ForEach-Object { '{0}: {1}' -f $_.Id, $_.Reason }) | Should -Be @(
            'sub-a: report missing (collected, but its report zip was not written or is gone; the next run collects it)'
            'sub-b: retry limit reached (failed 3 runs in a row; to try it again, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed), or start a new run with -Fresh)'
        )
        $C.UnnamedMissing | Should -Be 0
    }

    It 'still names a failed subscription given as an object with Name and Id' {
        $Lines = @(Get-RunSummaryLogContent -FailedSubscriptions $script:Failed)
        $Lines | Should -Contain '  - Contoso-Prod-Sub (11111111-1111-1111-1111-111111111111)'
    }

    It 'drops TenantID / SubscriptionID / InventoryRoot from the parameter list' {
        $Params = @{
            TenantID        = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
            SubscriptionID  = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'
            InventoryRoot   = '/home/someone/InventoryReports'
            SkipConsumption = [switch]$true
            ParallelStreams = 4
        }
        $Text = (Get-RunSummaryLogContent -InvocationParameters $Params -Obfuscated) -join "`n"

        $Text | Should -Not -Match 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
        $Text | Should -Not -Match 'bbbbbbbb-bbbb'
        $Text | Should -Not -Match '/home/someone'
        $Text | Should -Match '-SkipConsumption'
        # Allowlisted tuning knob keeps its value even under obfuscation.
        $Text | Should -Match '-ParallelStreams 4'
    }

    It 'omits a non-allowlisted valued parameter value under obfuscation but keeps it otherwise' {
        $Params = @{ SomeFutureValuedParam = 'secret-value-123' }

        $Obf = (Get-RunSummaryLogContent -InvocationParameters $Params -Obfuscated) -join "`n"
        $Obf | Should -Not -Match 'secret-value-123'
        $Obf | Should -Match '-SomeFutureValuedParam <value omitted>'

        $Clear = (Get-RunSummaryLogContent -InvocationParameters $Params) -join "`n"
        $Clear | Should -Match '-SomeFutureValuedParam secret-value-123'
    }

    It 'renders a duration when start/end are supplied' {
        $Start = [datetime]'2026-01-01T00:00:00'
        $End = $Start.AddSeconds(125)
        $Text = (Get-RunSummaryLogContent -StartTime $Start -EndTime $End) -join "`n"
        $Text | Should -Match 'Total duration  : 2m 05s'
    }

    It 'renders the host / parallelism section in both modes when values are supplied' {
        foreach ($Obf in @($true, $false))
        {
            $Text = (Get-RunSummaryLogContent -Obfuscated:$Obf `
                    -HostVCpu 8 -HostRamGB 32 `
                    -Streams 4 -StreamsSource 'auto' `
                    -Concurrency 16 -ConcurrencySource 'explicit') -join "`n"

            $Text | Should -Match 'Host / parallelism:'
            $Text | Should -Match 'Host vCPU\s+:\s+8'
            $Text | Should -Match 'Host RAM \(GB\)\s+:\s+32'
            $Text | Should -Match 'Parallel streams\s+:\s+4 \(auto\)'
            $Text | Should -Match 'Concurrency limit\s+:\s+16 \(explicit\)'
        }
    }

    It 'omits the host / parallelism section entirely when no host values are supplied' {
        $Text = (Get-RunSummaryLogContent -Visible 1 -Eligible 1 -Processed 1) -join "`n"
        $Text | Should -Not -Match 'Host / parallelism:'
    }

    It 'names the exit code and what exit code 2 hides, in both modes' {
        $ExitLines = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $true -SubscriptionsFailed $true -ReportMade $true)
        foreach ($Obf in @($true, $false))
        {
            $Lines = @(Get-RunSummaryLogContent -Obfuscated:$Obf -Visible 2 -Eligible 2 -Processed 2 -ExitCodeLines $ExitLines)
            $At = [array]::IndexOf($Lines, 'Exit code:')
            $At | Should -BeGreaterThan -1
            $Lines[$At + 1] | Should -BeExactly ('  ' + $ExitLines[0])
            $Lines[$At + 2] | Should -BeExactly ('  ' + $ExitLines[1])
        }
    }

    It 'handles null/empty health collections without throwing (standalone-run safety)' {
        { Get-RunSummaryLogContent -Visible 0 -Eligible 0 -Processed 0 `
                -FailedSubscriptions $null -CollectorFailures $null `
                -MetricsFailedSubs $null -ConsumptionFailedSubs $null } | Should -Not -Throw
    }
}

Describe 'Exit-Wrapper and unreadable per-stream state files' {
    # The wrapper sets $UnreadableStreamFiles = @() before its start-up fold.
    # Read as one object, that empty list passed the $null filter, so every
    # later stop printed "Resume state ..., but not a clean run: the per-stream
    # state file  could not be read" with no file name.
    It 'says nothing about an unreadable per-stream state file' {
        # Code 7, which pwsh never gives on its own, so a failed dot-source or a
        # missing Exit-Wrapper cannot pass for it.
        $Script = ". '{0}'; `$UnreadableStreamFiles = @(); `$WrapperTranscriptStarted = `$false; Exit-Wrapper -Code 7" -f $script:FunctionsPath.Replace("'", "''")
        $Output = & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -Command $Script 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 7 -Because $Output
        $Output | Should -Not -Match 'not a clean run' -Because $Output
        $Output | Should -Not -Match 'Exception|is not recognized' -Because $Output
    }

    It 'says once that a moved-aside state file made the run not clean, and whether the state was kept' {
        $State = Join-Path $TestDrive 'state.json'
        Set-Content -LiteralPath $State -Value '{}'
        # Checks the once-only guard: if a stop ever follows the end-of-run
        # summary, it does not repeat the line (no such stop exists today).
        $Script = (". '{0}'; `$UnreadableStreamFiles = @([pscustomobject]@{{ Name = 'stream-1.json'; MovedTo = 'stream-1.json.unreadable' }}); `$ResumeStateFile = '{1}'; `$WrapperTranscriptStarted = `$false; " +
            "Write-UnreadableStreamStateSummary -Unreadable `$UnreadableStreamFiles -StateKept `$true | Out-Null; Exit-Wrapper -Code 7") -f $script:FunctionsPath.Replace("'", "''"), $State.Replace("'", "''")
        $Output = & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -Command $Script 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 7 -Because $Output
        @([regex]::Matches($Output, 'not a clean run')).Count | Should -Be 1 -Because $Output
        $Output | Should -Match 'Resume state kept, but not a clean run: the per-stream state file stream-1\.json could not be read and was moved aside to stream-1\.json\.unreadable'
    }

    It 'says it at the stop when no summary was said before, with the state cleared when no state file is left' {
        $Script = ". '{0}'; `$UnreadableStreamFiles = @([pscustomobject]@{{ Name = 'stream-2.json'; MovedTo = '' }}); `$ResumeStateFile = '{1}'; `$WrapperTranscriptStarted = `$false; Exit-Wrapper -Code 7" -f $script:FunctionsPath.Replace("'", "''"), (Join-Path $TestDrive 'gone.json').Replace("'", "''")
        $Output = & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -Command $Script 2>&1 | Out-String
        $LASTEXITCODE | Should -Be 7 -Because $Output
        @([regex]::Matches($Output, 'not a clean run')).Count | Should -Be 1 -Because $Output
        $Output | Should -Match 'Resume state cleared, but not a clean run: the per-stream state file stream-2\.json could not be read and was left in place'
    }
}

Describe 'Consumption failures: one rule for the count, the list and the sign-in skips' {

    BeforeAll {
        # Contoso-Billing twice (two of its pages failed), a twin with the same
        # name, and the '(auth)' sign-in rows of two subscriptions (one twice,
        # as an older stream left it) and of a direct run with no
        # SubscriptionId.
        $script:ConsumptionRows = @(
            [pscustomobject]@{ Name = 'Contoso-Billing'; Id = '44444444-4444-4444-4444-444444444444'; Message = 'page 2 failed' }
            [pscustomobject]@{ Name = 'Contoso-Billing'; Id = '44444444-4444-4444-4444-444444444444'; Message = 'page 3 failed' }
            [pscustomobject]@{ Name = 'Contoso-Billing'; Id = '55555555-5555-5555-5555-555555555555'; Message = 'page 2 failed' }
            [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'skipped'; SubscriptionId = '66666666-6666-6666-6666-666666666666' }
            [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'skipped'; SubscriptionId = '66666666-6666-6666-6666-666666666666' }
            [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'skipped'; SubscriptionId = '77777777-7777-7777-7777-777777777777' }
        )
    }

    It 'Get-ConsumptionFailureView names each real subscription once by name and id and counts the sign-in skips per subscription' {
        $View = Get-ConsumptionFailureView -ConsumptionFailedSubs $script:ConsumptionRows
        @($View.Subscriptions | ForEach-Object { $_.Id }) | Should -Be @('44444444-4444-4444-4444-444444444444', '55555555-5555-5555-5555-555555555555')
        $View.SignInSkipped | Should -Be 2
    }

    It 'Get-ConsumptionFailureView counts a sign-in row with no SubscriptionId once, and an empty list as none' {
        $Direct = @([pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'skipped' })
        $View = Get-ConsumptionFailureView -ConsumptionFailedSubs $Direct
        @($View.Subscriptions).Count | Should -Be 0
        $View.SignInSkipped | Should -Be 1
        (Get-ConsumptionFailureView -ConsumptionFailedSubs $null).SignInSkipped | Should -Be 0
    }

    It 'RunSummary.log counts by the same rule, and <Case>' -ForEach @(
        @{ Case = 'without -Obfuscated lists each real subscription once and no sign-in row'; Obfuscated = $false }
        @{ Case = 'with -Obfuscated names none'; Obfuscated = $true }
    ) {
        $Lines = Get-RunSummaryLogContent -Visible 4 -Eligible 4 -Processed 4 -ConsumptionFailedSubs $script:ConsumptionRows -Obfuscated:$Obfuscated
        $Text = $Lines -join "`n"
        $Text | Should -Match 'Consumption failed subs\s+: 2(\r?\n|$)'
        $Text | Should -Match 'Consumption sign-in skipped\s+: 2 subscription\(s\)'
        $Text | Should -Not -Match '66666666|77777777' -Because 'the sign-in rows are counted, not named'
        if ($Obfuscated)
        {
            $Text | Should -Not -Match 'Contoso|44444444|55555555'
        }
        else
        {
            @($Lines | Where-Object { $_ -like '  - Contoso-Billing (*' }).Count | Should -Be 2
            $Text | Should -Not -Match '\(auth\)'
        }
    }
}

Describe 'The wrapper keeps a resume state with one entry as a list' {
    # A function's return unrolls a one-item array to the item itself, so a
    # state file with one completed id (or one failure) read straight into
    # the wrapper's variables gave a string (or one object). The next += then
    # glued two ids into one ("<A><B>") instead of adding one.
    BeforeAll {
        $Wrapper = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $script:StateReads = @($Wrapper.EndBlock.Statements | Where-Object {
                $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -in @('$CompletedIds', '$FailedAttempts') -and $_.Right.Extent.Text -match 'Get-(CompletedSubscriptionIds|FailedAttempts) '
            } | ForEach-Object { [scriptblock]::Create($_.Extent.Text) })
        $script:OneDir = Join-Path ([System.IO.Path]::GetTempPath()) ('rda-one-entry-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:OneDir -Force | Out-Null
    }
    AfterAll { Remove-Item -LiteralPath $script:OneDir -Recurse -Force -ErrorAction SilentlyContinue }

    It 'reads one completed id and one failure as one-item lists, so the next id is added, not glued' {
        $script:StateReads.Count | Should -Be 2 -Because 'the wrapper reads both lists from the resume state'
        $ResumeStateFile = Join-Path $script:OneDir 'state.json'
        $TenantID = 't'
        $ResumeScope = $TenantID
        Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $TenantID -Ids @('sub-a') -FailedAttempts @([pscustomobject]@{ Id = 'sub-b'; Name = 'B'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'r'; Attempts = 1 })
        foreach ($Read in $script:StateReads) { . $Read }
        $CompletedIds += 'sub-c'
        @($CompletedIds) | Should -Be @('sub-a', 'sub-c')
        $FailedAttempts = Add-FailedAttempt -Existing $FailedAttempts -Id 'sub-d' -Name 'D' -Reason 'r'
        @($FailedAttempts).Count | Should -Be 2
    }

    It 'reads a resume state saved once its last failure was cleared as holding no failure, so a later clean run clears it' {
        # A success clears the last failure: Remove-FailedAttempt returns no
        # item, the save writes "FailedAttempts": [null], and a read that
        # counted that null kept the state as one pending retry on every
        # -Resume run that skipped every subscription.
        $ResumeStateFile = Join-Path $script:OneDir 'cleared.json'
        $TenantID = 't'
        $ResumeScope = $TenantID
        $FailedAttempts = Remove-FailedAttempt -Existing @([pscustomobject]@{ Id = 'sub-b'; Name = 'B'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'r'; Attempts = 1 }) -Id 'sub-b'
        Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $TenantID -Ids @('sub-a', 'sub-b') -FailedAttempts $FailedAttempts
        foreach ($Read in $script:StateReads) { . $Read }
        $FailedAttempts.Count | Should -Be 0 -Because 'the wrapper counts it so to call a run clean'
        (Get-Content -LiteralPath $ResumeStateFile -Raw | ConvertFrom-Json).FailedAttempts.Count | Should -Be 0 -Because 'the file holds an empty list, not [null], for any other reader'
        @($CompletedIds) | Should -Be @('sub-a', 'sub-b')
    }
}

Describe 'The resume state in a folder whose path holds [ or ]' {
    # -Path reads [ ] as a wildcard set, so the file was not found: the run
    # started fresh and its first save wrote over the saved state.
    BeforeAll {
        $script:BracketDir = Join-Path $script:TestRoot ('inv[1]_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path $script:BracketDir -Force | Out-Null
    }

    It 'saves and reads back the main resume state' {
        $Path = Join-Path $script:BracketDir 'state.json'
        Save-CompletedSubscriptionIds -Path $Path -Tenant 't' -Ids @('sub-a', 'sub-b') -FailedAttempts @([pscustomobject]@{ Id = 'sub-c'; Name = 'C'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'r'; Attempts = 1 })
        Test-Path -LiteralPath $Path -PathType Leaf | Should -BeTrue
        @(Get-CompletedSubscriptionIds -Path $Path -Tenant 't') | Should -Be @('sub-a', 'sub-b')
        @(Get-FailedAttempts -Path $Path -Tenant 't').Id | Should -Be @('sub-c')
    }

    It 'saves and reads back a stream resume state' {
        $Path = Join-Path $script:BracketDir 'stream-0.json'
        Write-StreamState -Path $Path -Completed @('sub-a') -FailedAttempts @()
        Test-Path -LiteralPath $Path -PathType Leaf | Should -BeTrue
        @((Read-StreamState -Path $Path).Completed) | Should -Be @('sub-a')
    }

    It 'finds the stream resume state files there' {
        $Tenant = 'tenant-brackets'
        foreach ($N in 0..1) { [System.IO.File]::WriteAllText((Join-Path $script:BracketDir (".resume-state-$(Get-TenantFileKey -Tenant $Tenant)-stream-$N.json")), '{}') }
        $Files = @(Get-StreamResumeStateFiles -InventoryRoot $script:BracketDir -Tenant $Tenant)
        $Files.Count | Should -Be 2
    }
}

Describe 'Add-ItemsToZipArchive adds to a zip as Compress-Archive -Update does' {
    BeforeAll {
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        # A run's outer zip (one inner zip in it) and the run-level extras the
        # wrapper folds in: two files, a folder with a file in a sub folder
        # and an empty sub folder, and an empty folder (which, as in
        # Compress-Archive, adds nothing). Built under $Parent.
        function script:New-ZipCase
        {
            param([string]$Parent)
            $Stage = Join-Path $Parent 'stage'
            $null = [System.IO.Directory]::CreateDirectory((Join-Path $Stage 'HTML_1/deep'))
            $null = [System.IO.Directory]::CreateDirectory((Join-Path $Stage 'HTML_1/blank'))
            $null = [System.IO.Directory]::CreateDirectory((Join-Path $Stage 'Empty_1'))
            [System.IO.File]::WriteAllText((Join-Path $Stage 'RunSummary.log'), 'run summary')
            [System.IO.File]::WriteAllText((Join-Path $Stage 'MainSummary.html'), '<html>main</html>')
            [System.IO.File]::WriteAllText((Join-Path $Stage 'HTML_1/deep/report.html'), '<html>sub</html>')
            $Inner = Join-Path $Parent 'ResourcesReport_1.zip'
            [System.IO.File]::WriteAllText((Join-Path $Parent 'Inventory_1.json'), '{}')
            $Zip = [System.IO.Compression.ZipFile]::Open($Inner, [System.IO.Compression.ZipArchiveMode]::Create)
            try { $null = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Zip, (Join-Path $Parent 'Inventory_1.json'), 'Inventory_1.json') } finally { $Zip.Dispose() }
            $Outer = Join-Path $Parent 'AllSubscriptions_ResourcesReport_1.zip'
            $Zip = [System.IO.Compression.ZipFile]::Open($Outer, [System.IO.Compression.ZipArchiveMode]::Create)
            try
            {
                $null = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Zip, $Inner, 'ResourcesReport_1.zip')
                # An entry the fold replaces.
                $Old = $Zip.CreateEntry('runsummary.LOG')
                $Writer = [System.IO.StreamWriter]::new($Old.Open())
                try { $Writer.Write('old') } finally { $Writer.Dispose() }
            }
            finally { $Zip.Dispose() }
            return [pscustomobject]@{ Outer = $Outer; Items = @(Get-ChildItem -LiteralPath $Stage -Force | ForEach-Object { $_.FullName }) }
        }
        # Each entry of a zip: its name and its text.
        function script:Get-ZipView
        {
            param([string]$Path)
            $Zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
            try
            {
                $View = @()
                foreach ($Entry in @($Zip.Entries | Sort-Object FullName))
                {
                    $Reader = [System.IO.StreamReader]::new($Entry.Open())
                    try { $View += ('{0}={1}' -f $Entry.FullName, $(if ($Entry.FullName -like '*.zip') { $Entry.Length } else { $Reader.ReadToEnd() })) }
                    finally { $Reader.Dispose() }
                }
                return $View
            }
            finally { $Zip.Dispose() }
        }
    }

    It 'gives the same entries and contents as Compress-Archive -Update' {
        $Root = Join-Path $script:TestRoot ('zip-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $A = New-ZipCase -Parent (Join-Path $Root 'a')
        Compress-Archive -LiteralPath $A.Items -DestinationPath $A.Outer -Update
        $B = New-ZipCase -Parent (Join-Path $Root 'b')
        Add-ItemsToZipArchive -ZipPath $B.Outer -Items $B.Items
        $Expected = Get-ZipView -Path $A.Outer
        $Expected | Should -Contain 'RunSummary.log=run summary'
        $Expected | Should -Contain 'HTML_1/deep/report.html=<html>sub</html>'
        $Expected | Should -Contain 'HTML_1/blank/='
        Get-ZipView -Path $B.Outer | Should -Be $Expected
    }

    It 'adds them to a zip in a folder whose path holds [ and ]' {
        $Root = Join-Path $script:TestRoot ('zip[1]-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Case = New-ZipCase -Parent $Root
        Add-ItemsToZipArchive -ZipPath $Case.Outer -Items $Case.Items
        $View = Get-ZipView -Path $Case.Outer
        $View | Should -Contain 'RunSummary.log=run summary'
        $View | Should -Contain 'MainSummary.html=<html>main</html>'
        $View | Should -Contain 'HTML_1/deep/report.html=<html>sub</html>'
        $View | Should -Contain 'HTML_1/blank/='
        @($View | Where-Object { $_ -like 'ResourcesReport_1.zip=*' }).Count | Should -Be 1
        @($View | Where-Object { $_ -like '*=old' }).Count | Should -Be 0
        @($View | Where-Object { $_ -like 'Empty_1*' }).Count | Should -Be 0
    }
}

Describe 'The stream worker does not say it is done when its summary cannot be written' {
    # Set-Content into a folder that is gone fails with a non-terminating
    # error, which a catch sees only with -ErrorAction Stop. Without it the
    # worker said "complete" and ended with exit 0 though it wrote no
    # summary. The REAL Run-AllSubscriptions.Stream.ps1 runs in its own pwsh,
    # with stand-ins for the Az module import and the context import; no
    # subscription is run (no name is passed for the one id, so the loop has
    # no pair), so no Azure call is made.
    BeforeAll {
        $script:WorkerDir = Join-Path $script:TestRoot ('worker_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $script:WorkerTree = Join-Path $script:WorkerDir 'tree'
        New-Item -ItemType Directory -Path $script:WorkerTree -Force | Out-Null
        $RepoRoot = Split-Path $PSScriptRoot -Parent
        foreach ($Item in @('Run-AllSubscriptions.Stream.ps1', 'Functions'))
        {
            Copy-Item -LiteralPath (Join-Path $RepoRoot $Item) -Destination $script:WorkerTree -Recurse -Force
        }
        $script:WorkerHarness = Join-Path $script:WorkerDir 'worker.ps1'
        @'
param([string]$Tree, [string]$Case)
$PSStyle.OutputRendering = 'PlainText'
function global:Import-Module
{
    [CmdletBinding()] param([Parameter(Position = 0)][string[]]$Name, [switch]$DisableNameChecking, [switch]$Force, [version]$MinimumVersion)
    if (@($Name).Count -eq 1 -and $Name[0] -like 'Az.*') { return }
    Microsoft.PowerShell.Core\Import-Module @PSBoundParameters
}
function global:Disable-AzContextAutosave { param($Scope) }
$Global:WorkerCase = $Case
function global:Import-AzContext { param($Path) if ($Global:WorkerCase -eq 'import-fails') { throw 'stand-in: the context snapshot cannot be imported' } }
$Root = Join-Path $Tree 'out'
New-Item -ItemType Directory -Path $Root -Force | Out-Null
# The summary goes in a folder that is not there.
$SummaryPath = Join-Path $Root 'gone/summary.json'
$Ids = if ($Case -eq 'empty-slice') { @() } else { @('12345678-1234-1234-1234-123456789012') }
$global:LASTEXITCODE = 0
& (Join-Path $Tree 'Run-AllSubscriptions.Stream.ps1') -TenantID '00000000-0000-0000-0000-000000000001' -RunId '11111111-2222-3333-4444-555555555555' -StreamId '0' -InventoryRoot $Root -ScriptRoot $Tree -AzContextPath (Join-Path $Root 'ctx.json') -StreamSummaryPath $SummaryPath -StreamFailuresPath (Join-Path $Root 'failures.log') -SubscriptionIds $Ids -SubscriptionNames @() -SkipMetrics -SkipConsumption
exit $LASTEXITCODE
'@ | Set-Content -LiteralPath $script:WorkerHarness -Encoding utf8
    }

    It 'a worker whose <Case> summary cannot be written says so and ends with exit 1' -ForEach @(
        @{ Case = 'end-of-run' }
        @{ Case = 'empty-slice' }
        @{ Case = 'import-fails' }
    ) {
        $Output = '' | & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -File $script:WorkerHarness -Tree $script:WorkerTree -Case $Case *>&1 | Out-String
        $Code = $LASTEXITCODE
        $Code | Should -Be 1 -Because $Output
        $Output | Should -Match ([regex]::Escape('[stream-0] FATAL: could not write stream summary to ')) -Because $Output
        $Output | Should -Not -Match '\[stream-0\] complete: ' -Because $Output
        Test-Path -LiteralPath (Join-Path $script:WorkerTree 'out/gone/summary.json') | Should -BeFalse
    }
}
