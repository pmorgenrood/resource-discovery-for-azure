# Requires -Modules Pester
# =============================================================================
# CollectorLoopMemory.Tests.ps1
#
# When the collector loop of ResourceInventory.ps1 (CreateResourceJobs) makes
# .NET free memory: after a collector that returned rows, and not after one that
# returned none.
#
# WHY THIS TEST EXISTS
# --------------------
# [System.GC]::Collect() stops the process until all memory is walked, and that
# takes longer the more rows the run holds. Most of the collectors find nothing
# in a subscription, and one that returned no row left nothing to free. A
# collection after each of them adds idle time to every subscription of a run. A
# loop that never collects lets the rows of the large collectors pile up.
#
# The step reads what a collector returned. A caller's session may have strict
# mode on (Set-StrictMode -Version Latest), where reading the first row of an empty
# list is an error: it would end the loop at the first collector with no row, and
# the rest of the subscription would be missing from the report.
#
# The real function is taken out of ResourceInventory.ps1 and run on a folder of
# small collectors, with the collection replaced by a counter. ResourceInventory.ps1
# is also run whole, from a session with strict mode on and from one without, against
# offline stand-ins (Tests/Helpers/EntryScriptRun.ps1). A run of
# Run-AllSubscriptions.ps1 from a session with strict mode on ends before its first
# collector; it calls the same loop, so the first test covers it. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/CollectorLoopMemory.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:Script = Join-Path (Split-Path $PSScriptRoot -Parent) 'ResourceInventory.ps1'
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Script, [ref]$null, [ref]$null)
    $script:Loop = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'CreateResourceJobs' }, $true))[0].Extent.Text
    $script:SmaBefore = Get-Variable -Name 'SmaResources' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    $script:FailuresBefore = Get-Variable -Name 'CollectorFailures' -Scope Global -ValueOnly -ErrorAction SilentlyContinue

    $script:Folder = Join-Path $TestDrive 'loop'
    $null = New-Item -Path (Join-Path $script:Folder 'Services') -ItemType Directory -Force
    foreach ($Collector in @(
            @{ Name = 'TwoRows'; Body = '[ordered]@{ Name = ''a'' }; [ordered]@{ Name = ''b'' }' }
            @{ Name = 'OneRow'; Body = '[ordered]@{ Name = ''c'' }' }
            @{ Name = 'NullFirst'; Body = '$null; [ordered]@{ Name = ''d'' }' }
            @{ Name = 'Nothing'; Body = '' }
            @{ Name = 'NullOnly'; Body = '$null' }
            @{ Name = 'EmptyList'; Body = '@()' }
            @{ Name = 'Failing'; Body = 'throw ''stand-in: this collector fails''' }
        ))
    {
        Set-Content -LiteralPath (Join-Path $script:Folder ('Services/{0}.ps1' -f $Collector.Name)) -Encoding utf8 -Value ("param(`$Sub, `$Resources, `$Task, `$ResourceIdDictionary)`n{0}" -f $Collector.Body)
    }
    # The function, with stand-ins for what it calls and a counter in the place of the collection.
    $script:Runner = Join-Path $script:Folder 'run-loop.ps1'
    Set-Content -LiteralPath $script:Runner -Encoding utf8 -Value (@(
            'param([switch]$Strict)'
            'if ($Strict) { Set-StrictMode -Version Latest }'
            '$Service = @(); $Obfuscate = [switch]$false; $Resources = @(); $Subscriptions = @(); $SubscriptionID = ''the-subscription'''
            '$CollectedAfter = [System.Collections.Generic.List[string]]::new()'
            'function Write-Log { }'
            'function Write-RdaProgress { }'
            'function Get-RdaErrorFacts { '''' }'
            'function Hide-RdaProxySignIn { param($Text) $Text }'
            'function Protect-RdaText { param([string]$Text) $Text }'
            'function Add-TestCollection { $CollectedAfter.Add($ModName) }'
            $script:Loop.Replace('[System.GC]::Collect()', 'Add-TestCollection')
            '$script:CollectorFailuresThisRun = @()'
            '$null = CreateResourceJobs'
            '$CollectedAfter'
        ) -join "`n")
}

AfterAll {
    $Global:SmaResources = $script:SmaBefore
    $Global:CollectorFailures = $script:FailuresBefore
}

Describe 'The collector loop' {

    It 'frees memory after a collector that returned rows, and not after one that returned none or failed (caller''s strict mode: <Strict>)' -ForEach @(@{ Strict = $false }, @{ Strict = $true }) {
        $Global:CollectorFailures = @()
        $script:Loop.Contains('[System.GC]::Collect()', [System.StringComparison]::Ordinal) | Should -BeTrue
        @(& $script:Runner -Strict:$Strict | Sort-Object) | Should -Be @('NullFirst', 'OneRow', 'TwoRows')
        # Only the collector that fails is named: the loop goes on after each of the others.
        @($Global:CollectorFailures | ForEach-Object { $_.Module }) | Should -Be @('Failing')
        # The rows are kept for the report all the same.
        @($Global:SmaResources.TwoRows).Count | Should -Be 2
        @($Global:SmaResources.OneRow).Count | Should -Be 1
        @($Global:SmaResources.PSObject.Properties.Name | Sort-Object) | Should -Be @('EmptyList', 'Failing', 'Nothing', 'NullFirst', 'NullOnly', 'OneRow', 'TwoRows')
    }
}

Describe 'A run of ResourceInventory.ps1 from a session with strict mode on' -Skip:([bool]$IsWindows) {

    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/EntryScriptRun.ps1')
        $script:Tool = New-RdaEntryScriptTool -TestBase (Join-Path $TestDrive 'entry')
    }

    It 'starts every collector and writes the rows of the collectors after an empty one' {
        $Plain = Invoke-RdaEntryScript -Tool $script:Tool -Entry DirectOne
        $Strict = Invoke-RdaEntryScript -Tool $script:Tool -Entry DirectOne -Strict
        $Plain.ExitCode | Should -Be 0 -Because $Plain.Console
        $Plain.Collectors | Should -BeGreaterThan 50
        $Strict.Collectors | Should -Be $Plain.Collectors -Because $Strict.Console
        $Plain.Rows.AVDUsers | Should -Be 2
        $Strict.Rows.AVDUsers | Should -Be 2 -Because $Strict.Console
    }
}
