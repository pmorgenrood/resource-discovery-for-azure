# =============================================================================
# ObfuscatedIdEmptyPart.Tests.ps1
#
# An id with an empty resource group ('/resourceGroups//...') under
# -Obfuscate: the id masker keeps the empty group empty, as it keeps an empty
# name, and the writer's own shape check (Test-ObfuscatedIdShape, which a
# seeded run uses to keep a seeded id) takes that masked id. So a seeded run
# keeps the id's tokens instead of masking it again.
#
# The functions are taken from ResourceInventory.ps1 with the PowerShell AST.
# Placeholder ids only.
# =============================================================================

BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/MaskedScreen.Functions.ps1')
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
    foreach ($Name in 'Get-ObfuscationPrefix', 'New-ObfuscatedNameToken', 'Get-ObfuscationSubscriptionIndex', 'Test-RdaIdPathMaskable', 'Get-ObfuscatedResourceId', 'Test-ObfuscatedIdShape', 'Test-ObfuscatedIdKeepsSystem', 'Add-RdaObfuscationToken')
    {
        $Fn = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $false)
        . ([scriptblock]::Create($Fn.Extent.Text))
    }
    function GetLocalVersion { '0.0.0-test' }
    $script:Sub = '11111111-1111-1111-1111-111111111111'
    $Vars = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Variables' }, $false)
    . ([scriptblock]::Create("function Invoke-RunVariables { `$Obfuscate = [switch]`$true; $($Vars.Body.Extent.Text.Substring(1, $Vars.Body.Extent.Text.Length - 2)) }"))
    $Setup = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'RunInventorySetup' }, $true)
    $Build = @($Setup.Body.FindAll({ param($N) $N -is [System.Management.Automation.Language.IfStatementAst] -and $N.Clauses[0].Item1.Extent.Text -eq '$Obfuscate.IsPresent' -and $N.Extent.Text -match 'Add-RdaObfuscationToken -Rows \$TokenLoopRows' }, $true))
    if ($Build.Count -ne 1) { throw 'The token loop block of RunInventorySetup was not found.' }
    . ([scriptblock]::Create("function Invoke-DictionaryBuild { param(`$Seed) `$Obfuscate = [switch]`$true; `$ObfuscationDictionary = `$Seed; function Write-Log { param(`$Message, `$Severity) [void]`$Global:EmptyPartLog.Add(`$Message) }; $($Build[0].Extent.Text) }"))
    $Global:EmptyPartLog = [System.Collections.Generic.List[string]]::new()
    function script:Set-Run
    {
        param([string]$Id)
        Invoke-RunVariables
        $Global:Subscriptions = @([pscustomobject]@{ id = $script:Sub; name = 'Sub One' })
        $Global:ObfuscationSubscriptionIndex = $null
        $Global:Resources = @([pscustomobject]@{ id = $Id; name = ($Id -split '/')[-1]; subscriptionId = $script:Sub; resourceGroup = '' })
    }
}

AfterAll {
    Remove-Variable -Scope Global -Name ObfuscationSubscriptionTokens, ObfuscationResourceGroupTokens, Subscriptions, ObfuscationSubscriptionIndex, Resources, ResourceIdDictionary, ResourceNameDictionary, ResourceSubscriptionDictionary, ResourceResourceGroupDictionary, TagValueDictionary, FreeTextDictionary, ResourceCount, ResourceContainers, ReportName, Version, RawRepo, TableStyle, EmptyPartLog -ErrorAction SilentlyContinue
}

Describe 'A masked id with an empty resource group' {
    It 'keeps the group empty, and the writer''s own shape check takes the masked id' {
        $Id = "/subscriptions/$($script:Sub)/resourceGroups//providers/Microsoft.Web/sites/app-a"
        Set-Run -Id $Id
        Invoke-DictionaryBuild
        $Masked = $Global:ResourceIdDictionary[$Id]
        $Masked | Should -Match '^/subscriptions/prod_[0-9a-f-]{36}/resourceGroups//providers/Microsoft\.Web/sites/prod_[0-9a-f-]{36}$'
        Test-ObfuscatedIdShape -RealId $Id -MaskedId $Masked | Should -BeTrue
    }

    It 'keeps such an id in a seeded run (write, then seed)' {
        $Id = "/subscriptions/$($script:Sub)/resourceGroups//providers/Microsoft.Web/sites/app-a"
        Set-Run -Id $Id
        Invoke-DictionaryBuild
        $First = $Global:ResourceIdDictionary[$Id]
        $Map = { param($Source) $Out = @{}; foreach ($Key in $Source.Keys) { $Out[$Source[$Key]] = $Key }; $Out }
        $Seed = Join-Path ([System.IO.Path]::GetTempPath()) ('rda-emptypart-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
        @{ ResourceIdMap = (& $Map $Global:ResourceIdDictionary); ResourceNameMap = (& $Map $Global:ResourceNameDictionary); SubscriptionMap = (& $Map $Global:ResourceSubscriptionDictionary); ResourceGroupMap = (& $Map $Global:ResourceResourceGroupDictionary) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Seed -Encoding utf8
        try
        {
            Set-Run -Id $Id
            $Global:EmptyPartLog.Clear()
            Invoke-DictionaryBuild -Seed $Seed
            $Global:ResourceIdDictionary[$Id] | Should -BeExactly $First
            @($Global:EmptyPartLog | Where-Object { $_ -like '*were not kept*' }).Count | Should -Be 0
            # The seed check takes no group slot for the empty group.
            $Global:ObfuscationResourceGroupTokens.ContainsKey('') | Should -BeFalse
        }
        finally { Remove-Item -LiteralPath $Seed -ErrorAction SilentlyContinue }
    }

    It 'gives a well-formed id a token for its subscription, group and name' {
        $Id = "/subscriptions/$($script:Sub)/resourceGroups/rg-a/providers/Microsoft.Compute/virtualMachines/vm-a"
        Set-Run -Id $Id
        Invoke-DictionaryBuild
        $Global:ResourceIdDictionary[$Id] | Should -Match '^/subscriptions/prod_[0-9a-f-]{36}/resourceGroups/prod_[0-9a-f-]{36}/providers/Microsoft\.Compute/virtualMachines/prod_[0-9a-f-]{36}$'
    }
}
