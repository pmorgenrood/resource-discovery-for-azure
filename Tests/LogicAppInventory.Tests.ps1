# Logic App inventory tests
# Run with: Invoke-Pester ./Tests/LogicAppInventory.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Every resource of the run's scope is in the inventory, a Logic App workflow
# with a large definition too: the resources it counts, the count line it
# prints ('Resources collected: N') and the rows the collectors and the
# masking read. A Resource Graph page too large for one answer is asked for
# again with fewer rows (see ResourceDiscoveryFailure.Tests.ps1), so the query
# leaves no resource out for its size.
#
# The tests copy the script and its folders to a temp dir and run the REAL
# ResourceInventory.ps1 in a child pwsh, once for each scope: -ResourceGroup,
# -SubscriptionID, and every subscription (under -RunAllSubs, which leaves the
# role check of every subscription to the wrapper). The Resource Graph
# stand-in holds three resources: a public IP, a Logic App with a small
# definition and one whose definition actions are 130,000 characters long.
# It applies the filters a query asks for (a resource group, a size clause on
# the definition actions), so a resource the query leaves out is missing from
# the run. No live Azure. Generic names and the documentation placeholder
# subscription id only.

BeforeAll {
    $env:RDA_AZPS_STANDINS = Join-Path $PSScriptRoot 'Helpers/AzPsStandIns.ps1'
    $script:RepoRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' | Resolve-Path | Select-Object -ExpandProperty Path
    $script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("LogicAppInventory_" + [guid]::NewGuid().ToString('N'))
    $script:Tree = Join-Path $script:WorkDir 'tree'
    New-Item -ItemType Directory -Path $script:Tree -Force | Out-Null

    foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -Path (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
    }

    $script:SubId = '12345678-1234-1234-1234-123456789012'
    $script:BigLogicAppId = '/subscriptions/{0}/resourcegroups/rg-demo/providers/microsoft.logic/workflows/wf-demo-large' -f $script:SubId

    $script:Harness = Join-Path $script:WorkDir 'run.ps1'
    @'
param([string]$Tree, [string]$Out, [string]$StateDir, [string]$Scope)
$PSStyle.OutputRendering = 'PlainText'
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$Global:HCallLog = Join-Path $StateDir 'graph-rows.log'
$SubId = '12345678-1234-1234-1234-123456789012'
$Global:StandInSubs = @([pscustomobject]@{ id = $SubId; name = 'Demo Subscription'; tenantId = 'tenant-demo'; state = 'Enabled' })
$Base = '/subscriptions/{0}/resourcegroups/rg-demo/providers' -f $SubId
$Global:HRows = @(
    @{ id = "$Base/microsoft.network/publicipaddresses/pip-demo"; name = 'pip-demo'; type = 'microsoft.network/publicipaddresses'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; sku = @{ name = 'Standard' }; properties = @{ publicIPAllocationMethod = 'Static'; publicIPAddressVersion = 'IPv4'; provisioningState = 'Succeeded' } },
    @{ id = "$Base/microsoft.logic/workflows/wf-demo-small"; name = 'wf-demo-small'; type = 'microsoft.logic/workflows'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; properties = @{ state = 'Enabled'; definition = @{ actions = @{ Compose = @{ type = 'Compose'; inputs = 'small' } } } } },
    @{ id = "$Base/microsoft.logic/workflows/wf-demo-large"; name = 'wf-demo-large'; type = 'microsoft.logic/workflows'; location = 'eastus'; subscriptionId = $SubId; resourceGroup = 'rg-demo'; properties = @{ state = 'Enabled'; definition = @{ actions = @{ Compose = @{ type = 'Compose'; inputs = ('x' * 130000) } } } } }
)
# The rows a query asks for: its resource group, and its size clause on the
# definition actions (a row whose actions, as JSON text, are that long or
# longer is left out).
function global:Get-StandInRows([string]$Query)
{
    $Rows = @($Global:HRows)
    if ($Query -match "resourceGroup == '([^']*)'") { $Group = $Matches[1]; $Rows = @($Rows | Where-Object { $_.resourceGroup -ceq $Group }) }
    if ($Query -match 'strlen\(properties\.definition\.actions\) < (\d+)')
    {
        $Limit = [int]$Matches[1]
        $Rows = @($Rows | Where-Object { $null -eq $_.properties.definition -or (ConvertTo-Json -InputObject $_.properties.definition.actions -Compress -Depth 10).Length -lt $Limit })
    }
    return $Rows
}
function global:Invoke-StandInGraph
{
    $global:LASTEXITCODE = 0
    $Joined = $args -join ' '
    if ($Joined -like 'account show*') { return '{"user":{"name":"tester"},"tenantId":"tenant-demo"}' }
    if ($Joined -like 'account list*') { return (ConvertTo-Json -InputObject @($Global:StandInSubs) -Compress) }
    if ($Joined -notlike 'graph*') { return $null }
    if ($Joined -match 'desktopvirtualizationresources') { return '{"data":[{"count_":0}],"count":1}' }
    # The count of the skipped network types: none.
    if ($Joined -match 'where type in~') { return '{"data":[],"count":0}' }
    $Query = [string]$args[[array]::IndexOf($args, '-q') + 1]
    $Rows = @(Get-StandInRows -Query $Query)
    if ($Joined -match 'summarize count\(\)') { return ('{{"data":[{{"count_":{0}}}],"count":1}}' -f $Rows.Count) }
    if ($Rows.Count -gt 0) { Add-Content -LiteralPath $Global:HCallLog -Value @($Rows | ForEach-Object { $_.id }) }
    return (@{ data = $Rows; count = $Rows.Count } | ConvertTo-Json -Depth 10 -Compress)
}
function global:Start-Sleep { param([Parameter(Position = 0)][double]$Seconds, [int]$Milliseconds) }
function global:Get-AzContext { [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = 'tenant-demo' }; Subscription = [pscustomobject]@{ Id = '12345678-1234-1234-1234-123456789012'; Name = 'Demo Subscription' }; Account = [pscustomobject]@{ Id = 'tester' } } }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
# Reader on the subscription for the up-front role check; any other Resource
# Manager call fails, so a new one shows up here.
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri)
    $Target = if ($Path) { $Path } else { $Uri }
    $Sub = $Global:StandInSubs[0].id
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10) } }
    if ($Target -match '/roleAssignments\?')
    {
        return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = "/subscriptions/$Sub/providers/Microsoft.Authorization/roleDefinitions/reader"; scope = "/subscriptions/$Sub"; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) })
    }
    if ($Target -match '/roleDefinitions/')
    {
        return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } })
    }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?')
    {
        return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) })
    }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}
. $env:RDA_AZPS_STANDINS
$Params = @{ SkipMetrics = $true; SkipConsumption = $true; OutputDirectory = $Out; Service = @('PublicIP') }
if ($Scope -eq 'ResourceGroup') { $Params.SubscriptionID = $SubId; $Params.ResourceGroup = 'rg-demo' }
if ($Scope -eq 'Subscription') { $Params.SubscriptionID = $SubId }
if ($Scope -eq 'All') { $Params.RunAllSubs = $true }
Set-Location $Tree
$global:LASTEXITCODE = 0
$Caught = $null
try { & (Join-Path $Tree 'ResourceInventory.ps1') @Params }
catch { $Caught = $_.Exception.Message }
$Code = $LASTEXITCODE
@{ ExitCode = $Code; Caught = $Caught; ResourceCount = $Global:ResourceCount } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $StateDir 'state.json')
exit $Code
'@ | Set-Content -Path $script:Harness -Encoding utf8

    # One run in a child pwsh: its exit code, what the harness saw inside, the
    # console text and the ids of the rows the page queries handed out.
    function Invoke-LogicAppRun
    {
        param([string]$Scope)
        $Name = [guid]::NewGuid().ToString('N')
        $Out = Join-Path $script:WorkDir ('out_' + $Name)
        $StateDir = Join-Path $script:WorkDir ('state_' + $Name)
        New-Item -ItemType Directory -Path $Out, $StateDir -Force | Out-Null
        $Console = @(& pwsh -NoProfile -NonInteractive -File $script:Harness -Tree $script:Tree -Out $Out -StateDir $StateDir -Scope $Scope 2>&1 | ForEach-Object { [string]$_ })
        $ProcessExit = $LASTEXITCODE
        $StateFile = Join-Path $StateDir 'state.json'
        $RowLog = Join-Path $StateDir 'graph-rows.log'
        return [pscustomobject]@{
            ProcessExit = $ProcessExit
            State       = $(if (Test-Path -LiteralPath $StateFile) { Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json } else { $null })
            Console     = ($Console -join "`n")
            Rows        = @(if (Test-Path -LiteralPath $RowLog) { Get-Content -LiteralPath $RowLog })
            Zip         = @(Get-ChildItem -Path $Out -Filter 'ResourcesReport_*.zip' -File -Recurse)
        }
    }
}

AfterAll {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir))
    {
        Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'A Logic App with a large definition is in the inventory' {

    It 'a -ResourceGroup run counts every resource of the group, the large Logic App too' {
        $Run = Invoke-LogicAppRun -Scope 'ResourceGroup'
        $Run.ProcessExit | Should -Be 0 -Because $Run.Console
        $Run.State.ResourceCount | Should -Be 3 -Because $Run.Console
        $Run.Console | Should -Match 'Resources collected: 3\b'
        $Run.Rows | Should -Contain $script:BigLogicAppId
        $Run.Zip.Count | Should -Be 1
    }

    It 'a -SubscriptionID run counts every resource of the subscription, the large Logic App too' {
        $Run = Invoke-LogicAppRun -Scope 'Subscription'
        $Run.ProcessExit | Should -Be 0 -Because $Run.Console
        $Run.State.ResourceCount | Should -Be 3 -Because $Run.Console
        $Run.Console | Should -Match 'Resources collected: 3\b'
        $Run.Rows | Should -Contain $script:BigLogicAppId
        $Run.Zip.Count | Should -Be 1
    }

    It 'a run over every subscription counts every resource, the large Logic App too' {
        $Run = Invoke-LogicAppRun -Scope 'All'
        $Run.State.Caught | Should -BeNullOrEmpty -Because $Run.Console
        $Run.State.ResourceCount | Should -Be 3 -Because $Run.Console
        $Run.Console | Should -Match 'Resources Output: 3 Resources Identified'
        $Run.Console | Should -Match 'Resources collected: 3\b'
        $Run.Rows | Should -Contain $script:BigLogicAppId
    }
}
