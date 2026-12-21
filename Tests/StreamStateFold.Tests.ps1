# Run-AllSubscriptions.ps1 at the start of a run: the per-stream resume state
# files (.resume-state-<key>-stream-<N>.json) an interrupted parallel run left.
#
#   - A run that continues the unfinished run ($Resume, which the wrapper sets
#     when Resolve-RunStart chooses Continue, with or without -Resume) and
#     -ResumeFailedOnly fold their records into the unified file and then remove
#     them, once the unified file on disk holds every record they gave. Left in
#     place, a run that does not reach the streams merge (sequential, one
#     subscription, or nothing left) would keep them, and every later run that
#     continues would fold the same old records in again.
#   - A file whose records are not all in the unified file afterwards is kept,
#     and the run says so.
#   - A new run (Resolve-RunStart chooses New: $Resume and $ResumeFailedOnly both
#     off) collects every subscription and writes its own state, so such files
#     are stale and are removed. The tests set $Resume as the wrapper does, so a
#     test name's 'without -Resume or -ResumeFailedOnly' is that new run.
#
# The startup block is taken from the wrapper's parsed source and run as
# written, with the real state helpers. Offline; placeholder ids only.
#
# Run with: Invoke-Pester ./Tests/StreamStateFold.Tests.ps1 -Output Detailed

BeforeAll {
    $RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    # The per-stream state files are named with the tenant key (Get-TenantFileKey), not the
    # tenant id: e3b98a4da31a is the key of the tenant 't' these tests use.
    if ((Get-TenantFileKey -Tenant 't') -ne 'e3b98a4da31a') { throw 'Expected e3b98a4da31a as the tenant key of t.' }
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
    $Found = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$Resume -or $ResumeFailedOnly' -and $_.Extent.Text.Contains('Get-StreamResumeStateFiles') })
    if ($Found.Count -ne 1) { throw ('expected one startup fold of the per-stream state files, found {0}' -f $Found.Count) }
    $script:FoldBlock = [scriptblock]::Create($Found[0].Extent.Text)
    # The parallel parent's merge of stream summaries and per-stream state, as in
    # ResumeCarry.Tests.ps1: the orchestration try-body from its summary loop on.
    $Orch = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.TryStatementAst] -and $args[0].Body.Extent.Text -match [regex]::Escape("`$WorkerScript = Join-Path `$PSScriptRoot 'Run-AllSubscriptions.Stream.ps1'") }, $true))
    if ($Orch.Count -ne 1) { throw ('expected one stream-orchestration try block, found {0}' -f $Orch.Count) }
    $Body = @($Orch[0].Body.Statements)
    $AggStart = -1
    for ($i = 0; $i -lt $Body.Count; $i++)
    {
        if ($Body[$i] -is [System.Management.Automation.Language.ForEachStatementAst] -and $Body[$i].Condition.Extent.Text -eq '$StreamSummaries' -and $Body[$i].Body.Extent.Text -match 'ResourceCounts') { $AggStart = $i; break }
    }
    if ($AggStart -lt 0) { throw 'expected the stream-summary loop in the wrapper' }
    $script:MergeBlock = [scriptblock]::Create(
        "param(`$StreamSummaries, `$InventoryRoot, `$TenantID, `$ResumeStateFile, `$CompletedIds, `$FailedAttempts, `$CompletedReports)`n`$ResumeScope = `$TenantID`n" +
        "`$SkippedSubscriptions = @(); `$SubResourceCounts = @(); `$FailedSubscriptions = @(); `$FailedSubscriptionDetail = @(); `$StreamSummaryFailed = @(); `$StreamSummaryCompletedIds = @(); `$UnreadableStreamSummaries = @(); `$DiagFile = `$null; `$GoneIds = @(); `$RunStartTime = (Get-Date).AddMinutes(-1)`n" +
        "# The run id the parent gives its streams, and the subscriptions each one runs
        # (from its summary rows, as the parent knows them before it starts; #66).
        `$RunId = 'test-run'; foreach (`$S in @(`$StreamSummaries | Where-Object { `$null -ne `$_ })) { if (-not `$S.PSObject.Properties['ExpectedIds']) { `$Rows = @(try { `$J = Get-Content -LiteralPath `$S.SummaryPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop; @(@(`$J.ResourceCounts) + @(`$J.Failed) | Where-Object { `$null -ne `$_ } | ForEach-Object { [string]`$_.Id }) } catch { }); `$S | Add-Member -NotePropertyName ExpectedIds -NotePropertyValue `$Rows } }`n" +
        (@($Body[$AggStart..($Body.Count - 1)] | ForEach-Object { $_.Extent.Text }) -join "`n"))
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('StreamStateFold_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null

    function script:New-StreamFile
    {
        param([string]$Root, [int]$N, [string[]]$Completed = @(), [object[]]$Failed = @())
        $Path = Join-Path $Root ('.resume-state-e3b98a4da31a-stream-{0}.json' -f $N)
        [pscustomobject]@{ Tenant = 't'; Completed = @($Completed); FailedAttempts = @($Failed); Reports = @() } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding utf8
        $Path
    }

    # Runs the startup block over $Root and returns what it printed and the state.
    function script:Invoke-Fold
    {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'ResumeScope', Justification = 'The dot-sourced state reads use it through dynamic scope.')]
        param([string]$Root, [bool]$Resume, [bool]$ResumeFailedOnly = $false)
        $InventoryRoot = $Root
        $TenantID = 't'
        $ResumeScope = $TenantID
        $ResumeStateFile = Join-Path $Root '.resume-state-t.json'
        $CompletedIds = @(Get-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $TenantID | Where-Object { $_ })
        $FailedAttempts = @(Get-FailedAttempts -Path $ResumeStateFile -Tenant $TenantID)
        $CompletedReports = @()
        $null = $InventoryRoot, $Resume, $ResumeFailedOnly, $CompletedReports, $CompletedIds, $FailedAttempts
        $UnreadableStreamFiles = @()
        $Lines = @(. $script:FoldBlock 6>&1 | ForEach-Object { [string]$_ })
        [pscustomobject]@{ Unreadable = @($UnreadableStreamFiles); Lines = $Lines; Completed = @(Get-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant 't'); Failed = @(Get-FailedAttempts -Path $ResumeStateFile -Tenant 't' | Where-Object { $null -ne $_ } | ForEach-Object Id) }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'The per-stream resume state files at the start of a run' {
    BeforeEach {
        $script:Root = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
    }

    It 'are folded into the unified file and removed on <Mode>, so a later -Resume does not fold them again' -ForEach @(@{ Mode = '-Resume'; Resume = $true; Rfo = $false }, @{ Mode = '-ResumeFailedOnly'; Resume = $false; Rfo = $true }) {
        $null = script:New-StreamFile -Root $script:Root -N 0 -Completed @('sub-a')
        $null = script:New-StreamFile -Root $script:Root -N 1 -Failed @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'stand-in'; Attempts = 3 })
        $R = script:Invoke-Fold -Root $script:Root -Resume $Resume -ResumeFailedOnly $Rfo
        @($R.Lines | Where-Object { $_ -like 'Recovered per-stream state*' }).Count | Should -Be 1
        # #38 folds the completion in too; once the unified file holds the
        # records (read back), the files go (#68), so a later run folds nothing.
        $R.Completed | Should -Be @('sub-a')
        $R.Failed | Should -Be @('sub-x')
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't') | Should -BeNullOrEmpty
        $R2 = script:Invoke-Fold -Root $script:Root -Resume $true
        @($R2.Lines | Where-Object { $_ -like 'Recovered per-stream state*' }) | Should -BeNullOrEmpty
    }

    It 'keep the higher count of failed runs over an entry dated later (a clock moved back; <Mode>)' -ForEach @(@{ Mode = '-Resume'; Resume = $true }, @{ Mode = 'a run without -Resume'; Resume = $false }) {
        Save-CompletedSubscriptionIds -Path (Join-Path $script:Root '.resume-state-t.json') -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = (Get-Date).AddDays(2).ToUniversalTime().ToString('o'); Reason = 'parent'; Attempts = 1 }) -Reports @()
        $null = script:New-StreamFile -Root $script:Root -N 0 -Failed @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = (Get-Date).AddDays(-1).ToUniversalTime().ToString('o'); Reason = 'stream'; Attempts = 2 })
        $null = script:Invoke-Fold -Root $script:Root -Resume $Resume
        $E = @(Get-FailedAttempts -Path (Join-Path $script:Root '.resume-state-t.json') -Tenant 't' | Where-Object Id -eq 'sub-x')
        [int]$E[0].Attempts | Should -Be 2
        [string]$E[0].Reason | Should -Be 'stream'
    }

    It 'Merge-RecoveredFailedAttempts picks the most failed runs, then the latest time, and drops completed ids' {
        $Old = [pscustomobject]@{ Id = 'a'; Name = 'A'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'old'; Attempts = 3 }
        $New = [pscustomobject]@{ Id = 'a'; Name = 'A'; LastFailedAt = '2030-01-01T00:00:00Z'; Reason = 'new'; Attempts = 1 }
        $T1 = [pscustomobject]@{ Id = 'b'; Name = 'B'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'b1'; Attempts = 2 }
        $T2 = [pscustomobject]@{ Id = 'b'; Name = 'B'; LastFailedAt = '2026-02-01T00:00:00Z'; Reason = 'b2'; Attempts = 2 }
        $C = [pscustomobject]@{ Id = 'c'; Name = 'C'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'c'; Attempts = 1 }
        $R = @(Merge-RecoveredFailedAttempts -ExistingFailedAttempts @($New, $T1, $C) -RecoveredFailedAttempts @($Old, $T2) -CompletedIds @('c'))
        @($R | ForEach-Object Id | Sort-Object) | Should -Be @('a', 'b')
        @($R | Where-Object Id -eq 'a')[0].Reason | Should -Be 'old'
        @($R | Where-Object Id -eq 'b')[0].Reason | Should -Be 'b2'
    }

    It 'are kept when the saved state does not match what was folded (a retry entry with an older count)' {
        $State = Join-Path $script:Root '.resume-state-t.json'
        $Path = script:New-StreamFile -Root $script:Root -N 0 -Failed @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-02-01T00:00:00Z'; Reason = 'newer'; Attempts = 3 })
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'older'; Attempts = 1 }) -Reports @()
        Mock Save-CompletedSubscriptionIds { }
        # The read-back fails, so the file stays folded (#38: removed when the
        # run clears the state), and the run goes on.
        $null = script:Invoke-Fold -Root $script:Root -Resume $true
        Test-Path -LiteralPath $Path | Should -BeTrue -Because 'the file on disk still holds the older entry'
    }

    It 'are kept when the saved retry entry differs only in its time' {
        $State = Join-Path $script:Root '.resume-state-t.json'
        $Path = script:New-StreamFile -Root $script:Root -N 0 -Failed @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-02-01T00:00:00Z'; Reason = 'same'; Attempts = 2 })
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'same'; Attempts = 2 }) -Reports @()
        Mock Save-CompletedSubscriptionIds { }
        $null = script:Invoke-Fold -Root $script:Root -Resume $true
        Test-Path -LiteralPath $Path | Should -BeTrue -Because 'the file on disk holds the older time'
    }
    It 'that cannot be read are moved aside, named and recorded as unread, and their records are not used' {
        $Bad = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-3.json'
        Set-Content -LiteralPath $Bad -Value '{ not json' -NoNewline
        $Good = script:New-StreamFile -Root $script:Root -N 0 -Completed @('sub-a')
        $R = script:Invoke-Fold -Root $script:Root -Resume $true
        Test-Path -LiteralPath $Bad | Should -BeFalse
        Test-Path -LiteralPath $Good | Should -BeFalse -Because 'the unified file holds its records, so the fold removes it (#68)'
        $Aside = @(Get-ChildItem -LiteralPath $script:Root -Force -Filter '.resume-state-e3b98a4da31a-stream-3.json.unreadable-*')
        $Aside.Count | Should -Be 1
        Get-Content -LiteralPath $Aside[0].FullName -Raw | Should -Be '{ not json'
        @($R.Unreadable | ForEach-Object { $_.MovedTo }) | Should -Be @($Aside[0].Name)
        @($R.Lines | Where-Object { $_ -like ('WARNING: The per-stream state file .resume-state-e3b98a4da31a-stream-3.json from an interrupted parallel run could not be read, so its records are not used:*It was moved aside to {0}.' -f $Aside[0].Name) }).Count | Should -Be 1
        $R.Completed | Should -Be @('sub-a')
    }

    It 'are folded, and the run goes on, when they hold no record and the unified file needs reconciling (a subscription both completed and failed)' {
        $State = Join-Path $script:Root '.resume-state-t.json'
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @('sub-x') -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'stand-in'; Attempts = 1 }) -Reports @()
        $Path = script:New-StreamFile -Root $script:Root -N 0
        Mock Exit-Wrapper { throw ('Exit-Wrapper ' + $Code) }
        $null = script:Invoke-Fold -Root $script:Root -Resume $true
        # The unified file holds the reconciled state, so the fold removes the file (#68).
        Test-Path -LiteralPath $Path | Should -BeFalse
    }

    It 'let a failure in a per-stream file win over an older completion in the unified file' {
        $State = Join-Path $script:Root '.resume-state-t.json'
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @('sub-a', 'sub-b') -FailedAttempts @() -Reports @()
        $null = script:New-StreamFile -Root $script:Root -N 0 -Failed @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'stand-in'; Attempts = 1 })
        $R = script:Invoke-Fold -Root $script:Root -Resume $true
        $R.Completed | Should -Be @('sub-b')
        $R.Failed | Should -Be @('sub-a')
    }

    It 'read back a retry entry whole: one that differs only in its name or the case of its reason is not saved, the same one read back is' {
        $State = Join-Path $script:Root '.resume-state-t.json'
        $Entry = [pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = (Get-Date '2026-02-01T00:00:00Z').ToString('o'); Reason = 'Same'; Attempts = 2 }
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @() -FailedAttempts @($Entry) -Reports @()
        Test-ResumeStateSaved -Path $State -Tenant 't' -Ids @() -FailedAttempts @($Entry) -Reports @() | Should -BeTrue
        Test-ResumeStateSaved -Path $State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X new'; LastFailedAt = $Entry.LastFailedAt; Reason = 'Same'; Attempts = 2 }) -Reports @() | Should -BeFalse
        Test-ResumeStateSaved -Path $State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = $Entry.LastFailedAt; Reason = 'same'; Attempts = 2 }) -Reports @() | Should -BeFalse
    }

    It 'put a file that is <Kind> aside on -Resume, not read it as a file with no record and remove it' -ForEach @(@{ Kind = 'empty'; Text = '' }, @{ Kind = 'an empty object'; Text = '{}' }, @{ Kind = 'a number'; Text = '0' }, @{ Kind = 'a string'; Text = '"text"' }) {
        $Odd = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-6.json'
        Set-Content -LiteralPath $Odd -Value $Text -NoNewline
        $R = script:Invoke-Fold -Root $script:Root -Resume $true
        Test-Path -LiteralPath $Odd | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:Root -Force -Filter '.resume-state-e3b98a4da31a-stream-6.json.unreadable-*').Count | Should -Be 1
        @($R.Unreadable).Count | Should -Be 1
    }

    It 'move a file that is not a stream state aside in a run without -Resume, not remove it' {
        $Odd = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-7.json'
        Set-Content -LiteralPath $Odd -Value '{}' -NoNewline
        $R = script:Invoke-Fold -Root $script:Root -Resume $false
        Test-Path -LiteralPath $Odd | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:Root -Force -Filter '.resume-state-e3b98a4da31a-stream-7.json.unreadable-*').Count | Should -Be 1
        @($R.Unreadable).Count | Should -Be 1
    }

    It 'end, in a run without -Resume, the older completion of a subscription they list as failed before they are removed' {
        $State = Join-Path $script:Root '.resume-state-t.json'
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @('sub-a', 'sub-b') -FailedAttempts @() -Reports @()
        $Path = script:New-StreamFile -Root $script:Root -N 0 -Failed @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'stand-in'; Attempts = 1 })
        $R = script:Invoke-Fold -Root $script:Root -Resume $false
        Test-Path -LiteralPath $Path | Should -BeFalse
        $R.Completed | Should -Be @('sub-b') -Because 'a -Resume after this run stops early must still collect Sub A'
    }

    It 'are merged whole into the retry list by a run without -Resume, also with no older completion, before they are removed' {
        $State = Join-Path $script:Root '.resume-state-t.json'
        # The unified file holds an older, lower count for Sub X and nothing for Sub Y.
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'older'; Attempts = 1 }) -Reports @()
        $Path = script:New-StreamFile -Root $script:Root -N 0 -Failed @(
            [pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-02-01T00:00:00Z'; Reason = 'newer'; Attempts = 3 },
            [pscustomobject]@{ Id = 'sub-y'; Name = 'Sub Y'; LastFailedAt = '2026-02-01T00:00:00Z'; Reason = 'only here'; Attempts = 2 })
        $null = script:Invoke-Fold -Root $script:Root -Resume $false
        Test-Path -LiteralPath $Path | Should -BeFalse
        $Saved = @(Get-FailedAttempts -Path $State -Tenant 't' | Where-Object { $null -ne $_ } | Sort-Object Id)
        @($Saved | ForEach-Object Id) | Should -Be @('sub-x', 'sub-y')
        [int]$Saved[0].Attempts | Should -Be 3
        $Saved[0].Reason | Should -Be 'newer'
        [int]$Saved[1].Attempts | Should -Be 2
        $Saved[1].Reason | Should -Be 'only here'
    }

    It 'are moved aside, not removed, by a run without -Resume when they cannot be read' {
        $Bad = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-4.json'
        Set-Content -LiteralPath $Bad -Value '{ not json' -NoNewline
        $R = script:Invoke-Fold -Root $script:Root -Resume $false
        Test-Path -LiteralPath $Bad | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:Root -Force -Filter '.resume-state-e3b98a4da31a-stream-4.json.unreadable-*').Count | Should -Be 1
        @($R.Lines | Where-Object { $_ -like 'WARNING: The per-stream state file .resume-state-e3b98a4da31a-stream-4.json from an interrupted parallel run could not be read, so its records are not used: the subscriptions it lists are not counted as completed and this run collects them again. It was moved aside to .resume-state-e3b98a4da31a-stream-4.json.unreadable-*.' }).Count | Should -Be 1
    }

    # $Resume and $ResumeFailedOnly off: a new run (see the head of this file).
    It 'are removed as stale by a run without -Resume or -ResumeFailedOnly' {
        $null = script:New-StreamFile -Root $script:Root -N 0 -Completed @('sub-a')
        $R = script:Invoke-Fold -Root $script:Root -Resume $false
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't') | Should -BeNullOrEmpty
        @($R.Lines | Where-Object { $_ -like 'Recovered per-stream state*' }) | Should -BeNullOrEmpty
        $R.Completed | Should -BeNullOrEmpty
    }
}

Describe 'A per-stream resume state file that cannot be retired at the start of a run' {
    BeforeEach {
        $script:Root = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        Mock Exit-Wrapper { throw ('Exit-Wrapper ' + $Code) }
    }

    It 'stops a run without -Resume with exit 1 when a stale file cannot be removed' {
        $null = script:New-StreamFile -Root $script:Root -N 0 -Completed @('sub-a')
        Mock Remove-Item -ParameterFilter { $LiteralPath -like '*-stream-*.json' } -MockWith { throw 'stand-in: read-only' }
        { script:Invoke-Fold -Root $script:Root -Resume $false } | Should -Throw 'Exit-Wrapper 1'
    }

    It 'leaves a file it cannot read where it is, and says it was not moved, when it cannot be moved aside either' {
        $Bad = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-2.json'
        Set-Content -LiteralPath $Bad -Value '{ not json' -NoNewline
        Mock Rename-Item { throw 'stand-in: read-only' }
        $Result = Move-UnreadableStreamStateFile -File (Get-Item -LiteralPath $Bad -Force) 6>$null
        $Result.NotMoved | Should -BeTrue
        Get-Content -LiteralPath $Bad -Raw | Should -Be '{ not json'
    }

}

Describe 'The end-of-run merge of the per-stream resume state files' {
    BeforeEach {
        $script:Root = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $script:State = Join-Path $script:Root '.resume-state-t.json'
        $script:Summary = Join-Path $script:Root '.rda-stream-0-summary.json'
        @{ RunId = 'test-run'; StreamId = '0'; Tenant = 't'; Status = 'partial-failure'; Completed = @('sub-a'); ResourceCounts = @(); Failed = @(@{ Id = 'sub-b'; Name = 'Sub B'; Reason = 'stand-in failure' }) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:Summary -Encoding utf8
        $script:Streams = @([pscustomobject]@{ StreamId = 0; SummaryPath = $script:Summary; FailuresPath = (Join-Path $script:Root 'failures-stream-0.log'); SubCount = 2 })
        Set-Variable -Name Subscriptions -Value @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' })
    }

    It 'puts a subscription the stream summary lists as failed on the retry list when the stream''s own file cannot be read' {
        Set-Content -LiteralPath (Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-0.json') -Value '{ not json' -NoNewline
        Set-Variable -Name UnreadableStreamFiles -Value @()
        Set-Variable -Name LeftStreamFiles -Value @()
        $null = & { . $script:MergeBlock $script:Streams $script:Root 't' $script:State @() @() @(); $UnreadableStreamFiles } 6>$null
        $Entry = @(Get-FailedAttempts -Path $script:State -Tenant 't' | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-b' })
        $Entry.Count | Should -Be 1 -Because 'otherwise -ResumeFailedOnly finds nothing to retry'
        $Entry[0].Name | Should -Be 'Sub B'
        $Entry[0].Reason | Should -Be 'stand-in failure'
    }

    It 'puts a stream file that is <Kind> aside, so the subscription the summary lists as failed is on the retry list' -ForEach @(@{ Kind = 'empty'; Text = '' }, @{ Kind = 'an empty object'; Text = '{}' }, @{ Kind = 'a number'; Text = '0' }, @{ Kind = 'a string'; Text = '"text"' }) {
        $Empty = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-0.json'
        Set-Content -LiteralPath $Empty -Value $Text -NoNewline
        Set-Variable -Name UnreadableStreamFiles -Value @()
        Set-Variable -Name LeftStreamFiles -Value @()
        $Unread = @(& { . $script:MergeBlock $script:Streams $script:Root 't' $script:State @() @() @(); $UnreadableStreamFiles } 6>$null)
        @($Unread | Where-Object { $_ -like '*.resume-state-e3b98a4da31a-stream-0.json.unreadable-*' }).Count | Should -Be 1
        @(Get-FailedAttempts -Path $script:State -Tenant 't' | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-b' }).Count | Should -Be 1
    }

    It 'counts a failure the stream''s own file recorded once, not again from the summary' {
        # The stream recorded the failure this run (a time after the run's start).
        [pscustomobject]@{ Tenant = 't'; Completed = @('sub-a'); FailedAttempts = @([pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B'; LastFailedAt = (Get-Date).ToUniversalTime().ToString('o'); Reason = 'stand-in failure'; Attempts = 1 }); Reports = @() } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-0.json') -Encoding utf8
        Set-Variable -Name UnreadableStreamFiles -Value @()
        Set-Variable -Name LeftStreamFiles -Value @()
        $null = & { . $script:MergeBlock $script:Streams $script:Root 't' $script:State @() @() @() } 6>$null
        [int](@(Get-FailedAttempts -Path $script:State -Tenant 't' | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-b' })[0].Attempts) | Should -Be 1
    }

    It 'keeps the resume state for the per-stream files it keeps because the state does not hold their records' {
        $File = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-0.json'
        [pscustomobject]@{ Tenant = 't'; RunId = 'test-run'; Completed = @('sub-a'); FailedAttempts = @(); Reports = @() } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $File -Encoding utf8
        Mock Test-ResumeStateSaved { $false }
        Set-Variable -Name UnreadableStreamFiles -Value @()
        Set-Variable -Name LeftStreamFiles -Value @()
        $Lines = @(& { . $script:MergeBlock $script:Streams $script:Root 't' $script:State @() @() @(); 'LEFT=' + ($LeftStreamFiles -join ',') } 6>&1 | ForEach-Object { [string]$_ })
        Test-Path -LiteralPath $File | Should -BeTrue -Because 'it holds records the state does not'
        @($Lines | Where-Object { $_ -eq ('LEFT=' + $File) }).Count | Should -Be 1 -Because 'so the run keeps the state and is not a clean run'
    }

    It 'records a merged file it cannot remove, so the run keeps the state and ends with exit 2' {
        $File = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-0.json'
        [pscustomobject]@{ Tenant = 't'; RunId = 'test-run'; Completed = @('sub-a'); FailedAttempts = @(); Reports = @() } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $File -Encoding utf8
        Mock Remove-Item -ParameterFilter { $LiteralPath -like '*-stream-*.json' } -MockWith { throw 'stand-in: read-only' }
        Set-Variable -Name UnreadableStreamFiles -Value @()
        Set-Variable -Name LeftStreamFiles -Value @()
        $Lines = @(& { . $script:MergeBlock $script:Streams $script:Root 't' $script:State @() @() @(); 'LEFT=' + ($LeftStreamFiles -join ',') } 6>&1 | ForEach-Object { [string]$_ })
        @($Lines | Where-Object { $_ -eq ('LEFT=' + $File) }).Count | Should -Be 1
        @($Lines | Where-Object { $_ -like ('WARNING: Could not remove the per-stream resume state file {0}:*ends with exit 2*' -f $File) }).Count | Should -Be 1
    }
}

Describe 'Resume state helpers with a folder whose path holds brackets' {
    It 'write and read back the state through literal paths' {
        $Dir = Join-Path $script:TestBase 'inv[1]'
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $State = Join-Path $Dir '.resume-state-t.json'
        $Failed = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'r'; Attempts = 1 })
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @('sub-a') -FailedAttempts $Failed -Reports @() 6>$null
        @(Get-CompletedSubscriptionIds -Path $State -Tenant 't') | Should -Be @('sub-a')
        @(Get-FailedAttempts -Path $State -Tenant 't' | ForEach-Object Id) | Should -Be @('sub-x')
        Test-ResumeStateSaved -Path $State -Tenant 't' -Ids @('sub-a') -FailedAttempts $Failed -Reports @() | Should -BeTrue
    }

    It 'find, write and read back the per-stream files through literal paths' {
        $Dir = Join-Path $script:TestBase 'streams[2]'
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Path = Join-Path $Dir '.resume-state-e3b98a4da31a-stream-0.json'
        Write-StreamState -Path $Path -Completed @('sub-a') -FailedAttempts @() -Reports @() 6>$null
        @(Get-StreamResumeStateFiles -InventoryRoot $Dir -Tenant 't' | ForEach-Object { $_.FullName }) | Should -Be @($Path)
        @((Read-StreamState -Path $Path).Completed) | Should -Be @('sub-a')
    }
}

Describe 'A temporary state file whose write fails without stopping' {
    It 'is not moved over the last good <Name> file' -ForEach @(@{ Name = 'per-stream' }, @{ Name = 'unified' }) {
        $Root = Join-Path $script:TestBase ('nonterm-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $Path = Join-Path $Root '.resume-state-e3b98a4da31a-stream-0.json'
        Set-Content -LiteralPath $Path -Value '{"Completed":["sub-good"]}' -NoNewline
        # What a full disk does: part of the file is written, and the error does not stop the pipeline.
        Mock Set-Content -ParameterFilter { $LiteralPath -like '*.tmp' } -MockWith {
            [System.IO.File]::WriteAllText($LiteralPath, '{"Compl')
            Write-Error 'stand-in: No space left on device'
        }
        if ($Name -eq 'per-stream')
        {
            $TenantID = 't'; $StreamId = 0; $Tag = '[stream-0]'; $null = $TenantID, $StreamId, $Tag
            Write-StreamState -Path $Path -Completed @('sub-new') 6>$null 2>$null
        }
        else
        {
            Save-CompletedSubscriptionIds -Path $Path -Tenant 't' -Ids @('sub-new') -FailedAttempts @() -Reports @() 6>$null 2>$null
        }
        Get-Content -LiteralPath $Path -Raw | Should -Be '{"Completed":["sub-good"]}'
        Test-Path -LiteralPath "$Path.tmp" | Should -BeFalse
    }
}

Describe 'Write-StreamState' {
    It 'leaves the file it had when the write is stopped, never one cut short' {
        $Dir = Join-Path $script:TestBase ('ws-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Path = Join-Path $Dir '.resume-state-e3b98a4da31a-stream-0.json'
        Write-StreamState -Path $Path -Completed @('sub-a') -FailedAttempts @() -Reports @() 6>$null
        $Before = Get-Content -LiteralPath $Path -Raw
        # The write stops part-way, as when the stream is killed during it.
        Mock Set-Content { $Target = if ($LiteralPath) { $LiteralPath } else { $Path }; [System.IO.File]::WriteAllText([string]$Target, '{ "Tena'); throw 'stand-in: stopped during the write' }
        Write-StreamState -Path $Path -Completed @('sub-a', 'sub-b') -FailedAttempts @() -Reports @() 6>$null
        Get-Content -LiteralPath $Path -Raw | Should -Be $Before
        @(Get-StreamResumeStateFiles -InventoryRoot $Dir -Tenant 't').Count | Should -Be 1
        Test-Path -LiteralPath ($Path + '.tmp') | Should -BeFalse -Because 'a failed write leaves no copy of the records behind'
    }
}

Describe 'Test-ResumeStateSaved under strict mode' {
    It 'reads a retry-list entry with no Reason without throwing' {
        $State = Join-Path $script:TestBase '.resume-state-strict.json'
        [pscustomobject]@{ TenantID = 't'; CompletedSubscriptionIds = @(); FailedAttempts = @([pscustomobject]@{ Id = 'sub-x'; Attempts = 1 }); CompletedReports = @() } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $State -Encoding utf8
        $Result = & {
            Set-StrictMode -Version Latest
            Test-ResumeStateSaved -Path $State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Attempts = 1 }) -Reports @()
        }
        $Result | Should -BeTrue
    }
}

Describe '-ResumeFailedOnly with a retry list none of whose subscriptions are listed' {
    It 'ends with exit 2 and names the way to start over, so a repeat run is not stuck without advice' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Block = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$ResumeFailedOnly' -and $_.Extent.Text.Contains('Nothing to retry') })
        $Block.Count | Should -Be 1
        function Exit-Wrapper { param([int]$Code) throw ('Exit-Wrapper ' + $Code) }
        $ResumeFailedOnly = $true
        $FailedAttempts = @([pscustomobject]@{ Id = 'sub-gone'; Name = 'Sub Gone'; Attempts = 1; Reason = 'r' })
        $Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' })
        Set-Variable -Name UnreadableStreamFiles -Value @()
        $TenantID = 't'
        $ResumeStateFile = '/x/.resume-state-t.json'
        $ResumeScope = $TenantID
        $null = $ResumeFailedOnly, $FailedAttempts, $Subscriptions, $UnreadableStreamFiles, $TenantID, $ResumeScope, $ResumeStateFile
        $script:Out = @()
        { . ([scriptblock]::Create($Block[0].Extent.Text)) 6>&1 | ForEach-Object { $script:Out += [string]$_ } } | Should -Throw 'Exit-Wrapper 2'
        # The way out is the run that continues once the subscription list is whole
        # (the gone entries were dropped before this block), not deleting the state.
        @($script:Out | Where-Object { $_ -like '*none are visible in the current subscription set, so nothing is retried*then run: *' }).Count | Should -Be 1
    }
}

Describe 'The end-of-run merge reads stream summaries by literal path' {
    It 'reads a summary in a folder whose path holds brackets, so its failures reach the retry list' {
        $Root = Join-Path $script:TestBase 'sum[1]'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $Summary = Join-Path $Root '.rda-stream-0-summary.json'
        @{ RunId = 'test-run'; StreamId = '0'; Tenant = 't'; Status = 'partial-failure'; Completed = @(); ResourceCounts = @(); Failed = @(@{ Id = 'sub-b'; Name = 'Sub B'; Reason = 'stand-in failure' }) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Summary -Encoding utf8
        $Streams = @([pscustomobject]@{ StreamId = 0; SummaryPath = $Summary; FailuresPath = (Join-Path $Root 'failures-stream-0.log'); SubCount = 1 })
        Set-Variable -Name Subscriptions -Value @([pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' })
        $State = Join-Path $Root '.resume-state-t.json'
        Set-Variable -Name UnreadableStreamFiles -Value @()
        Set-Variable -Name LeftStreamFiles -Value @()
        $null = & { . $script:MergeBlock $Streams $Root 't' $State @() @() @() } 6>$null
        @(Get-FailedAttempts -Path $State -Tenant 't' | Where-Object { $null -ne $_ } | ForEach-Object Id) | Should -Be @('sub-b')
    }
}

Describe 'Retry-list entries this run leaves out' {
    BeforeAll {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Top = @($Ast.EndBlock.Statements)
        $script:NotInRunSet = @($Top | Where-Object { $_.Extent.Text -like '$RetryNotInRunIds = *' })
        # sync/pr-61 also limits them to subscriptions the tenant still lists.
        $script:TopStatements = $Top
        $script:ListedSet = @($Top | Where-Object { $_.Extent.Text -like '$ListedSubscriptionIds = *' })
        $script:TimeAt = [array]::IndexOf($Top, @($Top | Where-Object { $_.Extent.Text.StartsWith('Write-Host ("Execution Time:') })[0])
        $script:StopAt = [array]::IndexOf($Top, @($Top | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text.Contains('Stop-Transcript') })[-1])
        $script:OwedSet = @($Top | Where-Object { $_.Extent.Text -like '$RetryOwedNotInRun = *' })
        $script:OwedIf = @($Top | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$RetryOwedNotInRun.Count -gt 0' })
        $script:WrapperSource = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
    }

    It 'are those whose subscription is not in the run''s set, named with the way out, and they make the run end with exit 2' {
        $script:NotInRunSet.Count | Should -Be 1
        $script:OwedSet.Count | Should -Be 1
        $script:OwedIf.Count | Should -Be 1
        $Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' })
        $RunSubscriptionIds = @('sub-a')
        $FailedAttempts = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = 1; Reason = 'r' }, [pscustomobject]@{ Id = 'sub-off'; Name = 'Sub Off'; Attempts = 1; Reason = 'r' })
        $RetryLimitedOwed = @()
        $TenantID = 't'
        $AllSubscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }, [pscustomobject]@{ Id = 'sub-off'; Name = 'Sub Off' })
        $ResumeScope = $TenantID
        $null = $Subscriptions, $RunSubscriptionIds, $FailedAttempts, $RetryLimitedOwed, $TenantID, $ResumeScope, $AllSubscriptions
        foreach ($Listed in $script:ListedSet) { . ([scriptblock]::Create($Listed.Extent.Text)) }
        . ([scriptblock]::Create($script:NotInRunSet[0].Extent.Text))
        . ([scriptblock]::Create($script:OwedSet[0].Extent.Text))
        @($RetryOwedNotInRun | ForEach-Object Id) | Should -Be @('sub-off')
        $Out = @(. ([scriptblock]::Create($script:OwedIf[0].Extent.Text)) 6>&1 | ForEach-Object { [string]$_ })
        @($Out | Where-Object { $_ -like 'Not In This Run:*Sub Off (sub-off)*' }).Count | Should -Be 1
        # The line names the run's own resume state files, named with the run's key (e3b98a4da31a for the tenant 't').
        @($Out | Where-Object { $_ -like '*delete the resume state files .resume-state-e3b98a4da31a.json and .resume-state-e3b98a4da31a-stream-`*.json in the inventory folder*' }).Count | Should -Be 1
        $script:WrapperSource | Should -Match ([regex]::Escape('if (@($RetryOwedNotInRun).Count -gt 0) { $ExitTwoReasons += '))
        $script:WrapperSource | Should -Match ([regex]::Escape('-ReportsMissing ($ExitTwoReasons.Count -gt 0)'))
    }

    It 'name the run''s own resume state files to delete, for a run of <Case>, under Not In This Run and Not Listed' -ForEach @(
        @{ Case = 'the tenant'; Sub = ''; Service = @() }
        @{ Case = 'one subscription'; Sub = 'aaaaaaaa-0000-4000-8000-000000000001'; Service = @() }
        @{ Case = 'the tenant with -Service AVD'; Sub = ''; Service = @('AVD') }
    ) {
        $NotListedIf = @($script:TopStatements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$RetryNotListed.Count -gt 0' })
        $NotListedIf.Count | Should -Be 1
        $TenantID = 't'
        # As Run-AllSubscriptions.ps1 makes them: the key, then the run's state file.
        $ResumeScope = Get-ResumeStateScope -Tenant $TenantID -SubscriptionID $Sub -Service $Service
        $ResumeStateFile = Get-ResumeStatePath -InventoryRoot $TestDrive -Tenant $ResumeScope
        $RetryOwedNotInRun = @([pscustomobject]@{ Id = 'sub-off'; Name = 'Sub Off' })
        $RetryNotListed = @([pscustomobject]@{ Id = 'sub-gone'; Name = 'Sub Gone' })
        $null = $TenantID, $ResumeScope, $RetryOwedNotInRun, $RetryNotListed
        $Names = '{0} and {1}' -f (Split-Path -Leaf $ResumeStateFile), (Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot $TestDrive -Tenant $ResumeScope -Stream '*'))
        foreach ($If in @($script:OwedIf[0], $NotListedIf[0]))
        {
            $Out = @(. ([scriptblock]::Create($If.Extent.Text)) 6>&1 | ForEach-Object { [string]$_ })
            $Delete = @($Out | Where-Object { $_ -like '*delete the resume state files*' })
            $Delete.Count | Should -Be 1
            $Delete[0].Contains("delete the resume state files $Names in the inventory folder", [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Delete[0]
        }
    }

    It 'are named in the run summary, before the wrapper transcript stops, so the transcript says why the run ends with exit 2' {
        $OwedIfAt = [array]::IndexOf($script:TopStatements, $script:OwedIf[0])
        $OwedIfAt | Should -BeLessThan $script:StopAt
    }

    It 'name a subscription the tenant no longer lists apart, not as pending (sync/pr-61)' -Skip:(-not (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw).Contains('$ListedSubscriptionIds = ')) {
        $NotListedSet = @($script:TopStatements | Where-Object { $_.Extent.Text -like '$RetryNotListed = *' })
        $NotListedIf = @($script:TopStatements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$RetryNotListed.Count -gt 0' })
        $NotListedSet.Count | Should -Be 1
        $NotListedIf.Count | Should -Be 1
        $FailedAttempts = @([pscustomobject]@{ Id = 'sub-gone'; Name = 'Sub Gone'; Attempts = 1; Reason = 'r' }, [pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; Attempts = 1; Reason = 'r' })
        $AllSubscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' })
        $TenantID = 't'
        $ResumeScope = $TenantID
        $null = $FailedAttempts, $AllSubscriptions, $TenantID, $ResumeScope
        foreach ($Listed in $script:ListedSet) { . ([scriptblock]::Create($Listed.Extent.Text)) }
        . ([scriptblock]::Create($NotListedSet[0].Extent.Text))
        @($RetryNotListed | ForEach-Object Id) | Should -Be @('sub-gone')
        $Out = @(. ([scriptblock]::Create($NotListedIf[0].Extent.Text)) 6>&1 | ForEach-Object { [string]$_ })
        @($Out | Where-Object { $_ -like 'Not Listed:*Sub Gone (sub-gone)*this run could not collect them*' }).Count | Should -Be 1
        # The pending count leaves them out (with those past the retry limit, #68).
        $script:WrapperSource | Should -Match ([regex]::Escape('$NotListedIdsForPending = @($RetryNotListed | ForEach-Object { [string]$_.Id })'))
        $script:WrapperSource | Should -Match ([regex]::Escape('$NotListedIdsForPending -notcontains [string]$_.Id }).Count'))
    }

    It 'are not counted on the Pending Retries line, which counts only the entries a -ResumeFailedOnly run can retry' {
        $script:WrapperSource | Should -Match ([regex]::Escape('Write-Host ("Pending Retries:         {0} subscription(s) on the retry list (FailedAttempts)" -f $PendingRetryCount)'))
        $script:WrapperSource | Should -Match ([regex]::Escape('$PendingRetryCount = @($FailedAttempts | Where-Object { $null -ne $_ -and $RetryLimitedIds -notcontains [string]$_.Id -and $OwedNotInRunIds -notcontains [string]$_.Id'))
    }

    It 'leave out a subscription the tenant no longer lists, which no run could collect (sync/pr-61)' -Skip:(-not (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw).Contains('$ListedSubscriptionIds = ')) {
        $Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' })
        $RunSubscriptionIds = @('sub-a')
        $FailedAttempts = @([pscustomobject]@{ Id = 'sub-gone'; Name = 'Sub Gone'; Attempts = 1; Reason = 'r' })
        $AllSubscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' })
        $null = $Subscriptions, $RunSubscriptionIds, $FailedAttempts, $AllSubscriptions
        foreach ($Listed in $script:ListedSet) { . ([scriptblock]::Create($Listed.Extent.Text)) }
        . ([scriptblock]::Create($script:NotInRunSet[0].Extent.Text))
        @($RetryNotInRunIds) | Should -BeNullOrEmpty
    }
}

Describe 'The stream worker and the Az context snapshot use literal paths' {
    It 'writes its summary, and the parent removes the snapshot, by literal path' {
        $RepoRoot = Split-Path $PSScriptRoot -Parent
        $Worker = Get-Content -LiteralPath (Join-Path $RepoRoot 'Run-AllSubscriptions.Stream.ps1') -Raw
        $Wrapper = Get-Content -LiteralPath (Join-Path $RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Worker | Should -Not -Match ([regex]::Escape('Set-Content -Path $StreamSummaryPath'))
        ([regex]::Matches($Worker, [regex]::Escape('Set-Content -LiteralPath $StreamSummaryPath'))).Count | Should -Be 3
        $Wrapper | Should -Not -Match ([regex]::Escape('Test-Path -Path $AzContextSnapshot'))
        $Wrapper | Should -Not -Match ([regex]::Escape('Remove-Item -Path $AzContextSnapshot'))
    }
}

Describe 'The end-of-run merge with a stream whose own file is unread (incomplete data)' {
    It 'puts a subscription the summary lists as incomplete on the retry list with its reason' {
        $Root = Join-Path $script:TestBase ('inc-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Root '.resume-state-e3b98a4da31a-stream-0.json') -Value '{ not json' -NoNewline
        $Summary = Join-Path $Root '.rda-stream-0-summary.json'
        @{ RunId = 'test-run'; StreamId = '0'; Tenant = 't'; Status = 'ok'; Completed = @(); ResourceCounts = @(); Failed = @(); Incomplete = @(@{ Id = 'sub-c'; Name = 'Sub C'; Reason = 'Metrics were left incomplete for Sub C.' }) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Summary -Encoding utf8
        $Streams = @([pscustomobject]@{ StreamId = 0; SummaryPath = $Summary; FailuresPath = (Join-Path $Root 'failures-stream-0.log'); SubCount = 1 })
        Set-Variable -Name Subscriptions -Value @([pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C' })
        $State = Join-Path $Root '.resume-state-t.json'
        Set-Variable -Name UnreadableStreamFiles -Value @()
        Set-Variable -Name LeftStreamFiles -Value @()
        $null = & { . $script:MergeBlock $Streams $Root 't' $State @() @() @() } 6>$null
        $Entry = @(Get-FailedAttempts -Path $State -Tenant 't' | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-c' })
        $Entry.Count | Should -Be 1
        $Entry[0].Reason | Should -Be 'Metrics were left incomplete for Sub C.'
    }
}

Describe 'The run''s exit code and stream summaries around a resume state that was not saved' {
    BeforeAll {
        $script:Src = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Tokens = $null
        $ParseErrors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$Tokens, [ref]$ParseErrors)
    }

    It 'ends with exit 2 while a resume state that could not be saved is still on disk' {
        $script:Src | Should -Match ([regex]::Escape('if ((Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) -and $ResumeStateSaveFailed -and -not (& $ClearStateDue)) { $ExitTwoReasons += '))
        $script:Src | Should -Match ([regex]::Escape('elseif ($ResumeStateSaveFailed)'))
        $script:Src | Should -Match ([regex]::Escape('if (& $ClearStateDue)'))
        $script:Src | Should -Match ([regex]::Escape('-ReportsMissing ($ExitTwoReasons.Count -gt 0)'))
    }

    It 'removes every stream summary an earlier run left before the sign-in snapshot and the first stream' {
        $Pre = @($script:Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.ForStatementAst] -and $args[0].Body.Extent.Text.Contains('$StaleSummary = Join-Path $InventoryRoot') }, $true))
        $Pre.Count | Should -Be 1
        $Launch = @($script:Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.ForStatementAst] -and $args[0].Body.Extent.Text.Contains('Start-Job') }, $true))
        $Snapshot = @($script:Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -in 'Save-AzContext', 'Save-StreamAzContextSnapshot' }, $true))
        # Each stream's snapshot is written by Save-StreamAzContextSnapshot, which calls Save-AzContext.
        $Snapshot.Count | Should -BeGreaterThan 0
        $Pre[0].Extent.StartOffset | Should -BeLessThan $Snapshot[0].Extent.StartOffset
        $Pre[0].Extent.StartOffset | Should -BeLessThan $Launch[0].Extent.StartOffset
        @($script:Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.ForStatementAst] -and $args[0].Body.Extent.Text.Contains('Start-Job') -and $args[0].Body.Extent.Text.Contains('Remove-Item -LiteralPath $SummaryPath') }, $true)) | Should -BeNullOrEmpty -Because 'no removal is left inside the launch loop'
        $script:PreBlock = [scriptblock]::Create("param(`$InventoryRoot, `$StreamCount)`n" + $Pre[0].Extent.Text)
    }

    It 'leaves no stream summary of an earlier run, and stops with exit 1 before any stream when one cannot be removed' {
        function Exit-Wrapper { param([int]$Code) throw ('EXIT ' + $Code) }
        Mock Write-Host { }
        $Dir = Join-Path $script:TestBase ('stale-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        foreach ($N in 0, 1) { Set-Content -LiteralPath (Join-Path $Dir ('.rda-stream-{0}-summary.json' -f $N)) -Value '{}' }
        & $script:PreBlock $Dir 2
        @(Get-ChildItem -LiteralPath $Dir -Force -Filter '.rda-stream-*-summary.json') | Should -BeNullOrEmpty
        foreach ($N in 0, 1) { Set-Content -LiteralPath (Join-Path $Dir ('.rda-stream-{0}-summary.json' -f $N)) -Value '{}' }
        Mock Remove-Item -ParameterFilter { [string]$LiteralPath -like '*.rda-stream-1-summary.json' } -MockWith { throw 'stand-in: denied' }
        { & $script:PreBlock $Dir 2 } | Should -Throw 'EXIT 1'
    }

    It 'says the state was cleared at the end of a clean run only when its removal worked' {
        $script:Src | Should -Match ([regex]::Escape('$StateFilesLeft = @(Remove-ResumeStateFiles -StreamFiles $StreamFilesToRemove -StateFile $ResumeStateFile)'))
        # Both lines of a cleared state, the one of a run that skipped subscriptions as not readable first.
        $script:Src | Should -Match ('if \(\$StateFilesLeft\.Count -eq 0 [^\r\n]*\)\r?\n\s*\{\r?\n\s*' + [regex]::Escape('if ($NotReadableSkippedCount -gt 0) { Write-Host (''Resume state cleared (completed; {0} subscription(s) skipped as not readable).'' -f $NotReadableSkippedCount) -ForegroundColor Green }') + '\r?\n\s*' + [regex]::Escape('else { Write-Host "Resume state cleared (clean run)." -ForegroundColor Green }'))
    }

    It 'removes the stream summaries by literal path' {
        $script:Src | Should -Not -Match ([regex]::Escape('Test-Path -Path $S.SummaryPath'))
        $script:Src | Should -Not -Match ([regex]::Escape('Remove-Item -Path $S.SummaryPath'))
    }
}

Describe '-ResumeFailedOnly with an empty retry list and a per-stream file it could not read' {
    It 'ends with exit 2, not a clean exit 0' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Block = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$ResumeFailedOnly' -and $_.Extent.Text.Contains('Nothing to retry') })
        $Block.Count | Should -Be 1
        function Exit-Wrapper { param([int]$Code) throw ('Exit-Wrapper ' + $Code) }
        $ResumeFailedOnly = $true
        $FailedAttempts = @()
        $UnreadableStreamFiles = @('/x/.resume-state-e3b98a4da31a-stream-0.json')
        $ResumeStateFile = '/x/.resume-state-t.json'
        $null = $ResumeFailedOnly, $FailedAttempts, $UnreadableStreamFiles, $ResumeStateFile
        $script:Out = @()
        { . ([scriptblock]::Create($Block[0].Extent.Text)) 6>&1 | ForEach-Object { $script:Out += [string]$_ } } | Should -Throw 'Exit-Wrapper 2'
        # The last line these statements print says why the code is 2. (The exit of a run, which a stand-in
        # replaces here, prints one more line after it: which file was moved aside.)
        @($script:Out | Where-Object { $_ -like 'Exit code*' }) | Should -Be @('Exit code 2: 1 per-stream resume state file(s) could not be read, so the records they hold were not used.')
        $script:Out[-1] | Should -Be 'Exit code 2: 1 per-stream resume state file(s) could not be read, so the records they hold were not used.'
    }

    It 'counts every file it could not read in its exit line' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Block = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$ResumeFailedOnly' -and $_.Extent.Text.Contains('Nothing to retry') })
        $Block.Count | Should -Be 1
        function Exit-Wrapper { param([int]$Code) throw ('Exit-Wrapper ' + $Code) }
        $ResumeFailedOnly = $true
        $FailedAttempts = @()
        $UnreadableStreamFiles = @('/x/.resume-state-e3b98a4da31a-stream-0.json', '/x/.resume-state-e3b98a4da31a-stream-1.json')
        $ResumeStateFile = '/x/.resume-state-t.json'
        $null = $ResumeFailedOnly, $FailedAttempts, $UnreadableStreamFiles, $ResumeStateFile
        $script:Out = @()
        { . ([scriptblock]::Create($Block[0].Extent.Text)) 6>&1 | ForEach-Object { $script:Out += [string]$_ } } | Should -Throw 'Exit-Wrapper 2'
        @($script:Out | Where-Object { $_ -like 'Exit code*' }) | Should -Be @('Exit code 2: 2 per-stream resume state file(s) could not be read, so the records they hold were not used.')
    }
}

Describe 'The README name of the stream resume state file a run writes when its resume state cannot be written' {
    It 'is the name Save-StreamSummaryOnlyState writes, with the run''s key, for a run of <Case>' -ForEach @(
        @{ Case = 'the whole tenant'; SubscriptionID = ''; Service = @() }
        @{ Case = 'one subscription'; SubscriptionID = '00000000-0000-0000-0000-000000000001'; Service = @() }
        @{ Case = 'the whole tenant with -Service AVD'; SubscriptionID = ''; Service = @('AVD') }
    ) {
        # The wrapper passes its run's key ($ResumeScope, Get-ResumeStateScope) as -Tenant.
        $Scope = Get-ResumeStateScope -Tenant 't' -SubscriptionID $SubscriptionID -Service $Service
        $Dir = Join-Path $script:TestBase ('summary-name-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Written = Save-StreamSummaryOnlyState -InventoryRoot $Dir -Tenant $Scope -RunId 'test-run' -CompletedIds @('a')
        $Written | Should -Not -BeNullOrEmpty
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Named = @([regex]::Matches($Readme, '`(\.resume-state-<[^>]+>-stream-summary-<run id>\.json)`') | ForEach-Object { $_.Groups[1].Value })
        $Named.Count | Should -Be 1
        # The file name holds the key's hash (Get-TenantFileKey), never the tenant id.
        $Named[0].Replace('<key>', (Get-TenantFileKey -Tenant $Scope)).Replace('<run id>', 'test-run') | Should -BeExactly (Split-Path -Leaf $Written)
        $Readme | Should -Not -Match '\.resume-state-<TenantID>'
    }
}

Describe 'The comments that name the per-stream files of a parallel run' {
    It 'name them as the run writes them: a stream''s resume state file with the key of the run''s resume state, its summary with the run key first' {
        $RepoRoot = Split-Path $PSScriptRoot -Parent
        # A stream's resume state file, as Get-ResumeStatePath names it for the key a run passes ($ResumeScope, from
        # Get-ResumeStateScope; here of a -SubscriptionID -Service run, whose key is not the tenant's).
        $Scope = Get-ResumeStateScope -Tenant 't' -SubscriptionID '00000000-0000-0000-0000-000000000001' -Service @('AVD')
        $Leaf = Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot '/x' -Tenant $Scope -Stream '7')
        $Leaf | Should -BeExactly ('.resume-state-{0}-stream-7.json' -f (Get-TenantFileKey -Tenant $Scope))
        $ResumeName = $Leaf.Replace((Get-TenantFileKey -Tenant $Scope), '<key>').Replace('-7.json', '-<N>.json')
        # A stream's summary, as the parallel parent names it: its format and the variables it is filled with, in order.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $At = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Left.Extent.Text -ceq '$SummaryPath' }, $true))
        $At.Count | Should -Be 1
        $Format = @($At[0].Right.FindAll({ param($N) $N -is [System.Management.Automation.Language.BinaryExpressionAst] -and $N.Operator -eq 'Format' }, $true))
        $Format.Count | Should -Be 1
        $Parts = @{ RunKey = '<run key>'; S = '<N>' }
        $SummaryName = $Format[0].Left.Value -f @($Format[0].Right.Elements | ForEach-Object { $Parts[$_.VariablePath.UserPath] })
        $SummaryName | Should -BeExactly '.rda-stream-<run key>-<N>-summary.json'
        # The comment on what each stream owns names both.
        $Lines = @(Get-Content -LiteralPath (Join-Path $RepoRoot 'Run-AllSubscriptions.ps1'))
        $From = @(0..($Lines.Count - 1) | Where-Object { $Lines[$_] -ceq '    # Each stream owns:' })
        $To = @(0..($Lines.Count - 1) | Where-Object { $Lines[$_] -ceq '    # All streams share:' })
        $From.Count | Should -Be 1
        $To.Count | Should -Be 1
        $Owns = (@($Lines[$From[0]..$To[0]] | ForEach-Object { $_ -replace '^\s*#\s?', '' }) -join ' ') -replace '\s+', ' '
        $Owns.Contains('$InventoryRoot/' + $ResumeName, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Owns
        $Owns.Contains('(' + $SummaryName + ')', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Owns
        # No comment of the wrapper, the stream worker or their functions names a stream's resume state file with
        # another part than that key, or a stream's summary with its number first.
        $Comments = foreach ($File in 'Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Functions/RunAllSubscriptions.Functions.ps1')
        {
            $Tokens = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot $File), [ref]$Tokens, [ref]$null)
            @($Tokens | Where-Object { $_.Kind -eq 'Comment' } | ForEach-Object { $_.Text })
        }
        $Text = @($Comments) -join "`n"
        $Keys = @([regex]::Matches($Text, '\.resume-state-<([^>]+)>-stream-') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        $Keys | Should -Be @('key')
        $Text | Should -Not -Match '\.rda-stream-<N>-summary-'
    }
}

Describe 'The README and comments that say how a run''s resume state files are named' {
    BeforeAll {
        $script:Root = Split-Path $PSScriptRoot -Parent
        $script:Readme = @(Get-Content -LiteralPath (Join-Path $script:Root 'README.md'))
        # The text of the comment lines right above the one line of $File that starts with $Code (after its
        # indent), up to the first line above them that is no comment.
        $script:CommentAbove = {
            param([string]$File, [string]$Code)
            $Lines = @(Get-Content -LiteralPath (Join-Path $script:Root $File))
            $At = @(0..($Lines.Count - 1) | Where-Object { $Lines[$_].TrimStart().StartsWith($Code, [System.StringComparison]::Ordinal) })
            $At.Count | Should -Be 1 -Because ('{0} has one line that starts with {1}' -f $File, $Code)
            $From = $At[0]
            while ($From -gt 0 -and $Lines[$From - 1] -match '^\s*#') { $From-- }
            $From | Should -BeLessThan $At[0] -Because ('a comment is right above {0} in {1}' -f $Code, $File)
            (@($Lines[$From..($At[0] - 1)] | ForEach-Object { $_ -replace '^\s*#\s?', '' }) -join ' ') -replace '\s+', ' '
        }
    }

    It 'names them with the key of the run: the tenant key only for a run of the whole tenant' {
        $TenantKey = Get-TenantFileKey -Tenant 't'
        Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot '/x' -Tenant (Get-ResumeStateScope -Tenant 't')) | Should -BeExactly ('.resume-state-{0}.json' -f $TenantKey)
        foreach ($Case in @(
                @{ SubscriptionID = '00000000-0000-0000-0000-000000000001'; Service = @() }
                @{ SubscriptionID = ''; Service = @('AVD') }
                @{ SubscriptionID = '00000000-0000-0000-0000-000000000001'; Service = @('AVD') }
            ))
        {
            $Scope = Get-ResumeStateScope -Tenant 't' -SubscriptionID $Case.SubscriptionID -Service $Case.Service
            Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot '/x' -Tenant $Scope) | Should -Not -BeExactly ('.resume-state-{0}.json' -f $TenantKey)
        }
        # The README's form of the key of such a run, as the code makes it from those placeholders.
        Get-ResumeStateScope -Tenant '<tenant id>' -SubscriptionID '<subscription id>' -Service @('<names>') | Should -BeExactly '<tenant id>/subscriptions/<subscription id>/service/<names>'
        $From = [array]::IndexOf($script:Readme, '#### File names in the inventory folder')
        $To = [array]::IndexOf($script:Readme, '#### One run at a time for each tenant')
        $From | Should -BeGreaterThan 0
        $To | Should -BeGreaterThan $From
        $Section = $script:Readme[$From..$To] -join ' '
        $Section.Contains('the run lock and the resume state files of a run of the whole tenant, are named with the **tenant key**') | Should -BeTrue -Because 'the README section on file names says which files the tenant key names'
        $Section.Contains('`<tenant id>`, then `/subscriptions/<subscription id>` for `-SubscriptionID` and `/service/<names>` for `-Service`') | Should -BeTrue -Because 'the README section on file names gives the key of a -SubscriptionID or -Service run'
    }

    It 'uses the placeholder key in every resume state file name in the README, and says what the key is made of where it names one' {
        $Text = $script:Readme -join "`n"
        @([regex]::Matches($Text, '\.resume-state-<([^>]+)>') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique) | Should -Be @('key')
        # The section on resuming says what <key> is made of.
        $From = [array]::IndexOf($script:Readme, '#### Resuming an interrupted run')
        $From | Should -BeGreaterThan 0
        $To = $From + 1
        while ($To -lt $script:Readme.Count -and -not $script:Readme[$To].StartsWith('#')) { $To++ }
        ($script:Readme[$From..($To - 1)] -join ' ').Contains('The `<key>` is made from the tenant, the subscription of a `-SubscriptionID` run and the names of a `-Service` run') | Should -BeTrue
        $Named = 0
        for ($I = 0; $I -lt $script:Readme.Count; $I++)
        {
            $Line = $script:Readme[$I]
            if (-not $Line.Contains('.resume-state-<key>')) { continue }
            $Named++
            # Where a line says what the key is made of, it names all of it.
            foreach ($Made in [regex]::Matches($Line, 'made from the tenant[^.;)]*'))
            {
                $Made.Value | Should -Match 'subscription' -Because $Line
                $Made.Value | Should -Match '`-Service`' -Because $Line
            }
            # Outside that section, a line that names such a file says what the key is made of, or links to the section.
            if ($I -gt $From -and $I -lt $To) { continue }
            ($Line.Contains('(#resuming-an-interrupted-run)') -or $Line -match 'made from the tenant, the subscription[^.;)]*`-Service`') | Should -BeTrue -Because $Line
        }
        $Named | Should -BeGreaterThan 3
    }

    It 'says in the comments of the wrapper and its functions that the key of a -SubscriptionID or -Service run names its files' {
        foreach ($Site in @(
                @{ File = 'Functions/RunAllSubscriptions.Functions.ps1'; Code = '$StateKey = Get-Variable -Name ''ResumeScope''' }
                @{ File = 'Functions/RunAllSubscriptions.Functions.ps1'; Code = 'function Get-TenantFileKey' }
                @{ File = 'Run-AllSubscriptions.ps1'; Code = '$TenantKeyProblem = $null' }
                @{ File = 'Run-AllSubscriptions.ps1'; Code = '$WorkerArgs = @{' }
            ))
        {
            $Said = & $script:CommentAbove $Site.File $Site.Code
            $Said | Should -Match '-SubscriptionID' -Because $Said
            $Said | Should -Match '-Service' -Because $Said
        }
        foreach ($Site in @(
                @{ File = 'Functions/RunAllSubscriptions.Functions.ps1'; Code = '$Path = Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $Tenant -Stream (''summary-' }
                @{ File = 'Functions/RunAllSubscriptions.Functions.ps1'; Code = 'function Get-ResumeStatePath' }
                @{ File = 'Run-AllSubscriptions.ps1'; Code = '$ResumeScope = Get-ResumeStateScope' }
            ))
        {
            $Said = & $script:CommentAbove $Site.File $Site.Code
            $Said | Should -Match 'Get-ResumeStateScope' -Because $Said
            $Said | Should -Not -Match 'tenant key' -Because $Said
            $Said | Should -Not -Match 'Without -SubscriptionID the key is the tenant' -Because $Said
        }
        # A file 'named for the tenant' (a parameter's help, and the README) is named for the subscription and
        # the -Service names too.
        $Clauses = @(foreach ($Code in '[string]$SubscriptionID,', '[string[]]$Service,')
            {
                [regex]::Matches((& $script:CommentAbove 'Run-AllSubscriptions.ps1' $Code), 'named for the tenant[^)]*\)') | ForEach-Object { $_.Value }
            })
        $Clauses += @([regex]::Matches(($script:Readme -join ' '), 'named for the tenant[^)]*\)') | ForEach-Object { $_.Value })
        $Clauses.Count | Should -Be 3
        foreach ($Clause in $Clauses)
        {
            $Clause | Should -Match 'subscription' -Because $Clause
            $Clause | Should -Match 'names' -Because $Clause
        }
    }
}
