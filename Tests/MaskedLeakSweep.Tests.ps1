# =============================================================================
# MaskedLeakSweep.Tests.ps1
#
# A -Obfuscate run of the real ResourceInventory.ps1 over the synthetic estate
# (Helpers/SyntheticReportZip.ps1), swept for the real values it masked: every
# member of the masked report zip, and the shareable diagnostics log the run
# writes beside it, must hold none of them. The real values are the ones the
# run's own dictionary file gives back (each real id's subscription, group and
# name parts, the subscription names, tag values and free text), plus the
# tenant id, and they are looked for as each kind of file writes them
# (Test-RdaMaskedOutputLeak: as is, JSON-escaped, CSV-quoted, HTML-encoded,
# URL-encoded, in any letter case, and in file names). A copy of a member with
# a real value written into it is found, so the sweep can fail.
#
# Offline: Az PowerShell stand-ins and made-up names only; the subscription id
# is the documentation placeholder.
#
# Run with: Invoke-Pester ./Tests/MaskedLeakSweep.Tests.ps1 -Output Detailed
# =============================================================================

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'Get-RdaRealValueSet reads the run dictionaries as globals.')]
param()

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
    # Get-RdaRealValueSet asks the run's own rule for the shape of an id.
    foreach ($Block in (Get-RdaLiveMaskFunction -RepoRoot $script:RepoRoot)) { . $Block }

    $script:Run = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot
    if ($script:Run.Exit -ne 0 -or [string]::IsNullOrEmpty($script:Run.ZipPath) -or [string]::IsNullOrEmpty($script:Run.DictionaryPath))
    {
        throw ("The masked run ended {0} with no report zip or dictionary:`n{1}" -f $script:Run.Exit, $script:Run.Console)
    }
    $script:Members = Join-Path $script:Run.WorkDir 'sweep'
    Expand-Archive -LiteralPath $script:Run.ZipPath -DestinationPath $script:Members
    $script:Files = @(Get-ChildItem -LiteralPath $script:Members -Recurse -File | ForEach-Object { $_.FullName })
    $script:Diagnostics = @(Get-ChildItem -LiteralPath (Join-Path $script:Run.WorkDir 'out') -Recurse -File -Filter 'Diagnostics_*.log' | ForEach-Object { $_.FullName })

    # The real values, as the run's dictionary file gives them back (token -> real value, per map),
    # read into the maps Get-RdaRealValueSet reads (real value -> token).
    $Dict = ConvertFrom-RdaJsonText -Text (Get-Content -LiteralPath $script:Run.DictionaryPath -Raw)
    $Read = {
        param($Map)
        $Out = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        if ($null -ne $Map) { foreach ($Token in @($Map.Keys)) { $Out[[string]$Map[$Token]] = [string]$Token } }
        , $Out
    }
    $Global:ResourceIdDictionary = & $Read $Dict['ResourceIdMap']
    $Global:ResourceNameDictionary = & $Read $Dict['ResourceNameMap']
    $Global:ResourceSubscriptionDictionary = & $Read $Dict['SubscriptionMap']
    $Global:ResourceResourceGroupDictionary = & $Read $Dict['ResourceGroupMap']
    $Global:TagValueDictionary = & $Read $Dict['TagMap']
    $Global:FreeTextDictionary = & $Read $Dict['FreeTextMap']
    $Global:ObfuscationSubscriptionTokens = $null
    $Global:ObfuscationResourceGroupTokens = $null
    $SubscriptionNames = @(if ($null -ne $Dict['SubscriptionNameMap']) { foreach ($Token in @($Dict['SubscriptionNameMap'].Keys)) { [string]$Dict['SubscriptionNameMap'][$Token] } })
    # The synthetic estate's tenant id (Helpers/SyntheticReportZip.ps1).
    $script:Real = @(Get-RdaRealValueSet -ExtraValue (@($SubscriptionNames) + @('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')))
}

AfterAll {
    Remove-RdaTestReportZip $script:Run
    foreach ($Name in @('ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary', 'TagValueDictionary', 'FreeTextDictionary', 'ObfuscationSubscriptionTokens', 'ObfuscationResourceGroupTokens'))
    {
        Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
    }
}

Describe 'A masked run holds none of the real values it masked' {
    It 'has real values of each kind to look for, a report zip with its diagnostics log, and the log beside it' {
        $script:Real | Should -Contain 'rg-demo'
        $script:Real | Should -Contain 'Demo Subscription'
        $script:Real | Should -Contain '12345678-1234-1234-1234-123456789012'
        @($script:Real).Count | Should -BeGreaterThan 20
        @($script:Files | Where-Object { (Split-Path -Leaf $_) -like 'Inventory_*.json' }).Count | Should -Be 1
        @($script:Files | Where-Object { (Split-Path -Leaf $_) -like 'Diagnostics_*.log' }).Count | Should -Be 1
        $script:Diagnostics.Count | Should -Be 1
    }

    It 'leaves no real value in any member of the masked report zip' {
        $Hits = @(Test-RdaMaskedOutputLeak -Path $script:Files -RealValue $script:Real)
        @($Hits | ForEach-Object { '{0}: {1}' -f $_.File, $_.Hits }) | Should -BeNullOrEmpty
    }

    It 'leaves no real value in the diagnostics log beside the zip' {
        $Hits = @(Test-RdaMaskedOutputLeak -Path $script:Diagnostics -RealValue $script:Real)
        @($Hits | ForEach-Object { '{0}: {1}' -f $_.File, $_.Hits }) | Should -BeNullOrEmpty
    }

    It 'finds a real value written into a copy of a member, so the sweep can fail' {
        $Inventory = @($script:Files | Where-Object { (Split-Path -Leaf $_) -like 'Inventory_*.json' })[0]
        $Copy = Join-Path $script:Run.WorkDir 'planted.json'
        Copy-Item -LiteralPath $Inventory -Destination $Copy
        Add-Content -LiteralPath $Copy -Value '"rg-demo"'
        @(Test-RdaMaskedOutputLeak -Path @($Copy) -RealValue $script:Real).Count | Should -Be 1
    }
}
