# The report zip the zip-reading test files (DataIntegrity, Frontdoor,
# Obfuscation, OutputCompleteness, ProdNonprodPrefix, ReferentialIntegrity,
# ReportSchema) check.
#
#   . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
#   $script:Fixture = Get-RdaTestReportZip
#   ...
#   AfterAll { Remove-RdaTestReportZip $script:Fixture }
#
# Get-RdaTestReportZip returns, in this order of preference:
#   1. $env:TEST_ZIP_PATH, when set;
#   2. the newest Tests/ResourcesReport_*.zip, when one exists (a real report
#      someone copied in);
#   3. a report it generates: the REAL ResourceInventory.ps1 run offline with
#      -Obfuscate, metrics and consumption on, in a child pwsh, over a synthetic
#      estate, the way ObfuscationRoundTrip.Tests.ps1 runs it. The run's local
#      ObfuscationDictionary_*.json is returned with it.
# The result has ZipPath, DictionaryPath and Dictionary (Get-RdaTestDictionaryState:
# DictionaryPath is $null when there is none), Generated, WorkDir and, for a
# generated zip, the run's Exit code and Console.
# A generated zip lives in a temp dir of its own, which Remove-RdaTestReportZip
# deletes; a zip the caller supplied is never touched.
#
# The synthetic estate covers what those files check: VMs with managed disks
# (disk managedBy -> AssociatedResource), a SQL server with a database in an
# elastic pool, a SQL VM on its parent VM, a classic Front Door with a WAF
# policy and a Standard Front Door profile, an AVD host pool with a session host
# on a VM, an AKS cluster with its scale set in the 'MC_' node resource group
# (aks_ hint), a scale set outside it (vmss_ hint), a Databricks workspace
# (databricks_ hint), a storage account, tagged resources, a non-production
# (nonprod_) VM, and usage rows for resources in and out of the inventory; and,
# for the cross-reference checks, a VM in an availability set and one in a scale
# set, a snapshot of a disk, a public IP on a NIC, an App Service on its plan, a
# Purview account, a Machine Learning workspace with its storage account and key
# vault, a SQL managed instance with a database, and a Traffic Manager profile;
# and a usage row of a Service Bus topic named '$system'.
# Placeholder ids and generic names only. No live Azure.

# The two shapes -Obfuscate writes, for the tests to match:
#   - a token: 'prod_' or 'nonprod_', a type hint on a resource name of a
#     Databricks, AKS-managed ('MC_' group) or scale set resource, and a GUID
#     (Name, Subscription and ResourceGroup values, tag values, free text);
#   - a masked resource id (ID values and every cross-reference to another
#     resource's id, consumption ResourceIds): the ARM id with its subscription,
#     resource group and each resource name replaced by a token. Namespace and
#     type segments are kept, and the subscription and resource group tokens carry
#     no type hint (Get-ObfuscatedResourceId in ResourceInventory.ps1).
function Get-RdaTokenPattern
{
    '^(prod|nonprod)_(databricks_|aks_|vmss_)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

# The contract shape: the masked id of a resource in a resource group, for the zip-backed tests:
#   /subscriptions/<sub tok>/resourcegroups/<rg tok>/providers/<ns>/<type>/<name tok>[/<type>/<name tok>...]
# Subscription and resource group tokens are prod_/nonprod_ + GUID (an AKS
# node group keeps its mc_ hint), name tokens may carry the databricks_/aks_/
# vmss_ hint, provider and type segments stay as written. Other shapes
# are accepted only by name, so a test says which it lets in:
#   -AllowParked          a subscription-scope id, which has no resourcegroups segment.
#   -AllowMetricFallback  an id whose subscription and resource group tokens hold
#                         sub_ and rg_ (prod_sub_<guid>, prod_rg_<guid>), as the
#                         metric step of older runs wrote them.
function Get-RdaContractIdPattern
{
    param([switch]$AllowParked, [switch]$AllowMetricFallback)
    $Guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    $P = '(?:prod|nonprod)_'
    $Names = '(?:/[a-z][a-z0-9.]*/' + $P + '(?:databricks_|aks_|vmss_)?' + $Guid + ')+'
    $Providers = '/providers/[a-z][a-z0-9.]*' + $Names
    $Shapes = @('^/subscriptions/' + $P + $Guid + '/resourcegroups/' + $P + '(?:mc_)?' + $Guid + $Providers + '$')
    if ($AllowParked)
    {
        $Shapes += '^/subscriptions/' + $P + $Guid + $Providers + '$'
    }
    if ($AllowMetricFallback)
    {
        $Shapes += '^/subscriptions/' + $P + 'sub_' + $Guid + '(?:/resourcegroups/' + $P + 'rg_(?:mc_)?' + $Guid + ')?' + $Providers + '$'
    }
    return ('(?i)(?:' + ($Shapes -join '|') + ')')
}

function Get-RdaMaskedIdPattern
{
    $Guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    $Scope = '(?:prod|nonprod)_' + $Guid
    $Name = '(?:prod|nonprod)_(?:databricks_|aks_|vmss_)?' + $Guid
    '^/subscriptions/' + $Scope + '(?:/resourcegroups/' + $Scope + ')?(?:/providers/[^/]+(?:/[^/]+/' + $Name + ')+)*$'
}

# A masked resource id, or a token (an id that is not an ARM id is masked to a
# single token).
function Get-RdaObfuscatedIdPattern
{
    '(?:' + (Get-RdaMaskedIdPattern) + ')|(?:' + (Get-RdaTokenPattern) + ')'
}

function Get-RdaTestReportZip
{
    [CmdletBinding()]
    param([string]$TestsRoot = (Split-Path -Path $PSScriptRoot -Parent))

    $Fixture = if (-not [string]::IsNullOrEmpty($env:TEST_ZIP_PATH))
    {
        [pscustomobject]@{ ZipPath = $env:TEST_ZIP_PATH; DictionaryPath = $null; Generated = $false; WorkDir = $null; Exit = $null; Console = $null }
    }
    else
    {
        $Real = Get-ChildItem -Path $TestsRoot -Filter 'ResourcesReport_*.zip' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($null -ne $Real) { [pscustomobject]@{ ZipPath = $Real.FullName; DictionaryPath = $null; Generated = $false; WorkDir = $null; Exit = $null; Console = $null } }
        else { New-RdaSyntheticReportZip -RepoRoot (Split-Path -Path $TestsRoot -Parent) -TestsRoot $TestsRoot }
    }
    $State = Get-RdaTestDictionaryState -ZipPath $Fixture.ZipPath -GeneratedPath $Fixture.DictionaryPath
    $Fixture.DictionaryPath = $State.Path
    $Fixture | Add-Member -NotePropertyName Dictionary -NotePropertyValue $State
    return $Fixture
}

# The obfuscation dictionary of a report zip, found in one place for every
# test file: $env:TEST_DICT_PATH, else the one a generated run wrote
# (-GeneratedPath), else the ObfuscationDictionary_*.json beside the zip (the
# one named after the zip, else the newest). Path is $null when there is none.
# Masked is true when an inventory ID of the zip starts with a masked
# subscription token. LookedFor names where the dictionary was looked for.
function Get-RdaTestDictionaryState
{
    param([string]$ZipPath, [string]$GeneratedPath)
    $Dir = if (-not [string]::IsNullOrEmpty($ZipPath)) { Split-Path -Path $ZipPath -Parent } else { $null }
    if (-not [string]::IsNullOrEmpty($env:TEST_DICT_PATH))
    {
        $Path = $env:TEST_DICT_PATH
        $LookedFor = $env:TEST_DICT_PATH
    }
    elseif (-not [string]::IsNullOrEmpty($GeneratedPath))
    {
        $Path = $GeneratedPath
        $LookedFor = $GeneratedPath
    }
    elseif ($null -ne $Dir)
    {
        $Named = Join-Path $Dir ('ObfuscationDictionary_{0}.json' -f [string]([System.IO.Path]::GetFileNameWithoutExtension($ZipPath)))
        $Path = if (Test-Path -LiteralPath $Named) { $Named } else { Get-ChildItem -LiteralPath $Dir -Filter 'ObfuscationDictionary_*.json' -File -ErrorAction SilentlyContinue | Sort-Object -Property { [datetime]$_.LastWriteTime } -Descending | Select-Object -First 1 -ExpandProperty FullName }
        $LookedFor = Join-Path $Dir 'ObfuscationDictionary_*.json'
    }
    else
    {
        $Path = $null
        $LookedFor = 'ObfuscationDictionary_*.json beside the report zip'
    }
    $Available = -not [string]::IsNullOrEmpty($Path) -and (Test-Path -LiteralPath $Path)
    [pscustomobject]@{ Path = $(if ($Available) { $Path } else { $null }); Available = $Available; Masked = (Test-RdaReportZipMasked -ZipPath $ZipPath); LookedFor = $LookedFor }
}

# True when an inventory ID in the zip's Inventory_*.json starts with a masked
# subscription token (an -Obfuscate run); false for any other zip.
function Test-RdaReportZipMasked
{
    param([string]$ZipPath)
    if ([string]::IsNullOrEmpty($ZipPath) -or -not (Test-Path -LiteralPath $ZipPath)) { return $false }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Zip = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path -LiteralPath $ZipPath).ProviderPath)
    try
    {
        $Entry = @($Zip.Entries | Where-Object { [regex]::IsMatch([string]$_.Name, '^Inventory.*\.json$', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant') }) | Select-Object -First 1
        if ($null -eq $Entry) { return $false }
        $Reader = [System.IO.StreamReader]::new($Entry.Open())
        try { $Text = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
        return ($Text -cmatch '"ID"\s*:\s*"/subscriptions/(prod|nonprod)_')
    }
    finally { $Zip.Dispose() }
}

# For a check that needs the dictionary: true when it is there; for a masked
# report without one, a failure that names where it was looked for; false
# (the caller skips) for a report made without -Obfuscate, which has none.
function Assert-RdaTestDictionary
{
    param([Parameter(Mandatory = $true)]$State)
    if ($State.Available) { return $true }
    if ($State.Masked) { throw ('This masked report has no obfuscation dictionary: none at {0}. Put it there or set $env:TEST_DICT_PATH to it.' -f [string]($State.LookedFor)) }
    return $false
}

function Remove-RdaTestReportZip
{
    param($Fixture)
    if ($null -ne $Fixture -and $Fixture.Generated -and $Fixture.WorkDir -and (Test-Path -LiteralPath $Fixture.WorkDir))
    {
        Remove-Item -LiteralPath $Fixture.WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-RdaSyntheticReportZip
{
    # -DroppedRows: the first usage row has a negative quantity, the second an empty
    # MeterId, and a last one no InstanceData (so an empty ResourceId): rows whose
    # usage is not counted.
    # -Marketplace: the Marketplace usage API gives one Claude record of a Foundry account
    # (and one monthly plan charge, which has no meter), and the usage pages give the same
    # usage once more as a row with only a meter id.
    # -NoMeterId, with -Marketplace: the Claude record has no meter id and no tags, and the
    # amount of that usage row; the monthly plan charge stands on a SaaS resource.
    # -ReportName: the run's -ReportName (ResourcesReport when not given), which names
    # its folder, its report zip and every file of it.
    param([string]$RepoRoot, [string]$TestsRoot, [switch]$Plain, [switch]$DroppedRows, [switch]$Marketplace, [switch]$NoMeterId, [string]$ReportName)

    $WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('RdaSyntheticReport_' + $PID + '_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $Tree = Join-Path $WorkDir 'tree'
    $Out = Join-Path $WorkDir 'out'
    New-Item -ItemType Directory -Path $Tree -Force | Out-Null
    New-Item -ItemType Directory -Path $Out -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Reveal.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -Path (Join-Path $RepoRoot $Item) -Destination $Tree -Recurse -Force
    }

    # Stand-in Az.Monitor: Get-AzMetric runs in ForEach-Object -Parallel and
    # thread-job runspaces, which only a module on PSModulePath reaches.
    $MonitorDir = Join-Path $WorkDir 'modules/Az.Monitor'
    New-Item -ItemType Directory -Path $MonitorDir -Force | Out-Null
    @'
function Get-AzMetric
{
    [CmdletBinding()]
    param([string]$ResourceId, [string[]]$MetricName, [datetime]$StartTime, [datetime]$EndTime, [timespan]$TimeGrain, [string]$AggregationType, $DefaultProfile, [switch]$DetailedOutput)
    foreach ($Name in @($MetricName))
    {
        $Data = [System.Collections.Generic.List[object]]::new()
        $Data.Add([pscustomobject]@{ TimeStamp = $StartTime; Average = 2; Minimum = 1; Maximum = 3; Total = 6; Count = 3 })
        [pscustomobject]@{ Id = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name; Name = [pscustomobject]@{ Value = $Name; LocalizedValue = $Name }; Data = $Data }
    }
}
Export-ModuleMember -Function Get-AzMetric
'@ | Set-Content -Path (Join-Path $MonitorDir 'Az.Monitor.psm1') -Encoding utf8

    $Harness = Join-Path $WorkDir 'run.ps1'
    @'
param([string]$Tree, [string]$Out, [string]$Modules, [string]$StandIns, [switch]$Plain, [switch]$DroppedRows, [switch]$Marketplace, [switch]$NoMeterId, [string]$ReportName)
$PSStyle.OutputRendering = 'PlainText'
$env:PSModulePath = $Modules + [System.IO.Path]::PathSeparator + $env:PSModulePath
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$SubId = '12345678-1234-1234-1234-123456789012'
$TenantId = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
$Rg = "/subscriptions/$SubId/resourceGroups/rg-demo"
$Base = "$Rg/providers"
$AksBase = "/subscriptions/$SubId/resourceGroups/rg-aks-demo/providers"
$NodeRg = 'MC_rg-aks-demo_aks-demo_eastus'
$NodeBase = "/subscriptions/$SubId/resourceGroups/$NodeRg/providers"
$Global:StandInSubs = @([pscustomobject]@{ id = $SubId; name = 'Demo Subscription'; tenantId = $TenantId; state = 'Enabled' })

function New-Vm([string]$Name, [string]$Os, [hashtable]$Tags)
{
    @{ id = "$Base/Microsoft.Compute/virtualMachines/$Name"; name = $Name; type = 'microsoft.compute/virtualmachines'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; tags = $Tags
        properties = @{ hardwareProfile = @{ vmSize = 'Standard_D2s_v3' }; timeCreated = '2024-03-15T09:41:27Z'
            storageProfile = @{ osDisk = @{ osType = $Os; managedDisk = @{ id = "$Base/Microsoft.Compute/disks/osdisk-$Name"; storageAccountType = 'Premium_LRS' } }; imageReference = @{ publisher = 'publisher-demo'; offer = 'ubuntu-24_04-lts'; sku = 'server'; exactVersion = '24.04.202409120' } }
            extended = @{ instanceView = @{ powerState = @{ displayStatus = 'VM running' }; osName = 'ubuntu'; osVersion = '24.04' } } } }
}
function New-Disk([string]$Vm)
{
    @{ id = "$Base/Microsoft.Compute/disks/osdisk-$Vm"; name = "osdisk-$Vm"; type = 'microsoft.compute/disks'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; managedBy = "$Base/Microsoft.Compute/virtualMachines/$Vm"
        sku = @{ name = 'Premium_LRS'; tier = 'Premium' }; properties = @{ diskSizeGB = 32; diskState = 'Attached'; osType = 'Linux'; timeCreated = '2024-03-15T09:41:27Z'; diskIOPSReadWrite = 120; diskMBpsReadWrite = 25 } }
}

$Global:StandInRows = @(
    (New-Vm 'vm-demo' 'Linux' @{ Environment = 'production'; CostCenter = 'cc-demo' } | ForEach-Object { $_.properties.availabilitySet = @{ id = "$Base/Microsoft.Compute/availabilitySets/avset-demo" }; $_ })
    (New-Vm 'vm-vmss-demo-0' 'Linux' $null | ForEach-Object { $_.properties.virtualMachineScaleSet = @{ id = "$Base/Microsoft.Compute/virtualMachineScaleSets/vmss-demo" }; $_ })
    (New-Disk 'vm-vmss-demo-0')
    @{ id = "$Base/Microsoft.Compute/availabilitySets/avset-demo"; name = 'avset-demo'; type = 'microsoft.compute/availabilitysets'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; sku = @{ name = 'Aligned' }
        properties = @{ platformFaultDomainCount = 2; platformUpdateDomainCount = 5; virtualMachines = @(@{ id = "$Base/Microsoft.Compute/virtualMachines/vm-demo" }) } }
    @{ id = "$Base/Microsoft.Compute/snapshots/snap-demo"; name = 'snap-demo'; type = 'microsoft.compute/snapshots'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; sku = @{ name = 'Standard_LRS' }
        properties = @{ diskSizeGB = 32; provisioningState = 'Succeeded'; osType = 'Linux'; incremental = $true; timeCreated = '2024-03-16T09:41:27Z'; creationData = @{ createOption = 'Copy'; sourceResourceId = "$Base/Microsoft.Compute/disks/osdisk-vm-demo" } } }
    @{ id = "$Base/Microsoft.Network/networkInterfaces/nic-demo"; name = 'nic-demo'; type = 'microsoft.network/networkinterfaces'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ ipConfigurations = @(@{ id = "$Base/Microsoft.Network/networkInterfaces/nic-demo/ipConfigurations/ipconfig1"; name = 'ipconfig1' }) } }
    @{ id = "$Base/Microsoft.Network/publicIPAddresses/pip-demo"; name = 'pip-demo'; type = 'microsoft.network/publicipaddresses'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; sku = @{ name = 'Standard' }
        properties = @{ publicIPAllocationMethod = 'Static'; publicIPAddressVersion = 'IPv4'; provisioningState = 'Succeeded'; ipConfiguration = @{ id = "$Base/Microsoft.Network/networkInterfaces/nic-demo/ipConfigurations/ipconfig1" } } }
    @{ id = "$Base/Microsoft.Web/serverFarms/plan-demo"; name = 'plan-demo'; type = 'microsoft.web/serverfarms'; kind = 'app'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; sku = @{ name = 'P1v3'; tier = 'PremiumV3'; capacity = 1 }
        properties = @{ status = 'Ready'; numberOfSites = 1 } }
    @{ id = "$Base/Microsoft.Web/sites/app-demo"; name = 'app-demo'; type = 'microsoft.web/sites'; kind = 'app'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ enabled = $true; state = 'Running'; sku = 'PremiumV3'; availabilityState = 'Normal'; containerSize = 0; serverFarmId = "$Base/Microsoft.Web/serverFarms/plan-demo"
            # As Resource Graph gives it: a container image from the customer's own registry.
            siteProperties = [ordered]@{ metadata = $null; properties = @([ordered]@{ name = 'LinuxFxVersion'; value = 'DOCKER|contosoregdemo.azurecr.io/teamdemo-api/webdemo:1.2.3' }, [ordered]@{ name = 'WindowsFxVersion'; value = $null }); appSettings = $null } } }
    @{ id = "$Base/Microsoft.Purview/accounts/pview-demo"; name = 'pview-demo'; type = 'microsoft.purview/accounts'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ sku = @{ name = 'Standard'; capacity = 1 }; createdBy = 'creator-demo'; friendlyName = 'Purview Demo'; createdAt = '2024-03-15T09:41:27Z' } }
    @{ id = "$Base/Microsoft.KeyVault/vaults/kv-demo"; name = 'kv-demo'; type = 'microsoft.keyvault/vaults'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ sku = @{ family = 'A'; name = 'standard' }; tenantId = $TenantId; enableSoftDelete = $true; enableRbacAuthorization = $true } }
    @{ id = "$Base/Microsoft.MachineLearningServices/workspaces/mlw-demo"; name = 'mlw-demo'; type = 'microsoft.machinelearningservices/workspaces'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; sku = @{ name = 'Basic' }
        properties = @{ friendlyName = 'ML Demo'; description = 'demo workspace'; storageAccount = "$Base/Microsoft.Storage/storageAccounts/stdemo"; keyVault = "$Base/Microsoft.KeyVault/vaults/kv-demo"; creationTime = '2024-03-15T09:41:27Z' } }
    @{ id = "$Base/Microsoft.Sql/managedInstances/sqlmi-demo"; name = 'sqlmi-demo'; type = 'microsoft.sql/managedinstances'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; sku = @{ name = 'GP_Gen5'; tier = 'GeneralPurpose'; family = 'Gen5'; capacity = 4 }
        properties = @{ vCores = 4; storageSizeInGB = 256; licenseType = 'LicenseIncluded'; state = 'Ready'; zoneRedundant = $false; instancePoolId = "$Base/Microsoft.Sql/instancePools/ipool-demo" } }
    @{ id = "$Base/Microsoft.Sql/managedInstances/sqlmi-demo/databases/midb-demo"; name = 'midb-demo'; type = 'microsoft.sql/managedinstances/databases'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ collation = 'SQL_Latin1_General_CP1_CI_AS'; creationDate = '2024-03-15T09:41:27Z'; status = 'Online' } }
    (New-Disk 'vm-demo')
    (New-Vm 'vm-test-demo' 'Linux' @{ Environment = 'test' })
    (New-Disk 'vm-test-demo')
    (New-Vm 'vm-sql-demo' 'Windows' $null)
    (New-Disk 'vm-sql-demo')
    (New-Vm 'vm-avd-demo-0' 'Windows' $null)
    (New-Disk 'vm-avd-demo-0')
    @{ id = "$Base/Microsoft.SqlVirtualMachine/SqlVirtualMachines/vm-sql-demo"; name = 'vm-sql-demo'; type = 'microsoft.sqlvirtualmachine/sqlvirtualmachines'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ virtualMachineResourceId = "$Base/Microsoft.Compute/virtualMachines/vm-sql-demo"; sqlServerLicenseType = 'PAYG'; sqlImageOffer = 'SQL2022-WS2022'; sqlManagement = 'Full'; sqlImageSku = 'Standard' } }
    @{ id = "$Base/Microsoft.Sql/servers/sqlsrv-demo"; name = 'sqlsrv-demo'; type = 'microsoft.sql/servers'; kind = 'v12.0'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; properties = @{ state = 'Ready'; version = '12.0' } }
    @{ id = "$Base/Microsoft.Sql/servers/sqlsrv-demo/databases/sqldb-demo"; name = 'sqldb-demo'; type = 'microsoft.sql/servers/databases'; kind = 'v12.0,user,vcore'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ status = 'Online'; maxSizeBytes = 34359738368; currentSku = @{ tier = 'GeneralPurpose'; capacity = 2 }; currentBackupStorageRedundancy = 'Geo'; elasticPoolId = "$Base/Microsoft.Sql/servers/sqlsrv-demo/elasticPools/pool-demo" } }
    @{ id = "$Base/Microsoft.Sql/servers/sqlsrv-demo/elasticPools/pool-demo"; name = 'pool-demo'; type = 'microsoft.sql/servers/elasticpools'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; properties = @{ state = 'Ready' } }
    @{ id = "$Base/Microsoft.Network/frontdoors/fd-demo"; name = 'fd-demo'; type = 'microsoft.network/frontdoors'; location = 'global'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ enabledState = 'Enabled'; provisioningState = 'Succeeded'; frontendEndpoints = @(
                @{ name = 'fe-demo'; properties = @{ hostName = 'fd-demo.example.test'; webApplicationFirewallPolicyLink = @{ id = "$Base/Microsoft.Network/FrontDoorWebApplicationFirewallPolicies/wafdemo" } } }
            ) } }
    @{ id = "$Base/Microsoft.Network/FrontDoorWebApplicationFirewallPolicies/wafdemo"; name = 'wafdemo'; type = 'microsoft.network/frontdoorwebapplicationfirewallpolicies'; location = 'global'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        sku = @{ name = 'Classic_AzureFrontDoor' }; properties = @{ policySettings = @{ enabledState = 'Enabled'; mode = 'Prevention' } } }
    @{ id = "$Base/Microsoft.Cdn/profiles/afd-demo"; name = 'afd-demo'; type = 'microsoft.cdn/profiles'; kind = 'frontdoor'; location = 'global'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        sku = @{ name = 'Standard_AzureFrontDoor' }; properties = @{ provisioningState = 'Succeeded'; resourceState = 'Active' } }
    @{ id = "$Base/Microsoft.DesktopVirtualization/hostpools/hp-demo"; name = 'hp-demo'; type = 'microsoft.desktopvirtualization/hostpools'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ hostPoolType = 'Pooled'; loadBalancerType = 'BreadthFirst'; maxSessionLimit = 10; preferredAppGroupType = 'Desktop' } }
    @{ id = "$AksBase/Microsoft.ContainerService/managedClusters/aks-demo"; name = 'aks-demo'; type = 'microsoft.containerservice/managedclusters'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-aks-demo'
        sku = @{ name = 'Base'; tier = 'Free' }; tags = @{ Environment = 'production' }
        properties = @{ kubernetesVersion = '1.29.4'; nodeResourceGroup = $NodeRg; networkProfile = @{ loadBalancerSku = 'Standard' }
            agentPoolProfiles = @(@{ name = 'nodepool1'; type = 'VirtualMachineScaleSets'; mode = 'System'; osType = 'Linux'; vmSize = 'Standard_D2s_v3'; osDiskSizeGB = 128; count = 2; maxPods = 30; orchestratorVersion = '1.29.4'; enableAutoScaling = $false }) } }
    @{ id = "$NodeBase/Microsoft.Compute/virtualMachineScaleSets/aks-nodepool1-vmss"; name = 'aks-nodepool1-vmss'; type = 'microsoft.compute/virtualmachinescalesets'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = $NodeRg
        sku = @{ name = 'Standard_D2s_v3'; tier = 'Standard'; capacity = 2 }
        properties = @{ timeCreated = '2024-03-15T09:41:27Z'; virtualMachineProfile = @{ storageProfile = @{ osDisk = @{ osType = 'Linux'; diskSizeGB = 128; managedDisk = @{ storageAccountType = 'Premium_LRS' } }; imageReference = @{ offer = 'aks'; version = 'latest' } } } } }
    @{ id = "$Base/Microsoft.Compute/virtualMachineScaleSets/vmss-demo"; name = 'vmss-demo'; type = 'microsoft.compute/virtualmachinescalesets'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        sku = @{ name = 'Standard_D2s_v3'; tier = 'Standard'; capacity = 1 }
        properties = @{ timeCreated = '2024-03-15T09:41:27Z'; virtualMachineProfile = @{ storageProfile = @{ osDisk = @{ osType = 'Linux'; diskSizeGB = 64; managedDisk = @{ storageAccountType = 'Standard_LRS' } }; imageReference = @{ offer = 'ubuntu-24_04-lts'; version = 'latest' } } } } }
    @{ id = "$Base/Microsoft.Databricks/workspaces/dbw-demo"; name = 'dbw-demo'; type = 'microsoft.databricks/workspaces'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        sku = @{ name = 'premium' }; properties = @{ createdDateTime = '2024-03-15T09:41:27Z'; managedResourceGroupId = "/subscriptions/$SubId/resourceGroups/rg-dbw-demo-managed"; parameters = @{ storageAccountName = @{ value = 'dbstoragedemo' }; storageAccountSkuName = @{ value = 'Standard_GRS' } } } }
    @{ id = "$Base/Microsoft.Network/trafficManagerProfiles/tm-demo"; name = 'tm-demo'; type = 'microsoft.network/trafficmanagerprofiles'; location = 'global'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ profileStatus = 'Enabled'; trafficRoutingMethod = 'Priority'; monitorConfig = @{ profileMonitorStatus = 'Online' } } }
    @{ id = "$Base/Microsoft.Storage/storageAccounts/stdemo"; name = 'stdemo'; type = 'microsoft.storage/storageaccounts'; kind = 'StorageV2'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        sku = @{ name = 'Standard_LRS'; tier = 'Standard' }; properties = @{ accessTier = 'Hot'; primaryLocation = 'eastus'; statusOfPrimary = 'available'; creationTime = '2024-03-15T09:41:27Z' } }
)
# desktopvirtualizationresources rows: the session host on vm-avd-demo-0.
$Global:StandInAvdRows = @(
    @{ id = "$Base/Microsoft.DesktopVirtualization/hostpools/hp-demo/sessionhosts/vm-avd-demo-0"; name = 'hp-demo/vm-avd-demo-0'; type = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'
        properties = @{ resourceId = "$Base/Microsoft.Compute/virtualMachines/vm-avd-demo-0"; agentVersion = '1.0.0.0'; allowNewSession = $true; updateState = 'Succeeded'; status = 'Available'; osVersion = '10.0.22631' } }
)
# Usage rows: resources in the inventory, and resources that are not in it.
$Global:StandInUsage = @(
    @{ Uri = "$Base/Microsoft.Compute/virtualMachines/vm-demo"; Category = 'Virtual Machines' }
    @{ Uri = "$Base/Microsoft.Compute/disks/osdisk-vm-demo"; Category = 'Storage' }
    @{ Uri = "$Base/Microsoft.Sql/servers/sqlsrv-demo/databases/sqldb-demo"; Category = 'SQL Database' }
    @{ Uri = "$Base/Microsoft.Sql/servers/sqlsrv-demo/databases/sqldb-gone"; Category = 'SQL Database' }
    @{ Uri = "$Base/Microsoft.Network/frontdoors/fd-demo"; Category = 'Azure Front Door Service' }
    @{ Uri = "/subscriptions/$SubId/resourceGroups/$NodeRg/providers/Microsoft.Compute/disks/osdisk-aks-gone"; Category = 'Storage' }
    @{ Uri = "/subscriptions/$SubId/providers/Microsoft.Insights/components/insights-gone"; Category = 'Application Insights' }
    # Ids that do not read as a resource id; the first in two rows.
    @{ Uri = "$Base//Microsoft.KeyVault/vaults/kv-demo-odd"; Category = 'Key Vault' }
    @{ Uri = "$Base//Microsoft.KeyVault/vaults/kv-demo-odd"; Category = 'Key Vault' }
    @{ Uri = "$Base/Microsoft.Logic/workflows/logic-demo-odd/"; Category = 'Logic Apps' }
    @{ Uri = "$Base/Microsoft.EventHub/namespaces/eh-demo-odd/ehdemoodd"; Category = 'Event Hubs' }
    @{ Uri = "/$Base/Microsoft.Network/loadBalancers/lb-demo-odd"; Category = 'Load Balancer' }
    @{ Uri = "$Base/Microsoft.ServiceBus/namespaces/sb-demo-gone/topics/`$system"; Category = 'Service Bus' }
) | ForEach-Object {
    [pscustomobject]@{
        InstanceData     = (@{ 'Microsoft.Resources' = @{ resourceUri = $_.Uri; location = 'eastus'; additionalInfo = @{ ServiceType = 'Standard'; ConsumptionMeter = 'meter-demo' } } } | ConvertTo-Json -Depth 5 -Compress)
        MeterCategory    = $_.Category; MeterId = 'meter-demo'; MeterName = 'Hours'; MeterRegion = 'US East'; MeterSubCategory = 'General'
        Quantity         = [decimal]24; Unit = '1 Hour'
        UsageStartTime   = [datetime]::SpecifyKind([datetime]'2026-10-01T00:00:00', 'Utc'); UsageEndTime = [datetime]::SpecifyKind([datetime]'2026-10-02T00:00:00', 'Utc')
    }
}
if ($DroppedRows)
{
    $Global:StandInUsage[0].Quantity = [decimal]-24
    $Global:StandInUsage[1].MeterId = ''
    # A last row with no InstanceData: it is written with an empty ResourceId.
    $NoId = $Global:StandInUsage[2].PSObject.Copy()
    $NoId.InstanceData = $null
    $Global:StandInUsage += $NoId
}
$FoundryId = "$Base/Microsoft.CognitiveServices/accounts/foundry-demo"
if ($Marketplace)
{
    # The Marketplace usage as Get-UsageAggregates gives it too: a meter id, no category,
    # name or unit.
    $Bare = $Global:StandInUsage[0].PSObject.Copy()
    $Bare.InstanceData = (@{ 'Microsoft.Resources' = @{ resourceUri = $FoundryId; location = 'eastus'; additionalInfo = @{} } } | ConvertTo-Json -Depth 5 -Compress)
    $Bare.MeterCategory = ''; $Bare.MeterId = 'claude-consumption-units'; $Bare.MeterName = ''; $Bare.MeterRegion = ''; $Bare.MeterSubCategory = ''; $Bare.Unit = ''
    $Global:StandInUsage += $Bare
}
function global:Invoke-StandInGraph
{
    $Joined = $args -join ' '
    $global:LASTEXITCODE = 0
    if ($Joined -like 'account show*') { return ('{"user":{"name":"tester"},"tenantId":"' + $TenantId + '"}') }
    if ($Joined -like 'account list*') { return (ConvertTo-Json -InputObject @($Global:StandInSubs) -Compress) }
    if ($Joined -like 'graph*')
    {
        $Rows = @(if ($Joined -match 'desktopvirtualizationresources') { $Global:StandInAvdRows } else { $Global:StandInRows })
        if ($Joined -match 'summarize count\(\)') { return ('{{"data":[{{"count_":{0}}}],"count":1}}' -f $Rows.Count) }
        return (@{ data = $Rows; count = $Rows.Count } | ConvertTo-Json -Depth 10 -Compress)
    }
    return $null
}
function global:Get-AzContext { [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' }; Subscription = [pscustomobject]@{ Id = '12345678-1234-1234-1234-123456789012'; Name = 'Demo Subscription' }; Account = [pscustomobject]@{ Id = 'tester' } } }
function global:Set-AzContext { [CmdletBinding()] param($Subscription, $Scope, $Context) $null }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
function global:Get-AzComputeResourceSku
{
    param($Location)
    [pscustomobject]@{ Name = 'Standard_D2s_v3'; ResourceType = 'virtualMachines'; Capabilities = @([pscustomobject]@{ Name = 'vCPUs'; Value = '2' }, [pscustomobject]@{ Name = 'MemoryGB'; Value = '8' }) }
}
function global:Get-AzUsageAggregate
{
    [CmdletBinding()]
    param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken)
    [pscustomobject]@{ UsageAggregations = @($Global:StandInUsage | ForEach-Object { [pscustomobject]@{ Properties = $_.PSObject.Copy() } }); ContinuationToken = $null }
}
# Get-UsageAggregates is an alias of Get-AzUsageAggregate once Az.Billing is
# loaded, and an alias wins over a function: the stand-in is the alias's target.
function global:Get-UsageAggregates { Get-AzUsageAggregate @args }
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri)
    $Target = if ($Path) { $Path } else { $Uri }
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10) } }
    if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = "/subscriptions/$SubId/providers/Microsoft.Authorization/roleDefinitions/reader"; scope = "/subscriptions/$SubId"; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) }) }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    if ($Target -match '/UsageAggregates\?') { return (& $Json @{ value = @(@{ properties = @{ quantity = 24; instanceData = $Global:StandInUsage[0].InstanceData } }) }) }
    if ($Target -match 'Microsoft\.ResourceGraph/resources') { return (& $Json @{ data = @(@{ subscriptionId = $SubId; ResourceCount = @($Global:StandInRows).Count }) }) }
    if ($Marketplace -and $Target -match '/providers/Microsoft\.Consumption/marketplaces\?')
    {
        $Offer = 'Claude in Microsoft Foundry (Anthropic hosted)'
        $Plan = 'claude-ccu-anthropic-hosted-plan'
        if ($NoMeterId)
        {
            return (& $Json @{ value = @(
                        @{ properties = @{ offerName = $Offer; planName = $Plan; unitOfMeasure = 'per 1 ccu'; consumedQuantity = 24; isRecurringCharge = $false; usageStart = '2026-10-01T00:00:00.0000000Z'; usageEnd = '2026-10-01T23:59:59.0000000Z'; instanceId = $FoundryId } }
                        @{ properties = @{ planName = $Plan; consumedQuantity = 1; isRecurringCharge = $true; usageStart = '2026-10-01T00:00:00.0000000Z'; usageEnd = '2026-10-01T23:59:59.0000000Z'; instanceId = "$Base/Microsoft.SaaS/resources/saas-demo" } }
                    ) })
        }
        return (& $Json @{ value = @(
                    @{ tags = [ordered]@{ deployment = 'dep-claude-demo'; model = 'claude-sonnet-5'; usage_type = 'input-tokens'; owner = 'team-demo' }
                        properties = @{ meterId = 'claude-consumption-units'; offerName = $Offer; planName = $Plan; unitOfMeasure = 'per 1 ccu'; consumedQuantity = 868.081; usageStart = '2026-10-01T00:00:00.0000000Z'; usageEnd = '2026-10-01T23:59:59.0000000Z'; instanceId = $FoundryId } }
                    @{ tags = $null
                        properties = @{ meterId = ''; offerName = $Offer; planName = $Plan; unitOfMeasure = ''; consumedQuantity = 1; isRecurringCharge = $true; usageStart = '2026-10-01T00:00:00.0000000Z'; usageEnd = '2026-10-31T23:59:59.0000000Z'; instanceId = $FoundryId } }
                ) })
    }
    if ($Marketplace -and $Target -match '/accounts/foundry-demo/deployments\?') { return (& $Json @{ value = @(@{ name = 'dep-claude-demo'; sku = @{ name = 'GlobalStandard' } }) }) }
    if ($Marketplace -and $Target -match '/accounts/foundry-demo\?') { return (& $Json @{ location = 'eastus' }) }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}

# Az PowerShell sign-in, subscription list and Resource Graph paging on top of the stand-ins above.
$env:RDA_AZPS_STANDINS = $StandIns
. $StandIns
Set-Location $Tree
$Params = @{ SubscriptionID = $SubId; OutputDirectory = $Out }
if (-not $Plain) { $Params.Obfuscate = $true }
if ($ReportName) { $Params.ReportName = $ReportName }
& (Join-Path $Tree 'ResourceInventory.ps1') @Params
exit $LASTEXITCODE
'@ | Set-Content -Path $Harness -Encoding utf8

    $Pwsh = (Get-Process -Id $PID).Path
    $ArgList = @('-NoProfile', '-NonInteractive', '-File', $Harness, '-Tree', $Tree, '-Out', $Out, '-Modules', (Join-Path $WorkDir 'modules'), '-StandIns', (Join-Path $TestsRoot 'Helpers/AzPsStandIns.ps1'))
    if ($Plain) { $ArgList += '-Plain' }
    if ($DroppedRows) { $ArgList += '-DroppedRows' }
    if ($Marketplace) { $ArgList += '-Marketplace' }
    if ($NoMeterId) { $ArgList += '-NoMeterId' }
    if ($ReportName) { $ArgList += @('-ReportName', $ReportName) }
    $Console = @(& $Pwsh @ArgList 2>&1 | ForEach-Object { [string]$_ })
    $Exit = $LASTEXITCODE
    # The run's report zip is named after its report name.
    $ZipFilter = if ($ReportName) { $ReportName + '_*.zip' } else { 'ResourcesReport_*.zip' }
    $Zip = Get-ChildItem -Path $Out -Filter $ZipFilter -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    $Dict = Get-ChildItem -Path $Out -Filter 'ObfuscationDictionary_*.json' -File -Recurse -ErrorAction SilentlyContinue | Select-Object -First 1
    # A run that did not end with 0 (a collector failed: exit 4) can still
    # leave a zip, with resource types missing, and the tests would then skip
    # what they cannot find. Such a zip is not offered: the caller's BeforeAll
    # throws with the run's exit code and console.
    if ($Exit -ne 0) { $Zip = $null }
    return [pscustomobject]@{
        ZipPath        = $(if ($null -ne $Zip) { $Zip.FullName } else { $null })
        DictionaryPath = $(if ($null -ne $Dict) { $Dict.FullName } else { $null })
        Generated      = $true
        WorkDir        = $WorkDir
        Exit           = $Exit
        Console        = ($Console -join "`n")
    }
}
