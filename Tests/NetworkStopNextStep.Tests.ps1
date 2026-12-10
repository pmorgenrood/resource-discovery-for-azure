# Requires -Modules Pester
# =============================================================================
# NetworkStopNextStep.Tests.ps1
#
# What Run-AllSubscriptions.ps1 says to run next after the network wait gave up,
# and what happens when that is run.
#
# WHY THIS TEST EXISTS
# --------------------
# A run the network stopped names the subscriptions it did not collect and the
# command to go on with. The failure shape: that command, followed as printed,
# ends with exit code 0 and "clean run" while the consolidated zip is wrong.
#   - When a run that continues this one is not safe (this run's records may be
#     in no file), the command must be the new run (-Fresh): a run that
#     continues can skip a subscription and carry its earlier report.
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
        }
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
