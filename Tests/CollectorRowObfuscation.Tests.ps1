# =============================================================================
# CollectorRowObfuscation.Tests.ps1
#
# Offline tests of the -Obfuscate step that masks each collector's rows in
# ResourceInventory.ps1 (CreateResourceJobs). Under the output contract every
# masked id is an ARM-shaped path whose parts are prod_/nonprod_ tokens, and
# a row's Subscription, ResourceGroup and Name are the tokens of its own id
# path. A row whose id the token loop did not mask, and a row whose ID is
# empty, must get such a path too: never a flat token, never an empty ID.
# The step adds no field a row lacks: a row with no ID, Name, Subscription
# or ResourceGroup field keeps none, as its plain row does.
#
# The step is taken from ResourceInventory.ps1 with the PowerShell AST and run
# against the run's dictionaries set up here. Generic names and the
# documentation placeholder subscription id only.
#
# Run with: Invoke-Pester ./Tests/CollectorRowObfuscation.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers/ContractIdPattern.ps1')
    $Script = Join-Path (Split-Path $PSScriptRoot -Parent) 'ResourceInventory.ps1'
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
    foreach ($Name in @('Get-ObfuscationPrefix', 'New-ObfuscatedNameToken', 'Get-ObfuscationSubscriptionIndex', 'Test-RdaTenantScopeIdMaskable', 'Get-ObfuscatedResourceId', 'Test-ObfuscatedIdShape', 'New-ObfuscatedRowIdWithoutId', 'Protect-RdaCollectorRow'))
    {
        $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $false))
        # A missing helper fails the tests that need it, not the whole file.
        if ($Fn.Count -eq 1) { . ([scriptblock]::Create($Fn[0].Extent.Text)) }
    }
    $Step = @($Ast.FindAll({
                param($N)
                $N -is [System.Management.Automation.Language.IfStatementAst] -and
                $N.Clauses[0].Item1.Extent.Text -eq '$Obfuscate.IsPresent' -and
                $N.Clauses[0].Item2.Extent.Text -match '^\{\s*(foreach \(\$resourceItem in \$Result\)|Protect-RdaCollectorRow -Rows \$Result -Collector \$ModName\s*\})'
            }, $true))
    if ($Step.Count -ne 1) { throw 'The -Obfuscate step over the collector rows was not found in ResourceInventory.ps1.' }
    . ([scriptblock]::Create("function Invoke-RowMasking { param(`$Result, `$ModName) `$Obfuscate = [switch]`$true; $($Step[0].Extent.Text); return `$Result }"))

    $script:Sub = '12345678-1234-1234-1234-123456789012'   # Azure docs placeholder
    $script:SubName = 'Demo Subscription'
    $script:Contract = Get-RdaContractIdPattern
    $script:Token = '^(prod|nonprod)_(databricks_|aks_|vmss_)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

    # The run's dictionaries as Variables (ResourceInventory.ps1) builds them:
    # keyed by real id, ignoring case.
    function Reset-ObfuscationState
    {
        $Global:Subscriptions = @([pscustomobject]@{ id = $script:Sub; name = $script:SubName })
        $Global:ResourceIdDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceNameDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceSubscriptionDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceResourceGroupDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ObfuscationSubscriptionTokens = @{}
        $Global:ObfuscationResourceGroupTokens = @{}
        $Global:ObfuscationSubscriptionIndex = $null
        $script:RdaNoIdRowsSeen = $null
    }

    function New-Row
    {
        param([string]$Id, [string]$Name = 'plan-a', [string]$Rg = 'rg-demo')
        @{ ID = $Id; Name = $Name; Subscription = $script:SubName; ResourceGroup = $Rg; Tags = @{ owner = 'team' } }
    }

    # The row's Subscription, ResourceGroup and Name are the tokens of its own id.
    function Assert-FieldsMatchPath
    {
        param($Row)
        $Parts = $Row.ID -split '/'
        $Row.Subscription | Should -BeExactly $Parts[2]
        $Row.ResourceGroup | Should -BeExactly $Parts[4]
        $Row.Name | Should -BeExactly $Parts[-1]
    }
}

AfterAll {
    foreach ($Name in @('Subscriptions', 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary', 'ObfuscationSubscriptionTokens', 'ObfuscationResourceGroupTokens', 'ObfuscationSubscriptionIndex'))
    {
        Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
    }
}

Describe 'Masking the collector rows under -Obfuscate' {
    BeforeEach { Reset-ObfuscationState }

    It 'keeps the token loop''s masked id and tokens for a discovered resource (control)' {
        $Id = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.web/serverfarms/plan-a"
        $Masked = Get-ObfuscatedResourceId -ResourceId $Id
        $Global:ResourceIdDictionary[$Id] = $Masked
        $Row = @(Invoke-RowMasking -Result @(New-Row -Id $Id) -ModName 'AppServicePlan')[0]
        $Row.ID | Should -BeExactly $Masked
        Assert-FieldsMatchPath $Row
    }

    It 'keeps the token loop''s masked id for a row whose collector gives the id in other casing' {
        $Id = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.web/serverfarms/plan-a"
        $Masked = Get-ObfuscatedResourceId -ResourceId $Id
        $Global:ResourceIdDictionary[$Id] = $Masked
        $Row = @(Invoke-RowMasking -Result @(New-Row -Id "/subscriptions/$script:Sub/resourceGroups/RG-Demo/providers/Microsoft.Web/serverFarms/Plan-A") -ModName 'AppServicePlan')[0]
        $Row.ID | Should -BeExactly $Masked
        Assert-FieldsMatchPath $Row
    }

    It 'gives a row whose id the token loop did not mask a masked ARM path, not a flat token' {
        $Id = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.web/serverfarms/plan-b"
        $Row = @(Invoke-RowMasking -Result @(New-Row -Id $Id -Name 'plan-b') -ModName 'AppServicePlan')[0]
        $Row.ID | Should -Match $script:Contract
        $Row.ID | Should -Not -Match 'plan-b|rg-demo|12345678-1234'
        Assert-FieldsMatchPath $Row
        $Global:ResourceIdDictionary[$Id] | Should -BeExactly $Row.ID -Because 'consumption rows of the same resource reuse this id'
    }

    It 'uses the run''s subscription and resource group tokens for that row, the ones the other rows of the group get' {
        $Other = Get-ObfuscatedResourceId -ResourceId "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.compute/virtualmachines/vm-a"
        $Id = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.web/serverfarms/plan-b"
        $Row = @(Invoke-RowMasking -Result @(New-Row -Id $Id -Name 'plan-b') -ModName 'AppServicePlan')[0]
        ($Row.ID -split '/')[2] | Should -BeExactly ($Other -split '/')[2]
        ($Row.ID -split '/')[4] | Should -BeExactly ($Other -split '/')[4]
    }

    It 'gives a dev-named row nonprod_ tokens' {
        $Id = "/subscriptions/$script:Sub/resourcegroups/rg-dev/providers/microsoft.web/serverfarms/plan-dev"
        $Row = @(Invoke-RowMasking -Result @(New-Row -Id $Id -Name 'plan-dev' -Rg 'rg-dev') -ModName 'AppServicePlan')[0]
        $Row.ResourceGroup | Should -Match '^nonprod_'
        $Row.Name | Should -Match '^nonprod_'
    }

    It 'gives a row with no id a non-empty masked ARM path in its own subscription and resource group, and clears its tags' {
        $Other = Get-ObfuscatedResourceId -ResourceId "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.compute/virtualmachines/vm-a"
        foreach ($Empty in @($null, ''))
        {
            $Row = @(Invoke-RowMasking -Result @(New-Row -Id $Empty) -ModName 'AppServicePlan')[0]
            $Row.ID | Should -Not -BeNullOrEmpty
            $Row.ID | Should -Match $script:Contract
            $Row.ID | Should -Match '/providers/rda\.noid/appserviceplan/'
            Assert-FieldsMatchPath $Row
            $Row.Subscription | Should -BeExactly ($Other -split '/')[2]
            $Row.ResourceGroup | Should -BeExactly ($Other -split '/')[4]
            $Row.Tags | Should -BeNullOrEmpty
        }
    }

    It 'records a row with no id in the id dictionary, so ResourceIdMap holds its id and reverses it to its subscription' {
        $Row = @(Invoke-RowMasking -Result @(New-Row -Id '') -ModName 'AppServicePlan')[0]
        $Keys = @($Global:ResourceIdDictionary.Keys | Where-Object { $Global:ResourceIdDictionary[$_] -ceq $Row.ID })
        $Keys.Count | Should -Be 1 -Because 'the dictionary file writes one ResourceIdMap entry per id'
        $Keys[0] | Should -Match ('^/subscriptions/' + [regex]::Escape($script:Sub) + '/resourcegroups/rg-demo/providers/rda\.noid/appserviceplan/plan-a~[0-9a-f]{8}$')
        $Global:ResourceNameDictionary[$Keys[0]] | Should -BeExactly $Row.Name
        $Global:ResourceSubscriptionDictionary[$Keys[0]] | Should -BeExactly $Row.Subscription
        $Global:ResourceResourceGroupDictionary[$Keys[0]] | Should -BeExactly $Row.ResourceGroup
    }

    It 'warns when a row with no id names a display name two subscriptions share' {
        $Global:Subscriptions = @([pscustomobject]@{ id = $script:Sub; name = $script:SubName }, [pscustomobject]@{ id = '22222222-2222-2222-2222-222222222222'; name = $script:SubName })
        $Global:ObfuscationSubscriptionIndex = $null
        $script:Warned = [System.Collections.Generic.List[string]]::new()
        # A Write-Log that is in the session already (the tool's own, loaded by a test file that ran
        # first) is put back after the stand-in, so the test files that follow still find it.
        # Its script block is kept, not the command: the command object follows the stand-in.
        $WriteLogCommand = Get-Command -Name Write-Log -CommandType Function -ErrorAction SilentlyContinue
        $WriteLogAtStart = if ($null -ne $WriteLogCommand) { $WriteLogCommand.ScriptBlock } else { $null }
        function global:Write-Log { param($Message, $Severity) if ($Severity -eq 'Warning') { $script:Warned.Add([string]$Message) } }
        $script:RdaNoIdNameIndex = $null
        try { $null = Invoke-RowMasking -Result @((New-Row -Id ''), (New-Row -Id '' -Name 'plan-b'), (New-Row -Id '' -Name 'plan-c')) -ModName 'AppServicePlan' }
        finally
        {
            Remove-Item -Path 'Function:\Write-Log' -ErrorAction SilentlyContinue
            if ($null -ne $WriteLogAtStart) { Set-Item -Path 'Function:\global:Write-Log' -Value $WriteLogAtStart }
        }
        ($script:Warned -join "`n") | Should -Match 'which 2 subscriptions share'
        @($script:Warned | Where-Object { $_ -match 'which 2 subscriptions share' }).Count | Should -Be 1 -Because 'it is said once per name'
    }

    It 'gives two rows with no id two ids' {
        $Rows = @(Invoke-RowMasking -Result @((New-Row -Id ''), (New-Row -Id '')) -ModName 'AppServicePlan')
        $Rows[0].ID | Should -Not -Be $Rows[1].ID
        @($Global:ResourceIdDictionary.Keys | Where-Object { $_ -match '~[0-9a-f]{8}-2$' }).Count | Should -Be 1 -Because 'the second row with the same four values adds -2'
    }

    It 'keeps no list of the real names of rows with no id, since nothing reads one' {
        $Global:RdaNoIdRealNames = $null
        $null = Invoke-RowMasking -Result @(New-Row -Id '' -Name 'plan-secret-a') -ModName 'AppServicePlan'
        $Global:RdaNoIdRealNames | Should -BeNullOrEmpty -Because 'a real name kept where no code reads it only adds a copy to protect'
        $Products = @(Get-ChildItem -LiteralPath (Split-Path $PSScriptRoot -Parent) -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -notmatch '[\\/]Tests[\\/]' })
        @($Products | Select-String -SimpleMatch 'RdaNoIdRealNames').Count | Should -Be 0 -Because 'the variable was the old diagnostics scrub''s input, and that scrub is gone'
    }

    It 'hashes with SHA256.Create and ComputeHash, not SHA256.HashData or Convert.ToHexString, which need .NET 5 (PowerShell 7.1), while the scripts accept PowerShell 7.0' {
        $Ast = (Get-Command -Name New-ObfuscatedRowIdWithoutId -CommandType Function).ScriptBlock.Ast
        $Members = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.MemberExpressionAst] }, $true) | ForEach-Object { [string]$_.Member })
        $Members | Should -Contain 'ComputeHash'
        $Members | Should -Not -Contain 'HashData'
        $Members | Should -Not -Contain 'ToHexString'
    }

    It 'gives the same row with no id the same stand-in id in the next run' {
        $null = Invoke-RowMasking -Result @(New-Row -Id '') -ModName 'AppServicePlan'
        $First = @($Global:ResourceIdDictionary.Keys)
        Reset-ObfuscationState
        $null = Invoke-RowMasking -Result @(New-Row -Id '') -ModName 'AppServicePlan'
        @($Global:ResourceIdDictionary.Keys) | Should -Be $First
    }

    It 'keeps a seeded run''s masked id for the same row with no id' {
        $Row1 = @(Invoke-RowMasking -Result @(New-Row -Id '') -ModName 'AppServicePlan')[0]
        $StandIn = @($Global:ResourceIdDictionary.Keys)[0]
        Reset-ObfuscationState
        $Global:ResourceIdDictionary[$StandIn] = $Row1.ID
        $Row2 = @(Invoke-RowMasking -Result @(New-Row -Id '') -ModName 'AppServicePlan')[0]
        $Row2.ID | Should -BeExactly $Row1.ID
        Assert-FieldsMatchPath $Row2
        $Global:ResourceNameDictionary[$StandIn] | Should -BeExactly $Row2.Name -Because 'the dictionary file can reverse the reused id''s name'
        $Global:ResourceSubscriptionDictionary[$StandIn] | Should -BeExactly $Row2.Subscription
        $Global:ResourceResourceGroupDictionary[$StandIn] | Should -BeExactly $Row2.ResourceGroup
    }

    It 'gives a row with no id, subscription or group still a full masked path' {
        $Row = @(Invoke-RowMasking -Result @(@{ ID = ''; Name = ''; Subscription = ''; ResourceGroup = '' }) -ModName 'AppServicePlan')[0]
        $Row.ID | Should -Match $script:Contract
        Assert-FieldsMatchPath $Row
    }

    It 'never writes a token without a prod_ or nonprod_ start' {
        $Id = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.web/serverfarms/plan-c"
        $Global:ResourceIdDictionary[$Id] = ''
        $Global:ResourceNameDictionary[$Id] = ''
        $Rows = @(Invoke-RowMasking -Result @((New-Row -Id $Id -Name 'plan-c'), (New-Row -Id '')) -ModName 'AppServicePlan')
        foreach ($Row in $Rows)
        {
            $Row.ID | Should -Match $script:Contract
            foreach ($F in @('Name', 'Subscription', 'ResourceGroup')) { $Row.$F | Should -Match $script:Token }
        }
    }
}

# A masked row has the same fields as the same row unmasked: the step masks
# the ID, Name, Subscription and ResourceGroup a row has, and adds none of
# them to a row that has no such field (the Azure Red Hat OpenShift, NetApp
# volume and Automation rows have no Name).
Describe 'Masking the collector rows keeps each row''s fields' {
    BeforeAll {
        $script:Root = Split-Path $PSScriptRoot -Parent
        # The functions file makes the tool's Write-Log in the global scope. AfterAll takes it away again and
        # puts back the one the session had, by its script block: the command object follows the new function.
        $WriteLogCommand = Get-Command -Name Write-Log -CommandType Function -ErrorAction SilentlyContinue
        $script:WriteLogBefore = if ($null -ne $WriteLogCommand) { $WriteLogCommand.ScriptBlock } else { $null }
        $FunctionsFile = Join-Path $script:Root 'Functions/ResourceInventory.Functions.ps1'
        . $FunctionsFile
        # The id shape, matched with case: every id these tests make is lower case.
        $script:ContractExact = (Get-RdaContractIdPattern).Replace('(?i)', '')
        function Assert-ContractId { param([string]$Id) $Id | Should -MatchExactly $script:ContractExact }
        function Assert-Token { param([string]$Value) $Value | Should -MatchExactly $script:Token }

        function Get-KeyList
        {
            param($Row)
            $Keys = [string[]]@($Row.Keys | ForEach-Object { [string]$_ })
            [Array]::Sort($Keys, [System.StringComparer]::Ordinal)
            $List = ''
            foreach ($K in $Keys) { $List = $List + ',' + $K }
            return $List.TrimStart(',')
        }

        # Every row literal of every collector: a hashtable with an 'ID' key,
        # read with the PowerShell AST, as file, line and its keys.
        $script:RowShapes = foreach ($File in Get-ChildItem -LiteralPath (Join-Path $script:Root 'Services') -Recurse -File | Where-Object { $_.Extension -ceq '.ps1' })
        {
            $FileAst = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$null, [ref]$null)
            foreach ($Ht in $FileAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.HashtableAst] }, $true))
            {
                $Keys = @($Ht.KeyValuePairs | ForEach-Object { $_.Item1.Extent.Text.Trim("'", '"') })
                if ($Keys -contains 'ID') { [pscustomobject]@{ File = $File.Name; Where = $File.Name + ':' + $Ht.Extent.StartLineNumber; Keys = $Keys } }
            }
        }

        # The real collector, as CreateResourceJobs calls it: plain with no
        # dictionary, masked with the run's id dictionary.
        function Invoke-Collector
        {
            param([string]$Path, $Records, [switch]$Masked)
            $Global:FreeTextDictionary = if ($Masked) { New-Object 'System.Collections.Generic.Dictionary[string,string]' } else { $null }
            $Dict = if ($Masked) { $Global:ResourceIdDictionary } else { $null }
            return , @(& (Join-Path $script:Root $Path) -Sub $Global:Subscriptions -Resources @($Records) -Task 'Processing' -ResourceIdDictionary $Dict)
        }

        function New-Record
        {
            param([string]$Type, [string]$Name, [string]$Path, $Properties)
            [pscustomobject]@{
                TYPE           = $Type
                id             = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/$Path"
                NAME           = $Name
                RESOURCEGROUP  = 'rg-demo'
                LOCATION       = 'eastus'
                subscriptionId = $script:Sub
                PROPERTIES     = $Properties
            }
        }
    }

    AfterAll {
        Remove-Variable -Name 'FreeTextDictionary' -Scope Global -ErrorAction SilentlyContinue
        Remove-Item -Path 'Function:\Write-Log' -ErrorAction SilentlyContinue
        if ($null -ne $script:WriteLogBefore) { Set-Item -Path 'Function:\global:Write-Log' -Value $script:WriteLogBefore }
    }

    BeforeEach { Reset-ObfuscationState }

    It 'finds the collector rows that have no Name field' {
        # The rows the cases below cover; a new one must be added to them.
        $NoName = [string[]]@($script:RowShapes | Where-Object { $_.Keys -notcontains 'Name' } | ForEach-Object { $_.File })
        [Array]::Sort($NoName, [System.StringComparer]::Ordinal)
        $NoName | Should -Be @('ARO.ps1', 'AutomationAcc.ps1', 'AutomationAcc.ps1', 'NetApp.ps1')
    }

    It 'adds no field to a row of any collector shape (<Kind> id)' -ForEach @(
        @{ Kind = 'masked' }
        @{ Kind = 'new' }
        @{ Kind = 'no' }
    ) {
        $Shapes = @($script:RowShapes)
        $Shapes.Count | Should -BeGreaterThan 50
        $Gained = [System.Collections.Generic.List[string]]::new()
        foreach ($Shape in $Shapes)
        {
            Reset-ObfuscationState
            $Id = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.test/things/row-a"
            if ($Kind -eq 'masked') { $Global:ResourceIdDictionary[$Id] = Get-ObfuscatedResourceId -ResourceId $Id }
            $Row = @{}
            foreach ($K in $Shape.Keys) { $Row[$K] = 'value-a' }
            $Row.ID = if ($Kind -eq 'no') { '' } else { $Id }
            if ($Row.ContainsKey('Subscription')) { $Row.Subscription = $script:SubName }
            $Before = Get-KeyList $Row
            $Out = @(Invoke-RowMasking -Result @($Row) -ModName 'Things')[0]
            if ((Get-KeyList $Out) -cne $Before) { $Gained.Add($Shape.Where) }
            Assert-ContractId $Out.ID
        }
        $Gained | Should -BeNullOrEmpty -Because 'a masked row has the fields of its plain row'
    }

    It 'masks the fields a row has and adds none it lacks, for a row with no <Missing> (<Kind> id)' -ForEach @(
        foreach ($Missing in @('Name', 'Subscription', 'ResourceGroup'))
        {
            foreach ($Kind in @('masked', 'new', 'no')) { @{ Missing = $Missing; Kind = $Kind } }
        }
    ) {
        $Id = "/subscriptions/$script:Sub/resourcegroups/rg-demo/providers/microsoft.test/things/row-a"
        if ($Kind -eq 'masked') { $Global:ResourceIdDictionary[$Id] = Get-ObfuscatedResourceId -ResourceId $Id }
        $Row = New-Row -Id $(if ($Kind -eq 'no') { '' } else { $Id }) -Name 'row-a'
        $Row.Remove($Missing)
        $Before = Get-KeyList $Row
        $Out = @(Invoke-RowMasking -Result @($Row) -ModName 'Things')[0]
        Get-KeyList $Out | Should -BeExactly $Before
        Assert-ContractId $Out.ID
        $Parts = $Out.ID -split '/'
        if ($Out.ContainsKey('Subscription')) { $Out.Subscription | Should -BeExactly $Parts[2] }
        if ($Out.ContainsKey('ResourceGroup')) { $Out.ResourceGroup | Should -BeExactly $Parts[4] }
        if ($Out.ContainsKey('Name')) { $Out.Name | Should -BeExactly $Parts[-1] -Because 'a row that has a Name keeps its name token' }
    }

    It 'adds no ID to a row that has none, and masks its other fields' {
        $Row = New-Row -Id '' -Name 'row-a'
        $Row.Remove('ID')
        $Out = @(Invoke-RowMasking -Result @($Row) -ModName 'Things')[0]
        Get-KeyList $Out | Should -BeExactly 'Name,ResourceGroup,Subscription,Tags'
        Assert-Token $Out.Name
        Assert-Token $Out.Subscription
        Assert-Token $Out.ResourceGroup
        $Out.Tags | Should -BeNullOrEmpty
    }

    It 'gives the <Collector> row under -Obfuscate the fields of its plain row' -ForEach @(
        @{ Collector = 'ARO'; Path = 'Services/Compute/ARO.ps1'; Records = { @(New-Record -Type 'microsoft.redhatopenshift/openshiftclusters' -Name 'aro-a' -Path 'microsoft.redhatopenshift/openshiftclusters/aro-a' -Properties ([pscustomobject]@{ clusterProfile = @{ version = '4.14' }; networkProfile = @{ outboundType = 'Loadbalancer' }; masterProfile = @{ vmSize = 'Standard_D8s_v3' }; workerProfiles = @(@{ vmSize = 'Standard_D4s_v3'; diskSizeGB = 128; count = 3 }) })) } }
        @{ Collector = 'NetApp'; Path = 'Services/Storage/NetApp.ps1'; Records = { @(New-Record -Type 'Microsoft.NetApp/netAppAccounts/capacityPools/volumes' -Name 'na-a/cp-a/vol-a' -Path 'microsoft.netapp/netappaccounts/na-a/capacitypools/cp-a/volumes/vol-a' -Properties ([pscustomobject]@{ usageThreshold = 1099511627776; serviceLevel = 'Premium'; protocolTypes = @('NFSv3'); throughputMibps = 64; ldapEnabled = $false })) } }
        @{ Collector = 'AutomationAcc'; Path = 'Services/Infrastructure/AutomationAcc.ps1'; Records = {
                @(
                    (New-Record -Type 'microsoft.automation/automationaccounts' -Name 'aa-a' -Path 'microsoft.automation/automationaccounts/aa-a' -Properties ([pscustomobject]@{ creationTime = '2026-01-01T00:00:00'; State = 'Ok'; sku = [pscustomobject]@{ name = 'Basic' } })),
                    (New-Record -Type 'microsoft.automation/automationaccounts/runbooks' -Name 'aa-a/rb-a' -Path 'microsoft.automation/automationaccounts/aa-a/runbooks/rb-a' -Properties ([pscustomobject]@{ lastModifiedTime = '2026-01-02T00:00:00'; state = 'Published'; runbookType = 'PowerShell' })),
                    (New-Record -Type 'microsoft.automation/automationaccounts' -Name 'aa-b' -Path 'microsoft.automation/automationaccounts/aa-b' -Properties ([pscustomobject]@{ creationTime = '2026-01-01T00:00:00'; State = 'Ok'; sku = [pscustomobject]@{ name = 'Basic' } }))
                )
            }
        }
    ) {
        $Records = & $Records
        $Plain = Invoke-Collector -Path $Path -Records $Records
        foreach ($R in $Records) { $Global:ResourceIdDictionary[$R.id] = Get-ObfuscatedResourceId -ResourceId $R.id }
        $Masked = @(Invoke-RowMasking -Result (Invoke-Collector -Path $Path -Records $Records -Masked) -ModName $Collector)
        $Plain.Count | Should -BeGreaterThan 0
        $Masked.Count | Should -Be $Plain.Count
        for ($i = 0; $i -lt $Plain.Count; $i++)
        {
            $Plain[$i].ContainsKey('Name') | Should -BeFalse -Because 'this collector writes no Name'
            Get-KeyList $Masked[$i] | Should -BeExactly (Get-KeyList $Plain[$i])
            Assert-ContractId $Masked[$i].ID
            $Masked[$i].Subscription | Should -BeExactly ($Masked[$i].ID -split '/')[2]
            $Masked[$i].ResourceGroup | Should -BeExactly ($Masked[$i].ID -split '/')[4]
        }
    }
}
