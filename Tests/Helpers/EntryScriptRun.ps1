# The two entry scripts, Run-AllSubscriptions.ps1 and ResourceInventory.ps1, run
# from a caller's session of a child pwsh, offline. Dot-source this file in a
# test's BeforeAll.
#
#   New-RdaEntryScriptTool -TestBase <scratch folder> [-RepoRoot <tree>]
#       copies the real scripts, functions and collectors, adds stand-ins for the
#       clock, the health check and the Az cmdlets, and returns the tool.
#   Invoke-RdaEntryScript -Tool <tool> -Entry Wrapper|Direct|DirectOne [-Strict] [-LogsHostDown] [-Service <names>]
#       runs one entry script and returns ExitCode, Console, Rows (collector name
#       -> number of rows, over every report), Seconds (the time the run spent in
#       pauses and health checks), LogsQueries, and Collectors (how many
#       collectors the run started).
#
# Wrapper runs Run-AllSubscriptions.ps1 -ParallelStreams 1, which calls the real
# ResourceInventory.ps1 for each of two subscriptions; Direct runs
# ResourceInventory.ps1 for both in one report; DirectOne runs it for one of them.
# Each subscription holds an Azure Virtual Desktop host pool, its session host and
# a VM. Metrics and consumption are skipped.
#   -Strict        the caller's session has Set-StrictMode -Version Latest.
#   -LogsHostDown  every Logs query fails as a lost connection does and the host
#                  never answers the health check; Azure Resource Manager answers.
# Placeholder ids only. Not for Windows, where a run writes to C:\InventoryReports.

function New-RdaEntryScriptTool
{
    param([Parameter(Mandatory = $true)][string]$TestBase, [string]$RepoRoot = (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent))
    $Tree = Join-Path $TestBase 'tree'
    New-Item -ItemType Directory -Path $Tree -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $Item) -Destination $Tree -Recurse -Force
    }
    # The clock of a wait is the sum of the pauses and checks so far, so no run waits for
    # real. The health check answers for Azure Resource Manager and is silent, for its
    # whole time limit, for any other host.
    Add-Content -LiteralPath (Join-Path $Tree 'Functions/Common.Functions.ps1') -Encoding utf8 -Value @'

function Global:Get-RdaElapsedSeconds
{
    param([System.Diagnostics.Stopwatch]$Clock)
    if (-not $Global:HClocks.ContainsKey($Clock)) { $Global:HClocks[$Clock] = $Global:HSeconds }
    return ($Global:HSeconds - $Global:HClocks[$Clock])
}
function Global:Test-RdaAzureEndpoint
{
    param([string]$Uri, [double]$TimeoutSeconds = 15, [switch]$AnyAnswer, [switch]$NoProxy)
    if (-not $Uri) { return [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
    $Global:HSeconds += $TimeoutSeconds
    return [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'no answer in time'; NameNotFound = $false }
}
'@
    $Modules = Join-Path $TestBase 'modules'
    foreach ($Name in @('Az.Accounts', 'Az.Compute', 'Az.Monitor', 'Az.Billing'))
    {
        $Dir = Join-Path $Modules (Join-Path $Name '99.0.0')
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psm1')) -Value '' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psd1')) -Value ([string]("@{{ ModuleVersion = '99.0.0'; RootModule = '{0}.psm1'; FunctionsToExport = @() }}" -f [string]($Name))) -Encoding utf8
    }
    $Runner = Join-Path $TestBase 'run.ps1'
    Set-Content -LiteralPath $Runner -Encoding utf8 -Value @'
param([string]$Tree, [string]$Modules, [string]$Entry, [string]$Service, [switch]$Strict, [switch]$LogsHostDown)
$PSStyle.OutputRendering = 'PlainText'
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$Global:HTenant = '12345678-1234-1234-1234-123456789012'
$Global:HSubs = @(@{ Id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'; Name = 'Sub A' }, @{ Id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'; Name = 'Sub B' })
$Global:HSub = $Global:HSubs[0].Id
$Global:HDown = [bool]$LogsHostDown
$Global:HSeconds = 0.0
$Global:HClocks = [System.Collections.Generic.Dictionary[object, double]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
$Global:HQueries = 0
# A stand-in answers the same with and without the caller's strict mode, so each turns it off for itself.
function global:Start-Sleep { param([Parameter(Position = 0)][double]$Seconds, [int]$Milliseconds) $Global:HSeconds += $Seconds + $Milliseconds / 1000 }
function global:Get-AzContext
{
    [CmdletBinding()] param([switch]$ListAvailable)
    [pscustomobject]@{
        Tenant       = [pscustomobject]@{ Id = $Global:HTenant }
        Subscription = [pscustomobject]@{ Id = $Global:HSub; Name = 'stand-in' }
        Account      = [pscustomobject]@{ Id = 'tester'; Type = 'User' }
        Environment  = [pscustomobject]@{ Name = 'AzureCloud'; ResourceManagerUrl = 'https://management.azure.com/'; ActiveDirectoryAuthority = 'https://login.microsoftonline.com/'; AzureOperationalInsightsEndpoint = 'https://api.loganalytics.io/v1'; AzureOperationalInsightsEndpointResourceId = 'https://api.loganalytics.io' }
    }
}
function global:Set-AzContext { [CmdletBinding()] param($Subscription, $Scope, $Context, $Tenant) if ($Subscription) { $Global:HSub = [string]$Subscription }; Get-AzContext }
function global:Get-AzSubscription { [CmdletBinding()] param($TenantId, $SubscriptionId, $SubscriptionName) foreach ($S in $Global:HSubs) { if (-not $SubscriptionId -or $SubscriptionId -eq $S.Id) { [pscustomobject]@{ Id = $S.Id; SubscriptionId = $S.Id; Name = $S.Name; TenantId = $Global:HTenant; HomeTenantId = $Global:HTenant; State = 'Enabled' } } } }
function global:Get-AzAccessToken { [CmdletBinding()] param($ResourceUrl, $TenantId, [switch]$AsSecureString, $ResourceTypeName) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig'); TenantId = $Global:HTenant; ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1); Type = 'Bearer' } }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Disable-AzContextAutosave { [CmdletBinding()] param($Scope) }
function global:Get-AzContextAutosaveSetting { [CmdletBinding()] param($Scope) [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
function global:Get-AzComputeResourceSku { [CmdletBinding()] param($Location, $DefaultProfile) [pscustomobject]@{ Name = 'Standard_D2s_v5'; ResourceType = 'virtualMachines'; Capabilities = @([pscustomobject]@{ Name = 'vCPUs'; Value = '2' }, [pscustomobject]@{ Name = 'MemoryGB'; Value = '8' }) } }
function global:Get-HarnessRows([string]$Sub, [switch]$Hosts)
{
    $Base = '/subscriptions/{0}/resourcegroups/rg-demo/providers' -f $Sub
    $Pool = $Base + '/microsoft.desktopvirtualization/hostpools/hp-demo'
    $Vm = $Base + '/microsoft.compute/virtualmachines/vm-demo'
    if ($Hosts) { return @{ id = ($Pool + '/sessionhosts/vm-demo.demo.local'); name = 'hp-demo/vm-demo.demo.local'; type = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; location = 'eastus'; subscriptionId = $Sub; resourceGroup = 'rg-demo'; properties = @{ agentVersion = '1.0.0'; allowNewSession = $true; status = 'Available'; updateState = 'Succeeded'; resourceId = $Vm } } }
    @{ id = $Pool; name = 'hp-demo'; type = 'microsoft.desktopvirtualization/hostpools'; location = 'eastus'; subscriptionId = $Sub; resourceGroup = 'rg-demo'; properties = @{ hostPoolType = 'Pooled'; loadBalancerType = 'BreadthFirst'; maxSessionLimit = 10; preferredAppGroupType = 'Desktop' } }
    @{ id = $Vm; name = 'vm-demo'; type = 'microsoft.compute/virtualmachines'; location = 'eastus'; subscriptionId = $Sub; resourceGroup = 'rg-demo'; properties = @{ hardwareProfile = @{ vmSize = 'Standard_D2s_v5' }; storageProfile = @{ osDisk = @{ osType = 'Windows' } } } }
}
function global:Invoke-AzRestMethod
{
    [CmdletBinding()] param($Method, $Path, $Payload, $Uri, $ResourceId)
    Set-StrictMode -Off
    $Target = if ($Path) { [string]$Path } else { [string]$Uri }
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10 -Compress); Headers = @{} } }
    $Sub = if ($Target -match '/subscriptions/([^/?]+)') { $Matches[1] } else { $Global:HSub }
    if ($Target -match '^https://api\.loganalytics\.io/')
    {
        $Global:HQueries++
        if ($Global:HDown) { throw [System.Net.Http.HttpRequestException]::new('Connection timed out (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::TimedOut)) }
        $Rows = foreach ($S in $Global:HSubs)
        {
            $Pool = (Get-HarnessRows $S.Id)[0].id
            , @('HostPool', $Pool, '', 3, 2, 5)
            , @('SessionHost', $Pool, 'vm-demo.demo.local', 3, 2, 5)
        }
        return (& $Json @{ tables = @(@{ name = 'PrimaryResult'; columns = @(@('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount') | ForEach-Object { @{ name = $_; type = 'string' } }); rows = @($Rows) }) })
    }
    if ($Target -match 'Microsoft\.ResourceGraph/resources')
    {
        $Asked = $Payload | ConvertFrom-Json
        $Ids = @($Asked.subscriptions)
        $Query = [string]$Asked.query
        if ($Query -match 'ResourceCount = count\(\) by subscriptionId') { return (& $Json @{ data = @($Ids | ForEach-Object { @{ subscriptionId = [string]$_; ResourceCount = 2 } }) }) }
        $Rows = @(foreach ($Id in $Ids) { Get-HarnessRows $Id -Hosts:($Query -match 'desktopvirtualizationresources') })
        if ($Query -match 'summarize count\(\)') { return (& $Json @{ data = @(@{ count_ = $Rows.Count }); count = 1 }) }
        return (& $Json @{ data = $Rows; count = $Rows.Count })
    }
    if ($Target -match '/resourcegroups\?') { return (& $Json @{ value = @() }) }
    if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = "/subscriptions/$Sub/providers/Microsoft.Authorization/roleDefinitions/reader"; scope = "/subscriptions/$Sub"; principalId = 'test-oid'; principalType = 'User' } }) }) }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    if ($Target -match '/hostpools/[^/]+/providers/microsoft\.insights/diagnosticSettings') { return (& $Json @{ value = @(@{ name = 'to-law'; properties = @{ workspaceId = "/subscriptions/$Sub/resourcegroups/rg-logs/providers/microsoft.operationalinsights/workspaces/law-one"; logs = @(@{ category = 'Connection'; enabled = $true }) } }) }) }
    if ($Target -match '/workspaces/law-one\?api-version') { return (& $Json @{ properties = @{ customerId = 'cccccccc-cccc-cccc-cccc-cccccccccccc'; retentionInDays = 90 } }) }
    [pscustomobject]@{ StatusCode = 404; Content = '{"error":{"code":"NotFound","message":"no stand-in for this path","details":[]}}'; Headers = @{} }
}
$env:PSModulePath = $Modules + [System.IO.Path]::PathSeparator + $env:PSModulePath
foreach ($Name in 'Az.Accounts', 'Az.Compute', 'Az.Monitor', 'Az.Billing') { Import-Module -Name $Name -Global }
# The stand-ins exist in this runspace only, so the role checks of several subscriptions run one at a time.
$Global:PSDefaultParameterValues = @{ 'Test-SubscriptionRoleAccessAll:ThrottleLimit' = 1; 'Invoke-ConsumptionDataCheck:ThrottleLimit' = 1 }
$Root = Join-Path $HOME 'InventoryReports'
$null = New-Item -ItemType Directory -Path $Root -Force
$Log = Join-Path $HOME 'console.log'
$Arguments = @{ TenantID = $Global:HTenant; SkipMetrics = $true; SkipConsumption = $true }
if ($Service) { $Arguments.Service = @($Service -split ',') }
Set-Location -LiteralPath $Tree
$global:LASTEXITCODE = 0
if ($Strict) { Set-StrictMode -Version Latest }
switch ($Entry)
{
    'Wrapper' { & (Join-Path $Tree 'Run-AllSubscriptions.ps1') @Arguments -ParallelStreams 1 *> $Log }
    'Direct' { & (Join-Path $Tree 'ResourceInventory.ps1') @Arguments -OutputDirectory $Root *> $Log }
    'DirectOne' { & (Join-Path $Tree 'ResourceInventory.ps1') @Arguments -SubscriptionID $Global:HSubs[0].Id -OutputDirectory $Root *> $Log }
}
$ExitCode = $LASTEXITCODE
Set-StrictMode -Off
$Rows = [ordered]@{}
foreach ($File in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter 'Inventory_*.json'))
{
    foreach ($Property in @((Get-Content -LiteralPath $File.FullName -Raw | ConvertFrom-Json).PSObject.Properties))
    {
        $Count = @($Property.Value | Where-Object { $null -ne $_ }).Count
        if ($Count -gt 0 -and $Property.Value -isnot [string]) { $Rows[$Property.Name] = [int]$Rows[$Property.Name] + $Count }
    }
}
$DebugText = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.log' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
[pscustomobject]@{
    ExitCode    = $ExitCode
    Console     = [string](Get-Content -LiteralPath $Log -Raw)
    Rows        = [pscustomobject]$Rows
    Seconds     = $Global:HSeconds
    LogsQueries = $Global:HQueries
    Collectors  = [regex]::Matches($DebugText, 'START \(\d+/\d+\)').Count
} | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $HOME 'result.json') -Encoding utf8
'@
    return [pscustomobject]@{ Base = $TestBase; Tree = $Tree; Modules = $Modules; Runner = $Runner }
}

function Invoke-RdaEntryScript
{
    param([Parameter(Mandatory = $true)][object]$Tool, [Parameter(Mandatory = $true)][ValidateSet('Wrapper', 'Direct', 'DirectOne')][string]$Entry, [string]$Service = '', [switch]$Strict, [switch]$LogsHostDown)
    $CaseHome = Join-Path $Tool.Base ('home-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
    $SavedHome = $env:HOME
    try
    {
        $env:HOME = $CaseHome
        $Said = @(& (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -File $Tool.Runner -Tree $Tool.Tree -Modules $Tool.Modules -Entry $Entry -Service $Service -Strict:$Strict -LogsHostDown:$LogsHostDown 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
    }
    finally { $env:HOME = $SavedHome }
    $File = Join-Path $CaseHome 'result.json'
    if (-not (Test-Path -LiteralPath $File)) { throw ("the harness wrote no result for {0}:`n{1}" -f $Entry, $Said) }
    return (Get-Content -LiteralPath $File -Raw | ConvertFrom-Json)
}
