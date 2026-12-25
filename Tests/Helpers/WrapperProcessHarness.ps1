# Run-AllSubscriptions.ps1 run as its own pwsh process (stdin closed), against
# stand-in Azure, from a copy of the tool whose ResourceInventory.ps1 is a
# stand-in. Dot-source this file in a test's BeforeAll.
#
#   New-RdaWrapperProcessTool -TestBase <scratch folder>
#       copies the wrapper, its stream worker and helpers, writes the stand-in
#       ResourceInventory.ps1, the stand-in Az modules and an az.ps1 (found first
#       on the module path and PATH of the run), and a binary module with one
#       cmdlet, Get-RdaStuckAnswer, that never returns and ignores a stop request
#       (as an Az cmdlet blocked on a dead connection does).
#   Invoke-RdaWrapperProcess -Tool <tool> -CaseHome <home> -Scenario <json file> -Tenant <id> [-Streams N] [-Launch File|Command] [-ExtraArguments <args>]
#       runs the wrapper with that home (its InventoryReports folder is the
#       run's inventory root) and returns its exit code, its lines and whether
#       it ended within -TimeoutSeconds (a run still open then is killed).
#
# The scenario file holds Tenant and Subscriptions (Id, Name), which the
# stand-in Azure lists, and these lists of subscription ids for the stand-in
# ResourceInventory.ps1:
#   PromptIds   once stream 1 has written its summary, prompt three times
#   DieIds      once stream 1 has written its summary, kill this worker process
#   NetDownIds  make one bounded call that never answers (when StuckCall is
#               true), then let the network wait give up, then throw, as a run
#               does when Azure could not be reached for the whole wait
#   NetDownAfterZipIds  write the report zip, record a consumption gap (unless
#               the id is also in NoGapIds), then let the network wait give up
#               and return, as a run that lost the network in its last phase
#   CollectorIncompleteIds  after the report zip is written, leave the entry of a
#               collector that read only part of its rows (AVDUsers, Incomplete),
#               before any network wait of NetDownAfterZipIds
#   NetDownNoZipIds  let the network wait give up and return without a report
#   KillIds     kill the process that runs this call at once (in a sequential
#               run, the wrapper's own process)
#   StuckIds    give up one bounded call that never answers and leave one thread
#               job that never returns (both stay behind in the process, whose
#               PID goes to <home>/stuck-<id>.pid), then collect as usual
#   SummaryBlockedIds  put a folder where the stream's summary goes, so the
#               stream worker cannot write it
#   WarnIds     write two warnings that name the subscription, then collect as
#               usual
# and, for the stand-in Azure: UpFrontNetDown (true) makes every up-front role
# check meet network loss after the network wait gave up, UsageCheckNetDown
# (true) does the same to every up-front usage check, TokenNetDown (true) to the
# sign-in's token check, and ListNetDown (true) to the subscription list.
# MetricRows (subscription id -> the rows of that subscription) and MetricQuery
# (Refused, Throws or Timeout) answer the metrics request estimate's Resource
# Graph query; each such query adds a line to <home>/metric-queries.txt.
# InsightsNotRegisteredIds lists the subscriptions whose Microsoft.Insights
# provider reads NotRegistered.
# MarketplaceRefusedIds (a list, which can be empty) makes the stand-in Azure
# answer the Marketplace usage list: HTTP 403 for these subscriptions, an empty
# list for any other. Each such question writes its subscription id to a file of
# its own, <home>/marketplace-asked-<a new guid>.txt, and a subscription in the
# list ends with the consumption gap ResourceInventory.ps1 records for a refusal.
# Without this list the answer is HTTP 404, as for any path with no stand-in.
# MarketplaceNotOfferedIds lists the subscriptions whose plan has no Marketplace
# usage list, as ResourceInventory.ps1 leaves them in $Global:MarketplaceNotOfferedSubs.
# Every call of the stand-in adds its subscription id to <home>/called.txt.
# Each call opens the file for itself alone and tries again while another call
# holds it. So no call is lost when two streams record at the same moment: on
# Windows; on Linux and macOS when .NET's file locking is on (the default) and
# the file system has locks (see the comment at the record).
# Every call also writes what it was given of -UseBatchMetrics, '<id> True' or
# '<id> False', to a file of its own: <home>/given-<a new guid>.txt.
# Cloud (a name) is the Azure environment the stand-in context names; without
# it the context names AzureCloud.
# On Windows the wrapper writes to C:\InventoryReports, whatever the home. A test
# that runs there uses the helpers at the end of this file: it runs only with
# RDA_TEST_WINDOWS_WRAPPER=1 and no C:\InventoryReports yet, makes that folder,
# and removes only the folder it made (Get-RdaWrapperProcessSkip,
# Get-RdaWrapperInventoryRoot, New-RdaWrapperInventoryRoot,
# Remove-RdaWrapperInventoryRoot). The other tests that use this harness skip
# Windows.

function New-RdaWrapperProcessTool
{
    param([Parameter(Mandatory = $true)][string]$TestBase)

    # --- The tool: the wrapper and its helpers as they are, and a stand-in
    # ResourceInventory.ps1 that writes one report folder and zip per call.
    $RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    $ToolRoot = Join-Path $TestBase 'tool'
    New-Item -ItemType Directory -Path $ToolRoot -Force | Out-Null
    foreach ($Item in @('Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Version.json', 'Functions', 'Extension'))
    {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $Item) -Destination $ToolRoot -Recurse -Force
    }
    @'
param([string]$TenantID, [string]$SubscriptionID, [switch]$RunAllSubs, [switch]$Obfuscate, [switch]$SkipMetrics, [switch]$SkipConsumption, [switch]$DeviceLogin, [switch]$UseBatchMetrics, [int]$ConcurrencyLimit)
$Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
# The case's own folder (on Windows $HOME is the user's profile, not the HOME the
# harness sets), and the wrapper's inventory root, by the wrapper's own rule.
$CaseHome = $env:RDA_STANDIN_HOME
if ([string]::IsNullOrEmpty($CaseHome)) { throw 'stand-in: RDA_STANDIN_HOME is not set; the test that starts the wrapper sets it to the case folder' }
$Root = if ($PSVersionTable.Platform -eq 'Unix') { Join-Path $HOME 'InventoryReports' } else { 'C:\InventoryReports' }
# The record of this call: one id a line. Each stream is a process of its own, and two can record at the same
# moment. An append that shares the file can land where another append of that moment lands, and that line is
# lost. So the file is opened for this call alone (FileShare None), and a call that finds it held tries again.
# On Windows any other open of the file fails until this one is closed
# (https://learn.microsoft.com/en-us/dotnet/api/system.io.fileshare). On Linux and macOS .NET takes an
# advisory lock on the file instead (flock, exclusive): it is not mandatory, so it holds off only an open that
# asks for a lock too, as an open by .NET does. .NET takes no lock when its file locking is turned off, as the
# switch DOTNET_SYSTEM_IO_DISABLEFILELOCKING does (the locking is on by default), or where the file system
# has no locks: a line can then be lost, as with an append that shares the file
# (https://github.com/dotnet/runtime/blob/main/src/libraries/System.Private.CoreLib/src/Microsoft/Win32/SafeHandles/SafeFileHandle.Unix.cs).
$CalledLine = [System.Text.Encoding]::UTF8.GetBytes($SubscriptionID + [Environment]::NewLine)
for ($CalledTry = 1; ; $CalledTry++)
{
    try
    {
        $CalledStream = [System.IO.FileStream]::new((Join-Path $CaseHome 'called.txt'), [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try { $CalledStream.Write($CalledLine, 0, $CalledLine.Length) } finally { $CalledStream.Dispose() }
        break
    }
    catch [System.IO.IOException]
    {
        # After 400 tries the call fails, and says so.
        if ($CalledTry -ge 400) { throw }
        Start-Sleep -Milliseconds 5
    }
}
# What this call was given of -UseBatchMetrics, in a file of its own, so two streams never write one file.
Set-Content -LiteralPath (Join-Path $CaseHome ('given-{0}.txt' -f [guid]::NewGuid().ToString('N'))) -Value ('{0} {1}' -f $SubscriptionID, [bool]$UseBatchMetrics) -Encoding utf8
# One bounded call that never answers is given up and left behind in this process,
# and the subscription is then collected as usual.
if (@($Scenario.StuckIds) -contains $SubscriptionID)
{
    # The process that holds the stuck call, for a test that checks it ends.
    Set-Content -LiteralPath (Join-Path $CaseHome ('stuck-' + $SubscriptionID + '.pid')) -Value ([string]$PID)
    Import-Module Rda.StuckStandIn
    try { Invoke-RdaBoundedCommand -CommandName 'Get-RdaStuckAnswer' -TimeoutSeconds 2 }
    catch { $null = $_ }
    # And a metrics request left on a dead connection: a thread job that never returns.
    $StuckJob = Start-ThreadJob -ScriptBlock { [System.Threading.Thread]::Sleep(600000) }
    (Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue($StuckJob)
}
# The stream's summary path is taken by a folder, so the stream worker cannot write
# its summary (this stand-in runs in the worker, which holds $StreamSummaryPath).
if (@($Scenario.SummaryBlockedIds) -contains $SubscriptionID -and $StreamSummaryPath)
{
    New-Item -ItemType Directory -Path (Join-Path $StreamSummaryPath 'blocked') -Force | Out-Null
}
if (@($Scenario.WarnIds) -contains $SubscriptionID) { foreach ($N in 'first', 'second') { Write-Warning ('stand-in: the {0} warning for {1}' -f $N, $SubscriptionID) } }
if (@($Scenario.NetDownIds) -contains $SubscriptionID)
{
    if ($Scenario.StuckCall)
    {
        Import-Module Rda.StuckStandIn
        try { Invoke-RdaBoundedCommand -CommandName 'Get-RdaStuckAnswer' -TimeoutSeconds 2 }
        catch { $null = $_ }
    }
    # A budget of 1 s: no check fits, so the wait gives up at once.
    $null = Wait-RdaNetworkRecovery -Activity 'a stand-in call' -BudgetSeconds 1
    throw 'stand-in: Azure could not be reached'
}
if (@($Scenario.NetDownNoZipIds) -contains $SubscriptionID)
{
    $null = Wait-RdaNetworkRecovery -Activity 'a stand-in call' -BudgetSeconds 1
    return
}
# The process is killed at once, as when the machine or the session ends mid-run.
if (@($Scenario.KillIds) -contains $SubscriptionID) { Stop-Process -Id $PID -Force }
# Once stream 1 has written its summary, this stream either prompts three times
# (its job is Blocked until the wrapper answers) or its worker process is killed.
if (@($Scenario.PromptIds) -contains $SubscriptionID -or @($Scenario.DieIds) -contains $SubscriptionID)
{
    # The stream summary is named with the run's key: .rda-stream-<run key>-<N>-summary.json.
    $Deadline = (Get-Date).AddSeconds(240)
    while (@(Get-ChildItem -LiteralPath $Root -Force -File -Filter '.rda-stream-*-1-summary.json' -ErrorAction SilentlyContinue).Count -eq 0 -and (Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 100 }
    if (@($Scenario.DieIds) -contains $SubscriptionID) { Stop-Process -Id $PID -Force }
    foreach ($N in 1..3)
    {
        try { $null = Read-Host 'stand-in prompt' }
        catch { Add-Content -LiteralPath (Join-Path $CaseHome ('answered-' + $SubscriptionID)) -Value $_.Exception.Message }
        Start-Sleep -Seconds 2
    }
}
$Stamp = (Get-Date -Format 'yyyyMMddHHmmssfff') + $SubscriptionID
$Folder = Join-Path $Root ('ResourcesReport' + $Stamp)
New-Item -ItemType Directory -Path $Folder -Force | Out-Null
Set-Content -LiteralPath (Join-Path $Folder ('Inventory_ResourcesReport_{0}.json' -f $Stamp)) -Value ('{"VirtualMachines":[{"Name":"vm","Subscription":"' + $SubscriptionID + '"}]}') -Encoding utf8
$Zip = Join-Path $Folder ('ResourcesReport_{0}.zip' -f $Stamp)
Compress-Archive -Path (Join-Path $Folder '*.json') -DestinationPath $Zip -Force
$Global:ZipOutputFile = $Zip
$Global:Resources = @(1)
$Global:ResourceCount = 1
# A collector that wrote rows but could not read all of them leaves the entry ResourceInventory.ps1 adds for it.
if (@($Scenario.CollectorIncompleteIds) -contains $SubscriptionID)
{
    if ($null -eq $Global:CollectorFailures) { $Global:CollectorFailures = @() }
    $Global:CollectorFailures += [pscustomobject]@{ Id = $SubscriptionID; Module = 'AVDUsers'; Message = 'AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).'; Facts = ''; Incomplete = $true }
}
$Global:MarketplaceNotOfferedSubs = @(if (@($Scenario.MarketplaceNotOfferedIds) -contains $SubscriptionID -and -not $SkipConsumption) { [pscustomobject]@{ Name = $SubscriptionID; Id = $SubscriptionID; Plan = 'Microsoft Customer Agreement' } })
if (@($Scenario.MarketplaceRefusedIds) -contains $SubscriptionID -and -not $SkipConsumption)
{
    if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
    $Global:ConsumptionFailedSubs += [pscustomobject]@{ Name = $SubscriptionID; Id = $SubscriptionID; Message = 'stand-in: the Marketplace usage was refused (HTTP 403)'; Complete = $false; PageAtFailure = 1; RecordsCollected = 1 }
}
if (@($Scenario.NetDownAfterZipIds) -contains $SubscriptionID)
{
    if (@($Scenario.NoGapIds) -notcontains $SubscriptionID)
    {
        if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
        $Global:ConsumptionFailedSubs += [pscustomobject]@{ Name = $SubscriptionID; Id = $SubscriptionID; Message = 'stand-in: consumption stopped part-way'; Complete = $false; PageAtFailure = 2; RecordsCollected = 1 }
    }
    $null = Wait-RdaNetworkRecovery -Activity 'a stand-in call' -BudgetSeconds 1
    # The mark that wait sets when a proxy that asks for a sign-in ended it, which takes 105 seconds.
    if ($Scenario.ProxySignIn) { $Global:RdaNetworkProxySignIn = $true }
}
'@ | Set-Content -LiteralPath (Join-Path $ToolRoot 'ResourceInventory.ps1') -Encoding utf8

    # --- Stand-in Azure: sign-in, context, token and subscription calls, the
    # Resource Manager paths a run reads, and the az CLI sign-in checks.
    $Modules = Join-Path $TestBase 'modules'
    $Accounts = @'
function Get-RdaStandInScenario { Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json }
function Get-RdaStandInContext
{
    [pscustomobject]@{
        Account      = [pscustomobject]@{ Id = 'operator@example.com'; Type = 'User' }
        Tenant       = [pscustomobject]@{ Id = (Get-RdaStandInScenario).Tenant }
        Subscription = $null
        Environment  = [pscustomobject]@{ Name = $(if ((Get-RdaStandInScenario).Cloud) { [string](Get-RdaStandInScenario).Cloud } else { 'AzureCloud' }); ResourceManagerUrl = 'https://management.azure.com/' }
    }
}
function Get-AzContext { [CmdletBinding()] param() Get-RdaStandInContext }
function Set-AzContext { [CmdletBinding()] param($Subscription, $Tenant, $Context) Get-RdaStandInContext }
function Import-AzContext { [CmdletBinding()] param($Path) Get-RdaStandInContext }
function Save-AzContext { [CmdletBinding()] param($Path, [switch]$Force) Set-Content -LiteralPath $Path -Value '{}' }
function Disable-AzContextAutosave { [CmdletBinding()] param($Scope) }
function Get-AzContextAutosaveSetting { [CmdletBinding()] param($Scope) [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
function Connect-AzAccount { [CmdletBinding()] param($Tenant, [switch]$UseDeviceAuthentication) throw 'stand-in: no sign-in expected' }
function Get-AzAccessToken
{
    [CmdletBinding()] param($TenantId, $ResourceUrl, [switch]$AsSecureString)
    # TokenNetDown: the sign-in's token check (-TenantId) meets network loss after
    # the network wait gave up (the mark the wait leaves).
    if ($TenantId -and (Get-RdaStandInScenario).TokenNetDown)
    {
        $Global:RdaNetworkDown = $true
        throw [System.Net.Http.HttpRequestException]::new('No such host is known. (login.microsoftonline.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
    }
    # The token names the caller's object id, which the up-front role check reads.
    $Claims = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"stand-in-caller"}')).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    [pscustomobject]@{ Token = ('e30.{0}.c2ln' -f $Claims); Type = 'Bearer'; ExpiresOn = (Get-Date).AddHours(1) }
}
function Get-AzSubscription
{
    [CmdletBinding()] param($TenantId, $SubscriptionId)
    $Scenario = Get-RdaStandInScenario
    # ListNetDown: the subscription list meets network loss after the network wait gave up.
    if ($Scenario.ListNetDown)
    {
        $Global:RdaNetworkDown = $true
        throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
    }
    @($Scenario.Subscriptions | ForEach-Object { [pscustomobject]@{ Id = $_.Id; SubscriptionId = $_.Id; Name = $_.Name; State = 'Enabled'; TenantId = $Scenario.Tenant } })
}
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Payload)
    $Answer = { param([int]$Status, $Body) [pscustomobject]@{ StatusCode = $Status; Content = (ConvertTo-Json -InputObject $Body -Depth 8 -Compress); Headers = @{} } }
    if ($Path -match '^/subscriptions/([^/?]+)/resourcegroups\?') { return & $Answer 200 @{ value = @() } }
    # The up-front access and usage checks: Reader at every subscription for the
    # caller, one resource each, and one usage row above zero.
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/roleAssignments\?')
    {
        $Id = $Matches[1]
        # UpFrontNetDown: the role check meets network loss after the network wait
        # gave up (the mark the wait leaves), in whichever runspace it runs.
        if ((Get-RdaStandInScenario).UpFrontNetDown)
        {
            $Global:RdaNetworkDown = $true
            throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
        }
        return & $Answer 200 @{ value = @(@{ properties = @{ scope = "/subscriptions/$Id"; principalId = 'stand-in-caller'; roleDefinitionId = "/subscriptions/$Id/providers/Microsoft.Authorization/roleDefinitions/stand-in-reader" } }) }
    }
    if ($Path -match '/providers/Microsoft\.Authorization/roleDefinitions/[^/?]+\?')
    {
        return & $Answer 200 @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/permissions\?') { return & $Answer 200 @{ value = @(@{ actions = @('*/read'); notActions = @() }) } }
    if ($Method -eq 'POST' -and $Path -like '/providers/Microsoft.ResourceGraph/resources*')
    {
        $Asked = $Payload | ConvertFrom-Json
        $Ids = @($Asked.subscriptions)
        # The metrics request estimate's query (the one that asks for Rows): each call adds
        # its subscription ids, as one line, to <home>/metric-queries.txt, and is answered
        # from the scenario's MetricRows (subscription id -> the Rows of that subscription),
        # or as MetricQuery says: Refused (HTTP 403), Throws, or Timeout (as a call that ran
        # out of its time limit throws). The refusal and the thrown error name a person, an id
        # and a path, as Azure's can. With no MetricRows the answer holds no row.
        if ([string]$Asked.query -match 'make_list')
        {
            $Scenario = Get-RdaStandInScenario
            Add-Content -LiteralPath (Join-Path $env:RDA_STANDIN_HOME 'metric-queries.txt') -Value ($Ids -join ',')
            $How = if ($null -ne $Scenario.PSObject.Properties['MetricQuery']) { [string]$Scenario.MetricQuery } else { '' }
            if ($How -eq 'Refused') { return & $Answer 403 @{ error = @{ code = 'AuthorizationFailed'; message = 'stand-in: the query is refused for someone@example.com at /subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/rg-payroll' } } }
            if ($How -eq 'Throws') { throw [System.InvalidOperationException]::new("stand-in: the query failed for someone@example.com at /subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/rg-payroll`nits second line") }
            if ($How -eq 'Timeout') { throw [System.TimeoutException]::new('Invoke-AzRestMethod did not answer within 120 s') }
            $Listed = if ($null -ne $Scenario.PSObject.Properties['MetricRows']) { $Scenario.MetricRows } else { $null }
            $Data = @(foreach ($Id in $Ids) { if ($null -ne $Listed -and $null -ne $Listed.PSObject.Properties[[string]$Id]) { @{ subscriptionId = $Id; Rows = @($Listed.PSObject.Properties[[string]$Id].Value) } } })
            return & $Answer 200 @{ data = $Data }
        }
        return & $Answer 200 @{ data = @($Ids | ForEach-Object { @{ subscriptionId = $_; ResourceCount = 1 } }) }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Commerce/UsageAggregates\?')
    {
        if ((Get-RdaStandInScenario).UsageCheckNetDown)
        {
            $Global:RdaNetworkDown = $true
            throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
        }
        return & $Answer 200 @{ value = @(@{ properties = @{ quantity = 1.5; meterCategory = 'Stand-in'; instanceData = '' } }) }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Consumption/marketplaces\?')
    {
        $Id = $Matches[1]
        $Scenario = Get-RdaStandInScenario
        if ($null -ne $Scenario.PSObject.Properties['MarketplaceRefusedIds'])
        {
            Set-Content -LiteralPath (Join-Path $env:RDA_STANDIN_HOME ('marketplace-asked-{0}.txt' -f [guid]::NewGuid().ToString('N'))) -Value $Id
            if (@($Scenario.MarketplaceRefusedIds) -contains $Id) { return & $Answer 403 @{ error = @{ code = 'AuthorizationFailed'; message = 'stand-in: the client does not have authorization' } } }
            return & $Answer 200 @{ value = @() }
        }
    }
    # InsightsNotRegisteredIds: Microsoft.Insights reads NotRegistered on these subscriptions
    # (the -UseBatchMetrics preflight); on any other its state cannot be read.
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Insights\?')
    {
        $Scenario = Get-RdaStandInScenario
        if ($null -ne $Scenario.PSObject.Properties['InsightsNotRegisteredIds'] -and @($Scenario.InsightsNotRegisteredIds) -contains $Matches[1]) { return & $Answer 200 @{ namespace = 'Microsoft.Insights'; registrationState = 'NotRegistered' } }
    }
    return & $Answer 404 @{ error = @{ code = 'NotFound'; message = 'stand-in: no answer for this path' } }
}
'@
    $Billing = @'
function Get-UsageAggregates
{
    [CmdletBinding()] param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, [switch]$ShowDetails, $ContinuationToken)
    [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }
}
'@
    foreach ($Module in @(@{ Name = 'Az.Accounts'; Body = $Accounts }, @{ Name = 'Az.Billing'; Body = $Billing }, @{ Name = 'Az.Compute'; Body = '' }, @{ Name = 'Az.Monitor'; Body = '' }))
    {
        $Dir = Join-Path $Modules (Join-Path $Module.Name '99.0.0')
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir ($Module.Name + '.psm1')) -Value ([string]$Module.Body) -Encoding utf8
        Set-Content -LiteralPath (Join-Path $Dir ($Module.Name + '.psd1')) -Value ([string]("@{{ ModuleVersion = '99.0.0'; RootModule = '{0}.psm1'; FunctionsToExport = '*' }}" -f [string]($Module.Name))) -Encoding utf8
    }
    # A real cmdlet (Invoke-RdaBoundedCommand bounds cmdlets only) that sleeps for
    # ever and does nothing when told to stop.
    $StuckDir = Join-Path $Modules (Join-Path 'Rda.StuckStandIn' '1.0.0')
    New-Item -ItemType Directory -Path $StuckDir -Force | Out-Null
    $StuckSource = @'
[System.Management.Automation.Cmdlet("Get", "RdaStuckAnswer")]
public class GetRdaStuckAnswer : System.Management.Automation.PSCmdlet
{
    protected override void ProcessRecord() { System.Threading.Thread.Sleep(System.Threading.Timeout.Infinite); }
}
'@
    Add-Type -TypeDefinition $StuckSource -OutputAssembly (Join-Path $StuckDir 'Rda.StuckStandIn.dll') -OutputType Library
    Set-Content -LiteralPath (Join-Path $StuckDir 'Rda.StuckStandIn.psd1') -Value "@{ ModuleVersion = '1.0.0'; RootModule = 'Rda.StuckStandIn.dll'; CmdletsToExport = '*' }" -Encoding utf8

    $Bin = Join-Path $TestBase 'bin'
    New-Item -ItemType Directory -Path $Bin -Force | Out-Null
    @'
$Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
if ($args.Count -ge 2 -and $args[0] -eq 'account' -and $args[1] -eq 'show') { [pscustomobject]@{ tenantId = $Scenario.Tenant } | ConvertTo-Json -Compress; exit 0 }
if ($args.Count -ge 2 -and $args[0] -eq 'account' -and $args[1] -eq 'get-access-token') { exit 0 }
exit 1
'@ | Set-Content -LiteralPath (Join-Path $Bin 'az.ps1') -Encoding utf8

    return [pscustomobject]@{ Wrapper = (Join-Path $ToolRoot 'Run-AllSubscriptions.ps1'); Modules = $Modules; Bin = $Bin }
}

function Invoke-RdaWrapperProcess
{
    param(
        [Parameter(Mandatory = $true)][object]$Tool,
        [Parameter(Mandatory = $true)][string]$CaseHome,
        [Parameter(Mandatory = $true)][string]$Scenario,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [int]$Streams = 2,
        [int]$TimeoutSeconds = 180,
        # 'File': pwsh -File <wrapper> ...; 'Command': pwsh -Command "& '<wrapper>' ...",
        # as a scheduler or pipeline often starts it.
        [ValidateSet('File', 'Command')][string]$Launch = 'File',
        # More wrapper arguments, after -TenantID and -ParallelStreams (with -Launch File only).
        [string[]]$ExtraArguments = @(),
        # pwsh reads the profile of the case's home (<case home>/.config/powershell/profile.ps1), as a pwsh started without -NoProfile does.
        [switch]$WithProfile,
        # The process stops at Ctrl+C (SIGINT) as one started in a terminal does, also when this test process ignores it (Get-RdaInterruptSkip).
        [switch]$TakesInterrupt
    )
    if ($Launch -eq 'Command' -and $ExtraArguments.Count -gt 0) { throw '-ExtraArguments is for -Launch File only.' }
    $Pwsh = Join-Path $PSHOME 'pwsh'
    $Perl = if ($TakesInterrupt) { Get-Command -Name perl -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 } else { $null }
    $Info = [System.Diagnostics.ProcessStartInfo]::new($(if ($Perl) { $Perl.Source } else { $Pwsh }))
    if ($Perl) { foreach ($Arg in '-e', '$SIG{INT} = "DEFAULT"; exec { $ARGV[0] } @ARGV or die "exec: $!"', $Pwsh) { $Info.ArgumentList.Add($Arg) } }
    $Start = if ($Launch -eq 'Command') { @('-Command', ("& '{0}' -TenantID '{1}' -ParallelStreams {2}" -f [string]($Tool.Wrapper), [string]($Tenant), [string]($Streams))) } else { @(@('-File', $Tool.Wrapper, '-TenantID', $Tenant, '-ParallelStreams', [string]$Streams) + $ExtraArguments) }
    $First = if ($WithProfile) { @('-NoLogo', '-NonInteractive') } else { @('-NoLogo', '-NoProfile', '-NonInteractive') }
    foreach ($Arg in @($First + $Start)) { $Info.ArgumentList.Add($Arg) }
    $Info.UseShellExecute = $false
    $Info.RedirectStandardInput = $true
    $Info.RedirectStandardOutput = $true
    $Info.RedirectStandardError = $true
    $Info.Environment['HOME'] = $CaseHome
    $Info.Environment['PSModulePath'] = $Tool.Modules
    $Info.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
    $Info.Environment['PATH'] = $Tool.Bin + [IO.Path]::PathSeparator + $env:PATH
    $Info.Environment['RDA_STANDIN_AZURE'] = $Scenario
    $Info.Environment['RDA_STANDIN_HOME'] = $CaseHome
    $Info.Environment['NO_COLOR'] = '1'
    # The profile folder is the case home's own, whatever the host sets.
    if ($WithProfile) { $null = $Info.Environment.Remove('XDG_CONFIG_HOME') }
    $Proc = [System.Diagnostics.Process]::Start($Info)
    $Proc.StandardInput.Close()
    $Out = $Proc.StandardOutput.ReadToEndAsync()
    $Err = $Proc.StandardError.ReadToEndAsync()
    $Ended = $Proc.WaitForExit($TimeoutSeconds * 1000)
    if (-not $Ended) { $Proc.Kill($true) }
    $Proc.WaitForExit()
    $Text = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n")
    return [pscustomobject]@{ Ended = $Ended; ExitCode = $Proc.ExitCode; Text = $Text; Error = [string]$Err.Result }
}

# Why a test that sends Ctrl+C (SIGINT) to a run skips on this host, or $null when
# it runs. A test runner that a non-interactive shell started in the background
# ignores the signal, and so does every process it starts. perl sets it back.
function Get-RdaInterruptSkip
{
    if (Get-Command -Name perl -CommandType Application -ErrorAction SilentlyContinue) { return $null }
    $Ignored = @(Get-Content -LiteralPath '/proc/self/status' -ErrorAction SilentlyContinue | Where-Object { $_ -like 'SigIgn:*' } | Where-Object { ([Convert]::ToUInt64(($_ -replace '^SigIgn:\s*', ''), 16) -band 2) -ne 0 })
    if ($Ignored.Count -eq 0) { return $null }
    return 'this test process ignores Ctrl+C (SIGINT), so the run it starts would too, and perl is not there to set it back'
}

# The wrapper's inventory root for a case: <case home>/InventoryReports, or, on
# Windows, $WindowsRoot (the wrapper's fixed C:\InventoryReports).
function Get-RdaWrapperInventoryRoot
{
    param([Parameter(Mandatory = $true)][string]$CaseHome, [bool]$OnWindows = [bool]$IsWindows, [string]$WindowsRoot = 'C:\InventoryReports')
    if ($OnWindows) { return $WindowsRoot }
    return (Join-Path $CaseHome 'InventoryReports')
}

# Why a test that runs the wrapper as a process skips on this host, or $null
# when it runs. On Windows it runs only when RDA_TEST_WINDOWS_WRAPPER is 1 and
# $WindowsRoot does not exist yet: the test makes that folder and removes it
# after, so it never removes reports it did not write.
function Get-RdaWrapperProcessSkip
{
    param([bool]$OnWindows = [bool]$IsWindows, [string]$OptIn = $env:RDA_TEST_WINDOWS_WRAPPER, [string]$WindowsRoot = 'C:\InventoryReports')
    if (-not $OnWindows) { return $null }
    if ($OptIn -ne '1') { return ('the wrapper writes to {0} on Windows; set RDA_TEST_WINDOWS_WRAPPER=1 to run this test there (it needs {0} absent, makes it and removes it after)' -f [string]($WindowsRoot)) }
    if (Test-Path -LiteralPath $WindowsRoot) { return ('RDA_TEST_WINDOWS_WRAPPER=1 is set, but {0} already exists; this test runs only where it makes that folder itself, so it never removes reports it did not write' -f [string]($WindowsRoot)) }
    return $null
}

# Makes a case's inventory root, which must not exist yet, with a marker file
# that names this test run, and returns the marker's path.
function New-RdaWrapperInventoryRoot
{
    param([Parameter(Mandatory = $true)][string]$Root)
    if (Test-Path -LiteralPath $Root) { throw ('{0} already exists; a wrapper process test uses only an inventory root it makes.' -f [string]($Root)) }
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    $Marker = Join-Path $Root ('.rda-wrapper-test-' + [guid]::NewGuid().ToString('N'))
    Set-Content -LiteralPath $Marker -Value 'made by a wrapper process test' -Encoding utf8
    return $Marker
}

# Removes an inventory root made by New-RdaWrapperInventoryRoot ($Marker is in
# it). A root that does not hold that marker is left as it is. True when removed.
function Remove-RdaWrapperInventoryRoot
{
    param([Parameter(Mandatory = $true)][string]$Root, [string]$Marker)
    if ([string]::IsNullOrEmpty($Marker) -or -not (Test-Path -LiteralPath $Marker -PathType Leaf)) { return $false }
    if ([System.IO.Path]::GetFullPath((Split-Path -Parent $Marker)) -ne [System.IO.Path]::GetFullPath($Root)) { return $false }
    Remove-Item -LiteralPath $Root -Recurse -Force
    return $true
}
