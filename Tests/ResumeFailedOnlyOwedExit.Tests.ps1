# Requires -Modules Pester
# =============================================================================
# ResumeFailedOnlyOwedExit.Tests.ps1
#
# The exit code of a -ResumeFailedOnly run that leaves a subscription not
# collected.
#
# WHY THIS TEST EXISTS
# --------------------
# -ResumeFailedOnly retries only the retry list. After a run that stopped part
# way (the network wait gave up), the subscriptions it never reached are on no
# list, so this mode leaves them out: it names them under Not Collected and
# keeps the resume state. The failure shape: that run ends with exit code 0 and
# "clean run", on the console and in RunSummary.log of its consolidated zip,
# while that zip holds only the reports it collected.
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
