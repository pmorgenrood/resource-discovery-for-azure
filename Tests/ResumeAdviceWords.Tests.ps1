# Requires -Modules Pester
# =============================================================================
# ResumeAdviceWords.Tests.ps1
#
# The words of the lines that tell a run to go on with -Resume.
#
# WHY THIS TEST EXISTS
# --------------------
# A reader types what such a line says. A run can be started with neither
# -Resume nor -ResumeFailedOnly, with -Fresh, with -ResumeFailedOnly, with
# -Resume, or with -ResumeFailedOnly and -Resume. A line of the form "with
# -Resume in place of -ResumeFailedOnly" puts -Resume where -ResumeFailedOnly
# stood: in a run started with both, the typed command gives -Resume twice,
# and PowerShell refuses a switch given twice. A line that names the command
# that results ("without -ResumeFailedOnly, with -Resume") is true in every
# start mode.
#
# The lines that tell a -ResumeFailedOnly run how to start over put -Fresh in,
# which is refused with -ResumeFailedOnly and with -Resume: they name both as
# out ("without -ResumeFailedOnly or -Resume, with -Fresh").
#
# The first tests read every such line of the scripts and type it, to the
# letter (Tests/Helpers/TypedAdviceLine.ps1), in each start mode a run can
# print it in: the typed command holds every switch the line puts in, none it
# takes out, and no switch twice. The other tests run the wrapper (its own
# pwsh process against stand-in Azure, Tests/Helpers/WrapperProcessHarness.ps1),
# type the line the run printed, and hold the next run against its exit code,
# the reports in its consolidated zip and the resume state. The same is done
# for the lines of a run that leaves a subscription on no retry list in
# ResumeFailedOnlyOwedExit.Tests.ps1, and for the log line of the AVD user
# counts in NetworkStopNextStep.Tests.ps1.
#
# Run with:
#   Invoke-Pester ./Tests/ResumeAdviceWords.Tests.ps1 -Output Detailed
# =============================================================================

BeforeDiscovery {
    $Root = Split-Path $PSScriptRoot -Parent
    $Modes = @(
        @{ Mode = 'neither switch'; Arguments = @() }
        @{ Mode = '-Fresh'; Arguments = @('-Fresh') }
        @{ Mode = '-ResumeFailedOnly'; Arguments = @('-ResumeFailedOnly') }
        @{ Mode = '-Resume'; Arguments = @('-Resume') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Arguments = @('-ResumeFailedOnly', '-Resume') }
    )
    # A case is named by the words it types, not by the line number of its text, so an edit above a text renames
    # no case: the file, the first 90 characters of the text, and its place among the texts of that file that
    # start with the same words.
    $NameCases = {
        param($Found)
        $Seen = @{}
        foreach ($One in $Found)
        {
            $Words = if ($One.Text.Length -gt 90) { $One.Text.Substring(0, 90) + '...' } else { $One.Text }
            $Key = '{0} "{1}"' -f $One.File, $Words
            $Seen[$Key] = 1 + [int]$Seen[$Key]
            $One.Where = if ($Seen[$Key] -gt 1) { '{0} ({1})' -f $Key, $Seen[$Key] } else { $Key }
        }
    }
    # Every text of the scripts that says how to change "the same command" and puts -Resume in.
    $Lines = @(foreach ($Relative in 'Run-AllSubscriptions.ps1', 'Functions/RunAllSubscriptions.Functions.ps1', 'Functions/Common.Functions.ps1', 'Services/Compute/AVDUsers.ps1')
        {
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $Relative), [ref]$null, [ref]$null)
            foreach ($Node in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $N -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
            {
                if ($Node.Value -match 'the same command (with|without) -' -and $Node.Value -match ', with -Resume\b| in place of -')
                {
                    [pscustomobject]@{ File = $Relative; Where = ''; Text = [string]$Node.Value }
                }
            }
        })
    $script:LineCount = $Lines.Count
    & $NameCases $Lines
    # Every text of the scripts that tells a -ResumeFailedOnly run how to start over: it puts -Fresh in, or the
    # setting a caller gives ({0}) after -Fresh while a resume state file is kept. The arm with no state file left
    # puts in the setting alone, with no -Fresh, so it is not one of them.
    $Over = @(foreach ($Relative in 'Functions/RunAllSubscriptions.Functions.ps1', 'Functions/Common.Functions.ps1')
        {
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $Relative), [ref]$null, [ref]$null)
            foreach ($Node in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))
            {
                if ($Node.Value -match 'the same command without -ResumeFailedOnly(?: or -Resume)?, with -Fresh|the same command without -ResumeFailedOnly or -Resume, with \{0\}')
                {
                    [pscustomobject]@{ File = $Relative; Where = ''; Text = [string]$Node.Value }
                }
            }
        })
    $script:OverCount = $Over.Count
    & $NameCases $Over
    $script:OverCases = @(foreach ($Line in $Over)
        {
            foreach ($M in @($Modes | Where-Object { $_.Arguments -contains '-ResumeFailedOnly' })) { @{ Where = $Line.Where; Text = $Line.Text; Mode = $M.Mode; Arguments = $M.Arguments } }
        })
    # A line that takes -Fresh out is printed by a run of any start mode. A line that takes only
    # -ResumeFailedOnly out is printed by a -ResumeFailedOnly run, and -Fresh is refused with that switch, so
    # it is typed in the two start modes that hold -ResumeFailedOnly.
    $script:Cases = @(foreach ($Line in $Lines)
        {
            foreach ($M in $Modes)
            {
                if ($Line.Text -notmatch '-Fresh or -ResumeFailedOnly' -and $M.Arguments -notcontains '-ResumeFailedOnly') { continue }
                @{ Where = $Line.Where; Text = $Line.Text; Mode = $M.Mode; Arguments = $M.Arguments }
            }
        })
}

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('ResumeAdviceWords_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    # Made-up subscription ids in the form Azure gives them, by letter.
    $script:IdOf = @{}
    $script:LetterOf = @{}
    foreach ($Letter in 'A', 'B', 'C')
    {
        $L = $Letter.ToLowerInvariant()
        $script:IdOf[$Letter] = ('{0}{0}{0}{0}{0}{0}{0}{0}-0000-4000-8000-00000000000{0}' -f $L)
        $script:LetterOf[$script:IdOf[$Letter]] = $Letter
    }
    . (Join-Path $PSScriptRoot 'Helpers/TypedAdviceLine.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    # The wrapper tool of the process tests is made by the first of them that runs.
    $script:Tool = $null
    function script:Get-Tool
    {
        if ($null -ne $script:Tool) { return $script:Tool }
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        # One more key for the stand-in Azure of this file's tool: RoleCheckErrorIds lists the subscriptions
        # whose role assignment call answers 500, so the role check cannot finish for them and the run skips
        # them. It is laid around the stand-in's own answer, in this file's copy of the stand-in module.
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
        return $script:Tool
    }

    function script:New-CaseHome
    {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        return $CaseHome
    }

    # One run of the wrapper in $CaseHome, over Sub A, Sub B and Sub C. A scenario names its subscriptions by
    # letter. Returns what the run recorded: its exit code and lines, the subscriptions whose report its new
    # consolidated zip holds, the lines of RunSummary.log in that zip, and whether the resume state is kept.
    function script:Invoke-Step
    {
        param([string]$CaseHome, [hashtable]$Scenario = @{}, [string[]]$ExtraArguments = @())
        $Tool = script:Get-Tool
        $Root = Join-Path $CaseHome 'InventoryReports'
        $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Body = @{ Tenant = $script:Tenant; Subscriptions = @('A', 'B', 'C' | ForEach-Object { [pscustomobject]@{ Id = $script:IdOf[$_]; Name = ('Sub ' + $_) } }) }
        foreach ($Key in $Scenario.Keys) { $Body[$Key] = @($Scenario[$Key] | ForEach-Object { $script:IdOf[[string]$_] }) }
        Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
        $OuterBefore = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        $Run = Invoke-RdaWrapperProcess -Tool $Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams 1 -TimeoutSeconds 240 -ExtraArguments $ExtraArguments
        if (-not $Run.Ended) { throw 'The wrapper run did not end within 240 seconds.' }
        $Text = @($Run.Text | ForEach-Object { [string]$_ })
        $Reports = @()
        $Log = @()
        foreach ($Outer in @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | Where-Object { $OuterBefore -notcontains $_.FullName }))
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
        [pscustomobject]@{
            ExitCode  = $Run.ExitCode
            Text      = $Text
            Why       = ($Text -join "`n") + "`n" + [string]$Run.Error
            Reports   = @($Reports | Sort-Object)
            Log       = $Log
            StateKept = (Test-Path -LiteralPath (Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant) -PathType Leaf)
        }
    }

    # Three runs that leave Sub A past the retry limit: in each, a collector of Sub A reads only part of its
    # rows (a failed run of Sub A is counted) and the network stops the run on Sub B, so Sub C is not reached.
    function script:Invoke-ThreeRunsThatFailSubA
    {
        param([string]$CaseHome)
        $Fails = @{ CollectorIncompleteIds = @('A'); NetDownAfterZipIds = @('B'); NoGapIds = @('B') }
        foreach ($Arguments in @(), @('-Resume'), @('-Resume'))
        {
            $Run = script:Invoke-Step -CaseHome $CaseHome -Scenario $Fails -ExtraArguments $Arguments
            $Run.ExitCode | Should -Be 2 -Because $Run.Why
        }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'The lines of the scripts that tell a run to go on with -Resume' {
    It 'are the twenty-eight the scripts hold (a line added or taken away is added or taken away here)' -ForEach @(@{ Found = $script:LineCount }) {
        $Found | Should -Be 28
    }

    It 'types to a command with -Resume once, in a run started with <Mode>: <Where>' -ForEach $script:Cases {
        $Typed = @(Get-RdaTypedAdviceArguments -Line $Text -Arguments $Arguments)
        $Said = ' (typed: {0}) from: {1}' -f ($Typed -join ' '), $Text
        @($Typed | Where-Object { $_ -eq '-Resume' }).Count | Should -Be 1 -Because ('the command the line names holds -Resume once' + $Said)
        @($Typed | Where-Object { $_ -in '-Fresh', '-ResumeFailedOnly' }) | Should -BeNullOrEmpty -Because ('that command is neither a new run nor a retry of the list only' + $Said)
        @($Typed | Group-Object | Where-Object Count -GT 1) | Should -BeNullOrEmpty -Because ('no switch is given twice' + $Said)
    }
}

Describe 'The lines of the scripts that tell a -ResumeFailedOnly run how to start over' {
    It 'are the four the scripts hold (a line added or taken away is added or taken away here)' -ForEach @(@{ Found = $script:OverCount }) {
        $Found | Should -Be 4
    }

    It 'types to a command with -Fresh and neither -ResumeFailedOnly nor -Resume, in a run started with <Mode>: <Where>' -ForEach $script:OverCases {
        # A caller of Get-RunGoOnCommand gives the setting with -Fresh while a resume state file is kept.
        $Line = $Text.Replace('{0}', '-Fresh -IncludeDisabled')
        $Typed = @(Get-RdaTypedAdviceArguments -Line $Line -Arguments $Arguments)
        $Said = ' (typed: {0}) from: {1}' -f ($Typed -join ' '), $Line
        @($Typed | Where-Object { $_ -eq '-Fresh' }).Count | Should -Be 1 -Because ('the command the line names is a new run' + $Said)
        @($Typed | Where-Object { $_ -in '-Resume', '-ResumeFailedOnly' }) | Should -BeNullOrEmpty -Because ('-Fresh is refused with either' + $Said)
    }

    It 'Get-RunGoOnCommand names, for a -ResumeFailedOnly run while a resume state file is kept, a command that types to a new run with the setting, in a run started with <Mode>' -ForEach @(
        @{ Mode = '-ResumeFailedOnly'; Arguments = @('-ResumeFailedOnly') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Arguments = @('-ResumeFailedOnly', '-Resume') }
    ) {
        $Line = Get-RunGoOnCommand -Switches '-IncludeDisabled' -StateKept $true -ResumeFailedOnly $true
        $Line | Should -Be 'run the same command without -ResumeFailedOnly or -Resume, with -Fresh -IncludeDisabled'
        @(Get-RdaTypedAdviceArguments -Line $Line -Arguments $Arguments) | Should -Be @('-Fresh', '-IncludeDisabled') -Because $Line
    }

    It 'Get-RunGoOnCommand names the setting alone for a -ResumeFailedOnly run with no resume state file left, and a new run or a re-run for any other run' {
        Get-RunGoOnCommand -Switches '-SkipConsumption' -StateKept $false -ResumeFailedOnly $true | Should -Be 'run the same command without -ResumeFailedOnly, with -SkipConsumption'
        Get-RunGoOnCommand -Switches '-SkipConsumption' -StateKept $true -ResumeFailedOnly $false | Should -Be 'start a new run with -Fresh -SkipConsumption'
        Get-RunGoOnCommand -Switches '-SkipConsumption' -StateKept $false -ResumeFailedOnly $false | Should -Be 're-run with -SkipConsumption'
    }
}

Describe 'The start line of a run that continues, typed to start over' -Skip:$IsWindows {
    It 'names a command that is a new run and collects every subscription, in a run started with <Mode>' -ForEach @(
        @{ Mode = '-ResumeFailedOnly'; Arguments = @('-ResumeFailedOnly') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Arguments = @('-ResumeFailedOnly', '-Resume') }
    ) {
        # Sub A and Sub B complete, the network stops the run on Sub C; a retry of the list collects Sub C.
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        # The run under test continues the unfinished run; its start line says how to start over.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Arguments
        $Start = @($R3.Text | Where-Object { $_ -like 'Continuing the run started *' })
        $Start.Count | Should -Be 1 -Because $R3.Why
        $Start[0] | Should -BeLike '* To start over, run the same command without -ResumeFailedOnly or -Resume, with -Fresh.' -Because $R3.Why

        $Typed = @(Get-RdaTypedAdviceArguments -Line $Start[0] -Arguments $Arguments)
        $Typed | Should -Be @('-Fresh') -Because $Start[0]
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        @($R4.Text | Where-Object { $_ -like 'ERROR: -Fresh starts a new run and * continues the unfinished one*' }) | Should -BeNullOrEmpty -Because $R4.Why
        $R4.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $Start[0], $R4.Why)
        $R4.Reports | Should -Be @('A', 'B', 'C') -Because $R4.Why
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }

    It 'in a run started with -Resume alone says to pass -Fresh; that command is refused with exit 1 at its start, and the refusal names -Fresh alone, which starts over' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') } -ExtraArguments '-Resume'
        $Start = @($R2.Text | Where-Object { $_ -like 'Continuing the run started *' })
        $Start.Count | Should -Be 1 -Because $R2.Why
        $Start[0] | Should -BeLike '* Pass -Fresh to start over.' -Because $R2.Why

        # The run was started with -Resume; passing -Fresh gives -Resume -Fresh.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-Resume', '-Fresh'
        $R3.ExitCode | Should -Be 1 -Because $R3.Why
        $R3.Text | Should -Contain 'ERROR: -Fresh starts a new run and -Resume continues the unfinished one, so they cannot be used together. This run stops here (exit 1), before it signs in, collects anything or writes the resume state.' -Because $R3.Why
        $R3.Text | Should -Contain '  Next: run the same command with only one of them: -Fresh to start over, or -Resume.' -Because $R3.Why
        $R3.StateKept | Should -BeTrue -Because 'the refused run writes nothing'
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-Fresh'
        $R4.ExitCode | Should -Be 0 -Because $R4.Why
        $R4.Reports | Should -Be @('A', 'B', 'C') -Because $R4.Why
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }
}

Describe 'A subscription past the retry limit: the line printed for it, typed' -Skip:$IsWindows {
    It 'the "Not retried" line and the reason in RunSummary.log name one command, and it collects the subscription, in a run started with <Mode>' -ForEach @(
        @{ Mode = 'neither switch'; Arguments = @() }
        @{ Mode = '-Resume'; Arguments = @('-Resume') }
        @{ Mode = '-ResumeFailedOnly'; Arguments = @('-ResumeFailedOnly') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Arguments = @('-ResumeFailedOnly', '-Resume') }
    ) {
        $CaseHome = script:New-CaseHome
        script:Invoke-ThreeRunsThatFailSubA -CaseHome $CaseHome
        # The run under test: Azure answers. It does not retry Sub A and collects Sub B.
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Arguments
        $R4.ExitCode | Should -Be 2 -Because $R4.Why
        $NotRetried = @($R4.Text | Where-Object { $_ -like 'Not retried: *' })
        $NotRetried.Count | Should -Be 1 -Because $R4.Why
        $NotRetried[0] | Should -BeLike 'Not retried: Sub A (*) failed 3 runs in a row;*' -Because $R4.Why
        $Reason = @($R4.Log | Where-Object { $_ -like '*retry limit reached (failed 3 runs in a row; to try it again, *' })
        $Reason.Count | Should -Be 1 -Because ($R4.Log -join "`n")

        $Typed = @(Get-RdaTypedAdviceArguments -Line $NotRetried[0] -Arguments $Arguments)
        @(Get-RdaTypedAdviceArguments -Line $Reason[0] -Arguments $Arguments) | Should -Be $Typed -Because 'the log names the command the console names'
        $R5 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R5.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $NotRetried[0], $R5.Why)
        $R5.Reports | Should -Be @('A', 'B', 'C') -Because $R5.Why
        $R5.StateKept | Should -BeFalse -Because $R5.Why
    }

    It 'the line for one the access check skipped names a command that collects it once the check passes, in a run started with <Mode>' -ForEach @(
        @{ Mode = '-Fresh'; Arguments = @('-Fresh') }
        @{ Mode = '-RetryLimitReached and neither switch'; Arguments = @('-RetryLimitReached') }
        @{ Mode = '-Resume and -RetryLimitReached'; Arguments = @('-Resume', '-RetryLimitReached') }
        @{ Mode = '-ResumeFailedOnly and -RetryLimitReached'; Arguments = @('-ResumeFailedOnly', '-RetryLimitReached') }
        @{ Mode = '-ResumeFailedOnly, -Resume and -RetryLimitReached'; Arguments = @('-ResumeFailedOnly', '-Resume', '-RetryLimitReached') }
    ) {
        # A run reads the role of a subscription past the retry limit when it is a new run or has
        # -RetryLimitReached; any other run leaves that subscription out ahead of the check.
        $CaseHome = script:New-CaseHome
        script:Invoke-ThreeRunsThatFailSubA -CaseHome $CaseHome
        # The run under test: the role check of Sub A cannot finish, so the run skips Sub A.
        $R4 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('A') } -ExtraArguments $Arguments
        $R4.ExitCode | Should -Be 2 -Because $R4.Why
        $Skipped = @($R4.Text | Where-Object { $_ -like '  Sub A was skipped by the access check at the start of this run*' })
        $Skipped.Count | Should -Be 1 -Because $R4.Why

        # The check passes. The command that line names collects Sub A and what else is left.
        $Typed = @(Get-RdaTypedAdviceArguments -Line $Skipped[0] -Arguments $Arguments)
        $R5 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R5.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $Skipped[0], $R5.Why)
        $R5.Reports | Should -Be @('A', 'B', 'C') -Because $R5.Why
        $R5.StateKept | Should -BeFalse -Because $R5.Why
    }
}

Describe 'A -ResumeFailedOnly run with an empty retry list, of a run past -ResumeMaxAgeDays: its "Next" line, typed' -Skip:$IsWindows {
    It 'names a command that puts every report into one consolidated zip and ends clean, in a run started with <Mode>' -ForEach @(
        @{ Mode = '-ResumeFailedOnly'; Arguments = @('-ResumeFailedOnly') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Arguments = @('-ResumeFailedOnly', '-Resume') }
    ) {
        # Sub A and Sub B complete, and the network stops the run on Sub C, the last. A retry of the list
        # collects Sub C: its zip holds that one report, so the consolidated zip of the run is owed.
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Reports | Should -Be @('C') -Because $R2.Why
        # The unfinished run started 8 days ago.
        $StatePath = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        $State = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json
        $State | Add-Member -NotePropertyName RunStartedAt -NotePropertyValue ([datetime]::UtcNow.AddDays(-8).ToString('o', [cultureinfo]::InvariantCulture)) -Force
        $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StatePath -Encoding utf8

        # The run under test finds the retry list empty and names the run that builds the zip.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Arguments
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $Next = @($R3.Text | Where-Object { $_ -like '  Next: run the same command *the unfinished run is past -ResumeMaxAgeDays*' })
        $Next.Count | Should -Be 1 -Because $R3.Why

        $Typed = @(Get-RdaTypedAdviceArguments -Line $Next[0] -Arguments $Arguments)
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R4.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $Next[0], $R4.Why)
        $R4.Reports | Should -Be @('A', 'B', 'C') -Because $R4.Why
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }
}
