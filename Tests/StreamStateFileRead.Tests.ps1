#Requires -Modules Pester
# The wrapper's reads of the per-stream resume state files, run as written
# (lifted from Run-AllSubscriptions.ps1): the startup fold of -Resume and
# -ResumeFailedOnly, the end-of-run merge of a parallel run, and the end-of-run
# exit rule for a file that could not be moved aside. A file that cannot be
# read, or is not an object with a Completed list, is moved aside and kept; a
# file an older version wrote (no FailedAttempts list) is read, under strict
# mode too.

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    # The per-stream state files are named with the tenant key (Get-TenantFileKey), not the
    # tenant id: e3b98a4da31a is the key of the tenant 't' these tests use.
    if ((Get-TenantFileKey -Tenant 't') -ne 'e3b98a4da31a') { throw 'Expected e3b98a4da31a as the tenant key of t.' }
    function Exit-Wrapper { param([int]$Code = 0) throw ('EXIT {0}' -f $Code) }

    $Tokens = $null
    $ParseErrors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$Tokens, [ref]$ParseErrors)
    $Top = @($Ast.EndBlock.Statements)

    # The startup fold: the top-level 'if ($Resume -or $ResumeFailedOnly)' that reads the per-stream files.
    $Fold = @($Top | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$Resume -or $ResumeFailedOnly' -and $_.Extent.Text -match 'Get-StreamResumeStateFiles' })
    if ($Fold.Count -ne 1) { throw "Expected one startup fold in the wrapper, found $($Fold.Count)." }
    $script:FoldBlock = [scriptblock]::Create(
        "param(`$InventoryRoot, `$TenantID, `$ResumeStateFile, `$Resume, `$ResumeFailedOnly)`n`$ResumeScope = `$TenantID`n`$RunId = ''`n" +
        "`$CompletedIds = @(); `$FailedAttempts = @(); `$FoldedStreamFiles = @(); `$UnreadableStreamFiles = @(); `$CompletedReports = @()`n" +
        $Fold[0].Extent.Text + "`n" +
        "[pscustomobject]@{ CompletedIds = @(`$CompletedIds); FailedAttempts = @(`$FailedAttempts); Folded = @(`$FoldedStreamFiles); Unreadable = @(`$UnreadableStreamFiles) }")

    # The end-of-run merge: from '$AllStreamFiles = ...' to the end of its block.
    $Assign = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -and $args[0].Left.Extent.Text -eq '$AllStreamFiles' }, $true))
    if ($Assign.Count -ne 1) { throw "Expected one end-of-run read of the per-stream files, found $($Assign.Count)." }
    $Siblings = @($Assign[0].Parent.Statements)
    $From = [array]::IndexOf($Siblings, $Assign[0])
    $MergeText = (@($Siblings[$From..($Siblings.Count - 1)] | ForEach-Object { $_.Extent.Text }) -join "`n")
    $script:MergeBlock = [scriptblock]::Create(
        "param(`$InventoryRoot, `$TenantID, `$ResumeStateFile, `$SeedCompleted = @(), `$Slices = @())`n`$ResumeScope = `$TenantID`n`$RunId = ''`n`$RunRecord = New-ResumeRunRecord -Start ([pscustomobject]@{ Mode = 'New'; Reason = 'none' }) -StoredRun ([pscustomobject]@{ Values = [ordered]@{} }) -StoredRunId '' -StartedAt ([datetime]::UtcNow) -Settings (Get-RunDataSettings) -Window (Get-ConsumptionWindow)`n" +
        "`$CompletedIds = @(`$SeedCompleted); `$FailedAttempts = @(); `$UnreadableStreamFiles = @(); `$StreamStateNotMoved = @(); `$LeftStreamFiles = @(); `$CompletedReports = @(); `$StreamFailedIds = @(); `$StreamNoReportIds = @(); `$StreamNotStarted = @(); `$StreamFailedEntries = @(); `$StreamUnfinished = @(); `$StreamIncompleteIds = @(); `$StreamSummaryCompletedIds = @(); `$StreamSummaryFailed = @(); `$StreamSummaries = @(); `$RunId = 'test-run'; `$Subscriptions = @()`n" +
        $MergeText + "`n" +
        "[pscustomobject]@{ CompletedIds = @(`$CompletedIds); FailedAttempts = @(`$FailedAttempts); Unreadable = @(`$UnreadableStreamFiles); NotMoved = @(`$StreamStateNotMoved); Left = @(`$LeftStreamFiles); RunEndUnreadable = `$RunEndUnreadable }")

    # The end-of-run stop and exit rule for a file the merge could not move aside.
    $Stop = @($Top | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$StreamStateNotMoved.Count -gt 0' })
    $ExitRule = @($Top | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '$StreamStateNotMoved.Count -gt 0 -and $WrapperExitCode -ne 2' })
    # (Checked in each test of the end of the run, so the other tests still run without it.)
    $script:EndBlock = { throw 'Expected the end-of-run stop and exit rule for a per-stream file that could not be moved aside.' }
    if ($Stop.Count -eq 1 -and $ExitRule.Count -eq 1)
    {
        $script:EndBlock = [scriptblock]::Create(
            "param(`$StreamStateNotMoved, `$WrapperExitCode, `$ResumeFailedOnly)`n" +
            $Stop[0].Extent.Text + "`n" +
            ($ExitRule[0].Extent.Text -replace '\bexit 1\b', "throw 'EXIT 1'") + "`n" +
            "'NO EXIT CHANGE'")
    }

    # The last lines of the run and its exit: the exit code and its lines, worked out where the
    # wrapper works them out, then the stop, the lines and the exit rule above, in the wrapper's order.
    $CodeAt = @($Top | Where-Object { $_.Extent.Text.StartsWith('$WrapperExitCode = Get-WrapperExitCode ') })
    $LinesAt = @($Top | Where-Object { $_.Extent.Text.StartsWith('$ExitCodeLines = @(Get-WrapperExitCodeSummary ') })
    $PrintAt = @($Top | Where-Object { $_ -is [System.Management.Automation.Language.ForEachStatementAst] -and $_.Condition.Extent.Text -eq '$ExitCodeLines' })
    $script:LastLinesBlock = { throw 'Expected the exit code, its lines and the loop that prints them at the end of the wrapper.' }
    if ($CodeAt.Count -eq 1 -and $LinesAt.Count -eq 1 -and $PrintAt.Count -eq 1 -and $Stop.Count -eq 1 -and $ExitRule.Count -eq 1)
    {
        $script:LastLinesBlock = [scriptblock]::Create(
            "param(`$StreamStateNotMoved, `$AuthSkipped, `$ExitTwoReasons, `$OuterZipFile)`n" +
            "`$CollectorsFailed = `$false; `$SubscriptionsFailed = `$false; `$UnreadableStreamSummaries = @(); `$ConsumptionIncomplete = `$false; `$MetricsIncompleteRun = `$false; `$NetworkStopKept = @(); `$NotReadableSkippedCount = 0; `$ResumeFailedOnly = `$false; `$ContinueUnsafe = `$false; `$FreshCommand = ''`n" +
            $CodeAt[0].Extent.Text + "`n" +
            $LinesAt[0].Extent.Text + "`n" +
            $Stop[0].Extent.Text + "`n" +
            $PrintAt[0].Extent.Text + "`n" +
            ($ExitRule[0].Extent.Text -replace '\bexit 1\b', "throw 'EXIT 1'") + "`n" +
            "'NO EXIT CHANGE'")
    }

    # The end-of-run clean-up of the resume state.
    # Its condition is read from $ClearStateDue, which the wrapper sets above the clear, so that is lifted with it.
    $ClearDue = @($Top | Where-Object { $_.Extent.Text.StartsWith('$ClearStateDue = ') } | ForEach-Object { $_.Extent.Text }) -join "`n"
    $Cleanup = @($Top | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '& $ClearStateDue' })
    if ($Cleanup.Count -ne 1) { throw "Expected one end-of-run clean-up of the resume state, found $($Cleanup.Count)." }
    $script:CleanupBlock = [scriptblock]::Create(
        "param(`$ResumeStateFile, `$RunEndUnreadable, `$UnreadableStreamFiles = @())`n" +
        # The retry entries left are counted before the clean-up ($RetryOwedCount, safe under strict mode).
        "`$FailedSubscriptions = @(); `$FailedAttempts = @(); `$RetryOwedCount = 0; `$LeftStreamFiles = @(); `$FoldedStreamFiles = @()`n" +
        $ClearDue + "`n" +
        $Cleanup[0].Extent.Text)

    function script:New-StreamFile
    {
        # -RunId: a file a stream of the run with that id wrote carries it (Write-StreamState).
        param([string]$Dir, [int]$N, [string]$Text, [string]$RunId)
        $Path = Join-Path $Dir ('.resume-state-e3b98a4da31a-stream-{0}.json' -f $N)
        if ($RunId -and $Text.StartsWith('{')) { $Text = '{ "RunId": "' + $RunId + '", ' + $Text.Substring(1).TrimStart() }
        Set-Content -LiteralPath $Path -Value $Text -NoNewline
        return $Path
    }
}

Describe 'The startup fold of the per-stream resume state files' {
    BeforeEach {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Lines.Add([string]$Object) }
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
        $script:State = Join-Path $script:Dir '.resume-state-t.json'
    }

    It 'moves aside a file that is an object with no Completed list, and does not fold it in' {
        $Bad = script:New-StreamFile -Dir $script:Dir -N 0 -Text '{}'
        $R = & $script:FoldBlock $script:Dir 't' $script:State $true $false
        Test-Path -LiteralPath $Bad | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:Dir -Force -Filter '.resume-state-e3b98a4da31a-stream-0.json.unreadable-*').Count | Should -Be 1
        @($R.Folded) | Should -BeNullOrEmpty
        @($R.Unreadable | ForEach-Object Name) | Should -Be @('.resume-state-e3b98a4da31a-stream-0.json')
    }

    It 'folds in a file an older version wrote (no FailedAttempts list) under strict mode' {
        $null = script:New-StreamFile -Dir $script:Dir -N 1 -Text '{ "Completed": [ "sub-a" ] }'
        $R = & { Set-StrictMode -Version Latest; & $script:FoldBlock $script:Dir 't' $script:State $true $false }
        @($R.CompletedIds) | Should -Be @('sub-a')
        # Its record is saved (read back), so the fold removes it (#68): no file
        # is left for the clean-run clean-up.
        @($R.Folded) | Should -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $script:Dir '.resume-state-e3b98a4da31a-stream-1.json') | Should -BeFalse
    }

    It 'stops with exit 1 before it saves any record when a file it cannot read cannot be moved aside' {
        $null = script:New-StreamFile -Dir $script:Dir -N 0 -Text '{ "Completed": [ "sub-a" ], "FailedAttempts": [] }'
        $Bad = script:New-StreamFile -Dir $script:Dir -N 1 -Text 'cut'
        Mock Rename-Item { throw 'denied' }
        Mock Save-CompletedSubscriptionIds { }
        { & $script:FoldBlock $script:Dir 't' $script:State $true $false } | Should -Throw 'EXIT 1'
        Should -Invoke Save-CompletedSubscriptionIds -Times 0 -Exactly
        Test-Path -LiteralPath $Bad | Should -BeTrue
    }
}

Describe 'The end-of-run merge of the per-stream resume state files' {
    BeforeEach {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Lines.Add([string]$Object) }
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
        $script:State = Join-Path $script:Dir '.resume-state-t.json'
    }

    It 'moves aside a file it cannot read (<Label>) and keeps it, and removes the files it read' -TestCases @(
        @{ Label = 'cut short'; Text = '{ "Completed": [' }
        @{ Label = 'empty'; Text = '' }
        @{ Label = 'no Completed list'; Text = '{}' }
    ) {
        $Good = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": [ "sub-a" ], "FailedAttempts": [] }'
        $Bad = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 1 -Text $Text
        $R = & $script:MergeBlock $script:Dir 't' $script:State
        Test-Path -LiteralPath $Bad | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:Dir -Force -Filter '.resume-state-e3b98a4da31a-stream-1.json.unreadable-*').Count | Should -Be 1 -Because 'it is kept for inspection, not deleted'
        Test-Path -LiteralPath $Good | Should -BeFalse -Because 'its records are in the resume state now'
        @($R.CompletedIds) | Should -Be @('sub-a')
        @($R.Unreadable | ForEach-Object Name) | Should -Be @('.resume-state-e3b98a4da31a-stream-1.json')
        @($R.NotMoved) | Should -BeNullOrEmpty
        @($script:Lines | Where-Object { $_ -like 'WARNING: The per-stream state file .resume-state-e3b98a4da31a-stream-1.json could not be read, so its records are not used:*' }).Count | Should -Be 1
    }

    It 'reads a file an older version wrote (no FailedAttempts list) under strict mode' {
        $Good = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": [ "sub-a" ] }'
        $R = & { Set-StrictMode -Version Latest; & $script:MergeBlock $script:Dir 't' $script:State }
        @($R.CompletedIds) | Should -Be @('sub-a')
        Test-Path -LiteralPath $Good | Should -BeFalse
    }

    It 'keeps a file it read when the resume state on disk does not hold its records, and names it as left' {
        $Good = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": [ "sub-a" ], "FailedAttempts": [] }'
        Mock Set-Content -ParameterFilter { [string]$Path -like '*.tmp' -or [string]$LiteralPath -like '*.tmp' } -MockWith { throw 'stand-in: disk full' }
        $R = & $script:MergeBlock $script:Dir 't' $script:State
        Test-Path -LiteralPath $Good | Should -BeTrue -Because 'it holds the only copy of its records'
        @($R.Left) | Should -Be @($Good)
    }

    It 'keeps the resume state for a file it read but cannot remove' {
        $Good = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": [ "sub-a" ], "FailedAttempts": [] }'
        Mock Remove-Item -ParameterFilter { [string]$LiteralPath -eq $Good -or [string]$Path -eq $Good } -MockWith { Write-Error 'stand-in: read-only' }
        $R = & $script:MergeBlock $script:Dir 't' $script:State
        @($R.Left) | Should -Be @($Good)
        @($script:Lines | Where-Object { $_ -like 'WARNING: Could not remove the per-stream resume state file*this run keeps the resume state*' }).Count | Should -Be 1
    }

    It 'takes every subscription of this run off the completed list when a file cannot be read (<Label>)' -TestCases @(
        @{ Label = 'an earlier run completed it'; Stale = $null }
        @{ Label = 'a file an earlier run left lists it'; Stale = '{ "Completed": [ "sub-a" ], "FailedAttempts": [] }' }
    ) {
        # sub-a and sub-x were completed by an earlier run; this run's streams ran sub-a and sub-b.
        $null = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": ['
        $null = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 1 -Text '{ "Completed": [ "sub-b" ], "FailedAttempts": [] }'
        if ($Stale) { $null = script:New-StreamFile -Dir $script:Dir -N 5 -Text $Stale }
        $Slices = @(, @([pscustomobject]@{ Id = 'sub-a'; Name = 'A' })) + @(, @([pscustomobject]@{ Id = 'sub-b'; Name = 'B' }))
        $R = & $script:MergeBlock $script:Dir 't' $script:State @('sub-a', 'sub-x') $Slices
        @($R.CompletedIds | Sort-Object) | Should -Be @('sub-x') -Because 'the unreadable file may hold this run''s failure of either, so a later -Resume collects both'
        @(Get-CompletedSubscriptionIds -Path $script:State -Tenant 't' | Sort-Object) | Should -Be @('sub-x')
    }

    It 'keeps the earlier completions when every file was read' {
        $null = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 1 -Text '{ "Completed": [ "sub-b" ], "FailedAttempts": [] }'
        $Slices = @(, @([pscustomobject]@{ Id = 'sub-a'; Name = 'A' })) + @(, @([pscustomobject]@{ Id = 'sub-b'; Name = 'B' }))
        $R = & $script:MergeBlock $script:Dir 't' $script:State @('sub-a', 'sub-x') $Slices
        @($R.CompletedIds | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-x')
    }

    It 'leaves alone a file it cannot read that cannot be moved aside, and names it for the end of the run' {
        $Bad = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 2 -Text 'cut'
        Mock Rename-Item { throw 'denied' }
        $R = & $script:MergeBlock $script:Dir 't' $script:State
        Test-Path -LiteralPath $Bad | Should -BeTrue
        @($R.NotMoved | ForEach-Object Name) | Should -Be @('.resume-state-e3b98a4da31a-stream-2.json')
    }
}

Describe 'The end-of-run clean-up of the resume state after the merge' {
    BeforeEach {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Lines.Add([string]$Object) }
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
        $script:State = Join-Path $script:Dir '.resume-state-t.json'
    }

    It 'keeps the resume state the merge saved when it could not read a per-stream file' {
        # sub-x was completed by an earlier run; this run's sub-a and sub-b lost their completions.
        $null = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": ['
        $Slices = @(, @([pscustomobject]@{ Id = 'sub-a'; Name = 'A' })) + @(, @([pscustomobject]@{ Id = 'sub-b'; Name = 'B' }))
        $R = & $script:MergeBlock $script:Dir 't' $script:State @('sub-a', 'sub-x') $Slices
        $R.RunEndUnreadable | Should -BeTrue -Because 'the merge sets the flag the clean-up reads'
        & $script:CleanupBlock $script:State $R.RunEndUnreadable $R.Unreadable
        Test-Path -LiteralPath $script:State | Should -BeTrue -Because 'the next -Resume must still skip sub-x and collect sub-a and sub-b'
        @(Get-CompletedSubscriptionIds -Path $script:State -Tenant 't') | Should -Be @('sub-x')
        @($script:Lines | Where-Object { $_ -eq 'Resume state cleared (clean run).' }) | Should -BeNullOrEmpty
    }

    It 'clears the resume state of a clean run' {
        Save-CompletedSubscriptionIds -Path $script:State -Tenant 't' -Ids @('sub-a')
        & $script:CleanupBlock $script:State $false
        Test-Path -LiteralPath $script:State | Should -BeFalse
        @($script:Lines | Where-Object { $_ -eq 'Resume state cleared (clean run).' }).Count | Should -Be 1
    }
}

Describe 'The end of a run whose merge could not move a per-stream file aside' {
    BeforeEach {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Lines.Add([string]$Object) }
        $script:NotMoved = @([pscustomobject]@{ Kind = 'Stream'; Name = '.resume-state-e3b98a4da31a-stream-2.json'; MovedTo = $null; Path = '/x/.resume-state-e3b98a4da31a-stream-2.json'; Problem = $null; Reason = 'denied'; NotMoved = $true; Unreadable = $true })
    }

    It 'ends with exit 1 in place of exit <Code>, and names the file with the command that removes it' -TestCases @(@{ Code = 0 }, @{ Code = 3 }, @{ Code = 5 }) {
        { & $script:EndBlock $script:NotMoved $Code $false } | Should -Throw 'EXIT 1'
        $script:Lines[0] | Should -Be 'ERROR: The per-stream state file .resume-state-e3b98a4da31a-stream-2.json could not be read, and it could not be moved aside: denied'
        @($script:Lines | Where-Object { $_ -like '  This run ends with exit 1 in place of 0 and 3-5;*' }).Count | Should -Be 1
        @($script:Lines | Where-Object { $_ -eq "  Remove-Item -LiteralPath '/x/.resume-state-e3b98a4da31a-stream-2.json' -Force" }).Count | Should -Be 1
    }

    It 'keeps exit 2, and changes nothing when every file was moved aside' {
        & $script:EndBlock $script:NotMoved 2 $false | Should -Be 'NO EXIT CHANGE'
        $script:Lines.Clear()
        & $script:EndBlock @() 0 $false | Should -Be 'NO EXIT CHANGE'
        $script:Lines.Count | Should -Be 0
    }
}

Describe 'The last exit code line of a run whose merge could not move a per-stream file aside' {
    BeforeEach {
        $script:Printed = [System.Collections.Generic.List[object]]::new()
        Mock Write-Host { $script:Printed.Add([pscustomobject]@{ Text = [string]$Object; Color = [string]$ForegroundColor }) }
        $script:NotMoved = @([pscustomobject]@{ Kind = 'Stream'; Name = '.resume-state-e3b98a4da31a-stream-2.json'; MovedTo = $null; Path = '/x/.resume-state-e3b98a4da31a-stream-2.json'; Problem = $null; Reason = 'denied'; NotMoved = $true; Unreadable = $true })
        $script:Zip = Join-Path $TestDrive 'AllSubscriptions_ResourcesReport_x.zip'
        Set-Content -LiteralPath $script:Zip -Value 'zip'
        function script:Get-ExitLines { @($script:Printed | Where-Object { $_.Text -like 'Exit code *' }) }
    }

    It 'names exit 1, the code the run ends with, in its last line, not exit 0' {
        { & $script:LastLinesBlock $script:NotMoved $false @() $script:Zip } | Should -Throw 'EXIT 1'
        @($script:Printed)[-1].Text | Should -BeExactly 'Exit code 1: a per-stream state file could not be moved aside (see the ERROR above); the rest of the run went as usual.'
        @($script:Printed)[-1].Color | Should -Be 'Yellow'
        @(script:Get-ExitLines).Count | Should -Be 1
    }

    It 'names exit 1 first and then the exit 3 it hides' {
        { & $script:LastLinesBlock $script:NotMoved $true @() $script:Zip } | Should -Throw 'EXIT 1'
        @(script:Get-ExitLines | ForEach-Object Text) | Should -Be @(
            'Exit code 1: a per-stream state file could not be moved aside (see the ERROR above); the rest of the run went as usual.'
            'Exit code 1 takes priority over exit code 3, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem.'
        )
    }

    It 'keeps the lines of exit 2 when that is the code of the run' {
        & $script:LastLinesBlock $script:NotMoved $false @('a per-stream resume state file is kept (named above)') $script:Zip | Should -Be 'NO EXIT CHANGE'
        @(script:Get-ExitLines | ForEach-Object Text) | Should -Be @('Exit code 2: a per-stream resume state file is kept (named above).')
    }

    It 'says clean run in green, with no exit change, when every file was moved aside' {
        & $script:LastLinesBlock @() $false @() $script:Zip | Should -Be 'NO EXIT CHANGE'
        @($script:Printed)[-1].Text | Should -BeExactly 'Exit code 0: clean run, no failures of any kind.'
        @($script:Printed)[-1].Color | Should -Be 'Green'
    }
}

Describe 'The early exit 2 of a run whose merge could not move a per-stream file aside' {
    It 'names the file with what to do before the per-subscription output check ends the run with exit 2' {
        $Tokens = $null
        $ParseErrors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$Tokens, [ref]$ParseErrors)
        $Gap = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.StatementBlockAst] -and $args[0].Extent.Text.Contains('Recover by either:') -and $args[0].Extent.Text.Contains('Exit-Wrapper -Code 2') -and $args[0].Parent -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Sort-Object { $_.Extent.Text.Length } | Select-Object -First 1)
        $Gap.Count | Should -Be 1
        $Text = $Gap[0].Extent.Text
        $Stop = $Text.IndexOf('Stop-WrongShapeStateNotMoved -Files $StreamStateNotMoved -AfterCollection -NoExit')
        $Stop | Should -BeGreaterThan -1
        $Stop | Should -BeLessThan $Text.IndexOf('Exit-Wrapper -Code 2')
    }

    It 'says at the move that the run ends with exit 1, or exit 2 when a report is missing' {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Lines.Add([string]$Object) }
        $Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $File = script:New-StreamFile -Dir $Dir -N 3 -Text 'cut'
        Mock Rename-Item { throw 'denied' }
        $null = Move-UnreadableStreamStateFile -File (Get-Item -LiteralPath $File -Force) -AtRunEnd
        $script:Lines[1] | Should -Be "  This run does not use the file's records and does not write over it. It goes on as usual and ends with exit 1 (exit 2 when a report is missing or a subscription failed), with what to do next at its end."
    }
}

Describe 'The retry-list writer when a write of the resume state stops part way' {
    It 'is not moved over the last good file, and leaves no temporary file' {
        Mock Write-Host { }
        $Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $State = Join-Path $Dir '.resume-state-t.json'
        Save-CompletedSubscriptionIds -Path $State -Tenant 't' -Ids @('sub-good') -FailedAttempts @()
        $Good = Get-Content -LiteralPath $State -Raw
        # What a full disk does: part of the file is written, and the error does not stop the pipeline.
        Mock Set-Content -ParameterFilter { [string]$LiteralPath -like '*.tmp' -or [string]$Path -like '*.tmp' } -MockWith {
            $Target = if ($LiteralPath) { [string]$LiteralPath } else { [string]$Path }
            [System.IO.File]::WriteAllText($Target, '{"Compl')
            Write-Error 'stand-in: No space left on device'
        }
        Update-ResumeStateRetryList -Path $State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-good'; Name = 'Sub Good'; LastFailedAt = (Get-Date).ToString('o'); Reason = 'skipped by the up-front role check'; Attempts = 1 }) 2>$null
        Get-Content -LiteralPath $State -Raw | Should -Be $Good
        Test-Path -LiteralPath "$State.tmp" | Should -BeFalse
    }
}

Describe 'The shape of a per-stream file and the read-back of the end-of-run merge' {
    BeforeEach {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Lines.Add([string]$Object) }
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
        $script:State = Join-Path $script:Dir '.resume-state-t.json'
    }

    It 'reads a file whose Completed or FailedAttempts is not a list of the written shape (<Text>) as one that cannot be read' -TestCases @(
        @{ Text = '{"Completed":"sub-a"}' }
        @{ Text = '{"Completed":null}' }
        @{ Text = '{"Completed":{}}' }
        @{ Text = '{"Completed":[],"FailedAttempts":"sub-b"}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":null}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":["x"]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[{}]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[{"Id":""}]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[{"Id":7}]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[{"Id":"sub-b","Attempts":1}]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[{"Id":"sub-b","LastFailedAt":"soon","Attempts":1}]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[{"Id":"sub-b","LastFailedAt":7,"Attempts":1}]}' }
        @{ Text = '{"Completed":[{"Id":"sub-a"}]}' }
        @{ Text = '{"Completed":[null]}' }
        @{ Text = '{"Completed":[""]}' }
    ) {
        $File = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text $Text
        Read-StreamResumeStateFile -Path $File | Should -BeNullOrEmpty
    }

    It 'reads a retry entry with no LastFailedAt as a file that cannot be read under strict mode too, so the merge never converts it' {
        $File = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{"Completed":["sub-a"],"FailedAttempts":[{"Id":"sub-b","Attempts":1}]}'
        $R = & { Set-StrictMode -Version Latest; Read-StreamResumeStateFile -Path $File }
        $R | Should -BeNullOrEmpty
    }

    # [null] is what Write-StreamState writes for an empty retry list: @($null).
    It 'reads a file of the written shape, and an older one with no FailedAttempts (<Text>)' -TestCases @(
        @{ Text = '{"Completed":[],"FailedAttempts":[]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[{"Id":"sub-b","Name":"B","LastFailedAt":"2026-11-01T00:00:00Z","Reason":"r","Attempts":1}]}' }
        @{ Text = '{"Completed":["sub-a","sub-c"]}' }
        @{ Text = '{"Completed":["sub-a"],"FailedAttempts":[null]}' }
    ) {
        $File = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text $Text
        Read-StreamResumeStateFile -Path $File | Should -Not -BeNullOrEmpty
    }

    It 'keeps a file whose newer retry entry did not reach the state, though the state already has that id' {
        Save-CompletedSubscriptionIds -Path $script:State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-11-01T00:00:00.0000000Z'; Reason = 'old'; Attempts = 1 })
        $File = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": [], "FailedAttempts": [ { "Id": "sub-x", "Name": "Sub X", "LastFailedAt": "2026-11-09T00:00:00.0000000Z", "Reason": "new", "Attempts": 2 } ] }'
        Mock Set-Content -ParameterFilter { [string]$Path -like '*.tmp' -or [string]$LiteralPath -like '*.tmp' } -MockWith { throw 'stand-in: disk full' }
        $R = & $script:MergeBlock $script:Dir 't' $script:State
        Test-Path -LiteralPath $File | Should -BeTrue -Because 'it holds the only copy of the newer entry'
        @($R.Left) | Should -Be @($File)
    }

    It 'removes a file whose records did reach the state' {
        Save-CompletedSubscriptionIds -Path $script:State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-11-01T00:00:00.0000000Z'; Reason = 'old'; Attempts = 1 })
        $File = script:New-StreamFile -RunId 'test-run' -Dir $script:Dir -N 0 -Text '{ "Completed": [ "sub-a" ], "FailedAttempts": [ { "Id": "sub-x", "Name": "Sub X", "LastFailedAt": "2026-11-09T00:00:00.0000000Z", "Reason": "new", "Attempts": 2 } ] }'
        $R = & $script:MergeBlock $script:Dir 't' $script:State
        Test-Path -LiteralPath $File | Should -BeFalse
        @($R.Left) | Should -BeNullOrEmpty
    }
}
