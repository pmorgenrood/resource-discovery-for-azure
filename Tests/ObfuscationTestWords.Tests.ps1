# =============================================================================
# ObfuscationTestWords.Tests.ps1
#
# Under -Obfuscate a token starts with 'nonprod_' when the real value looks
# like a test one, else with 'prod_'. A value is a test one when it holds one
# of the words dev, test, qa, tst, development, non-prod, uat, nonprod, np,
# stg, staging, sandbox, sbx, demo or perf as a whole word (a word ends at the
# start or end of the value or at any character that is not a letter or a
# digit, so '_' splits words as '-' does), or a d-, t- or s- hint at the start
# or after a '-' or '_' (with '_' in place of either '-'). 'dr' is not one of
# the words: a disaster recovery copy is 'prod_'.
#
# The rule is written in the name, subscription, resource group and tag value
# steps of ResourceInventory.ps1 and in Protect-FreeTextValue; every copy must
# be the one in Get-ObfuscationPrefix.
#
# The functions are taken from ResourceInventory.ps1 and
# Functions/ResourceInventory.Functions.ps1 with the PowerShell AST.
# Made-up names and placeholder ids only.
#
# Run with: Invoke-Pester ./Tests/ObfuscationTestWords.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $Root = Split-Path $PSScriptRoot -Parent
    $script:RiPath = Join-Path $Root 'ResourceInventory.ps1'
    $script:FnPath = Join-Path $Root 'Functions/ResourceInventory.Functions.ps1'
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:RiPath, [ref]$null, [ref]$null)
    foreach ($Name in 'Get-ObfuscationPrefix', 'New-ObfuscatedNameToken', 'Get-ObfuscationSubscriptionIndex', 'Test-RdaTenantScopeIdMaskable', 'Get-ObfuscatedResourceId', 'Test-ObfuscatedIdShape', 'New-ObfuscatedRowIdWithoutId', 'Add-RdaObfuscationToken', 'Protect-RdaCollectorRow')
    {
        $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $false))
        if ($Fn.Count -ne 1) { throw "Function $Name was not found in ResourceInventory.ps1." }
        . ([scriptblock]::Create($Fn[0].Extent.Text))
    }
    $FnAst = [System.Management.Automation.Language.Parser]::ParseFile($script:FnPath, [ref]$null, [ref]$null)
    $FreeText = @($FnAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -like '*Protect-FreeTextValue' }, $false))
    if ($FreeText.Count -ne 1) { throw 'Protect-FreeTextValue was not found in Functions/ResourceInventory.Functions.ps1.' }
    . ([scriptblock]::Create($FreeText[0].Extent.Text))
    function GetLocalVersion { '0.0.0-test' }
    $Vars = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Variables' }, $false)
    . ([scriptblock]::Create("function Invoke-RunVariables { `$Obfuscate = [switch]`$true; $($Vars.Body.Extent.Text.Substring(1, $Vars.Body.Extent.Text.Length - 2)) }"))

    $script:Guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    $script:SubA = '11111111-1111-1111-1111-111111111111'
    $script:SubB = '22222222-2222-2222-2222-222222222222'

    # The -match patterns of a file whose text holds the rule's word list or
    # its d-/t-/s- hint.
    function script:Get-RulePattern
    {
        param([System.Management.Automation.Language.Ast]$Tree)
        @($Tree.FindAll({
                    param($N)
                    $N -is [System.Management.Automation.Language.BinaryExpressionAst] -and
                    $N.Operator -eq [System.Management.Automation.Language.TokenKind]::Imatch -and
                    $N.Right -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                    ($N.Right.Value.Contains('(dev|test|qa') -or $N.Right.Value.Contains('([dts])'))
                }, $true) | ForEach-Object { $_.Right.Value })
    }
    $PrefixFn = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Get-ObfuscationPrefix' }, $false)
    $script:RulePatterns = @(script:Get-RulePattern $PrefixFn)
    $script:RiPatterns = @(script:Get-RulePattern $Ast)
    $script:FnPatterns = @(script:Get-RulePattern $FnAst)
}

AfterAll {
    Remove-Variable -Scope Global -Name ObfuscationSubscriptionTokens, ObfuscationResourceGroupTokens, Subscriptions, ObfuscationSubscriptionIndex, Resources, ResourceIdDictionary, ResourceNameDictionary, ResourceSubscriptionDictionary, ResourceResourceGroupDictionary, TagValueDictionary, FreeTextDictionary, ResourceCount, ResourceContainers, ReportName, Version, RawRepo, TableStyle -ErrorAction SilentlyContinue
}

Describe 'The test words of the prod_/nonprod_ rule' {
    It 'gives ''<Value>'' the front <Prefix>' -ForEach @(
        @{ Value = 'web-stg-01'; Prefix = 'nonprod_' }
        @{ Value = 'app-np-02'; Prefix = 'nonprod_' }
        @{ Value = 'sandbox-vm1'; Prefix = 'nonprod_' }
        @{ Value = 'Demo Subscription'; Prefix = 'nonprod_' }
        @{ Value = 'perf-lab-01'; Prefix = 'nonprod_' }
        @{ Value = 'sbx-01'; Prefix = 'nonprod_' }
        @{ Value = 'STAGING'; Prefix = 'nonprod_' }
        @{ Value = 'web_dev_01'; Prefix = 'nonprod_' }
        @{ Value = 'vm_qa'; Prefix = 'nonprod_' }
        @{ Value = 'rg_s_01'; Prefix = 'nonprod_' }
        @{ Value = 'd_app01'; Prefix = 'nonprod_' }
        @{ Value = 'rg-t_01'; Prefix = 'nonprod_' }
        @{ Value = 'web-dev-01'; Prefix = 'nonprod_' }
        @{ Value = 'rg-s-01'; Prefix = 'nonprod_' }
        @{ Value = 'dr-site-01'; Prefix = 'prod_' }
        @{ Value = 'rg_dr_01'; Prefix = 'prod_' }
        @{ Value = 'performance-vm'; Prefix = 'prod_' }
        @{ Value = 'npm-cache'; Prefix = 'prod_' }
        @{ Value = 'demonstration'; Prefix = 'prod_' }
        @{ Value = 'stgaccount01'; Prefix = 'prod_' }
        @{ Value = 'web_dev1'; Prefix = 'prod_' }
        @{ Value = 'webapp01'; Prefix = 'prod_' }
        @{ Value = 'ads-01'; Prefix = 'prod_' }
    ) {
        Get-ObfuscationPrefix $Value | Should -BeExactly $Prefix
    }

    It 'is one rule: every copy in ResourceInventory.ps1 and Protect-FreeTextValue is the one in Get-ObfuscationPrefix' {
        $script:RulePatterns.Count | Should -Be 2
        $script:RiPatterns.Count | Should -BeGreaterThan 2
        $script:FnPatterns.Count | Should -BeGreaterThan 0
        foreach ($Pattern in @($script:RiPatterns) + @($script:FnPatterns))
        {
            $script:RulePatterns -ccontains $Pattern | Should -BeTrue -Because "'$Pattern' is a copy of the rule"
        }
    }
}

Describe 'The test words in each masked field' {
    BeforeEach {
        Invoke-RunVariables
        $Global:Subscriptions = @([pscustomobject]@{ id = $script:SubA; name = 'Sandbox Sub' }, [pscustomobject]@{ id = $script:SubB; name = 'Core Sub' })
        $Global:ObfuscationSubscriptionIndex = $null
        $script:IdTest = "/subscriptions/$($script:SubA)/resourceGroups/rg_stg/providers/Microsoft.Compute/virtualMachines/web_dev_01"
        $script:IdProd = "/subscriptions/$($script:SubB)/resourceGroups/rg-core/providers/Microsoft.Compute/virtualMachines/performance-vm"
        Add-RdaObfuscationToken -Rows @(
            [pscustomobject]@{ id = $script:IdTest; name = 'web_dev_01'; subscriptionId = $script:SubA; resourceGroup = 'rg_stg' }
            [pscustomobject]@{ id = $script:IdProd; name = 'performance-vm'; subscriptionId = $script:SubB; resourceGroup = 'rg-core' }
        )
    }

    It 'gives the name, subscription and resource group of a test resource nonprod_ tokens, in its row and in its masked id' {
        $Global:ResourceNameDictionary[$script:IdTest] | Should -Match ('^nonprod_' + $script:Guid + '$')
        $Global:ResourceSubscriptionDictionary[$script:IdTest] | Should -Match ('^nonprod_' + $script:Guid + '$')
        $Global:ResourceResourceGroupDictionary[$script:IdTest] | Should -Match ('^nonprod_' + $script:Guid + '$')
        $Global:ResourceIdDictionary[$script:IdTest] | Should -Match ('^/subscriptions/nonprod_' + $script:Guid + '/resourceGroups/nonprod_' + $script:Guid + '/providers/Microsoft\.Compute/virtualMachines/nonprod_' + $script:Guid + '$')
    }

    It 'gives a resource whose names hold no test word prod_ tokens' {
        $Global:ResourceNameDictionary[$script:IdProd] | Should -Match ('^prod_' + $script:Guid + '$')
        $Global:ResourceSubscriptionDictionary[$script:IdProd] | Should -Match ('^prod_' + $script:Guid + '$')
        $Global:ResourceResourceGroupDictionary[$script:IdProd] | Should -Match ('^prod_' + $script:Guid + '$')
        $Global:ResourceIdDictionary[$script:IdProd] | Should -Match ('^/subscriptions/prod_' + $script:Guid + '/resourceGroups/prod_' + $script:Guid + '/providers/Microsoft\.Compute/virtualMachines/prod_' + $script:Guid + '$')
    }

    It 'gives a tag value with a test word a nonprod_ token, and one without a prod_ token' {
        $Row = @{ ID = $script:IdProd; Name = 'performance-vm'; Subscription = 'Core Sub'; ResourceGroup = 'rg-core'; Tags = @([pscustomobject]@{ Name = 'env'; Value = 'staging' }, [pscustomobject]@{ Name = 'team'; Value = 'performance' }) }
        Protect-RdaCollectorRow -Rows @($Row) -Collector 'VirtualMachines'
        $Row.Tags[0].Value | Should -Match ('^nonprod_' + $script:Guid + '$')
        $Row.Tags[1].Value | Should -Match ('^prod_' + $script:Guid + '$')
    }

    It 'gives a free-text value with a test word a nonprod_ token, and one without a prod_ token' {
        Protect-FreeTextValue 'Sandbox team' | Should -Match ('^nonprod_' + $script:Guid + '$')
        Protect-FreeTextValue 'Performance team' | Should -Match ('^prod_' + $script:Guid + '$')
    }
}
