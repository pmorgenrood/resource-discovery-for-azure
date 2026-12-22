# Requires -Modules Pester
# =============================================================================
# UseBatchMetricsName.Tests.ps1
#
# Run-AllSubscriptions.ps1 as its own pwsh process against stand-in Azure and a
# stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1), run
# with the switch -UseBatchMetrics and with its alias -UseMetricsBatch:
#   - every line the run prints names -UseBatchMetrics, whichever name was typed
#     (the line that checks Microsoft.Insights, and the command printed after a
#     network stop), and the printed command, run as printed, ends the run;
#   - a run that stopped goes on under either name, or under neither, and the
#     run after it starts a new run. The switch is not one of the settings a
#     continuing run must keep, so no name of it is kept in the saved run state;
#   - every inner run is given the switch as it was typed, through one stream
#     and through two (the stand-in inner run writes down what it was given);
#   - in a cloud other than AzureCloud a run with the switch checks
#     Microsoft.Insights and gives the switch to every inner run all the same.
# The wrapper writes to C:\InventoryReports on Windows, so these tests do not run there.
#
# Run with:
#   Invoke-Pester ./Tests/UseBatchMetricsName.Tests.ps1 -Output Detailed
# =============================================================================
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'The wrapper''s own statements, run in a test, read the variables the test sets.')]
param()

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('UseBatchMetricsName_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase

    function script:New-CaseHome
    {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        return $CaseHome
    }

    # One run of the wrapper in $CaseHome. Returns the exit code, the lines, the ids the stand-in collected in it,
    # and what each of those inner runs was given of the switch ('<id> True' or '<id> False').
    function script:Invoke-Step
    {
        param([string]$CaseHome, [hashtable]$Scenario = @{}, [string[]]$ExtraArguments = @(), [int]$Streams = 1)
        $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Body = @{ Tenant = $script:Tenant; Subscriptions = @('A', 'B', 'C' | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Sub ' + $_) } }) }
        foreach ($Key in $Scenario.Keys) { $Body[$Key] = $Scenario[$Key] }
        Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
        $CalledFile = Join-Path $CaseHome 'called.txt'
        $CalledBefore = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile }).Count
        $GivenBefore = @(Get-ChildItem -LiteralPath $CaseHome -File -Filter 'given-*.txt' | ForEach-Object { $_.Name })
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 180 -ExtraArguments $ExtraArguments
        if (-not $Run.Ended) { throw 'The wrapper run did not end within 180 seconds.' }
        $CalledAll = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile })
        $Called = @($CalledAll | Select-Object -Skip $CalledBefore)
        $Given = @(Get-ChildItem -LiteralPath $CaseHome -File -Filter 'given-*.txt' | Where-Object { $GivenBefore -cnotcontains $_.Name } | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw).Trim() } | Sort-Object)
        [pscustomobject]@{ ExitCode = $Run.ExitCode; Text = @($Run.Text | ForEach-Object { [string]$_ }); Called = $Called; Given = $Given; Why = ((@($Run.Text) | Select-Object -Last 25) -join "`n") }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'The wrapper run with -UseBatchMetrics or its alias -UseMetricsBatch' -Skip:$IsWindows {

    It 'prints -UseBatchMetrics, whichever name was typed, and its printed command ends the run: <Typed>' -ForEach @(
        @{ Typed = '-UseBatchMetrics' }, @{ Typed = '-UseMetricsBatch' }
    ) {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('sub-a'); NoGapIds = @('sub-a') } -ExtraArguments $Typed
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -ceq '-UseBatchMetrics: checking the Microsoft.Insights resource provider on 3 subscription(s)...' }).Count | Should -Be 1 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -match 'UseMetricsBatch' }).Count | Should -Be 0 -Because $R1.Why
        $StopLines = @($R1.Text | Where-Object { $_.StartsWith('Stopped By Network:', [System.StringComparison]::Ordinal) })
        $StopLines.Count | Should -Be 1 -Because $R1.Why
        $At = [array]::IndexOf([string[]]$R1.Text, [string]$StopLines[0])
        $Printed = ([string]$R1.Text[$At + 2]).Trim()
        # Case for case: the command is pasted as printed.
        $Printed | Should -MatchExactly '^\./Run-AllSubscriptions\.ps1 -TenantID \S+ .*-UseBatchMetrics\z'

        # The printed command, as printed: its own arguments after the tenant are what the next run is given.
        $Tokens = $null
        $ParseErrors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Printed, [ref]$Tokens, [ref]$ParseErrors)
        $ParseErrors | Should -BeNullOrEmpty -Because $Printed
        $Command = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))[0]
        $Words = @($Command.CommandElements | Select-Object -Skip 1 | ForEach-Object { if ($_ -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Value } else { $_.Extent.Text } })
        $NextArguments = @($Words | Select-Object -Skip 2)
        @($NextArguments | Where-Object { $_ -ceq '-UseBatchMetrics' }).Count | Should -Be 1 -Because $Printed
        @($NextArguments | Where-Object { $_ -match 'batch' -and $_ -cne '-UseBatchMetrics' }).Count | Should -Be 0 -Because $Printed
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $NextArguments
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -match 'UseMetricsBatch' }).Count | Should -Be 0 -Because $R2.Why
    }

    It 'goes on with a run that stopped without the switch, started again with <Name>, and the run after it starts a new run' -ForEach @(
        @{ Name = 'the switch'; Arguments = @('-UseBatchMetrics') }
        @{ Name = 'its alias'; Arguments = @('-UseMetricsBatch') }
        @{ Name = 'neither'; Arguments = @() }
    ) {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('sub-a'); NoGapIds = @('sub-a') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        @($R1.Called) | Should -Be @('sub-a') -Because 'the run stops at the subscription that met the network stop'
        # Azure answers again: the run goes on, with the other name or none, and collects what is left.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Arguments
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -match 'UseMetricsBatch' }).Count | Should -Be 0 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -match 'settings differ|Resolve-RunStart|different settings' }).Count | Should -Be 0 -Because $R2.Why
        @($R1.Called) + @($R2.Called) | Sort-Object -Unique | Should -Be @('sub-a', 'sub-b', 'sub-c')
        # The run after that one has nothing to continue and collects every subscription again.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Arguments
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        @($R3.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $R3.Why
    }

    It 'gives every inner run the switch as it was typed, through <Streams> stream(s): <Name>' -ForEach @(
        @{ Streams = 1; Name = 'the switch'; Arguments = @('-UseBatchMetrics'); Got = 'True' }
        @{ Streams = 1; Name = 'its alias'; Arguments = @('-UseMetricsBatch'); Got = 'True' }
        @{ Streams = 1; Name = 'no switch'; Arguments = @(); Got = 'False' }
        @{ Streams = 2; Name = 'the switch'; Arguments = @('-UseBatchMetrics'); Got = 'True' }
        @{ Streams = 2; Name = 'its alias'; Arguments = @('-UseMetricsBatch'); Got = 'True' }
        @{ Streams = 2; Name = 'its alias cut short, in small letters'; Arguments = @('-usemetricsb'); Got = 'True' }
        @{ Streams = 2; Name = 'its alias given as false'; Arguments = @('-UseMetricsBatch:$false'); Got = 'False' }
        @{ Streams = 2; Name = 'no switch'; Arguments = @(); Got = 'False' }
    ) {
        $Run = script:Invoke-Step -CaseHome (script:New-CaseHome) -ExtraArguments $Arguments -Streams $Streams
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        # What the stand-in inner run of each subscription wrote down that it was given.
        $Run.Given | Should -BeExactly @('sub-a', 'sub-b', 'sub-c' | ForEach-Object { '{0} {1}' -f $_, $Got }) -Because $Run.Why
        @($Run.Text | Where-Object { $_ -match 'UseMetricsBatch' }).Count | Should -Be 0 -Because $Run.Why
    }

    It 'checks Microsoft.Insights and gives the switch to every inner run in a cloud other than AzureCloud too' {
        $Run = script:Invoke-Step -CaseHome (script:New-CaseHome) -Scenario @{ Cloud = 'AzureUSGovernment' } -ExtraArguments '-UseBatchMetrics'
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        @($Run.Text | Where-Object { $_ -ceq '-UseBatchMetrics: checking the Microsoft.Insights resource provider on 3 subscription(s)...' }).Count | Should -Be 1 -Because $Run.Why
        $Run.Given | Should -BeExactly @('sub-a True', 'sub-b True', 'sub-c True') -Because $Run.Why
    }
}
