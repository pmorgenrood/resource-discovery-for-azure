# The whole tool as its own pwsh process against stand-in Azure: the wrapper with
# the REAL ResourceInventory.ps1, for a test of what one run says from its first
# line to its last. Dot-source this file in a test's BeforeAll, after
# WrapperProcessHarness.ps1, whose Invoke-RdaWrapperProcess starts the wrapper.
#
#   New-RdaWholeRunTool -TestBase <scratch folder>
#       the tool of New-RdaWrapperProcessTool with the real ResourceInventory.ps1,
#       two of its collectors (VirtualMachines, VMDisk), six planted ones, and
#       stand-in Azure that gives each subscription its machine and disk.
#   Invoke-RdaWholeDirectRun -Tool <tool> -CaseHome <home> -Scenario <json file> -ArgumentText <text>
#       starts ResourceInventory.ps1 itself, with the text as it is typed at a prompt.
#
# A sign-in of a service principal (-Appid) adds its id and the tenant to
# <home>/signed-in.txt; any other sign-in fails.
#
# The scenario file holds Tenant and Subscriptions (Id, Name, Vm, Rg), and by
# subscription id:
#   CollectorFaults    the text the first planted collector throws; {0} is the
#                      machine's Azure id, {1} its name, {2} its resource group
#   StopFaults         the same for every planted collector, so the run stops
#                      collecting that subscription (too many failures in a row)
#   UsageFaults        the text the usage query throws
#   KillOnceIds        (a list) the process that collects this subscription is
#                      killed, the first time only
# Made-up names and placeholder ids only.

function New-RdaWholeRunTool
{
    param([Parameter(Mandatory = $true)][string]$TestBase)
    $Tool = New-RdaWrapperProcessTool -TestBase $TestBase
    $RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $ToolRoot = Split-Path $Tool.Wrapper -Parent
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'ResourceInventory.ps1') -Destination $ToolRoot -Force
    foreach ($Collector in 'Compute/VirtualMachines.ps1', 'Storage/VMDisk.ps1')
    {
        $To = Join-Path $ToolRoot (Join-Path 'Services' $Collector)
        New-Item -ItemType Directory -Path (Split-Path $To -Parent) -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $RepoRoot (Join-Path 'Services' $Collector)) -Destination $To
    }
    $Planted = @'
param($Sub, $Resources, $Task, $ResourceIdDictionary)
if ($Task -ne 'Processing') { return }
$Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
$Vm = @($Resources | Where-Object { $_.type -eq 'microsoft.compute/virtualmachines' })[0]
if ($null -eq $Vm) { return }
$Id = [string]$Vm.subscriptionId
$Mark = Join-Path $env:RDA_STANDIN_HOME ('killed-' + $Id)
if (@($Scenario.KillOnceIds) -contains $Id -and -not (Test-Path -LiteralPath $Mark)) { Set-Content -LiteralPath $Mark -Value $PID; Stop-Process -Id $PID -Force; Start-Sleep -Seconds 60 }
$Texts = @(if ($PSCommandPath -like '*ZPlanted1.ps1') { $Scenario.CollectorFaults.$Id }; $Scenario.StopFaults.$Id) | Where-Object { $_ }
foreach ($Text in $Texts) { throw ($Text -f [string]$Vm.id, [string]$Vm.name, [string]$Vm.resourceGroup) }
'@
    foreach ($N in 1..6) { Set-Content -LiteralPath (Join-Path $ToolRoot ('Services/Compute/ZPlanted{0}.ps1' -f $N)) -Value $Planted -Encoding utf8 }

    $Accounts = @'
$script:Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
$script:Current = $null
$script:Account = [pscustomobject]@{ Id = 'operator@example.com'; Type = 'User' }
function Get-RdaStandInContext
{
    [pscustomobject]@{ Account = $script:Account; Tenant = [pscustomobject]@{ Id = $script:Scenario.Tenant }; Subscription = [pscustomobject]@{ Id = $script:Current; Name = 'stand-in' }; Environment = [pscustomobject]@{ Name = 'AzureCloud'; ResourceManagerUrl = 'https://management.azure.com/' } }
}
function Get-AzContext { [CmdletBinding()] param([switch]$ListAvailable) Get-RdaStandInContext }
function Set-AzContext { [CmdletBinding()] param($Subscription, $Tenant, $Context, $Scope) if ($Subscription) { $script:Current = [string]$Subscription }; Get-RdaStandInContext }
function Import-AzContext { [CmdletBinding()] param($Path) Get-RdaStandInContext }
function Save-AzContext { [CmdletBinding()] param($Path, [switch]$Force) Set-Content -LiteralPath $Path -Value '{}' }
function Disable-AzContextAutosave { [CmdletBinding()] param($Scope) }
function Get-AzContextAutosaveSetting { [CmdletBinding()] param($Scope) [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
function Connect-AzAccount
{
    [CmdletBinding()] param($Tenant, [switch]$UseDeviceAuthentication, $Scope, [switch]$ServicePrincipal, [pscredential]$Credential)
    if (-not $ServicePrincipal) { throw 'stand-in: no sign-in expected' }
    $script:Account = [pscustomobject]@{ Id = $Credential.UserName; Type = 'ServicePrincipal' }
    Add-Content -LiteralPath (Join-Path $env:RDA_STANDIN_HOME 'signed-in.txt') -Value ($Credential.UserName + ' ' + $Tenant)
}
function Get-AzAccessToken
{
    [CmdletBinding()] param($TenantId, $ResourceUrl, [switch]$AsSecureString, $ResourceTypeName)
    $Claims = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"stand-in-caller"}')).TrimEnd('=')
    [pscustomobject]@{ Token = ('e30.{0}.c2ln' -f $Claims); Type = 'Bearer'; TenantId = $script:Scenario.Tenant; ExpiresOn = (Get-Date).AddHours(1) }
}
function Get-AzSubscription
{
    [CmdletBinding()] param($TenantId, $SubscriptionId)
    foreach ($Sub in $script:Scenario.Subscriptions)
    {
        if ($SubscriptionId -and $Sub.Id -ne $SubscriptionId) { continue }
        [pscustomobject]@{ Id = $Sub.Id; SubscriptionId = $Sub.Id; Name = $Sub.Name; State = 'Enabled'; TenantId = $script:Scenario.Tenant; HomeTenantId = $script:Scenario.Tenant }
    }
}
function Get-RdaStandInRow
{
    param([string[]]$Ids)
    foreach ($Sub in @($script:Scenario.Subscriptions | Where-Object { $Ids -contains $_.Id }))
    {
        $Base = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Compute' -f $Sub.Id, $Sub.Rg
        @{ id = "$Base/virtualMachines/$($Sub.Vm)"; name = $Sub.Vm; type = 'microsoft.compute/virtualmachines'; location = 'westeurope'; subscriptionId = $Sub.Id; resourceGroup = $Sub.Rg; zones = @(); tags = @{}
            properties = @{ hardwareProfile = @{ vmSize = 'Standard_D2s_v3' }; storageProfile = @{ osDisk = @{ osType = 'Linux'; diskSizeGB = 64; managedDisk = @{ id = "$Base/disks/$($Sub.Vm)-os"; storageAccountType = 'Premium_LRS' } }; dataDisks = @(); imageReference = @{ offer = 'ubuntu'; publisher = 'canonical'; sku = '24' } }; extended = @{ instanceView = @{ powerState = @{ displayStatus = 'VM running' } } }; networkProfile = @{ networkInterfaces = @() }; timeCreated = '2024-03-15T09:41:27Z' }
        }
        @{ id = "$Base/disks/$($Sub.Vm)-os"; name = "$($Sub.Vm)-os"; type = 'microsoft.compute/disks'; location = 'westeurope'; subscriptionId = $Sub.Id; resourceGroup = $Sub.Rg; managedBy = "$Base/virtualMachines/$($Sub.Vm)"; sku = @{ name = 'Premium_LRS' }; properties = @{ diskSizeGB = 64; diskState = 'Attached'; timeCreated = '2024-03-15T09:41:27Z' } }
    }
}
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Uri, [string]$Payload)
    $Target = if ($Path) { $Path } else { $Uri }
    $Answer = { param([int]$Status, $Body) [pscustomobject]@{ StatusCode = $Status; Content = (ConvertTo-Json -InputObject $Body -Depth 12 -Compress); Headers = @{} } }
    $Id = if ($Target -match '/subscriptions/([^/?]+)') { $Matches[1] } else { '' }
    if ($Target -match '/roleAssignments\?') { return & $Answer 200 @{ value = @(@{ properties = @{ scope = "/subscriptions/$Id"; principalId = 'stand-in-caller'; roleDefinitionId = "/subscriptions/$Id/providers/Microsoft.Authorization/roleDefinitions/reader" } }) } }
    if ($Target -match '/roleDefinitions/') { return & $Answer 200 @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } } }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return & $Answer 200 @{ value = @(@{ actions = @('*/read'); notActions = @() }) } }
    if ($Target -match 'Microsoft\.ResourceGraph/resources')
    {
        $Asked = $Payload | ConvertFrom-Json
        $Rows = @(Get-RdaStandInRow -Ids @($Asked.subscriptions))
        $Query = [string]$Asked.query
        # Resource Graph compares text with == by its letters, and keeps the group in small ones.
        if ($Query -match "resourceGroup == '([^']*)'") { $Want = $Matches[1]; $Rows = @($Rows | Where-Object { $_.resourceGroup -ceq $Want }) }
        if ($Query -match 'make_list') { return & $Answer 200 @{ data = @() } }
        if ($Query -match 'desktopvirtualizationresources') { return & $Answer 200 @{ data = @(@{ count_ = 0 }); count = 1 } }
        if ($Query -match 'ResourceCount') { return & $Answer 200 @{ data = @($Asked.subscriptions | ForEach-Object { @{ subscriptionId = $_; ResourceCount = 2 } }) } }
        if ($Query -match 'summarize count\(\)') { return & $Answer 200 @{ data = @(@{ count_ = $Rows.Count }); count = 1 } }
        return & $Answer 200 @{ data = $Rows; count = $Rows.Count }
    }
    if ($Target -match '/UsageAggregates\?') { return & $Answer 200 @{ value = @(@{ properties = @{ quantity = 1.5; meterCategory = 'Storage'; instanceData = '' } }) } }
    if ($Target -match '/marketplaces\?') { return & $Answer 200 @{ value = @() } }
    return & $Answer 404 @{ error = @{ code = 'NotFound'; message = 'stand-in: no answer for this path' } }
}
'@
    $Billing = @'
function Get-AzUsageAggregate
{
    [CmdletBinding()] param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, [switch]$ShowDetails, $ContinuationToken, $DefaultProfile)
    $Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
    $Id = [string](Get-AzContext).Subscription.Id
    if ($Scenario.UsageFaults.$Id) { throw [string]$Scenario.UsageFaults.$Id }
    $Sub = @($Scenario.Subscriptions | Where-Object { $_.Id -eq $Id })[0]
    $Instance = @{ 'Microsoft.Resources' = @{ resourceUri = "/subscriptions/$Id/resourceGroups/$($Sub.Rg)/providers/Microsoft.Compute/virtualMachines/$($Sub.Vm)"; location = 'westeurope'; additionalInfo = @{} } } | ConvertTo-Json -Depth 5 -Compress
    $Day = (Get-Date).ToUniversalTime().Date
    [pscustomobject]@{ UsageAggregations = @([pscustomobject]@{ Properties = [pscustomobject]@{ InstanceData = $Instance; MeterCategory = 'Virtual Machines'; MeterId = 'm1'; MeterName = 'D2s v3'; MeterRegion = 'EU West'; MeterSubCategory = 'Dsv3'; Quantity = [decimal]24; Unit = '1 Hour'; UsageStartTime = $Day.AddDays(-3); UsageEndTime = $Day.AddDays(-2) } }); ContinuationToken = $null }
}
function Get-UsageAggregates { Get-AzUsageAggregate @args }
'@
    $Monitor = @'
function Get-AzMetric
{
    [CmdletBinding()] param($ResourceId, $MetricName, $StartTime, $EndTime, $TimeGrain, $AggregationType, $DefaultProfile)
    foreach ($Name in @($MetricName)) { [pscustomobject]@{ Name = [pscustomobject]@{ Value = $Name }; Unit = 'Percent'; Data = @([pscustomobject]@{ TimeStamp = (Get-Date).AddDays(-1); Average = 5; Maximum = 9; Minimum = 1; Total = 5; Count = 1 }) } }
}
'@
    $Compute = @'
function Get-AzComputeResourceSku { [CmdletBinding()] param($Location, $DefaultProfile) [pscustomobject]@{ Name = 'Standard_D2s_v3'; ResourceType = 'virtualMachines'; Capabilities = @([pscustomobject]@{ Name = 'vCPUs'; Value = '2' }, [pscustomobject]@{ Name = 'MemoryGB'; Value = '8' }) } }
'@
    foreach ($Module in @(@{ Name = 'Az.Accounts'; Body = $Accounts }, @{ Name = 'Az.Billing'; Body = $Billing }, @{ Name = 'Az.Monitor'; Body = $Monitor }, @{ Name = 'Az.Compute'; Body = $Compute }))
    {
        Set-Content -LiteralPath (Join-Path $Tool.Modules ('{0}/99.0.0/{0}.psm1' -f $Module.Name)) -Value ([string]$Module.Body) -Encoding utf8
    }
    return $Tool
}

function Invoke-RdaWholeDirectRun
{
    param(
        [Parameter(Mandatory = $true)][object]$Tool,
        [Parameter(Mandatory = $true)][string]$CaseHome,
        [Parameter(Mandatory = $true)][string]$Scenario,
        # All that is typed after the script's name, or a whole command that starts with './'.
        [Parameter(Mandatory = $true)][string]$ArgumentText,
        [int]$TimeoutSeconds = 180
    )
    $Command = if ($ArgumentText.StartsWith('./')) { $ArgumentText } else { './ResourceInventory.ps1 ' + $ArgumentText }
    $Info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
    foreach ($Arg in '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', ($Command + '; exit $LASTEXITCODE')) { $Info.ArgumentList.Add($Arg) }
    $Info.WorkingDirectory = Split-Path $Tool.Wrapper -Parent
    $Info.UseShellExecute = $false
    $Info.RedirectStandardInput = $true
    $Info.RedirectStandardOutput = $true
    $Info.RedirectStandardError = $true
    foreach ($Pair in @{ HOME = $CaseHome; PSModulePath = $Tool.Modules; POWERSHELL_TELEMETRY_OPTOUT = '1'; PATH = $Tool.Bin + [IO.Path]::PathSeparator + $env:PATH; RDA_STANDIN_AZURE = $Scenario; RDA_STANDIN_HOME = $CaseHome; NO_COLOR = '1' }.GetEnumerator()) { $Info.Environment[$Pair.Key] = $Pair.Value }
    $Proc = [System.Diagnostics.Process]::Start($Info)
    $Proc.StandardInput.Close()
    $Out = $Proc.StandardOutput.ReadToEndAsync()
    $Err = $Proc.StandardError.ReadToEndAsync()
    $Ended = $Proc.WaitForExit($TimeoutSeconds * 1000)
    if (-not $Ended) { $Proc.Kill($true) }
    $Proc.WaitForExit()
    return [pscustomobject]@{ Ended = $Ended; ExitCode = $Proc.ExitCode; Text = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n"); Error = [string]$Err.Result }
}
