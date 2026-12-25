# Requires -Modules Pester
# =============================================================================
# ResumeFailedOnlyOwedExit.Tests.ps1
#
# The exit code of a -ResumeFailedOnly run that leaves a subscription not
# collected, and the way on a run names while a subscription is on no retry
# list.
#
# WHY THIS TEST EXISTS
# --------------------
# -ResumeFailedOnly retries only the retry list. After a run that stopped part
# way (the network wait gave up), the subscriptions it never reached are on no
# list, so this mode leaves them out: it names them under Not Collected and
# keeps the resume state. The failure shapes:
#   - that run ends with exit code 0 and "clean run", on the console and in
#     RunSummary.log of its consolidated zip, while that zip holds only the
#     reports it collected;
#   - a run that leaves a subscription on no retry list still names
#     -ResumeFailedOnly as a way on, beside the command that collects it.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1).
# Each case is held against what the run recorded: its exit code, its lines,
# the reports in its new consolidated zip, the exit code lines of RunSummary.log
# in that zip, and the resume state file. The wrapper writes to
# C:\InventoryReports on Windows, so the process tests do not run there.
#
# Run with:
#   Invoke-Pester ./Tests/ResumeFailedOnlyOwedExit.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('ResumeFailedOnlyOwedExit_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    # Made-up subscription ids in the form Azure gives them, by letter.
    $script:IdOf = @{}
    $script:LetterOf = @{}
    foreach ($Letter in 'A', 'B', 'C', 'D')
    {
        $L = $Letter.ToLowerInvariant()
        $script:IdOf[$Letter] = ('{0}{0}{0}{0}{0}{0}{0}{0}-0000-4000-8000-00000000000{0}' -f $L)
        $script:LetterOf[$script:IdOf[$Letter]] = $Letter
    }
    # Eight more, E1 to E8, for a run that leaves a count of two digits.
    foreach ($Number in 1..8)
    {
        $script:IdOf["E$Number"] = ('eeeeeee{0}-0000-4000-8000-00000000000{0}' -f $Number)
        $script:LetterOf[$script:IdOf["E$Number"]] = "E$Number"
    }
    . (Join-Path $PSScriptRoot 'Helpers/TypedAdviceLine.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:NotCollectedLine = 'Exit code 2: {0} subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list.'
    $script:CleanLine = 'Exit code 0: clean run, no failures of any kind.'

    function script:New-CaseHome
    {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        return $CaseHome
    }

    # The next run a line of a run's end names, typed to the letter (Tests/Helpers/TypedAdviceLine.ps1): the
    # arguments the run was given, changed as the line says and in no other way. "Re-run with
    # -ResumeFailedOnly" adds that switch.
    function script:Get-TypedArguments
    {
        param([string]$Line, [string[]]$Arguments = @())
        if ($Line -match '^Re-run with -ResumeFailedOnly\b') { return , [string[]]@($Arguments + '-ResumeFailedOnly') }
        return , [string[]](Get-RdaTypedAdviceArguments -Line $Line -Arguments $Arguments)
    }

    # One run of the wrapper in $CaseHome. A scenario names its subscriptions by
    # letter. Returns what the run recorded: its exit code and lines, the
    # subscriptions whose report its new consolidated zip holds, the lines of
    # RunSummary.log in that zip, and the resume state file after the run.
    function script:Invoke-Step
    {
        param([string]$CaseHome, [string[]]$Names = @('A', 'B', 'C'), [hashtable]$Scenario = @{}, [int]$Streams = 1, [string[]]$ExtraArguments = @())
        $Root = Join-Path $CaseHome 'InventoryReports'
        $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Body = @{ Tenant = $script:Tenant; Subscriptions = @($Names | ForEach-Object { [pscustomobject]@{ Id = $script:IdOf[$_]; Name = ('Sub ' + $_) } }) }
        foreach ($Key in $Scenario.Keys) { $Body[$Key] = @($Scenario[$Key] | ForEach-Object { $script:IdOf[[string]$_] }) }
        Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
        $OuterBefore = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 180 -ExtraArguments $ExtraArguments
        if (-not $Run.Ended) { throw 'The wrapper run did not end within 180 seconds.' }
        $Text = @($Run.Text | ForEach-Object { [string]$_ })
        $NewOuter = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | Where-Object { $OuterBefore -notcontains $_.FullName })
        $Reports = @()
        $Log = @()
        foreach ($Outer in $NewOuter)
        {
            $Zip = [System.IO.Compression.ZipFile]::OpenRead($Outer.FullName)
            try
            {
                # The stand-in names a report zip with its subscription id at the end.
                foreach ($Name in @($Zip.Entries | ForEach-Object { $_.FullName } | Where-Object { $_ -like 'ResourcesReport_*.zip' }))
                {
                    $Id = @($script:LetterOf.Keys | Where-Object { $Name.EndsWith($_ + '.zip', [System.StringComparison]::Ordinal) })[0]
                    $Reports += $(if ($Id) { $script:LetterOf[$Id] } else { $Name })
                }
                $Entry = $Zip.GetEntry('RunSummary.log')
                if ($null -ne $Entry)
                {
                    $Reader = [System.IO.StreamReader]::new($Entry.Open())
                    try { $Log = @($Reader.ReadToEnd().TrimStart([char]0xFEFF) -split "`r?`n") } finally { $Reader.Dispose() }
                }
            }
            finally { $Zip.Dispose() }
        }
        while ($Log.Count -gt 0 -and $Log[-1] -eq '') { $Log = @($Log | Select-Object -SkipLast 1) }
        # The exit code lines of the log: the indented lines under 'Exit code:'.
        $At = [array]::IndexOf([string[]]$Log, 'Exit code:')
        $LogExit = @(if ($At -ge 0) { for ($i = $At + 1; $i -lt $Log.Count -and $Log[$i].StartsWith('  ', [System.StringComparison]::Ordinal); $i++) { $Log[$i].Trim() } })
        $StatePath = Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant
        $State = if (Test-Path -LiteralPath $StatePath -PathType Leaf) { Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } else { $null }
        [pscustomobject]@{
            ExitCode  = $Run.ExitCode
            Text      = $Text
            Why       = ($Text -join "`n") + "`n" + [string]$Run.Error
            ExitLines = @($Text | Where-Object { $_ -cmatch '^Exit code' })
            Reports   = @($Reports | Sort-Object)
            Log       = $Log
            LogExit   = $LogExit
            StateKept = ($null -ne $State)
            Completed = @(if ($null -ne $State) { @($State.CompletedSubscriptionIds) | Where-Object { $_ } | ForEach-Object { $script:LetterOf[[string]$_] } | Sort-Object })
            RetryList = @(if ($null -ne $State) { @($State.FailedAttempts) | Where-Object { $null -ne $_ } | ForEach-Object { $script:LetterOf[[string]$_.Id] } | Sort-Object })
        }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A -ResumeFailedOnly run that leaves a subscription not collected' -Skip:$IsWindows {
    It 'ends with exit code 2 and says how many are not collected, on the console and in the log of its zip, after <Name>' -ForEach @(
        @{ Name = 'a network stop that kept the report of the first subscription'; Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') } }
        @{ Name = 'a network stop that left no report of the first subscription'; Scenario = @{ NetDownNoZipIds = @('A') } }
        @{ Name = 'a network stop that ended the collection of the first subscription with an error'; Scenario = @{ NetDownIds = @('A') } }
    ) {
        $CaseHome = script:New-CaseHome
        # The network stops the run on Sub A; Sub B and Sub C are not reached.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario $Scenario
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.RetryList | Should -Be @('A') -Because $R1.Why
        $R1.Completed | Should -BeNullOrEmpty -Because $R1.Why

        # Azure answers. The retry of the list collects Sub A only.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R2.Text | Should -Contain 'Not Collected:           2 (Sub B, Sub C) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @(($script:NotCollectedLine -f 2)) -Because $R2.Why
        @($R2.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R2.Why
        # Its zip holds the one report it collected, and the log in that zip says the same as the console.
        $R2.Reports | Should -Be @('A') -Because $R2.Why
        $R2.LogExit | Should -Be @(($script:NotCollectedLine -f 2)) -Because ($R2.Log -join "`n")
        # The resume state is kept for the two that no run has collected.
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        $R2.Completed | Should -Be @('A')
        $R2.RetryList | Should -BeNullOrEmpty
    }

    It 'ends with exit code 2 with 2 streams, after a network stop on the first subscription of each stream' {
        # Four subscriptions in two streams: stream 0 holds A and C, stream 1 holds B and D.
        $CaseHome = script:New-CaseHome
        $Names = @('A', 'B', 'C', 'D')
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -Scenario @{ NetDownAfterZipIds = @('A', 'B'); NoGapIds = @('A', 'B') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.RetryList | Should -Be @('A', 'B') -Because $R1.Why

        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -ExtraArguments '-ResumeFailedOnly'
        $R2.Text | Should -Contain 'Not Collected:           2 (Sub C, Sub D) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @(($script:NotCollectedLine -f 2)) -Because $R2.Why
        $R2.Reports | Should -Be @('A', 'B') -Because $R2.Why
        $R2.LogExit | Should -Be @(($script:NotCollectedLine -f 2)) -Because ($R2.Log -join "`n")
        $R2.Completed | Should -Be @('A', 'B')
        $R2.RetryList | Should -BeNullOrEmpty
    }

    It 'gives the saved state one exit code: the same mode again ends 2 and collects nothing, and -Resume then collects the rest, ends 0 and leaves no state' {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why

        # The same mode again: the retry list is empty, and the two subscriptions are still on no list.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.Text | Should -Contain 'ResumeFailedOnly: no failed subscriptions in resume state. Nothing to retry.' -Because $R3.Why
        $R3.Reports | Should -BeNullOrEmpty -Because 'it collects nothing and makes no consolidated zip'
        $R3.Completed | Should -Be @('A')
        $R3.RetryList | Should -BeNullOrEmpty

        # The run both of them name: it collects Sub B and Sub C and carries the report of Sub A.
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-Resume'
        $R4.ExitCode | Should -Be 0 -Because $R4.Why
        $R4.ExitLines | Should -Be @($script:CleanLine) -Because $R4.Why
        $R4.Reports | Should -Be @('A', 'B', 'C') -Because $R4.Why
        $R4.LogExit | Should -Be @($script:CleanLine) -Because ($R4.Log -join "`n")
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }

    It 'names both causes after a stop on the middle subscription: the earlier report that is not in its zip, and the one not collected' {
        $CaseHome = script:New-CaseHome
        # Sub A completes, the network stops the run on Sub B, Sub C is not reached.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('B'); NoGapIds = @('B') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.Completed | Should -Be @('A') -Because $R1.Why

        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $Both = @(
            'Exit code 2: the reports of subscriptions completed earlier in the run are not in this -ResumeFailedOnly zip (see Not finished above).'
            ($script:NotCollectedLine -f 1)
        )
        $R2.ExitLines | Should -Be $Both -Because $R2.Why
        $R2.LogExit | Should -Be $Both -Because ($R2.Log -join "`n")
        $R2.Reports | Should -Be @('B') -Because $R2.Why
    }

    It 'names both causes after a stop on the first subscription of one stream of four, with 2 streams given to both runs' {
        # Stream 0 holds Sub A and Sub C, stream 1 holds Sub B and Sub D. The network stops stream 1 on
        # Sub B, so Sub D is not reached; stream 0 collects Sub A and Sub C.
        $CaseHome = script:New-CaseHome
        $Names = @('A', 'B', 'C', 'D')
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -Scenario @{ NetDownAfterZipIds = @('B'); NoGapIds = @('B') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.Completed | Should -Be @('A', 'C') -Because $R1.Why
        $R1.RetryList | Should -Be @('B') -Because $R1.Why

        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -ExtraArguments '-ResumeFailedOnly'
        $Both = @(
            'Exit code 2: the reports of subscriptions completed earlier in the run are not in this -ResumeFailedOnly zip (see Not finished above).'
            ($script:NotCollectedLine -f 1)
        )
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be $Both -Because $R2.Why
        $R2.LogExit | Should -Be $Both -Because ($R2.Log -join "`n")
        $R2.Reports | Should -Be @('B') -Because $R2.Why
        $R2.Text | Should -Contain 'Not Collected:           1 (Sub D) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why

        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -ExtraArguments '-Resume'
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.Reports | Should -Be $Names -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'still ends 0 with "clean run" when its retry leaves no subscription not collected' {
        # One subscription: the network stops the run on it, and the retry collects it.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names @('A') -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1.ExitCode | Should -Be 3 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names @('A') -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:CleanLine) -Because $R2.Why
        $R2.LogExit | Should -Be @($script:CleanLine) -Because ($R2.Log -join "`n")
        $R2.Reports | Should -Be @('A') -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'ends with exit code 2 with -Obfuscate too, and the log of its zip holds the same line and no name or id of a subscription' {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') } -ExtraArguments '-Obfuscate'
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly', '-Obfuscate'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @(($script:NotCollectedLine -f 2)) -Because $R2.Why
        $R2.LogExit | Should -Be @(($script:NotCollectedLine -f 2)) -Because ($R2.Log -join "`n")
        $R2.Log.Count | Should -BeGreaterThan 10 -Because 'the zip of the run holds its RunSummary.log'
        $LogText = $R2.Log -join "`n"
        $LogText | Should -Not -Match 'Sub [A-D]\b' -Because $LogText
        foreach ($Id in $script:IdOf.Values) { $LogText.Contains($Id) | Should -BeFalse -Because $LogText }
    }

    It 'writes a log the offline mask reads: the masked log holds the same exit code line and no name or id of a subscription' {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        # The plain log names the two subscriptions that are not in the zip.
        @($R2.Log | Where-Object { $_ -match 'Sub B' }).Count | Should -BeGreaterThan 0 -Because ($R2.Log -join "`n")

        # The offline mask reads the plain log and writes it again with counts only.
        $Read = ConvertFrom-RdaRunSummaryText -Lines $R2.Log
        $LogArguments = $Read.Arguments
        $Masked = @(Get-RunSummaryLogContent @LogArguments -Obfuscated)
        $Masked | Should -Contain ('  ' + ($script:NotCollectedLine -f 2)) -Because ($Masked -join "`n")
        @($Masked | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because ($Masked -join "`n")
        $MaskedText = $Masked -join "`n"
        $MaskedText | Should -Not -Match 'Sub [A-D]\b' -Because $MaskedText
        foreach ($Id in $script:IdOf.Values) { $MaskedText.Contains($Id) | Should -BeFalse -Because $MaskedText }
    }

    It 'writes a log the offline mask reads when the count has two digits: eleven subscriptions are not collected' {
        # Twelve subscriptions. The network stops the run on Sub A, the first; the retry collects it and
        # leaves the other eleven out.
        $CaseHome = script:New-CaseHome
        $Names = @('A', 'B', 'C', 'D') + @(1..8 | ForEach-Object { 'E{0}' -f $_ })
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Reports | Should -Be @('A') -Because $R2.Why
        $R2.ExitLines | Should -Be @(($script:NotCollectedLine -f 11)) -Because $R2.Why
        $R2.LogExit | Should -Be @(($script:NotCollectedLine -f 11)) -Because ($R2.Log -join "`n")

        $Read = ConvertFrom-RdaRunSummaryText -Lines $R2.Log
        $LogArguments = $Read.Arguments
        $Masked = @(Get-RunSummaryLogContent @LogArguments -Obfuscated)
        $Masked | Should -Contain ('  ' + ($script:NotCollectedLine -f 11)) -Because ($Masked -join "`n")
    }

    It 'names under Not Collected a command that, typed to the letter, collects the rest: <Kind>' -ForEach @(
        @{ Kind = 'sequential'; Streams = 1; Mode = @('-ResumeFailedOnly') }
        @{ Kind = 'with 2 streams given'; Streams = 2; Mode = @('-ResumeFailedOnly') }
        @{ Kind = 'a run started with -Resume as well'; Streams = 1; Mode = @('-ResumeFailedOnly', '-Resume') }
    ) {
        # The network stops the run on Sub A, so Sub C is not reached (with 2 streams Sub B is in the
        # other stream and is collected). The retry collects Sub A and leaves the rest out.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -ExtraArguments $Mode
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Not Collected:*no run has completed these*' }).Count | Should -Be 1 -Because $R2.Why

        # The line under that list is the one way on the run names. Typed as it reads, it collects the rest.
        $Way = @($R2.Text | Where-Object { $_.EndsWith(' to collect them; it skips the subscriptions already completed, and one that is still without a read role is named and not collected.', [System.StringComparison]::Ordinal) })
        $Way.Count | Should -Be 1 -Because $R2.Why
        $Typed = script:Get-TypedArguments -Line $Way[0] -Arguments $Mode
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -ExtraArguments $Typed
        $R3.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $Way[0], $R3.Why)
        $R3.Reports | Should -Be @('A', 'B', 'C') -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }
}

Describe 'The way on a run names while a subscription is on no retry list' -Skip:$IsWindows {
    BeforeAll {
        $script:ResumeAdvice = 'Run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to retry them and to collect the subscriptions under Not Collected or Sign-In Ran Out below that are on no retry list; one that is still without a read role is named and not collected.'
        $script:RetryListAdvice = 'Re-run with -ResumeFailedOnly to retry them.'
        $script:BelowAdvice = 'The command below, with -Resume, retries them too.'
        $script:NotFailedOnly = 'Not -ResumeFailedOnly: it would leave out a subscription that is on no retry list (named under Subscriptions Failed above, or under Not Collected or Sign-In Ran Out below).'
        $script:StaysLine = "It stays in the retry list, so the command this run names at its end collects 'Sub {0}' again (after 3 failed runs in a row, only with -RetryLimitReached)."

        # The lines of a run that name -ResumeFailedOnly as a way on: every line that holds the switch,
        # but the lines that say not to run it.
        function script:Get-FailedOnlyWayOn([string[]]$Text)
        {
            @($Text | Where-Object { $_ -match '-ResumeFailedOnly' -and $_ -notmatch 'without (-Fresh or )?-ResumeFailedOnly, with -Resume|^Not -ResumeFailedOnly: ' })
        }

        # The switches of the command a run prints under the lists of a network stop, as printed.
        function script:Get-PrintedSwitches([string[]]$Text)
        {
            $Commands = @($Text | Where-Object { $_ -match '^\s+\./Run-AllSubscriptions\.ps1 -TenantID \S+' } | ForEach-Object { ([regex]::Match($_, '-TenantID \S+(.*)$').Groups[1].Value).Trim() } | Select-Object -Unique)
            if ($Commands.Count -ne 1) { throw ('The run prints {0} different commands: {1}' -f $Commands.Count, ($Commands -join ' | ')) }
            return @($Commands[0] -split ' ' | Where-Object { $_ })
        }

        # A folder where a stream's state file goes: that stream cannot save its state, so it does not collect
        # its subscription, and the run lists that subscription as failed.
        function script:New-StreamStateBlock([string]$CaseHome, [int]$Stream)
        {
            $State = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
            $Block = $State -replace '\.json$', ('-stream-{0}.json' -f $Stream)
            New-Item -ItemType Directory -Path $Block -Force | Out-Null
            return $Block
        }

        # One more key for the stand-in Azure of this file's tool: RoleCheckErrorIds lists the subscriptions
        # whose role assignment call answers 500, so the role check cannot finish for them and the run
        # skips them. It is laid around the stand-in's own answer, in this file's copy of the stand-in module.
        Add-Content -LiteralPath (Join-Path $script:Tool.Modules 'Az.Accounts/99.0.0/Az.Accounts.psm1') -Encoding utf8 -Value @'
$RdaStandInRestMethod = ${function:Invoke-AzRestMethod}
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Payload)
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/roleAssignments\?' -and @((Get-RdaStandInScenario).RoleCheckErrorIds) -contains $Matches[1])
    {
        return [pscustomobject]@{ StatusCode = 500; Content = '{"error":{"code":"InternalError","message":"stand-in: the role check cannot finish"}}'; Headers = @{} }
    }
    & $RdaStandInRestMethod @PSBoundParameters
}
'@
    }

    It 'after a network stop, <Kind>: every line sends to the run that continues, and the command it prints collects every subscription' -ForEach @(
        @{ Kind = 'sequential'; Streams = 1; Names = @('A', 'B', 'C'); Stopped = @('A'); Left = 'Sub B, Sub C' }
        @{ Kind = 'with 2 streams'; Streams = 2; Names = @('A', 'B', 'C', 'D'); Stopped = @('A', 'B'); Left = 'Sub C, Sub D' }
    ) {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -Scenario @{ NetDownAfterZipIds = $Stopped; NoGapIds = $Stopped }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like ('Not Collected:*({0}) - Azure could not be reached*' -f $Left) }).Count | Should -Be 1 -Because $R1.Why
        # The retry list holds the stopped subscriptions; its advice names the run that continues.
        $R1.Text | Should -Contain ('Pending Retries:         {0} subscription(s) on the retry list (FailedAttempts)' -f $Stopped.Count) -Because $R1.Why
        $R1.Text | Should -Contain $script:ResumeAdvice -Because $R1.Why
        $R1.Text | Should -Not -Contain $script:RetryListAdvice -Because $R1.Why
        script:Get-FailedOnlyWayOn $R1.Text | Should -BeNullOrEmpty -Because $R1.Why
        # The line printed while a stopped subscription was recorded points to the end of the run.
        foreach ($Letter in $Stopped)
        {
            @($R1.Text | Where-Object { $_.EndsWith(($script:StaysLine -f $Letter), [System.StringComparison]::Ordinal) }).Count | Should -Be 1 -Because $R1.Why
        }

        # The command the run prints, as printed, collects every subscription.
        $Switches = @(script:Get-PrintedSwitches $R1.Text)
        $Switches | Should -Be @('-Resume') -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -ExtraArguments $Switches
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.Reports | Should -Be $Names -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'gives a subscription that went on the retry list early in the run the same way on when the network stops the run later' {
        # Sub A: a collector read only part of its rows, so it goes on the retry list while the run
        # goes on. Sub B: the network stops the run. Sub C is not reached.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ CollectorIncompleteIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.RetryList | Should -Be @('A', 'B') -Because $R1.Why
        # The line for Sub A is printed while Sub A is collected, ahead of the stop, and stays true after it.
        $Early = @($R1.Text | Where-Object { $_.EndsWith(($script:StaysLine -f 'A'), [System.StringComparison]::Ordinal) })
        $Early.Count | Should -Be 1 -Because $R1.Why
        $EarlyAt = [array]::IndexOf([string[]]$R1.Text, [string]$Early[0])
        $NextStart = 'Processing subscription: Sub B ({0})' -f $script:IdOf['B']
        $NextAt = [array]::IndexOf([string[]]$R1.Text, $NextStart)
        $NextAt | Should -BeGreaterThan -1 -Because $R1.Why
        $EarlyAt | Should -BeLessThan $NextAt -Because 'the line is printed before Sub B is collected'
        $R1.Text | Should -Contain $script:ResumeAdvice -Because $R1.Why
        script:Get-FailedOnlyWayOn $R1.Text | Should -BeNullOrEmpty -Because $R1.Why

        $Switches = @(script:Get-PrintedSwitches $R1.Text)
        $Switches | Should -Be @('-Resume') -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Switches
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.Reports | Should -Be @('A', 'B', 'C') -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'does not name -ResumeFailedOnly beside a failed subscription when the network stopped the run ahead of another subscription (2 streams)' {
        # Stream 0 holds Sub A and Sub C, stream 1 holds Sub B. Stream 1 cannot save its state, so Sub B
        # is listed as failed; the network stops stream 0 on Sub A, so Sub C is not reached.
        $CaseHome = script:New-CaseHome
        $Block = script:New-StreamStateBlock -CaseHome $CaseHome -Stream 1
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Streams 2 -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Subscriptions Failed:    1 (Sub B *' }).Count | Should -Be 1 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Not Collected:*(Sub C) - Azure could not be reached*' }).Count | Should -Be 1 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Run the same command again (without -Fresh), or with -Resume, to retry failed and any unprocessed subscriptions*' }).Count | Should -Be 1 -Because $R1.Why
        $R1.Text | Should -Contain $script:NotFailedOnly -Because $R1.Why
        script:Get-FailedOnlyWayOn $R1.Text | Should -BeNullOrEmpty -Because $R1.Why

        # The cause is fixed. The command the run prints collects all three.
        Remove-Item -LiteralPath $Block -Recurse -Force
        $Switches = @(script:Get-PrintedSwitches $R1.Text)
        $Switches | Should -Be @('-Resume') -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Streams 2 -ExtraArguments $Switches
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.Reports | Should -Be @('A', 'B', 'C') -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'does not name -ResumeFailedOnly when a stream could not save its state and no network stop happened (2 streams)' {
        # Stream 1 holds Sub B and cannot save its state, so Sub B is listed as failed and is on no retry
        # list. Nothing stops the run: Sub A and Sub C are collected.
        $CaseHome = script:New-CaseHome
        $Block = script:New-StreamStateBlock -CaseHome $CaseHome -Stream 1
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Streams 2
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Subscriptions Failed:    1 (Sub B *' }).Count | Should -Be 1 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Not Collected:*' }) | Should -BeNullOrEmpty -Because $R1.Why
        $R1.Text | Should -Contain $script:NotFailedOnly -Because $R1.Why
        script:Get-FailedOnlyWayOn $R1.Text | Should -BeNullOrEmpty -Because $R1.Why

        @($R1.Text | Where-Object { $_ -like 'Run the same command again (without -Fresh), or with -Resume, to retry failed and any unprocessed subscriptions*' }).Count | Should -Be 1 -Because $R1.Why
        Remove-Item -LiteralPath $Block -Recurse -Force
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Streams 2 -ExtraArguments @('-Resume')
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.Reports | Should -Be @('A', 'B', 'C') -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'a -ResumeFailedOnly run with a subscription listed as failed, which leaves others not collected, names -Resume in place of its own mode (2 streams)' {
        # The network stops both streams on their first subscription: Sub A and Sub B are on the retry
        # list, Sub C and Sub D are not reached.
        $CaseHome = script:New-CaseHome
        $Names = @('A', 'B', 'C', 'D')
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -Scenario @{ NetDownAfterZipIds = @('A', 'B'); NoGapIds = @('A', 'B') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why

        # The retry: stream 1 cannot save its state, so Sub B is listed as failed; Sub A is collected.
        $Block = script:New-StreamStateBlock -CaseHome $CaseHome -Stream 1
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Subscriptions Failed:    1 (Sub B *' }).Count | Should -Be 1 -Because $R2.Why
        $R2.Text | Should -Contain 'Not Collected:           2 (Sub C, Sub D) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        $R2.Text | Should -Contain 'Run the same command without -ResumeFailedOnly, with -Resume, to retry failed and any unprocessed subscriptions (those past the retry limit only with -RetryLimitReached).' -Because $R2.Why
        $R2.Text | Should -Contain $script:NotFailedOnly -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Run the same command again*' -or $_ -like 'Or re-run with -ResumeFailedOnly*' }) | Should -BeNullOrEmpty -Because $R2.Why
        $R2.ExitLines | Should -Contain ($script:NotCollectedLine -f 2) -Because $R2.Why

        # The cause is fixed. The run the lines name collects the three that are left and carries the report of Sub A.
        Remove-Item -LiteralPath $Block -Recurse -Force
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -ExtraArguments '-Resume'
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.Reports | Should -Be $Names -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'a run started with -ResumeFailedOnly and -Resume, with a subscription listed as failed, names the same command without -ResumeFailedOnly, with -Resume, and that command typed to the letter collects every subscription' {
        # The network stops both streams on their first subscription: Sub A and Sub B are on the retry
        # list, Sub C and Sub D are not reached. In the retry, stream 1 cannot save its state, so Sub B is
        # listed as failed and Sub C and Sub D stay not collected.
        $CaseHome = script:New-CaseHome
        $Names = @('A', 'B', 'C', 'D')
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -Scenario @{ NetDownAfterZipIds = @('A', 'B'); NoGapIds = @('A', 'B') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $Block = script:New-StreamStateBlock -CaseHome $CaseHome -Stream 1
        $Mode = @('-ResumeFailedOnly', '-Resume')
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -ExtraArguments $Mode
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $Way = @($R2.Text | Where-Object { $_ -like 'Run the same command *, to retry failed and any unprocessed subscriptions*' })
        $Way.Count | Should -Be 1 -Because $R2.Why
        $Typed = script:Get-TypedArguments -Line $Way[0] -Arguments $Mode
        $Typed | Should -Be @('-Resume') -Because $Way[0]
        Remove-Item -LiteralPath $Block -Recurse -Force
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -ExtraArguments $Typed
        $R3.ExitCode | Should -Be 0 -Because ('typed [{0}] from: {1}`n{2}' -f ($Typed -join ' '), $Way[0], $R3.Why)
        $R3.Reports | Should -Be $Names -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'names under Pending Retries a command that, typed to the letter, collects every subscription: <Name>' -ForEach @(
        # The line that says how to retry the list (Read = 'advice'), in each mode a run can be started in.
        @{ Name = 'a run with neither switch that the network stops'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'advice'; Steps = @(
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @() }
            )
        }
        @{ Name = 'a -Resume run that the network stops again'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'advice'; Steps = @(
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @() }
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @('-Resume') }
            )
        }
        @{ Name = 'a -ResumeFailedOnly run that the network stops again'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'advice'; Steps = @(
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @() }
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @('-ResumeFailedOnly') }
            )
        }
        @{ Name = 'a -ResumeFailedOnly run that the network stops again, with 2 streams given'; Names = @('A', 'B', 'C'); Streams = 2; Read = 'advice'; Steps = @(
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @() }
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @('-ResumeFailedOnly') }
            )
        }
        @{ Name = 'a run started with -ResumeFailedOnly and -Resume that the network stops again'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'advice'; Steps = @(
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @() }
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @('-ResumeFailedOnly', '-Resume') }
            )
        }
        @{ Name = 'a -Fresh run that the network stops'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'advice'; Steps = @(
                @{ Scenario = @{ CollectorIncompleteIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }; Arguments = @('-Fresh') }
            )
        }
        # The fix line of a subscription on the retry list that the role check skipped (Read = 'fix').
        @{ Name = 'the fix of a skipped subscription, in a run with neither switch that the network stops'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'fix'; Steps = @(
                @{ Scenario = @{ RoleCheckErrorIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }; Arguments = @() }
            )
        }
        @{ Name = 'the fix of a skipped subscription, in a -Resume run that the network stops again'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'fix'; Steps = @(
                @{ Scenario = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }; Arguments = @() }
                @{ Scenario = @{ RoleCheckErrorIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }; Arguments = @('-Resume') }
            )
        }
        @{ Name = 'the fix of a skipped subscription, in a -ResumeFailedOnly run that leaves another not collected'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'fix'; Steps = @(
                @{ Scenario = @{ CollectorIncompleteIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }; Arguments = @() }
                @{ Scenario = @{ RoleCheckErrorIds = @('A') }; Arguments = @('-ResumeFailedOnly') }
            )
        }
        @{ Name = 'the fix of a skipped subscription, in a run started with -ResumeFailedOnly and -Resume that leaves another not collected'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'fix'; Steps = @(
                @{ Scenario = @{ CollectorIncompleteIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }; Arguments = @() }
                @{ Scenario = @{ RoleCheckErrorIds = @('A') }; Arguments = @('-ResumeFailedOnly', '-Resume') }
            )
        }
        @{ Name = 'the fix of a skipped subscription, in a -Fresh run that the network stops'; Names = @('A', 'B', 'C'); Streams = 1; Read = 'fix'; Steps = @(
                @{ Scenario = @{ RoleCheckErrorIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }; Arguments = @('-Fresh') }
            )
        }
        @{ Name = 'the fix of a skipped subscription, in a -Fresh run with 2 streams that the network stops'; Names = @('A', 'B', 'C', 'D'); Streams = 2; Read = 'fix'; Steps = @(
                @{ Scenario = @{ RoleCheckErrorIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }; Arguments = @('-Fresh') }
            )
        }
    ) {
        # The runs of the case; the last one leaves a subscription on no retry list.
        $CaseHome = script:New-CaseHome
        $Run = $null
        foreach ($Step in $Steps) { $Run = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -Scenario $Step.Scenario -ExtraArguments $Step.Arguments }
        $Run.ExitCode | Should -Be 2 -Because $Run.Why
        @($Run.Text | Where-Object { $_ -like 'Pending Retries:*' }).Count | Should -Be 1 -Because $Run.Why

        # The line under test: the one line that starts with '  To retry them: ' (the fix of the skipped
        # subscription), or the one line outside the lists that holds ' to retry them' (how to retry the list).
        $Way = @(if ($Read -eq 'fix') { $Run.Text | Where-Object { $_ -like '  To retry them: *' } } else { $Run.Text | Where-Object { $_ -notlike ' *' -and $_ -like '* to retry them*' } })
        $Way.Count | Should -Be 1 -Because $Run.Why

        # Typed as it reads, with the arguments that run was given, it collects every subscription.
        $Typed = script:Get-TypedArguments -Line $Way[0] -Arguments $Steps[-1].Arguments
        $Next = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -ExtraArguments $Typed
        $Next.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $Way[0], $Next.Why)
        $Next.Reports | Should -Be $Names -Because $Next.Why
        $Next.StateKept | Should -BeFalse -Because $Next.Why
    }

    It 'a -ResumeFailedOnly run that the network stops again does not name its own mode while it leaves others not collected' {
        $CaseHome = script:New-CaseHome
        $Stop = @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario $Stop
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario $Stop -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Text | Should -Contain 'Not Collected:           2 (Sub B, Sub C) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        $R2.Text | Should -Contain $script:ResumeAdvice -Because $R2.Why
        $R2.Text | Should -Not -Contain $script:RetryListAdvice -Because $R2.Why
    }

    It 'names one command when the network stops the run on its last subscription with no report, and it leads to the whole report' {
        # Sub A and Sub B complete. The network stops the run on Sub C and keeps no report of it, so Sub C
        # is under Not Collected and on the retry list: no subscription is on no retry list.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownNoZipIds = @('C') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.Completed | Should -Be @('A', 'B') -Because $R1.Why
        $R1.RetryList | Should -Be @('C') -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Not Collected:*(Sub C) - Azure could not be reached*' }).Count | Should -Be 1 -Because $R1.Why
        $R1.Text | Should -Contain $script:BelowAdvice -Because $R1.Why
        script:Get-FailedOnlyWayOn $R1.Text | Should -BeNullOrEmpty -Because $R1.Why
        $R1.Text | Should -Not -Contain $script:ResumeAdvice -Because $R1.Why
        $Switches = @(script:Get-PrintedSwitches $R1.Text)
        $Switches | Should -Be @('-Resume') -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Switches
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.Reports | Should -Be @('A', 'B', 'C') -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'a -ResumeFailedOnly run that the network stops on its list, with every other subscription completed, names one command, and it leads to the whole report' {
        # Sub A and Sub B are on the retry list (a collector read only part of their rows), Sub C completed.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ CollectorIncompleteIds = @('A', 'B') }
        $R1.RetryList | Should -Be @('A', 'B') -Because $R1.Why
        $R1.Completed | Should -Be @('C') -Because $R1.Why
        # The retry: the network stops it on Sub A with no report, so Sub B is not started. Both are still on the retry list.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownNoZipIds = @('A') } -ExtraArguments '-ResumeFailedOnly'
        $R2.RetryList | Should -Be @('A', 'B') -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Not Collected:*' -and $_ -like '*no run has completed these*' }) | Should -BeNullOrEmpty -Because $R2.Why
        $R2.Text | Should -Contain $script:BelowAdvice -Because $R2.Why
        script:Get-FailedOnlyWayOn $R2.Text | Where-Object { $_ -notlike 'Continuing the run started*' -and $_ -notlike 'Not finished: *' -and $_ -notlike 'Exit code *' } | Should -BeNullOrEmpty -Because $R2.Why
        $R2.Text | Should -Not -Contain $script:ResumeAdvice -Because $R2.Why
        $Switches = @(script:Get-PrintedSwitches $R2.Text)
        $Switches | Should -Be @('-Resume') -Because $R2.Why
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Switches
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.Reports | Should -Be @('A', 'B', 'C') -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'a run that the network stops on its last subscription, whose report is kept, names one command, and it leads to the whole report' {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }
        $R1.ExitCode | Should -Be 3 -Because $R1.Why
        $R1.Completed | Should -Be @('A', 'B') -Because $R1.Why
        $R1.Text | Should -Contain $script:BelowAdvice -Because $R1.Why
        script:Get-FailedOnlyWayOn $R1.Text | Should -BeNullOrEmpty -Because $R1.Why
        $Switches = @(script:Get-PrintedSwitches $R1.Text)
        $Switches | Should -Be @('-Resume') -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Switches
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.Reports | Should -Be @('A', 'B', 'C') -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'names the one command below when the run leaves no subscription on no retry list' {
        # One subscription: the network stops the run on it. It is on the retry list, and no other is left.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names @('A') -Scenario @{ NetDownAfterZipIds = @('A'); NoGapIds = @('A') }
        $R1.ExitCode | Should -Be 3 -Because $R1.Why
        $R1.Text | Should -Contain $script:BelowAdvice -Because $R1.Why
        script:Get-FailedOnlyWayOn $R1.Text | Should -BeNullOrEmpty -Because $R1.Why
        $R1.Text | Should -Not -Contain $script:ResumeAdvice -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Not Collected:*' }) | Should -BeNullOrEmpty -Because $R1.Why
    }
}
