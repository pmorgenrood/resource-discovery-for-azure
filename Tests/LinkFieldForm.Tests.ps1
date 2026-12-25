# Link fields: one form in the plain and in the masked report
# Run with: Invoke-Pester ./Tests/LinkFieldForm.Tests.ps1 -Output Detailed
#
# A field that points at another resource holds that resource's whole id in a
# plain run and its masked id under -Obfuscate, so the masked value, mapped back,
# is the plain value. One field holds a name: SQLDB ElasticPoolID is the pool's
# name in a plain run and, under -Obfuscate, the last part of the pool's masked
# id, which is that pool's name token. A field with no target holds the same
# empty value in both. A target the run does not know is 'obfuscated'.
#
# The REAL collectors run on synthetic records shaped as the inventory builds
# them (JSON text lowercased, then ConvertFrom-Json). No live Azure.

BeforeAll {
    $script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    . (Join-Path $script:Root 'Functions/ResourceInventory.Functions.ps1')
    . (Join-Path $script:Root 'Functions/OfflineObfuscation.Functions.ps1')
    foreach ($Block in (Get-RdaLiveMaskFunction -RepoRoot $script:Root)) { . $Block }
    # The Azure documentation placeholder; not a real subscription id.
    $script:Guid = '12345678-1234-1234-1234-123456789012'
    $script:Subs = @([pscustomobject]@{ id = $script:Guid; Name = 'sub-placeholder' })
    $script:Base = "/subscriptions/$($script:Guid)/resourcegroups/rg-a/providers"
    # The size lookup of a scale set asks two Azure commands, keeps their answer and files a subscription
    # with no sizes as incomplete. A stand-in answers for each command. AfterAll puts the commands and the
    # two variables back as they were, so no test file after this one reads them.
    $script:CommandsAtStart = @{}
    foreach ($Name in 'Get-AzComputeResourceSku', 'Get-AzContext')
    {
        $Found = Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue
        if ($null -ne $Found) { $script:CommandsAtStart[$Name] = $Found.ScriptBlock }
    }
    function global:Get-AzComputeResourceSku { param($Location) @() }
    function global:Get-AzContext { [pscustomobject]@{ Name = 'made-up context'; Environment = $null; Account = $null } }
    $script:VariablesAtStart = @{}
    foreach ($Name in 'RdaVmSizeSkuCache', 'MetricsFailedSubs')
    {
        $Found = Get-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
        if ($null -ne $Found) { $script:VariablesAtStart[$Name] = $Found.Value }
        Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
    }

    # A masked id in the shape ResourceInventory.ps1 gives one: every name a token.
    function New-MaskedId
    {
        param([string]$Id)
        $Parts = $Id.Split('/')
        # /subscriptions/<2>/resourcegroups/<4>/providers/<namespace>/<type>/<8>[/<type>/<10>...]
        foreach ($i in @(2, 4) + @(for ($N = 8; $N -lt $Parts.Count; $N += 2) { $N })) { $Parts[$i] = 'prod_' + [guid]::NewGuid().ToString() }
        $Parts -join '/'
    }

    # The field of the first row, of a plain run and of a masked one that knows $Known.
    function Get-BothForms
    {
        param([string]$Collector, [string]$Field, [object[]]$Records, [string[]]$Known)
        $Lower = @((ConvertTo-Json -InputObject @($Records) -Depth 20).ToLower() | ConvertFrom-Json)
        $Dictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        $Dictionary["$($script:Base)/microsoft.example/things/other"] = 'prod_other'
        foreach ($Id in @($Known)) { if ($Id) { $Dictionary[$Id] = New-MaskedId $Id } }
        $Path = Join-Path $script:Root $Collector
        [pscustomobject]@{
            Plain      = @(& $Path -Sub $script:Subs -Resources $Lower -Task 'Processing' -ResourceIdDictionary $null)[0][$Field]
            Masked     = @(& $Path -Sub $script:Subs -Resources $Lower -Task 'Processing' -ResourceIdDictionary $Dictionary)[0][$Field]
            Dictionary = $Dictionary
        }
    }

    function New-Record
    {
        param([string]$Type, [string]$Id, $Properties, [string]$Group = 'rg-a')
        @{ type = $Type; id = $Id; name = $Id.Split('/')[-1]; resourceGroup = $Group; location = 'eastus'; subscriptionId = $script:Guid; kind = 'v12.0,user,vcore'; sku = @{ name = 's'; tier = 't'; capacity = 1 }; properties = $Properties }
    }

    $script:Server = "$($script:Base)/microsoft.sql/servers/srv-a"
    $script:Vm = "$($script:Base)/microsoft.compute/virtualmachines/vm-a"
    $script:Cluster = "$($script:Base)/microsoft.containerservice/managedclusters/aks-a"
    $script:Fabric = "$($script:Base)/microsoft.servicefabric/clusters/sf-a"
    $script:Links = @{
        StorageAccount     = "$($script:Base)/microsoft.storage/storageaccounts/st-a"
        KeyVault           = "$($script:Base)/microsoft.keyvault/vaults/kv-a"
        ApplicationInsight = "$($script:Base)/microsoft.insights/components/ai-a"
        ContainerRegistry  = "$($script:Base)/microsoft.containerregistry/registries/cr-a"
    }
    $script:AzureName = @{ StorageAccount = 'storageaccount'; KeyVault = 'keyvault'; ApplicationInsight = 'applicationinsights'; ContainerRegistry = 'containerregistry' }

    function New-Database { param([string]$Server, $PoolId) New-Record -Type 'microsoft.sql/servers/databases' -Id "$Server/databases/db-a" -Properties @{ status = 'online'; currentSku = @{ tier = 'gp'; capacity = 2 }; elasticPoolId = $PoolId } }
    function New-Workspace { param([hashtable]$Values) New-Record -Type 'microsoft.machinelearningservices/workspaces' -Id "$($script:Base)/microsoft.machinelearningservices/workspaces/ml-a" -Properties $Values }
    $script:ManagedGroup = "/subscriptions/$($script:Guid)/resourcegroups/databricks-rg-a"
    $script:ManagedAccount = "$($script:ManagedGroup)/providers/microsoft.storage/storageaccounts/dbstoragex1"
    function New-DatabricksWorkspace { param([hashtable]$Values, [string]$Name = 'dbw-a') New-Record -Type 'microsoft.databricks/workspaces' -Id "$($script:Base)/microsoft.databricks/workspaces/$Name" -Properties $Values }
    function New-ScaleSet { param([string]$Group, [string]$Endpoint) New-Record -Type 'microsoft.compute/virtualmachinescalesets' -Id "/subscriptions/$($script:Guid)/resourcegroups/$Group/providers/microsoft.compute/virtualmachinescalesets/set-a" -Properties @{ virtualMachineProfile = @{ extensionProfile = @{ extensions = @(@{ properties = @{ settings = @{ clusterEndpoint = $Endpoint } } }) } } } -Group $Group }
}

AfterAll {
    Remove-Variable -Scope Global -Name Subscriptions, ResourceIdDictionary, ResourceNameDictionary, ResourceSubscriptionDictionary, ResourceResourceGroupDictionary, ObfuscationSubscriptionTokens, ObfuscationResourceGroupTokens -ErrorAction SilentlyContinue
    foreach ($Name in 'Get-AzComputeResourceSku', 'Get-AzContext')
    {
        Remove-Item -Path "Function:\$Name" -ErrorAction SilentlyContinue
        if ($script:CommandsAtStart.ContainsKey($Name)) { Set-Item -Path "Function:\global:$Name" -Value $script:CommandsAtStart[$Name] }
    }
    foreach ($Name in 'RdaVmSizeSkuCache', 'MetricsFailedSubs')
    {
        if ($script:VariablesAtStart.ContainsKey($Name)) { Set-Variable -Name $Name -Scope Global -Value $script:VariablesAtStart[$Name] }
        else { Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue }
    }
}

Describe 'A link field holds the whole id, plain and masked' {
    It 'SQLDB DatabaseServer, of a server named <Name> too' -ForEach @(@{ Name = 'srv-a' }, @{ Name = 'databases' }) {
        $Id = "$($script:Base)/microsoft.sql/servers/$Name"
        $Both = Get-BothForms -Collector 'Services/Data/SQLDB.ps1' -Field 'DatabaseServer' -Records @(New-Database $Id $null) -Known $Id
        $Both.Plain | Should -BeExactly $Id
        $Both.Masked | Should -BeExactly $Both.Dictionary[$Id]
        (Get-BothForms -Collector 'Services/Data/SQLDB.ps1' -Field 'DatabaseServer' -Records @(New-Database $Id $null) -Known @()).Masked | Should -BeExactly 'obfuscated'
    }

    It 'SQLMIDB ManagedInstance, of an instance named <Name> too' -ForEach @(@{ Name = 'mi-a' }, @{ Name = 'databases' }) {
        $Id = "$($script:Base)/microsoft.sql/managedinstances/$Name"
        $Record = New-Record -Type 'microsoft.sql/managedinstances/databases' -Id "$Id/databases/db-a" -Properties @{ status = 'online' }
        $Both = Get-BothForms -Collector 'Services/Data/SQLMIDB.ps1' -Field 'ManagedInstance' -Records @($Record) -Known $Id
        $Both.Plain | Should -BeExactly $Id
        $Both.Masked | Should -BeExactly $Both.Dictionary[$Id]
        (Get-BothForms -Collector 'Services/Data/SQLMIDB.ps1' -Field 'ManagedInstance' -Records @($Record) -Known @()).Masked | Should -BeExactly 'obfuscated'
    }

    It 'MachineLearning <Field>; an empty one is empty in both' -ForEach @(@{ Field = 'StorageAccount' }, @{ Field = 'KeyVault' }, @{ Field = 'ApplicationInsight' }, @{ Field = 'ContainerRegistry' }) {
        $Id = $script:Links[$Field]
        $Workspace = New-Workspace @{ $script:AzureName[$Field] = $Id }
        $Both = Get-BothForms -Collector 'Services/Analytics/MachineLearning.ps1' -Field $Field -Records @($Workspace) -Known $Id
        $Both.Plain | Should -BeExactly $Id
        $Both.Masked | Should -BeExactly $Both.Dictionary[$Id]
        (Get-BothForms -Collector 'Services/Analytics/MachineLearning.ps1' -Field $Field -Records @($Workspace) -Known @()).Masked | Should -BeExactly 'obfuscated'
        foreach ($Empty in $null, '')
        {
            $Both = Get-BothForms -Collector 'Services/Analytics/MachineLearning.ps1' -Field $Field -Records @(New-Workspace @{ $script:AzureName[$Field] = $Empty }) -Known $Id
            $null -eq $Both.Plain | Should -BeTrue
            $null -eq $Both.Masked | Should -BeTrue -Because 'a masked report does not show a link the workspace does not have'
        }
    }

    It 'VMSS AKS: the container cluster of its node group, or the Service Fabric cluster of its endpoint; empty in both without one' {
        $Aks = New-Record -Type 'microsoft.containerservice/managedclusters' -Id $script:Cluster -Properties @{ nodeResourceGroup = 'mc_a' }
        $Both = Get-BothForms -Collector 'Services/Containers/VMSS.ps1' -Field 'AKS' -Records @((New-ScaleSet 'mc_a' 'none'), $Aks) -Known $script:Cluster
        $Both.Plain | Should -BeExactly $script:Cluster
        $Both.Masked | Should -BeExactly $Both.Dictionary[$script:Cluster]
        $Sfc = New-Record -Type 'microsoft.servicefabric/clusters' -Id $script:Fabric -Properties @{ clusterEndpoint = 'https://sf-a.example.test' }
        $Records = @((New-ScaleSet 'rg-a' 'https://sf-a.example.test'), $Sfc)
        $Both = Get-BothForms -Collector 'Services/Containers/VMSS.ps1' -Field 'AKS' -Records $Records -Known $script:Fabric
        $Both.Plain | Should -BeExactly $script:Fabric
        $Both.Masked | Should -BeExactly $Both.Dictionary[$script:Fabric]
        (Get-BothForms -Collector 'Services/Containers/VMSS.ps1' -Field 'AKS' -Records $Records -Known @()).Masked | Should -BeExactly 'obfuscated'
        $Both = Get-BothForms -Collector 'Services/Containers/VMSS.ps1' -Field 'AKS' -Records @(New-ScaleSet 'rg-a' 'none') -Known @()
        $Both.Plain | Should -BeNullOrEmpty
        $Both.Masked | Should -BeNullOrEmpty
    }

    It 'VMSS AKS: the container cluster of the scale set''s own subscription, when <Case>' -ForEach @(
        @{ Case = 'a cluster of another subscription has a node group of the same name'; Own = $true }
        @{ Case = 'only a cluster of another subscription has it: empty in both'; Own = $false }
    ) {
        $Far = New-Record -Type 'microsoft.containerservice/managedclusters' -Id '/subscriptions/22222222-2222-2222-2222-222222222222/resourcegroups/rg-a/providers/microsoft.containerservice/managedclusters/aks-far' -Properties @{ nodeResourceGroup = 'mc_a' }
        $Far.subscriptionId = '22222222-2222-2222-2222-222222222222'
        $Near = New-Record -Type 'microsoft.containerservice/managedclusters' -Id $script:Cluster -Properties @{ nodeResourceGroup = 'mc_a' }
        $Records = @((New-ScaleSet 'mc_a' 'none'), $Far) + @(if ($Own) { $Near })
        $Both = Get-BothForms -Collector 'Services/Containers/VMSS.ps1' -Field 'AKS' -Records $Records -Known @($script:Cluster, $Far.id)
        if ($Own)
        {
            $Both.Plain | Should -BeExactly $script:Cluster
            $Both.Masked | Should -BeExactly $Both.Dictionary[$script:Cluster]
        }
        else
        {
            $Both.Plain | Should -BeNullOrEmpty
            $Both.Masked | Should -BeNullOrEmpty
        }
    }

    It 'VMSS AKS: a Service Fabric cluster with <Case> is of no scale set; empty in both' -ForEach @(
        @{ Case = 'no endpoint'; Cluster = @{ clusterState = 'deploying' } }
        @{ Case = 'an empty endpoint'; Cluster = @{ clusterEndpoint = '' } }
    ) {
        $Sfc = New-Record -Type 'microsoft.servicefabric/clusters' -Id $script:Fabric -Properties $Cluster
        $NoProfile = New-ScaleSet 'rg-a' 'none'
        $NoProfile.properties = @{ virtualMachineProfile = $null }
        foreach ($Set in $NoProfile, (New-ScaleSet 'rg-a' $null), (New-ScaleSet 'rg-a' ''))
        {
            $Both = Get-BothForms -Collector 'Services/Containers/VMSS.ps1' -Field 'AKS' -Records @($Set, $Sfc) -Known $script:Fabric
            $Both.Plain | Should -BeNullOrEmpty
            $Both.Masked | Should -BeNullOrEmpty
        }
    }

    It 'VMSS AKS: one id, the first, when two clusters share the endpoint' {
        $Two = @('sf-a', 'sf-b' | ForEach-Object { New-Record -Type 'microsoft.servicefabric/clusters' -Id "$($script:Base)/microsoft.servicefabric/clusters/$_" -Properties @{ clusterEndpoint = 'https://sf.example.test' } })
        $Both = Get-BothForms -Collector 'Services/Containers/VMSS.ps1' -Field 'AKS' -Records (@(New-ScaleSet 'rg-a' 'https://sf.example.test') + $Two) -Known $script:Fabric
        $Both.Plain | Should -BeExactly $script:Fabric
        $Both.Masked | Should -BeExactly $Both.Dictionary[$script:Fabric]
    }

    It 'Frontdoor WebApplicationFirewall: each policy''s id' {
        $Waf = "$($script:Base)/microsoft.network/frontdoorwebapplicationfirewallpolicies/waf-a"
        $Door = New-Record -Type 'microsoft.network/frontdoors' -Id "$($script:Base)/microsoft.network/frontdoors/fd-a" -Properties @{ frontendEndpoints = @(@{ properties = @{ webApplicationFirewallPolicyLink = @{ id = $Waf } } }) }
        $Both = Get-BothForms -Collector 'Services/Infrastructure/Frontdoor.ps1' -Field 'WebApplicationFirewall' -Records @($Door) -Known $Waf
        $Both.Plain | Should -BeExactly $Waf
        $Both.Masked | Should -BeExactly $Both.Dictionary[$Waf]
    }
}

Describe 'A link field with no target holds one value, plain and masked' {
    It 'SQLVM ParentVirtualMachine is None' {
        $Record = New-Record -Type 'microsoft.sqlvirtualmachine/sqlvirtualmachines' -Id "$($script:Base)/microsoft.sqlvirtualmachine/sqlvirtualmachines/vm-a" -Properties @{ sqlManagement = 'full' }
        $Both = Get-BothForms -Collector 'Services/Data/SQLVM.ps1' -Field 'ParentVirtualMachine' -Records @($Record) -Known $script:Vm
        $Both.Plain | Should -BeExactly 'None'
        $Both.Masked | Should -BeExactly 'None'
    }

    It 'Databricks StorageAccount is empty for a workspace with no account of its own (a serverless one)' {
        foreach ($Properties in @{ parameters = @{} }, @{ parameters = @{ storageAccountName = @{ value = '' } }; managedResourceGroupId = $script:ManagedGroup }, @{})
        {
            $Both = Get-BothForms -Collector 'Services/Analytics/Databricks.ps1' -Field 'StorageAccount' -Records @(New-DatabricksWorkspace $Properties) -Known $script:ManagedAccount
            $null -eq $Both.Plain | Should -BeTrue
            $null -eq $Both.Masked | Should -BeTrue
        }
    }
}

Describe 'Databricks StorageAccount holds the account in the workspace''s managed resource group' {
    It 'is that account''s whole id, plain and masked; obfuscated when the report does not hold the account' {
        foreach ($Group in $script:ManagedGroup, "$($script:ManagedGroup)/")
        {
            $Record = New-DatabricksWorkspace @{ managedResourceGroupId = $Group; parameters = @{ storageAccountName = @{ value = 'dbstoragex1' } } }
            $Both = Get-BothForms -Collector 'Services/Analytics/Databricks.ps1' -Field 'StorageAccount' -Records @($Record) -Known $script:ManagedAccount
            $Both.Plain | Should -BeExactly $script:ManagedAccount
            $Both.Masked | Should -BeExactly $Both.Dictionary[$script:ManagedAccount]
            (Get-BothForms -Collector 'Services/Analytics/Databricks.ps1' -Field 'StorageAccount' -Records @($Record) -Known @()).Masked | Should -BeExactly 'obfuscated'
        }
    }

    It 'is the account''s name in a plain run when Azure sends no managed resource group' {
        $Record = New-DatabricksWorkspace @{ parameters = @{ storageAccountName = @{ value = 'dbstoragex1' } } }
        $Both = Get-BothForms -Collector 'Services/Analytics/Databricks.ps1' -Field 'StorageAccount' -Records @($Record) -Known $script:ManagedAccount
        $Both.Plain | Should -BeExactly 'dbstoragex1'
        $Both.Masked | Should -BeExactly 'obfuscated'
    }

    It 'is the ID of the account''s own row, masked in a run and offline, from a whole id and from a name alone' {
        $Account = New-Record -Type 'microsoft.storage/storageaccounts' -Id $script:ManagedAccount -Properties @{ accessTier = 'hot' } -Group 'databricks-rg-a'
        $Workspaces = @('dbw-a', 'dbw-b' | ForEach-Object { New-DatabricksWorkspace @{ managedResourceGroupId = $script:ManagedGroup; parameters = @{ storageAccountName = @{ value = $(if ($_ -eq 'dbw-a') { 'dbstoragex1' } else { 'dbstoragegone' }) } } } $_ })
        $Rows = @((ConvertTo-Json -InputObject @($Workspaces + $Account) -Depth 20).ToLower() | ConvertFrom-Json)
        $Global:Subscriptions = @([pscustomobject]@{ id = $script:Guid; name = 'sub-placeholder' })
        foreach ($Name in 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary') { Set-Variable -Scope Global -Name $Name -Value (New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)) }
        $Global:ObfuscationSubscriptionTokens = @{}
        $Global:ObfuscationResourceGroupTokens = @{}
        Add-RdaObfuscationToken -Rows $Rows
        $Token = $Global:ResourceIdDictionary[$script:ManagedAccount]
        $Token | Should -Match '/providers/microsoft\.storage/storageaccounts/prod_'

        $Collector = Join-Path $script:Root 'Services/Analytics/Databricks.ps1'
        $Live = @(& $Collector -Sub $script:Subs -Resources $Rows -Task 'Processing' -ResourceIdDictionary $Global:ResourceIdDictionary)
        $Rules = @(Get-RdaOfflineFieldRule | Where-Object { $_.Section -eq 'Databricks' })
        $Indexes = @{ 'Databricks.StorageAccount' = New-RdaNameIndex -Inventory @{ StorageAcc = @(@{ ID = $script:ManagedAccount; Name = 'dbstoragex1' }) } -Sections $Rules[0].Sections }
        $Live[0].StorageAccount | Should -BeExactly $Token
        $Live[1].StorageAccount | Should -BeExactly 'obfuscated'
        foreach ($Form in 'id', 'name')
        {
            $Plain = @(& $Collector -Sub $script:Subs -Resources $Rows -Task 'Processing' -ResourceIdDictionary $null)
            if ($Form -eq 'id') { $Plain[0].StorageAccount | Should -BeExactly $script:ManagedAccount }
            else { foreach ($Row in $Plain) { $Row.StorageAccount = $Row.StorageAccount.Split('/')[-1] } }
            foreach ($Row in $Plain) { Protect-RdaOfflineField -Row $Row -Rules $Rules -NameIndexes $Indexes }
            $Plain[0].StorageAccount | Should -BeExactly $Token -Because "the $Form names the account of the report"
            $Plain[1].StorageAccount | Should -BeExactly 'obfuscated' -Because 'the report does not hold that account'
        }
    }
}

Describe 'SQLDB ElasticPoolID holds the name of the pool' {
    It 'is the last part of the pool''s id, plain and masked, for a pool named <Name>' -ForEach @(@{ Name = 'pool-a' }, @{ Name = 'none' }) {
        $Pool = "$($script:Server)/elasticpools/$Name"
        $Both = Get-BothForms -Collector 'Services/Data/SQLDB.ps1' -Field 'ElasticPoolID' -Records @(New-Database $script:Server $Pool) -Known $Pool
        $Both.Plain | Should -BeExactly $Name
        $Both.Masked | Should -BeExactly $Both.Dictionary[$Pool].Split('/')[-1]
        $Both.Masked | Should -Match '^prod_[0-9a-f-]{36}$'
        (Get-BothForms -Collector 'Services/Data/SQLDB.ps1' -Field 'ElasticPoolID' -Records @(New-Database $script:Server $Pool) -Known @()).Masked | Should -BeExactly 'obfuscated'
    }

    It 'is the pool of the database''s own server when two servers have a pool of one name, with the <First> first in the list, in a run and offline' -ForEach @(@{ First = 'databases' }, @{ First = 'pools' }) {
        $Servers = @('srv-a', 'srv-b' | ForEach-Object { "$($script:Base)/microsoft.sql/servers/$_" })
        $Databases = @($Servers | ForEach-Object { New-Database $_ "$_/elasticpools/pool-one" })
        $Pools = @($Servers | ForEach-Object { New-Record -Type 'microsoft.sql/servers/elasticpools' -Id "$_/elasticpools/pool-one" -Properties @{ state = 'ready' } })
        $Rows = @((ConvertTo-Json -InputObject @(if ($First -eq 'pools') { $Pools + $Databases } else { $Databases + $Pools }) -Depth 20).ToLower() | ConvertFrom-Json)
        $Global:Subscriptions = @([pscustomobject]@{ id = $script:Guid; name = 'sub-placeholder' })
        foreach ($Name in 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary') { Set-Variable -Scope Global -Name $Name -Value (New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)) }
        $Global:ObfuscationSubscriptionTokens = @{}
        $Global:ObfuscationResourceGroupTokens = @{}
        Add-RdaObfuscationToken -Rows $Rows

        $Live = @(& (Join-Path $script:Root 'Services/Data/SQLDB.ps1') -Sub $script:Subs -Resources $Rows -Task 'Processing' -ResourceIdDictionary $Global:ResourceIdDictionary)
        $Plain = @(& (Join-Path $script:Root 'Services/Data/SQLDB.ps1') -Sub $script:Subs -Resources $Rows -Task 'Processing' -ResourceIdDictionary $null)
        $Rules = @(Get-RdaOfflineFieldRule | Where-Object { $_.Section -eq 'SQLDB' })
        $Live.Count | Should -Be 2
        for ($i = 0; $i -lt 2; $i++)
        {
            $Plain[$i].ElasticPoolID | Should -BeExactly 'pool-one'
            $PoolToken = $Global:ResourceIdDictionary["$($Servers[$i])/elasticpools/pool-one"].Split('/')[-1]
            $PoolToken | Should -Be $Global:ResourceNameDictionary["$($Servers[$i])/elasticpools/pool-one"] -Because 'it is the Name of the pool''s own row'
            $Live[$i].ElasticPoolID | Should -BeExactly $PoolToken
            $Row = $Plain[$i]
            Protect-RdaOfflineField -Row $Row -Rules $Rules -NameIndexes @{}
            $Row.ElasticPoolID | Should -BeExactly $PoolToken
            $Row.DatabaseServer | Should -BeExactly $Live[$i].DatabaseServer
        }
        $Live[0].ElasticPoolID | Should -Not -Be $Live[1].ElasticPoolID
    }

    It 'is None in both for a database in no pool' {
        foreach ($Empty in $null, '')
        {
            $Both = Get-BothForms -Collector 'Services/Data/SQLDB.ps1' -Field 'ElasticPoolID' -Records @(New-Database $script:Server $Empty) -Known $script:Server
            $Both.Plain | Should -BeExactly 'None'
            $Both.Masked | Should -BeExactly 'None'
        }
    }
}
