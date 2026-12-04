# Requires -Modules Pester
# =============================================================================
# VmSizeSubscriptionKey.Tests.ps1
#
# The VM size lookup (Get-RdaVmSizeSkus in Functions/Common.Functions.ps1) and
# the two collectors that call it (Services/Compute/VirtualMachines.ps1 and
# Services/Containers/VMSS.ps1).
#
# WHY THIS TEST EXISTS
# --------------------
# Under Run-AllSubscriptions.ps1 the Azure context during collection is not the
# subscription being collected: the context is switched per subscription only
# later, in the consumption phase, and not at all with -SkipConsumption. The
# failure shape: a lookup keyed by the context's subscription, which files a
# refusal, a spent wait budget or a "marked incomplete" flag under one
# subscription and applies it to every later one, so their VMs and scale sets
# get blank CPU and memory, no gap of their own is recorded, and the run can end
# as complete. These tests prove that each lookup is asked, keyed and filed
# under the subscription of the rows it sizes, that a gap or a hold of one
# subscription leaves the next one alone, that the lists kept hold only what the
# collectors read and are dropped at each run of ResourceInventory.ps1, and that
# the key parts cannot run together.
#
# The seam: stand-ins for Get-AzContext and Get-AzComputeResourceSku, replaced by
# Pester mocks, and the collectors run as scripts on made-up rows. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/VmSizeSubscriptionKey.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    # Get-IncompleteDataReason: how the wrappers decide a subscription stays on the retry list.
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
    $script:VmCollector = Join-Path $script:RepoRoot 'Services/Compute/VirtualMachines.ps1'
    $script:VmssCollector = Join-Path $script:RepoRoot 'Services/Containers/VMSS.ps1'

    # Stand-ins for Mock to replace, so the suite needs no Az module.
    function Get-AzComputeResourceSku { param($Location, $DefaultProfile) }
    function Get-AzContext { param([switch]$ListAvailable) }

    function New-ContextStandIn
    {
        param([string]$SubscriptionId, [string]$Name = '', [string]$Account = 'reader@example.test')
        [pscustomobject]@{
            Subscription = [pscustomobject]@{ Id = $SubscriptionId; Name = $Name }
            Account      = [pscustomobject]@{ Id = $Account }
        }
    }

    function New-Refusal
    {
        param([int]$Status)
        $Ex = [System.Exception]::new(('HTTP {0}' -f [string]($Status)))
        $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue $Status -Force
        $Ex
    }

    function New-SizeList
    {
        @(
            [pscustomobject]@{
                Name         = 'Standard_D2s_v3'
                ResourceType = 'virtualMachines'
                Capabilities = @(
                    [pscustomobject]@{ Name = 'vCPUs'; Value = '2' }
                    [pscustomobject]@{ Name = 'MemoryGB'; Value = '8' }
                    [pscustomobject]@{ Name = 'MaxDataDiskCount'; Value = '4' }
                )
                Restrictions = @('not kept')
                LocationInfo = @('not kept')
            }
            [pscustomobject]@{ Name = 'Premium_LRS'; ResourceType = 'disks' }
        )
    }

    function New-VmRow
    {
        param([string]$Name, [string]$SubscriptionId, [string]$Location = 'eastus')
        [pscustomobject]@{
            TYPE           = 'microsoft.compute/virtualmachines'
            id             = "/subscriptions/$SubscriptionId/resourcegroups/rg-vm/providers/microsoft.compute/virtualmachines/$Name"
            NAME           = $Name
            RESOURCEGROUP  = 'rg-vm'
            LOCATION       = $Location
            subscriptionId = $SubscriptionId
            PROPERTIES     = [pscustomobject]@{ hardwareProfile = [pscustomobject]@{ vmSize = 'Standard_D2s_v3' } }
        }
    }

    function New-VmssRow
    {
        param([string]$Name, [string]$SubscriptionId, [string]$Location = 'eastus')
        [pscustomobject]@{
            TYPE           = 'microsoft.compute/virtualmachinescalesets'
            id             = "/subscriptions/$SubscriptionId/resourcegroups/rg-vmss/providers/microsoft.compute/virtualmachinescalesets/$Name"
            NAME           = $Name
            RESOURCEGROUP  = 'rg-vmss'
            LOCATION       = $Location
            subscriptionId = $SubscriptionId
            sku            = [pscustomobject]@{ name = 'Standard_D2s_v3'; tier = 'Standard'; capacity = 2 }
            PROPERTIES     = [pscustomobject]@{}
        }
    }

    $script:Subs = @(
        [pscustomobject]@{ id = 'sub-a'; Name = 'Alpha' }
        [pscustomobject]@{ id = 'sub-b'; Name = 'Bravo' }
    )
}

Describe 'Get-RdaVmSizeSkus files each lookup under the subscription of the rows it sizes' {

    BeforeEach {
        $Global:RdaVmSizeSkuCache = @{}
        $Global:RdaNetworkDown = $false
        $Global:MetricsFailedSubs = @()
        $script:SavedSubscriptions = Get-Variable -Name Subscriptions -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $Global:Subscriptions = $script:Subs
        Mock Write-Log { }
        Mock Start-Sleep { }
        # The context of a wrapper run while it collects: a subscription the run does not collect.
        Mock Get-AzContext { if ($ListAvailable) { @() } else { New-ContextStandIn -SubscriptionId 'sub-default' -Name 'Default' } }
    }

    AfterEach {
        $Global:RdaVmSizeSkuCache = $null
        $Global:RdaNetworkDown = $false
        $Global:MetricsFailedSubs = $null
        $Global:Subscriptions = $script:SavedSubscriptions
    }

    It 'asks again for the next subscription after one was refused (HTTP 403), and marks each one incomplete under its own id' {
        Mock Get-AzComputeResourceSku { throw (New-Refusal -Status 403) }
        $Rows = @((New-VmRow -Name 'vm-a' -SubscriptionId 'sub-a'), (New-VmRow -Name 'vm-b' -SubscriptionId 'sub-b'))
        $Out = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/VirtualMachines.ps1') -Sub $script:Subs -Resources $Rows -Task 'Processing')
        $Out.Count | Should -Be 2
        Should -Invoke Get-AzComputeResourceSku -Times 2 -Exactly
        $Marks = @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs)
        @($Marks | ForEach-Object { $_.Id } | Sort-Object -Culture 'en-US') | Should -Be @('sub-a', 'sub-b')
        @($Marks | Where-Object { $_.Id -eq 'sub-b' })[0].Name | Should -Be 'Bravo'
        @($Marks | Where-Object { $_.Id -eq 'sub-default' }).Count | Should -Be 0
    }

    It 'keeps the next subscription asking after one used up its wait budget' {
        # sub-a waits 300 s twice, so its next wait passes the budget and it is held for
        # the rest of the run. sub-b has its own budget and is asked.
        Mock Get-ConsumptionErrorStatusCode { 429 }
        Mock Get-RdaRetryAfterSeconds { 300 }
        Mock Get-AzComputeResourceSku {
            if ($script:InB) { return (New-SizeList) }
            throw [System.Exception]::new('Too many requests')
        }
        $script:InB = $false
        Get-RdaVmSizeSkus -Location 'eastus' -SubscriptionId 'sub-a' | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -Times 3 -Exactly
        $script:InB = $true
        @(Get-RdaVmSizeSkus -Location 'eastus' -SubscriptionId 'sub-b')[0].Name | Should -Be 'Standard_D2s_v3'
        Should -Invoke Get-AzComputeResourceSku -Times 4 -Exactly
        $Global:RdaVmSizeSkuCache['sub-a|retry-not-before'] | Should -Be ([datetime]::MaxValue)
        $Global:RdaVmSizeSkuCache.ContainsKey('sub-b|retry-not-before') | Should -BeFalse
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs | ForEach-Object { $_.Id }) | Should -Be @('sub-a')
    }

    It 'asks in the context the sign-in holds for that subscription when there is one' {
        Mock Get-AzContext {
            if ($ListAvailable) { @((New-ContextStandIn -SubscriptionId 'sub-default'), (New-ContextStandIn -SubscriptionId 'sub-b' -Account 'someone-else@example.test'), (New-ContextStandIn -SubscriptionId 'sub-b')) }
            else { New-ContextStandIn -SubscriptionId 'sub-default' }
        }
        Mock Get-AzComputeResourceSku { New-SizeList }
        $null = Get-RdaVmSizeSkus -Location 'eastus' -SubscriptionId 'sub-b'
        Should -Invoke Get-AzComputeResourceSku -Times 1 -Exactly -ParameterFilter { $DefaultProfile.Subscription.Id -eq 'sub-b' -and $DefaultProfile.Account.Id -eq 'reader@example.test' }
    }

    It 'asks in the current context, and still files under the subscription asked for, when the sign-in holds none for it' {
        Mock Get-AzComputeResourceSku { New-SizeList }
        $null = Get-RdaVmSizeSkus -Location 'eastus' -SubscriptionId 'sub-b'
        Should -Invoke Get-AzComputeResourceSku -Times 1 -Exactly -ParameterFilter { $DefaultProfile.Subscription.Id -eq 'sub-default' }
        $Global:RdaVmSizeSkuCache.ContainsKey('sub-b|eastus') | Should -BeTrue
        $Global:RdaVmSizeSkuCache.ContainsKey('sub-default|eastus') | Should -BeFalse
    }

    It 'keeps only the name, the type and the vCPUs and MemoryGB capabilities of each size' {
        Mock Get-AzComputeResourceSku { New-SizeList }
        $Skus = @(Get-RdaVmSizeSkus -Location 'eastus' -SubscriptionId 'sub-a')
        $Skus.Count | Should -Be 1
        @($Skus[0].PSObject.Properties.Name | Sort-Object -Culture 'en-US') | Should -Be @('Capabilities', 'Name', 'ResourceType')
        @($Skus[0].Capabilities | ForEach-Object { '{0}={1}' -f [string]($_.Name), [string]($_.Value) }) | Should -Be @('vCPUs=2', 'MemoryGB=8')
        $Cached = @($Global:RdaVmSizeSkuCache['sub-a|eastus'])
        $Cached[0].PSObject.Properties['Restrictions'] | Should -BeNullOrEmpty
    }

    It 'sizes the collector rows of every subscription from the lists it reads' {
        Mock Get-AzComputeResourceSku { New-SizeList }
        $Rows = @((New-VmRow -Name 'vm-a' -SubscriptionId 'sub-a'), (New-VmRow -Name 'vm-b' -SubscriptionId 'sub-b'))
        $Out = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/VirtualMachines.ps1') -Sub $script:Subs -Resources $Rows -Task 'Processing')
        @($Out | ForEach-Object { '{0}:{1}:{2}' -f [string]($_.Name), [string]($_.CPU), [string]($_.Memory) }) | Should -Be @('vm-a:2:8', 'vm-b:2:8')
        $Scale = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Containers/VMSS.ps1') -Sub $script:Subs -Resources @(New-VmssRow -Name 'vmss-a' -SubscriptionId 'sub-a') -Task 'Processing')
        '{0}:{1}' -f [string]($Scale[0].vCPUs), [string]($Scale[0].RAM) | Should -Be '2:8'
        # Both collectors and both subscriptions: one call per subscription and region.
        Should -Invoke Get-AzComputeResourceSku -Times 2 -Exactly
    }

    It 'files a subscription id given in another case under the same key' {
        Mock Get-AzComputeResourceSku { New-SizeList }
        $null = Get-RdaVmSizeSkus -Location 'EastUS' -SubscriptionId 'SUB-A'
        $null = Get-RdaVmSizeSkus -Location 'eastus' -SubscriptionId 'sub-a'
        Should -Invoke Get-AzComputeResourceSku -Times 1 -Exactly
    }

    It 'refuses a <Part> that holds the key separator' -ForEach @(
        @{ Part = 'region'; Location = 'east|us'; SubscriptionId = 'sub-a' }
        @{ Part = 'subscription id'; Location = 'eastus'; SubscriptionId = 'sub-a|eastus' }
    ) {
        Mock Get-AzComputeResourceSku { New-SizeList }
        { Get-RdaVmSizeSkus -Location $Location -SubscriptionId $SubscriptionId } | Should -Throw
        Should -Invoke Get-AzComputeResourceSku -Times 0 -Exactly
    }

    It 'marks the scale sets'' subscription incomplete, without asking Azure, once the network is marked down' {
        $Global:RdaNetworkDown = $true
        Mock Get-AzComputeResourceSku { New-SizeList }
        $Scale = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Containers/VMSS.ps1') -Sub $script:Subs -Resources @(New-VmssRow -Name 'vmss-b' -SubscriptionId 'sub-b') -Task 'Processing')
        $Scale.Count | Should -Be 1
        $Scale[0].vCPUs | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -Times 0 -Exactly
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs | ForEach-Object { $_.Id }) | Should -Be @('sub-b')
        Get-IncompleteDataReason -MetricsEntries $Global:MetricsFailedSubs -MetricsBefore 0 | Should -Not -BeNullOrEmpty
    }
}

Describe 'The collectors without the lookup helper loaded' {

    It 'make no Azure size call from <Collector> once the network is marked down' -ForEach @(
        @{ Collector = 'VirtualMachines.ps1'; Kind = 'vm' }
        @{ Collector = 'VMSS.ps1'; Kind = 'vmss' }
    ) {
        # A fresh runspace: no Common.Functions.ps1, so the collector takes its own
        # path, as a collector test does.
        $Script = if ($Kind -eq 'vm') { $script:VmCollector } else { $script:VmssCollector }
        $Row = if ($Kind -eq 'vm') { New-VmRow -Name 'vm-x' -SubscriptionId 'sub-a' } else { New-VmssRow -Name 'vmss-x' -SubscriptionId 'sub-a' }
        $Ps = [PowerShell]::Create()
        try
        {
            $null = $Ps.AddScript({
                    param($Script, $Row, $Subs)
                    $Global:SizeCalls = 0
                    function Get-AzComputeResourceSku { param($Location) $Global:SizeCalls++ }
                    $Global:RdaNetworkDown = $true
                    $Out = @(& $Script -Sub $Subs -Resources @($Row) -Task 'Processing')
                    [pscustomobject]@{ Rows = $Out.Count; SizeCalls = $Global:SizeCalls; Helper = [bool](Get-Command -Name 'Get-RdaVmSizeSkus' -ErrorAction SilentlyContinue) }
                }).AddArgument($Script).AddArgument($Row).AddArgument($script:Subs)
            $Result = @($Ps.Invoke())[-1]
            $Result.Helper | Should -BeFalse
            $Result.Rows | Should -Be 1
            $Result.SizeCalls | Should -Be 0
        }
        finally
        {
            $Ps.Dispose()
        }
    }
}

Describe 'ResourceInventory.ps1 drops the VM size lists at each run' {

    It 'resets the lookup state at the top of the script, outside the direct-run block, so each -RunAllSubs run starts with none' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $TopLevel = @($Ast.EndBlock.Statements | Where-Object {
                $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -eq '$Global:RdaVmSizeSkuCache' -and $_.Right.Extent.Text -eq '@{}'
            })
        $TopLevel.Count | Should -Be 1
        # Before the statement that runs the collection (the first top-level statement,
        # not a function definition, that calls ExecuteInventoryProcessing).
        $Run = @($Ast.EndBlock.Statements | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Extent.Text -cmatch '\bExecuteInventoryProcessing\b' })
        $Run.Count | Should -BeGreaterThan 0
        $TopLevel[0].Extent.StartOffset | Should -BeLessThan $Run[0].Extent.StartOffset
    }
}
