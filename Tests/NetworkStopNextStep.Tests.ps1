# Requires -Modules Pester
# =============================================================================
# NetworkStopNextStep.Tests.ps1
#
# What Run-AllSubscriptions.ps1 says to run next after the network wait gave up,
# and what happens when that is run. Also what happens when the way on is run
# that the log line of the AVD user counts sends its reader to, at the end of
# a run the network stopped and of one it did not.
#
# WHY THIS TEST EXISTS
# --------------------
# A run the network stopped names the subscriptions it did not collect and the
# command to go on with. The failure shape: that command, followed as printed,
# ends with exit code 0 and "clean run" while the consolidated zip is wrong.
#   - When a run that continues this one is not safe (this run's records may be
#     in no file), the command must be the new run (-Fresh): a run that
#     continues can skip a subscription and carry its earlier report.
#   - After a stop on a subscription whose collector read only part of its rows,
#     the command printed under Stopped By Network must collect the stopped one
#     again, and the ones the run did not reach.
#   - The log line of the AVD user counts for host pools not read says to go on
#     with the run as its end says. That way on, run and taken again at the end
#     of each run after it, must reach a run with exit code 0.
#     It is the same command with -Resume (not -ResumeFailedOnly, which leaves
#     out a subscription that is on no retry list), the new run (-Fresh) where
#     the end names only that, and the command under Retry Limit Reached for a
#     subscription past the retry limit. A run killed before its end prints no
#     command.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1).
# The wrapper writes to C:\InventoryReports on Windows, so the process tests do
# not run there.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkStopNextStep.Tests.ps1 -Output Detailed
# =============================================================================
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'The wrapper''s own statements, run in a test, read the variables the test sets.')]
param()

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('NetworkStopNextStep_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    . (Join-Path $PSScriptRoot 'Helpers/TypedAdviceLine.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/OfflineObfuscation.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    function script:New-CaseHome
    {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        return $CaseHome
    }

    # One run of the wrapper in $CaseHome. Returns the run, the subscriptions the
    # stand-in collected in it, and the report zips its new consolidated zip holds.
    function script:Invoke-Step
    {
        param([string]$CaseHome, [string[]]$Names = @('A', 'B', 'C'), [hashtable]$Scenario = @{}, [int]$Streams = 1, [string[]]$ExtraArguments = @())
        $Root = Join-Path $CaseHome 'InventoryReports'
        $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Body = @{ Tenant = $script:Tenant; Subscriptions = @($Names | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Sub ' + $_) } }) }
        foreach ($Key in $Scenario.Keys) { $Body[$Key] = $Scenario[$Key] }
        Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
        $CalledFile = Join-Path $CaseHome 'called.txt'
        $CalledBefore = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile }).Count
        $OuterBefore = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 180 -ExtraArguments $ExtraArguments
        if (-not $Run.Ended) { throw 'The wrapper run did not end within 180 seconds.' }
        $Text = @($Run.Text | ForEach-Object { [string]$_ })
        $NewOuter = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | Where-Object { $OuterBefore -notcontains $_.FullName })
        $Reports = @(foreach ($Outer in $NewOuter)
            {
                $Zip = [System.IO.Compression.ZipFile]::OpenRead($Outer.FullName)
                try { @($Zip.Entries | ForEach-Object { $_.FullName } | Where-Object { $_ -like 'ResourcesReport_*.zip' }) } finally { $Zip.Dispose() }
            })
        [pscustomobject]@{
            ExitCode = $Run.ExitCode
            Text     = $Text
            Why      = ($Text -join "`n") + "`n" + [string]$Run.Error
            Called   = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile | Select-Object -Skip $CalledBefore })
            Reports  = $Reports
            # Every command line the run prints for the next run.
            Commands = @($Text | Where-Object { $_ -match '\./Run-AllSubscriptions\.ps1 -TenantID' })
            ExitLines = @($Text | Where-Object { $_ -cmatch '^Exit code' })
            Arguments = @($ExtraArguments)
        }
    }
    # What a printed command line gives the next run after the tenant: its own arguments, as printed (the harness
    # gives -TenantID and -ParallelStreams).
    function script:Get-PrintedArguments([string]$Line)
    {
        $Printed = $Line.Trim()
        $Tokens = $null
        $ParseErrors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Printed, [ref]$Tokens, [ref]$ParseErrors)
        $ParseErrors | Should -BeNullOrEmpty -Because $Printed
        $Command = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))[0]
        $Words = @($Command.CommandElements | Select-Object -Skip 1 | ForEach-Object { if ($_ -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Value } else { $_.Extent.Text } })
        [array]::IndexOf([string[]]$Words, '-TenantID') | Should -Be 0 -Because $Printed
        $Words[1] | Should -Be $script:Tenant -Because $Printed
        , [string[]]@($Words | Select-Object -Skip 2)
    }

    # The arguments of the way on a line of the run's end names, or $null when it names none: a command line of its
    # own, a command inside a sentence (it ends with a full stop there), or the switches a sentence names
    # ("Re-run with -ResumeFailedOnly ...", "continue this run with -Resume -RetryLimitReached ...").
    function script:Get-NamedArguments([string]$Line)
    {
        if ($Line.Trim().StartsWith('./Run-AllSubscriptions.ps1 ', [System.StringComparison]::Ordinal)) { return , [string[]](script:Get-PrintedArguments $Line) }
        $Command = [regex]::Match($Line, '\./Run-AllSubscriptions\.ps1 -TenantID \S+( -[A-Za-z]+)*')
        if ($Command.Success) { return , [string[]](script:Get-PrintedArguments $Command.Value) }
        $Switches = [regex]::Match($Line, '(?:[Rr]e-run|continue this run) with ((?:-[A-Za-z]+ ?)+)')
        if ($Switches.Success) { return , [string[]]@($Switches.Groups[1].Value.Trim() -split ' ' | Where-Object { $_ }) }
        return $null
    }

    # The advice the log line of the AVD user counts gives a run of Run-AllSubscriptions.ps1, read from the
    # collector's own line and taken apart: its opening, the ways on it names (parted by "; otherwise " and
    # ", or "), and the words in brackets at its end. Every part must be one this reader knows, word for word:
    # a way on it does not know is one these tests do not take, so it stops the test that reads the advice. A
    # clause the sentence does not hold is a clause its reader does not have, so a test that needs it fails: the
    # command under Retry Limit Reached for this subscription, the same command with -Resume, the new run
    # (-Fresh) where the end names only that, and that a run that stops before its end prints no command.
    function script:Get-AdviceClause
    {
        $Tokens = $null
        $ParseErrors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Services/Compute/AVDUsers.ps1'), [ref]$Tokens, [ref]$ParseErrors)
        $Advice = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $N.Value.StartsWith('run what the end of this run names for going on with it', [System.StringComparison]::Ordinal) }, $true) | ForEach-Object { $_.Value })
        $Advice.Count | Should -Be 1 -Because 'the collector holds one advice for a run of Run-AllSubscriptions.ps1'
        $Limit = 'the command printed under Retry Limit Reached when the end lists this subscription there'
        $Resume = 'the same command without -Fresh or -ResumeFailedOnly, with -Resume'
        $Fresh = 'a new run with -Fresh where the end names only that'
        $Stopped = 'a run that stops before its end prints no command, and its next start says what to do'
        $Parts = [regex]::Match($Advice[0], '^run what the end of this run names for going on with it: (?<Ways>[^()]*?)(?: \((?<Aside>[^()]*)\))?$')
        $Parts.Success | Should -BeTrue -Because ('the advice is its opening, the ways on it names and at most one aside in brackets at its end: ' + $Advice[0])
        $Ways = @($Parts.Groups['Ways'].Value -split '; otherwise |, or ')
        $Asides = @(if ($Parts.Groups['Aside'].Success) { $Parts.Groups['Aside'].Value })
        @($Ways | Where-Object { $_ -cnotin $Limit, $Resume, $Fresh }) | Should -BeNullOrEmpty -Because ('every way on the advice names is one these tests take: ' + $Advice[0])
        @($Asides | Where-Object { $_ -cne $Stopped }) | Should -BeNullOrEmpty -Because ('the aside of the advice is the one these tests hold: ' + $Advice[0])
        [pscustomobject]@{
            Text    = $Advice[0]
            Limit   = $Ways -ccontains $Limit
            Resume  = $Ways -ccontains $Resume
            Fresh   = $Ways -ccontains $Fresh
            Stopped = $Asides -ccontains $Stopped
        }
    }

    # The lines of a run's end: from its summary on, or, for a run that stops before its summary, every line
    # but the ones printed while a subscription is collected.
    function script:Get-EndLines([string[]]$Text)
    {
        $At = -1
        for ($I = 0; $I -lt $Text.Count; $I++) { if ($Text[$I] -cmatch '^=+ Summary =+$') { $At = $I } }
        if ($At -ge 0) { return , @($Text | Select-Object -Skip $At) }
        return , @($Text | Where-Object { -not $_.Contains('It stays in the retry list', [System.StringComparison]::Ordinal) -and $_ -cnotmatch '^Not retried: ' })
    }

    # The way on that advice sends the reader of a run's end to, for the subscription $Name, read from the end of
    # the run whose arguments were $LastArguments. Returns the line it reads (or the way it takes), the heading
    # and the arguments of the next run, or $null when the advice leads to no command at that end.
    function script:Get-AdviceCommand
    {
        param([string[]]$Text, [string]$Name, [string[]]$LastArguments = @())
        $Clause = script:Get-AdviceClause
        $NextHeading = '^(Pending Retries|Not Collected|Stopped By Network|Retry Limit Reached|Subscriptions Failed|Not In This Run|Not finished|Stream Summary Missing|Stream Summary Unreadable|Execution Time|Wrapper Transcript):'
        $End = script:Get-EndLines $Text
        if ($Clause.Limit)
        {
            for ($At = 0; $At -lt $End.Count; $At++)
            {
                $Listed = [regex]::Match($End[$At], '^Retry Limit Reached:\s+\d+ \((?<Names>.*?)\) - ')
                if (-not $Listed.Success -or @($Listed.Groups['Names'].Value -split ', ') -cnotcontains $Name) { continue }
                $Under = @(for ($I = $At + 1; $I -lt $End.Count -and $End[$I] -cnotmatch $NextHeading; $I++) { $End[$I] })
                $Line = @($Under | Where-Object { $_.Trim().StartsWith('./Run-AllSubscriptions.ps1 ', [System.StringComparison]::Ordinal) }) | Select-Object -First 1
                if ($null -ne $Line) { return [pscustomobject]@{ Under = 'Retry Limit Reached'; Line = [string]$Line; Arguments = [string[]](script:Get-PrintedArguments $Line) } }
            }
        }
        $Commands = @($End | Where-Object { $_ -match '\./Run-AllSubscriptions\.ps1 -TenantID' })
        $FreshOnly = $Commands.Count -gt 0 -and @($Commands | Where-Object { $_ -notmatch '\./Run-AllSubscriptions\.ps1 \S.*\s-Fresh\b' }).Count -eq 0
        # The lines that name a way on that continues the run: not the headings of the lists (their own text can say
        # why a subscription failed), and not a line that only says what a run that continues it would do. With one
        # such line the end does not name only a new run, also when it names a new run beside it ("the next run of
        # the same command collects them again. Or start a new run with -Fresh"). The words are the ones the
        # run's lines use for it: the same command again, re-run (to retry, with -Resume, with -ResumeFailedOnly),
        # run again once a cause is fixed, continue the run, or a printed command with -Resume. A line that says how to
        # start over ("delete the resume state files ...: the next run collects every subscription") is not one.
        $GoesOn = @($End | Where-Object { $_ -cnotmatch '^(Subscriptions Failed|Not Collected|Stopped By Network|Retry Limit Reached|Pending Retries|Not In This Run):' -and $_ -match '(?i)(run the same command again|next run of the same command|re-?run(ning)? with -Resume(FailedOnly)?\b|then run again(?! with -Fresh)|and run again(?! with -Fresh)|then re-run\b|re-run to retry|re-run for these|run the same command with -Resume\b|run the same command without (?:-Fresh or )?-ResumeFailedOnly(?!, with -Fresh)|continue the run|continue this run with|^\s*\./Run-AllSubscriptions\.ps1 \S.*\s-Resume\b)' })
        if ($Clause.Fresh -and $FreshOnly -and $GoesOn.Count -eq 0)
        {
            $Line = $Commands[0]
            return [pscustomobject]@{ Under = 'the new run the end names'; Line = [string]$Line; Arguments = [string[]](script:Get-NamedArguments $Line) }
        }
        if ($Clause.Resume -and $GoesOn.Count -gt 0)
        {
            # The same command, changed as the advice says, to the letter (Tests/Helpers/TypedAdviceLine.ps1).
            $Typed = @(Get-RdaTypedAdviceArguments -Line $Clause.Text -Arguments $LastArguments)
            return [pscustomobject]@{ Under = 'the way on the end names'; Line = [string]$GoesOn[0]; Arguments = [string[]]$Typed }
        }
        return $null
    }

    # What cannot be saved in a run: 'stream1' = stream 1 cannot write its state file (a folder where it goes);
    # 'main' = no save of the resume state reaches the disk (a folder with content where its temp file goes).
    # Returns the paths made.
    function script:Set-StateBlock([string]$CaseHome, [string]$What)
    {
        $State = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        if ($What -match 'main')
        {
            $Path = $State + '.tmp'
            New-Item -ItemType Directory -Path $Path -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $Path 'held') -Value 'the state temp path cannot be written'
            $Path
        }
        if ($What -match 'stream1')
        {
            $Path = $State -replace '\.json$', '-stream-1.json'
            New-Item -ItemType Directory -Path $Path -Force | Out-Null
            $Path
        }
    }

    # The given runs of a case (each with the state it cannot save, if any), then the way on the advice leads to at
    # the end of the last run, and so on up to a run with exit code 0 (at most $MostRuns in all). The
    # advice is read for $ReadsFor, and then for the subscription a run lists under Retry Limit Reached.
    function script:Invoke-AdviceChain
    {
        param([string]$CaseHome, [int]$Streams, [object[]]$Steps, [string]$ReadsFor = 'Sub A', [int]$MostRuns = 6)
        $Runs = @()
        foreach ($Step in $Steps)
        {
            $Made = @(if ($Step.Block) { script:Set-StateBlock $CaseHome $Step.Block })
            $Runs += script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -Scenario $Step.Scenario -ExtraArguments @(if ($Step.Arguments) { $Step.Arguments })
            foreach ($Path in $Made) { Remove-Item -LiteralPath $Path -Recurse -Force }
        }
        $Reads = $ReadsFor
        $Taken = @()
        while ($Runs[-1].ExitCode -ne 0 -and $Runs.Count -lt $MostRuns)
        {
            $Way = script:Get-AdviceCommand -Text $Runs[-1].Text -Name $Reads -LastArguments $Runs[-1].Arguments
            if ($null -eq $Way) { break }
            $Taken += , $Way
            $Runs += script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -ExtraArguments $Way.Arguments
            $Limit = [regex]::Match((@($Runs[-1].Text | Where-Object { $_ -cmatch '^Retry Limit Reached:' }) -join ' '), '^Retry Limit Reached:\s+\d+ \((?<Names>.*?)\) - ')
            if ($Limit.Success) { $Reads = @($Limit.Groups['Names'].Value -split ', ')[0] }
        }
        [pscustomobject]@{ Runs = $Runs; Taken = $Taken }
    }
    function script:Get-ReportZips([string]$CaseHome) { @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Recurse -File -Filter 'ResourcesReport_*.zip' | Where-Object { $_.Directory.Name -like 'ResourcesReport*' }) }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}
Describe 'A network stop in a run whose records could not be saved' -Skip:$IsWindows {
    It 'names only the -Fresh command, and that command collects every subscription again and carries no earlier report' {
        # Two streams: stream 0 holds A and C, stream 1 holds B.
        $CaseHome = script:New-CaseHome
        $Root = Join-Path $CaseHome 'InventoryReports'
        # An earlier run: the network stops Sub C; A and B complete, and the state is kept.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Streams 2 -Scenario @{ NetDownNoZipIds = @('sub-c') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $EarlierZips = @(script:Get-ReportZips $CaseHome | ForEach-Object { $_.Name })
        $EarlierZips.Count | Should -Be 2 -Because $R1.Why
        $State = Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant
        Test-Path -LiteralPath $State -PathType Leaf | Should -BeTrue -Because $R1.Why

        # A later run with -Fresh: no save of the resume state reaches the disk (a
        # folder with content where its temp file goes), stream 1 cannot write its
        # state file (a folder where it goes), and the network stops Sub C again.
        $Block = $State + '.tmp'
        New-Item -ItemType Directory -Path $Block -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Block 'held') -Value 'the state temp path cannot be written'
        $StreamBlock = $State -replace '\.json$', '-stream-1.json'
        New-Item -ItemType Directory -Path $StreamBlock -Force | Out-Null
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Streams 2 -Scenario @{ NetDownNoZipIds = @('sub-c') } -ExtraArguments '-Fresh'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $At = [array]::IndexOf([string[]]$R2.Text, [string](@($R2.Text | Where-Object { $_.StartsWith('Not Collected:', [System.StringComparison]::Ordinal) })[0]))
        $At | Should -BeGreaterThan -1 -Because $R2.Why
        $R2.Text[$At] | Should -BeLike 'Not Collected:           1 (Sub C) - *'
        $R2.Text[$At + 1] | Should -Be ('Once Azure can be reached, start a new run to collect them ({0}):' -f (Get-FreshOnlyReason))
        $R2.Text[$At + 2] | Should -BeLike '  ./Run-AllSubscriptions.ps1 -TenantID * -Fresh*'
        # Every command the run prints is the new run: none continues it. A command
        # inside a sentence ends with a full stop; -ResumeFailedOnly is named there
        # only as what not to run, so the check reads the command text alone.
        $R2.Commands.Count | Should -BeGreaterThan 0 -Because $R2.Why
        $Printed = @($R2.Commands | ForEach-Object { [regex]::Match($_, '\./Run-AllSubscriptions\.ps1 -TenantID \S+( -[A-Za-z]+)*').Value })
        @($Printed | Where-Object { $_ -notmatch ' -Fresh$' -or $_ -match ' -Resume' }) | Should -BeNullOrEmpty -Because $R2.Why

        # Both causes are fixed and Azure answers. The printed command, as printed: its own arguments after the
        # tenant are what the next run is given (the harness gives -TenantID and -ParallelStreams).
        foreach ($Path in @($Block, $StreamBlock)) { if (Test-Path -LiteralPath $Path -PathType Container) { Remove-Item -LiteralPath $Path -Recurse -Force } }
        $Printed = ([string]$R2.Text[$At + 2]).Trim()
        $Tokens = $null
        $ParseErrors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Printed, [ref]$Tokens, [ref]$ParseErrors)
        $ParseErrors | Should -BeNullOrEmpty -Because $Printed
        $Command = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))[0]
        $Words = @($Command.CommandElements | Select-Object -Skip 1 | ForEach-Object { if ($_ -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Value } else { $_.Extent.Text } })
        [array]::IndexOf([string[]]$Words, '-TenantID') | Should -Be 0 -Because $Printed
        $Words[1] | Should -Be $script:Tenant -Because $Printed
        $NextArguments = @($Words | Select-Object -Skip 2)
        $NextArguments | Should -Contain '-Fresh' -Because $Printed
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Streams 2 -ExtraArguments $NextArguments
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        @($R3.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because 'the new run collects every subscription again'
        $R3.Reports.Count | Should -Be 3 -Because $R3.Why
        @($R3.Reports | Where-Object { $EarlierZips -contains $_ }) | Should -BeNullOrEmpty -Because 'no report of the earlier run is carried'
    }
}

Describe 'A network stop on the first subscription, after a collector read only part of its rows (the AVD user counts)' -Skip:$IsWindows {
    It 'prints one command under Stopped By Network, and that command, run as printed, collects every subscription' {
        # The stand-in leaves the entry ResourceInventory.ps1 adds for a collector that read only part of its rows,
        # then the network wait gives up on Sub A. The log line of the AVD user counts for the pools not read
        # says to go on with the run as its end says: here the end names a command under Stopped By Network.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('sub-a'); NoGapIds = @('sub-a'); CollectorIncompleteIds = @('sub-a') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        @($R1.Called) | Should -Be @('sub-a') -Because 'the run stops at the subscription that met the network stop'
        @($R1.Text | Where-Object { $_.Contains('AVDUsers incomplete: AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed). It stays in the retry list', [System.StringComparison]::Ordinal) }).Count | Should -Be 1 -Because $R1.Why
        $StopLines = @($R1.Text | Where-Object { $_.StartsWith('Stopped By Network:', [System.StringComparison]::Ordinal) })
        $StopLines.Count | Should -Be 1 -Because $R1.Why
        $At = [array]::IndexOf([string[]]$R1.Text, [string]$StopLines[0])
        $R1.Text[$At] | Should -BeLike 'Stopped By Network:      1 (Sub A) - *'
        $R1.Text[$At + 1] | Should -Be 'Once Azure can be reached, continue the run to collect them again:'
        $R1.Text[$At + 2] | Should -BeLike '  ./Run-AllSubscriptions.ps1 -TenantID *'

        # Azure answers again. The printed command, as printed: its own arguments after the tenant are what the
        # next run is given (the harness gives -TenantID and -ParallelStreams).
        $Printed = ([string]$R1.Text[$At + 2]).Trim()
        $Tokens = $null
        $ParseErrors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Printed, [ref]$Tokens, [ref]$ParseErrors)
        $ParseErrors | Should -BeNullOrEmpty -Because $Printed
        $Command = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))[0]
        $Words = @($Command.CommandElements | Select-Object -Skip 1 | ForEach-Object { if ($_ -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Value } else { $_.Extent.Text } })
        [array]::IndexOf([string[]]$Words, '-TenantID') | Should -Be 0 -Because $Printed
        $Words[1] | Should -Be $script:Tenant -Because $Printed
        $NextArguments = @($Words | Select-Object -Skip 2)
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $NextArguments
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        @($R2.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because 'the command of the stop collects the stopped subscription again and the ones the run did not reach'
        $R2.Reports.Count | Should -Be 3 -Because $R2.Why
    }
}

# A host where .NET runs in globalization-invariant mode (some slim containers)
# can make no culture but the invariant one: a sort given -Culture 'en-US' throws.
# https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
Describe 'A network stop on a host in .NET globalization-invariant mode' -Skip:$IsWindows {
    It 'names the stopped subscription under Stopped By Network, with no error' {
        $CaseHome = script:New-CaseHome
        $Saved = $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT
        try
        {
            $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1'
            $R = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('sub-a'); NoGapIds = @('sub-a') }
        }
        finally { $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = $Saved }
        $R.ExitCode | Should -Be 2 -Because $R.Why
        $StopLines = @($R.Text | Where-Object { $_.StartsWith('Stopped By Network:', [System.StringComparison]::Ordinal) })
        $StopLines.Count | Should -Be 1 -Because $R.Why
        $StopLines[0] | Should -BeLike 'Stopped By Network:      1 (Sub A) - *'
        # The text of the error .NET gives for a culture it cannot make.
        $R.Why | Should -Not -Match 'is an invalid culture identifier' -Because 'no sort may fail for want of a culture'
    }
}

Describe 'The way on the log line of the AVD user counts sends its reader to, run from the run''s own end' -Skip:$IsWindows {
    # The stand-in leaves the collector's entry on Sub A (the AVD user counts not read). The collector's log line
    # gives one advice, whatever comes after: go on with the run as its end says. Each test gives the runs of a
    # case, reads that advice from the collector's own line, takes the way on it leads to at the end of the last
    # run, runs it, takes the end of that run the same way, and goes on up to a run with exit code 0.
    # That run must have collected every subscription that was left, in the runs the case says, and the commands
    # taken must be the ones the case says. The ends are those of a subscription under the retry limit or past it
    # (its third failed run in a row), of a run the network stopped (with the report kept or not, in this stream or
    # in another) or not, of a run with a failed subscription (a stream that cannot save its state), of one whose
    # resume state cannot be saved at all, of a -ResumeFailedOnly run, of a run that cannot carry an earlier report,
    # and of a run stopped before it collects because its resume state cannot be saved.
    It 'leads to a run that collects every subscription that was left: <Name>' -ForEach @(
        @{ Name = 'no failure and no stop (Pending Retries alone)'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') } }); Next = @('-Resume'); Collects = @('sub-a') }
        @{ Name = 'a failed subscription whose stream could not save its state'; Streams = 2; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Block = 'stream1' }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b') }
        @{ Name = 'a failed subscription, and no resume state could be saved at all'; Streams = 2; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Block = 'main+stream1' }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b') }
        @{ Name = 'Stopped By Network alone (a stop on the last subscription, its report kept)'; Streams = 1; ReadsFor = 'Sub C'; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-c'); NetDownAfterZipIds = @('sub-c'); NoGapIds = @('sub-c') } }); Next = @('-Resume'); Collects = @('sub-c') }
        @{ Name = 'a later subscription stopped with its report kept'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownAfterZipIds = @('sub-b'); NoGapIds = @('sub-b') } }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b', 'sub-c') }
        @{ Name = 'a later subscription stopped with no report (Not Collected)'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-b') } }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b', 'sub-c') }
        @{ Name = 'the stop on the first subscription, after its collector read only part of its rows'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownAfterZipIds = @('sub-a'); NoGapIds = @('sub-a') } }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b', 'sub-c') }
        @{ Name = 'a stop in another stream'; Streams = 2; ReadsFor = 'Sub B'; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-b'); NetDownAfterZipIds = @('sub-a'); NoGapIds = @('sub-a') } }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b', 'sub-c') }
        @{ Name = 'a stream that ends without its summary'; Streams = 2; ReadsFor = 'Sub B'; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-b'); DieIds = @('sub-a') } }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b', 'sub-c') }
        @{ Name = 'a -ResumeFailedOnly run in which the collector is incomplete again'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-ResumeFailedOnly') }); Next = @('-Resume'); Collects = @('sub-a') }
        @{ Name = 'a run started with -ResumeFailedOnly and -Resume in which the collector is incomplete again'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-ResumeFailedOnly', '-Resume') }); Next = @('-Resume'); Collects = @('sub-a') }
        @{ Name = 'a -Fresh run in which the collector is incomplete'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-Fresh') }); Next = @('-Resume'); Collects = @('sub-a') }
        @{ Name = 'a -ResumeFailedOnly run after a stop'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-b') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-ResumeFailedOnly') }); Next = @('-Resume'); Collects = @('sub-a', 'sub-c') }
        @{ Name = 'past the retry limit, the run not stopped'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-Resume') }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-Resume') }); Next = @('-Resume -RetryLimitReached'); Collects = @('sub-a') }
        @{ Name = 'past the retry limit, a later subscription stopped'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-b') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-b') }; Arguments = @('-Resume') }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-b') }; Arguments = @('-Resume') }); Next = @('-Resume -RetryLimitReached'); Collects = @('sub-a', 'sub-b', 'sub-c') }
        @{ Name = 'another subscription past the retry limit'; Streams = 1; Seed = @{ 'sub-b' = 2 }; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a', 'sub-b') } }); Next = @('-Resume', '-Resume -RetryLimitReached'); Collects = @('sub-b') }
        @{ Name = 'an earlier report that cannot be carried (the end names the same command, and a new run beside it)'; Streams = 1; Completed = @('sub-b'); Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-Resume') }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b') }
        @{ Name = 'a run stopped before it collects, because its resume state cannot be saved'; Streams = 1; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-b') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-Resume'); Block = 'main' }); Next = @('-Resume'); Collects = @('sub-a', 'sub-b', 'sub-c') }
    ) {
        $CaseHome = script:New-CaseHome
        # An earlier run's state, where the case has one: subscriptions it completed, with no record of their reports
        # (as a state file of an earlier version holds them), or failed runs it counted.
        if ($Completed.Count -gt 0) { Save-CompletedSubscriptionIds -Path (Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant) -Tenant $script:Tenant -Ids $Completed -FailedAttempts @() }
        if ($Seed.Count -gt 0)
        {
            $Entries = @($Seed.Keys | ForEach-Object { [pscustomobject]@{ Id = [string]$_; Name = ('Sub ' + ([string]$_).Substring(4).ToUpperInvariant()); LastFailedAt = (Get-Date).ToString('o'); Reason = 'an earlier failure'; Attempts = [int]$Seed[$_] } })
            Save-CompletedSubscriptionIds -Path (Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant) -Tenant $script:Tenant -Ids @() -FailedAttempts $Entries
        }
        $Chain = script:Invoke-AdviceChain -CaseHome $CaseHome -Streams $Streams -Steps $Steps -ReadsFor $(if ($ReadsFor) { $ReadsFor } else { 'Sub A' })
        $Last = $Chain.Runs[-1]
        $Why = 'the commands taken: [{0}]; exits: [{1}]; the last run: {2}' -f (@($Chain.Taken | ForEach-Object { $_.Arguments -join ' ' }) -join '] ['), (@($Chain.Runs | ForEach-Object { $_.ExitCode }) -join ','), $Last.Why
        @($Chain.Taken | ForEach-Object { $_.Arguments -join ' ' }) | Should -Be $Next -Because $Why
        $Chain.Runs.Count | Should -Be (@($Steps).Count + @($Next).Count) -Because $Why
        $Last.ExitCode | Should -Be 0 -Because $Why
        @($Last.Called | Sort-Object) | Should -Be $Collects -Because $Why
        @($Last.Reports | ForEach-Object { [regex]::Match([string]$_, '(sub-[a-z])\.zip$').Groups[1].Value } | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because ('the consolidated zip of the last run holds every report: ' + $Why)
        @($Last.Text | Where-Object { $_ -cmatch '^(Not Collected|Stopped By Network|Retry Limit Reached|Pending Retries|Subscriptions Failed):' }) | Should -BeNullOrEmpty -Because ('that run leaves no subscription to collect: ' + $Why)
    }

    It 'leads to the new run, and to no run that continues this one, when a run that continues it is not safe: <Name>' -ForEach @(
        @{ Name = 'under the retry limit, after an earlier run that saved its state'; Steps = @(@{ Scenario = @{ NetDownNoZipIds = @('sub-c') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a') }; Arguments = @('-Fresh'); Block = 'main+stream1' }) }
        @{ Name = 'under the retry limit, a stop as well'; Steps = @(@{ Scenario = @{ NetDownNoZipIds = @('sub-c') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-c') }; Arguments = @('-Fresh'); Block = 'main' }) }
        @{ Name = 'past the retry limit'; Steps = @(@{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-c') } }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-c') }; Arguments = @('-Resume') }, @{ Scenario = @{ CollectorIncompleteIds = @('sub-a'); NetDownNoZipIds = @('sub-c') }; Arguments = @('-Resume'); Block = 'main' }) }
    ) {
        # Two streams. The runs before the last save their state. In the last run no save of the resume state
        # reaches the disk (a folder with content where its temp file goes), so a run that continues it is not
        # safe, and the run says so.
        $CaseHome = script:New-CaseHome
        $Chain = script:Invoke-AdviceChain -CaseHome $CaseHome -Streams 2 -Steps $Steps
        $Last = $Chain.Runs[-1]
        $Why = 'the commands taken: [{0}]; exits: [{1}]; the last run: {2}' -f (@($Chain.Taken | ForEach-Object { $_.Arguments -join ' ' }) -join '] ['), (@($Chain.Runs | ForEach-Object { $_.ExitCode }) -join ','), $Last.Why
        $Chain.Taken.Count | Should -Be 1 -Because $Why
        $Chain.Taken[0].Arguments | Should -Contain '-Fresh' -Because $Why
        @($Chain.Taken[0].Arguments | Where-Object { $_ -like '-Resume*' -or $_ -eq '-RetryLimitReached' }) | Should -BeNullOrEmpty -Because ('the log line sends its reader to no run that continues this one: ' + $Why)
        $Earlier = $Chain.Runs[$Steps.Count - 1]
        @($Earlier.Text | Where-Object { $_.Contains((Get-FreshOnlyReason), [System.StringComparison]::Ordinal) }).Count | Should -BeGreaterThan 0 -Because ('the run says that a run that continues it is not safe: ' + $Earlier.Why)
        # A new run carries no earlier report: the reports in its consolidated zip are the subscriptions it collected.
        $Last.ExitCode | Should -Be 0 -Because $Why
        @($Last.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $Why
        @($Last.Reports | ForEach-Object { [regex]::Match([string]$_, '(sub-[a-z])\.zip$').Groups[1].Value } | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $Why
    }

    It 'gives no command to the reader of a run that was killed before its end, and the next start says what to do' {
        # The wrapper's own process is killed while it collects Sub B: no end is printed, and it leaves its run lock.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ CollectorIncompleteIds = @('sub-a'); KillIds = @('sub-b') }
        $R1.ExitCode | Should -Not -Be 0 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -cmatch '^=+ Summary =+$' }).Count | Should -Be 0 -Because 'the run was stopped before its end'
        (script:Get-AdviceClause).Stopped | Should -BeTrue -Because 'the advice says that such a run prints no command'
        script:Get-AdviceCommand -Text $R1.Text -Name 'Sub A' -LastArguments @() | Should -BeNullOrEmpty -Because $R1.Why
        # The next start does not collect. It prints the command that removes the lock the stopped run left, and
        # says to run this command again after that. Both are taken as printed: the line under that sentence is
        # run as it stands, and then the command of that start once more.
        $R2 = script:Invoke-Step -CaseHome $CaseHome
        $R2.ExitCode | Should -Be 1 -Because $R2.Why
        $At = [array]::IndexOf([string[]]@($R2.Text | ForEach-Object { $_.Trim() }), 'Remove the lock, then run this command again:')
        $At | Should -BeGreaterThan -1 -Because $R2.Why
        $Lock = @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Force -Filter '.run-lock-*.json')
        $Lock.Count | Should -Be 1 -Because $R2.Why
        $Remove = ([string]$R2.Text[$At + 1]).Trim()
        $Remove | Should -Be ("Remove-Item -LiteralPath '{0}' -Force" -f ($Lock[0].FullName -replace "'", "''")) -Because 'the printed command removes the lock the stopped run left, and nothing else'
        & ([scriptblock]::Create($Remove))
        Test-Path -LiteralPath $Lock[0].FullName | Should -BeFalse -Because ('the printed command, run as printed, removes the lock: ' + $Remove)
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $R2.Arguments
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        @($R3.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because 'after the lock is removed the same command goes on and collects every subscription not completed'
    }
}

Describe 'The way on under the two lists a network stop leaves, run from the wrapper''s own statements' {
    BeforeAll {
        $Tokens = $null
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$Tokens, [ref]$Errors)
        # The two blocks of the summary at the end of a run, found by their test and their heading.
        $script:ListBlocks = @($Ast.EndBlock.Statements | Where-Object {
                $_ -is [System.Management.Automation.Language.IfStatementAst] -and
                @('$NotAttemptedSubscriptions.Count -gt 0', '$NetworkStopKept.Count -gt 0') -contains $_.Clauses[0].Item1.Extent.Text -and
                ($_.Extent.Text.Contains('"Not Collected:  ') -or $_.Extent.Text.Contains('"Stopped By Network:  '))
            } | ForEach-Object { $_.Extent.Text })
    }

    It 'finds the block of each list' {
        $script:ListBlocks.Count | Should -Be 2
    }

    It 'names <Want> under both lists when a run that continues this one is <Case>' -ForEach @(
        @{ Case = 'safe'; Unsafe = $false; Want = '-Resume' }
        @{ Case = 'not safe'; Unsafe = $true; Want = '-Fresh' }
    ) {
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Lines.Add([string]$Object) }
        Mock Get-WrapperRunCommand { './Run-AllSubscriptions.ps1 -TenantID t ' + $Mode }
        $TenantID = 't'
        $RetryCommandSettings = $null
        $FreshCommand = './Run-AllSubscriptions.ps1 -TenantID t -Fresh'
        $ContinueUnsafe = $Unsafe
        $NotAttemptedSubscriptions = @([pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C' })
        $NetworkStopKept = @([pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' })
        foreach ($Block in $script:ListBlocks) { . ([scriptblock]::Create($Block)) }

        $script:Lines.Count | Should -Be 6 -Because ($script:Lines -join "`n")
        $script:Lines[0] | Should -BeLike 'Not Collected:           1 (Sub C) - *'
        $script:Lines[3] | Should -BeLike 'Stopped By Network:      1 (Sub B) - *'
        @($script:Lines[2], $script:Lines[5]) | Should -Be @(('  ./Run-AllSubscriptions.ps1 -TenantID t ' + $Want), ('  ./Run-AllSubscriptions.ps1 -TenantID t ' + $Want))
        if ($Unsafe)
        {
            $script:Lines[1] | Should -Be ('Once Azure can be reached, start a new run to collect them ({0}):' -f (Get-FreshOnlyReason))
            $script:Lines[4] | Should -Be ('Once Azure can be reached, start a new run to collect them again ({0}):' -f (Get-FreshOnlyReason))
            @($script:Lines | Where-Object { $_ -match '-Resume( |$)' }) | Should -BeNullOrEmpty -Because ($script:Lines -join "`n")
        }
        else
        {
            $script:Lines[1] | Should -Be 'Once Azure can be reached, continue the run to collect them:'
            $script:Lines[4] | Should -Be 'Once Azure can be reached, continue the run to collect them again:'
        }
    }
}
