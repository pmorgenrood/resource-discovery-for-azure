# -Service AVD through the real ResourceInventory.ps1
# Run with: Invoke-Pester ./Tests/AvdServiceRoute.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# The AVD user counts (AVDUsers.ps1) belong to the host pools the AVD
# collector lists, so -Service AVD runs both, and -Service AVDUsers runs only
# the counts. The counts use the run's consumption window
# (-ConsumptionWindowStart/-ConsumptionWindowEnd), and a masked run seeded with
# an earlier run's dictionary (-ObfuscationDictionary) gives the count rows the
# tokens of that run's AVD rows, so they join.
#
# The tests copy the script and its folders to a temp dir and run the REAL
# ResourceInventory.ps1 in a child pwsh with offline stand-ins: two
# subscriptions, each with a host pool, a session host and its VM; diagnostic
# settings that send Connection logs to one workspace; and a Log Analytics
# answer of counts. No live Azure. Generic names and placeholder ids only.

BeforeAll {
    $env:RDA_AZPS_STANDINS = Join-Path $PSScriptRoot 'Helpers/AzPsStandIns.ps1'
    $script:RepoRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' | Resolve-Path | Select-Object -ExpandProperty Path
    $script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("AvdServiceRoute_" + [guid]::NewGuid().ToString('N'))
    $script:Tree = Join-Path $script:WorkDir 'tree'
    New-Item -ItemType Directory -Path $script:Tree -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -Path (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
    }

    $script:SubA = '11111111-1111-1111-1111-111111111111'
    $script:SubB = '22222222-2222-2222-2222-222222222222'

    $script:Harness = Join-Path $script:WorkDir 'run.ps1'
    @'
param([string]$Tree, [string]$Out, [string]$StateDir, [string]$Scope, [string]$Service, [string]$Window, [string]$Dictionary, [switch]$Obfuscate, [switch]$NoDiagnostics, [int]$QueryFails = 0, [string]$QueryFailWith = 'Throttled')
$PSStyle.OutputRendering = 'PlainText'
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$Global:HCallLog = Join-Path $StateDir 'calls.log'
$Global:StandInNoDiagnostics = [bool]$NoDiagnostics
# The first $QueryFails Log Analytics queries are answered 429 (throttled), or with -QueryFailWith PartialError
# 200 with the count rows and a PartialError (the query API's partial answer).
$Global:StandInQueryFails = $QueryFails
$Global:StandInQueryFailWith = $QueryFailWith
$Global:StandInQueries = 0
$SubA = '11111111-1111-1111-1111-111111111111'
$SubB = '22222222-2222-2222-2222-222222222222'
$Global:StandInSubs = @(
    [pscustomobject]@{ id = $SubA; name = 'Demo Subscription A'; tenantId = 'tenant-demo'; state = 'Enabled' },
    [pscustomobject]@{ id = $SubB; name = 'Demo Subscription B'; tenantId = 'tenant-demo'; state = 'Enabled' }
)
function global:Get-StandInPoolId([string]$Sub, [string]$Pool) { '/subscriptions/{0}/resourcegroups/rg-avd/providers/microsoft.desktopvirtualization/hostpools/{1}' -f $Sub, $Pool }
function global:Get-StandInVmId([string]$Sub, [string]$Vm) { '/subscriptions/{0}/resourcegroups/rg-avd/providers/microsoft.compute/virtualmachines/{1}' -f $Sub, $Vm }
$Global:StandInSet = @(@{ Sub = $SubA; Pool = 'hp-a'; Vm = 'vm-a' }, @{ Sub = $SubB; Pool = 'hp-b'; Vm = 'vm-b' })
function global:Get-StandInRows
{
    foreach ($P in $Global:StandInSet)
    {
        @{ id = (Get-StandInPoolId $P.Sub $P.Pool); name = $P.Pool; type = 'microsoft.desktopvirtualization/hostpools'; location = 'eastus'; subscriptionId = $P.Sub; resourceGroup = 'rg-avd'; properties = @{ hostPoolType = 'Pooled'; loadBalancerType = 'BreadthFirst'; maxSessionLimit = 10; preferredAppGroupType = 'Desktop' } }
        @{ id = (Get-StandInVmId $P.Sub $P.Vm); name = $P.Vm; type = 'microsoft.compute/virtualmachines'; location = 'eastus'; subscriptionId = $P.Sub; resourceGroup = 'rg-avd'; properties = @{ hardwareProfile = @{ vmSize = 'Standard_D2s_v5' }; storageProfile = @{ osDisk = @{ osType = 'Windows' } } } }
    }
}
function global:Get-StandInHosts
{
    foreach ($P in $Global:StandInSet)
    {
        @{ id = ('{0}/sessionhosts/{1}.demo.local' -f (Get-StandInPoolId $P.Sub $P.Pool), $P.Vm); name = ('{0}/{1}.demo.local' -f $P.Pool, $P.Vm); type = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; location = 'eastus'; subscriptionId = $P.Sub; resourceGroup = 'rg-avd'; properties = @{ agentVersion = '1.0.0'; allowNewSession = $true; status = 'Available'; updateState = 'Succeeded'; resourceId = (Get-StandInVmId $P.Sub $P.Vm) } }
    }
}
function global:Invoke-StandInGraph
{
    $global:LASTEXITCODE = 0
    $Joined = $args -join ' '
    if ($Joined -like 'account*') { return '{}' }
    $Named = [System.Collections.Generic.List[string]]::new()
    for ($i = 0; $i -lt $args.Count; $i++)
    {
        if ($args[$i] -ne '--subscriptions') { continue }
        for ($j = $i + 1; $j -lt $args.Count -and -not ([string]$args[$j]).StartsWith('--'); $j++) { $Named.Add([string]$args[$j]) }
    }
    $Rows = @(if ($Joined -match 'desktopvirtualizationresources') { Get-StandInHosts } else { Get-StandInRows })
    $Rows = @($Rows | Where-Object { $Named -contains $_.subscriptionId })
    if ($Joined -match 'summarize count\(\)') { return ('{{"data":[{{"count_":{0}}}],"count":1}}' -f $Rows.Count) }
    return (@{ data = $Rows; count = $Rows.Count } | ConvertTo-Json -Depth 8 -Compress)
}
function global:Start-Sleep { param([Parameter(Position = 0)][double]$Seconds, [int]$Milliseconds) }
function global:Get-AzContext { Add-Content -LiteralPath $Global:HCallLog -Value 'call Get-AzContext'; [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = 'tenant-demo' }; Subscription = [pscustomobject]@{ Id = $SubA; Name = 'Demo Subscription A' }; Account = [pscustomobject]@{ Id = 'tester' }; Environment = [pscustomobject]@{ AzureOperationalInsightsEndpoint = 'https://api.loganalytics.io/v1'; AzureOperationalInsightsEndpointResourceId = 'https://api.loganalytics.io' } } }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri, $ResourceId)
    $Target = if ($Path) { $Path } else { $Uri }
    $Sub = if ($Target -match '/subscriptions/([^/?]+)') { $Matches[1] } else { $SubA }
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10 -Compress) } }
    if ($Target -match '/roleAssignments\?')
    {
        return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = "/subscriptions/$Sub/providers/Microsoft.Authorization/roleDefinitions/reader"; scope = "/subscriptions/$Sub"; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) })
    }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    if ($Target -match '/hostpools/[^/]+/providers/microsoft\.insights/diagnosticSettings')
    {
        if ($Global:StandInNoDiagnostics) { return (& $Json @{ value = @() }) }
        return (& $Json @{ value = @(@{ name = 'to-law'; properties = @{ workspaceId = "/subscriptions/$SubA/resourcegroups/rg-logs/providers/microsoft.operationalinsights/workspaces/law-one"; logs = @(@{ category = 'Connection'; enabled = $true }) } }) })
    }
    if ($Target -match '/workspaces/law-one\?api-version') { return (& $Json @{ properties = @{ customerId = 'aaaaaaaa-0000-0000-0000-000000000001'; retentionInDays = 90 } }) }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}
. $env:RDA_AZPS_STANDINS
# The Log Analytics query goes to -Uri with -ResourceId (the API's audience), as
# Az.Accounts' Invoke-AzRestMethod takes them; every other call goes on to the
# shared stand-in (Resource Graph), which goes on to the one above.
$Global:SharedRest = ${function:global:Invoke-AzRestMethod}
function global:Invoke-AzRestMethod
{
    [CmdletBinding()]
    param($Method, $Path, $Payload, $Uri, $ResourceId)
    # Every Azure call this harness answers, so a test can see that a run made none.
    Add-Content -LiteralPath $Global:HCallLog -Value ('call {0} {1}' -f $Method, $(if ($Path) { $Path } else { $Uri }))
    if ($Method -eq 'POST' -and [string]$Uri -match '^https://api\.loganalytics\.io/v1/workspaces/[^/]+/query$')
    {
        Add-Content -LiteralPath $Global:HCallLog -Value ('query ' + $Payload)
        $Global:StandInQueries++
        $Failing = $Global:StandInQueries -le $Global:StandInQueryFails
        if ($Failing -and $Global:StandInQueryFailWith -ne 'PartialError') { return [pscustomobject]@{ StatusCode = 429; Content = '' } }
        $Rows = foreach ($P in $Global:StandInSet)
        {
            , @('HostPool', (Get-StandInPoolId $P.Sub $P.Pool), '', 3, 2, 5)
            , @('SessionHost', (Get-StandInPoolId $P.Sub $P.Pool), ('{0}.demo.local' -f $P.Vm), 3, 2, 5)
        }
        $Answer = @{ tables = @(@{ name = 'PrimaryResult'; columns = @(@('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount') | ForEach-Object { @{ name = $_; type = 'string' } }); rows = @($Rows) }) }
        if ($Failing) { $Answer.error = @{ code = 'PartialError'; message = 'There were some errors when processing your query.'; details = @(@{ code = 'EngineError'; message = 'Something went wrong processing your query on the server.' }) } }
        return [pscustomobject]@{ StatusCode = 200; Content = ($Answer | ConvertTo-Json -Depth 10 -Compress) }
    }
    $Call = @{ Method = $Method }
    if ($Path) { $Call.Path = $Path }
    if ($Uri) { $Call.Uri = $Uri }
    if ($Payload) { $Call.Payload = $Payload }
    return (& $Global:SharedRest @Call)
}
$Params = @{ SkipMetrics = $true; SkipConsumption = $true; OutputDirectory = $Out; Service = @($Service -split ';') }
if ($Obfuscate) { $Params.Obfuscate = $true }
if ($Dictionary) { $Params.ObfuscationDictionary = $Dictionary }
if ($Window) { $Params.ConsumptionWindowStart = ($Window -split '/')[0]; $Params.ConsumptionWindowEnd = ($Window -split '/')[1] }
if ($Scope -eq 'SubscriptionA') { $Params.SubscriptionID = $SubA }
# A run over every subscription checks their roles side by side in other
# runspaces, where these stand-ins do not exist; -RunAllSubs leaves that check
# to the wrapper.
if ($Scope -eq 'All') { $Params.RunAllSubs = $true }
Set-Location $Tree
$global:LASTEXITCODE = 0
& (Join-Path $Tree 'ResourceInventory.ps1') @Params
$Code = $LASTEXITCODE
# The collector failures the run left for a wrapper, which reads them for its retry list.
ConvertTo-Json -InputObject @(@($Global:CollectorFailures) | Where-Object { $null -ne $_ } | ForEach-Object { [pscustomobject]@{ Module = [string]$_.Module; Message = [string]$_.Message; Incomplete = ($null -ne $_.PSObject.Properties['Incomplete'] -and $_.Incomplete -eq $true) } }) -Depth 3 | Set-Content -LiteralPath (Join-Path $StateDir 'failures.json')
exit $Code
'@ | Set-Content -Path $script:Harness -Encoding utf8

    # One direct run in a child pwsh: exit code, console, the inventory it
    # wrote, the queries it sent and its dictionary file.
    function Invoke-AvdRouteRun
    {
        param([string]$Scope, [string]$Service = 'AVD', [string]$Window = '', [string]$Dictionary = '', [switch]$Obfuscate, [switch]$NoDiagnostics, [int]$QueryFails = 0, [string]$QueryFailWith = 'Throttled')
        $Name = [guid]::NewGuid().ToString('N')
        $Out = Join-Path $script:WorkDir ('out_' + $Name)
        $StateDir = Join-Path $script:WorkDir ('state_' + $Name)
        New-Item -ItemType Directory -Path $Out, $StateDir -Force | Out-Null
        $Extra = @()
        if ($Window) { $Extra += @('-Window', $Window) }
        if ($Dictionary) { $Extra += @('-Dictionary', $Dictionary) }
        if ($Obfuscate) { $Extra += '-Obfuscate' }
        if ($NoDiagnostics) { $Extra += '-NoDiagnostics' }
        if ($QueryFails -gt 0) { $Extra += @('-QueryFails', [string]$QueryFails, '-QueryFailWith', $QueryFailWith) }
        $Console = @(& pwsh -NoProfile -NonInteractive -File $script:Harness -Tree $script:Tree -Out $Out -StateDir $StateDir -Scope $Scope -Service $Service @Extra 2>&1 | ForEach-Object { [string]$_ })
        $ProcessExit = $LASTEXITCODE
        $InvFile = @(Get-ChildItem -Path $Out -Filter 'Inventory_*.json' -File -Recurse)
        $DictFile = @(Get-ChildItem -Path $Out -Filter 'ObfuscationDictionary_*.json' -File -Recurse)
        $CallLog = Join-Path $StateDir 'calls.log'
        return [pscustomobject]@{
            ProcessExit = $ProcessExit
            Console     = ($Console -join "`n")
            Inventory   = $(if ($InvFile.Count -eq 1) { Get-Content -LiteralPath $InvFile[0].FullName -Raw | ConvertFrom-Json } else { $null })
            # As written: ConvertFrom-Json reads a date text as a date.
            InventoryText = $(if ($InvFile.Count -eq 1) { Get-Content -LiteralPath $InvFile[0].FullName -Raw } else { '' })
            Queries     = @(if (Test-Path -LiteralPath $CallLog) { Get-Content -LiteralPath $CallLog | Where-Object { $_ -like 'query *' } | ForEach-Object { $_.Substring(6) | ConvertFrom-Json } })
            Dictionary  = $(if ($DictFile.Count -eq 1) { $DictFile[0].FullName } else { $null })
            AzureCalls  = @(if (Test-Path -LiteralPath $CallLog) { Get-Content -LiteralPath $CallLog | Where-Object { $_ -like 'call *' } })
            OutFiles    = @(Get-ChildItem -LiteralPath $Out -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
            Failures    = @(if (Test-Path -LiteralPath (Join-Path $StateDir 'failures.json')) { @(Get-Content -LiteralPath (Join-Path $StateDir 'failures.json') -Raw | ConvertFrom-Json) | Where-Object { $null -ne $_ } })
        }
    }
}

AfterAll {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir))
    {
        Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'The collectors a -Service list picks' {
    BeforeAll {
        . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        $script:Names = @('AVD', 'AVDUsers', 'VirtualMachines', 'VMDisk')
    }

    It 'picks <Want> for -Service <Label>' -ForEach @(
        @{ Label = 'AVD'; Service = @('AVD'); Want = @('AVD', 'AVDUsers'); Unmatched = @() }
        @{ Label = 'avd (letter case aside)'; Service = @('avd'); Want = @('AVD', 'AVDUsers'); Unmatched = @() }
        @{ Label = 'AVDUsers'; Service = @('AVDUsers'); Want = @('AVDUsers'); Unmatched = @() }
        @{ Label = 'VirtualMachines'; Service = @('VirtualMachines'); Want = @('VirtualMachines'); Unmatched = @() }
        @{ Label = 'AVD,VMDisk as one text'; Service = @('AVD,VMDisk'); Want = @('AVD', 'AVDUsers', 'VMDisk'); Unmatched = @() }
        @{ Label = 'AVD twice and blanks'; Service = @(' AVD ', 'avd', '', ','); Want = @('AVD', 'AVDUsers'); Unmatched = @() }
        @{ Label = 'a name that is no collector'; Service = @('AVD', 'Avdx'); Want = @('AVD', 'AVDUsers'); Unmatched = @('Avdx') }
        @{ Label = 'nothing'; Service = @(); Want = @(); Unmatched = @() }
    ) {
        $Pick = Select-RdaServiceCollector -Names $script:Names -Service $Service
        @($Pick.Selected) | Should -Be $Want
        @($Pick.Unmatched) | Should -Be $Unmatched
    }

    It 'gives the asked-for names each once, trimmed, in the order given' {
        @((Select-RdaServiceCollector -Names $script:Names -Service @(' VMDisk', 'AVD,vmdisk', 'AVD')).Requested) | Should -Be @('VMDisk', 'AVD')
    }

    It 'ResourceInventory.ps1 picks its collectors and its pre-flight list with the helper, and nowhere else by -Service' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $Calls = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Select-RdaServiceCollector' }, $true))
        $Calls.Count | Should -Be 2
        $Jobs = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'CreateResourceJobs' }, $true))[0]
        @($Jobs.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Select-RdaServiceCollector' }, $true)).Count | Should -Be 1
        # No other comparison with the -Service list is left.
        $Text = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Raw
        $Text | Should -Not -Match '-in \$Service\b'
        $Text | Should -Not -Match '-notin \$MatchedNames'
    }
}

Describe '-Service AVD runs the AVD inventory and the AVD user counts' {

    It 'collects both for every subscription of the run, in the run''s window' {
        $Run = Invoke-AvdRouteRun -Scope 'All' -Window '2026-11-01/2026-12-01'
        $Run.ProcessExit | Should -Be 0 -Because $Run.Console
        $Run.Console | Should -Not -Match 'not read: ' -Because $Run.Console
        $Run.Console | Should -Match '-Service filter active: collecting 2 of \d+ collectors: \[AVD, AVDUsers\]'
        @($Run.Inventory.AVD).Count | Should -Be 2
        $Pools = @($Run.Inventory.AVDUsers | Where-Object { $_.Level -eq 'HostPool' })
        @($Pools | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('hp-a', 'hp-b')
        @($Run.Inventory.AVDUsers | Where-Object { $_.Level -eq 'SessionHost' }).Count | Should -Be 2
        [regex]::Matches($Run.InventoryText, '"WindowStart":"([^"]*)"').Groups.Where({ $_.Name -eq '1' }).Value | Sort-Object -Unique | Should -Be @('2026-11-01T00:00:00Z')
        [regex]::Matches($Run.InventoryText, '"WindowEnd":"([^"]*)"').Groups.Where({ $_.Name -eq '1' }).Value | Sort-Object -Unique | Should -Be @('2026-12-01T00:00:00Z')
        [regex]::Matches($Run.InventoryText, '"WindowStart":').Count | Should -Be 4
        @($Run.Inventory.AVDUsers | ForEach-Object { $_.WindowDays } | Sort-Object -Unique) | Should -Be @(30)
        $Run.Queries.Count | Should -Be 1
        # From as far back as the workspace keeps logs (90 days here) before the window start, to find the sessions
        # open at the start.
        $Run.Queries[0].timespan | Should -BeExactly '2026-08-03T00:00:00Z/2026-12-01T00:00:00Z'
        ([string]$Run.Queries[0].query).Contains('let WindowStart = datetime(2026-11-01T00:00:00Z);', [System.StringComparison]::Ordinal) | Should -BeTrue
        # The session host row names the VM, as the AVD row does.
        $Host0 = @($Run.Inventory.AVDUsers | Where-Object { $_.Level -eq 'SessionHost' -and $_.Name -eq 'hp-a' })[0]
        $Avd0 = @($Run.Inventory.AVD | Where-Object { $_.Name -eq 'hp-a' })[0]
        $Host0.HostId | Should -Be $Avd0.HostId
        $Host0.Hostname | Should -Be $Avd0.Hostname
    }

    It 'runs only <Want> for -Service <Service>' -ForEach @(
        @{ Service = 'AVDUsers'; Want = @('AVDUsers') }
        @{ Service = 'avd'; Want = @('AVD', 'AVDUsers') }
        @{ Service = 'VirtualMachines'; Want = @('VirtualMachines') }
    ) {
        $Run = Invoke-AvdRouteRun -Scope 'All' -Service $Service
        $Run.ProcessExit | Should -Be 0 -Because $Run.Console
        @($Run.Inventory.PSObject.Properties.Name | Where-Object { $_ -in @('AVD', 'AVDUsers', 'VirtualMachines') } | Sort-Object) | Should -Be $Want
    }

    It 'writes the AVD rows as before and no count row when no host pool sends its logs, and goes on' {
        $Run = Invoke-AvdRouteRun -Scope 'All' -NoDiagnostics
        $Run.ProcessExit | Should -Be 0 -Because $Run.Console
        $With = Invoke-AvdRouteRun -Scope 'All'
        # Field by field: the key order of a written row is not fixed between runs.
        $Flat = { param($Rows) @($Rows | ForEach-Object { (@($_.PSObject.Properties | Sort-Object Name | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) -join '|') } | Sort-Object) }
        & $Flat $Run.Inventory.AVD | Should -Be (& $Flat $With.Inventory.AVD)
        @(& $Flat $Run.Inventory.AVD).Count | Should -Be 2
        @($Run.Inventory.AVDUsers) | Where-Object { $null -ne $_ } | Should -BeNullOrEmpty
        $Run.Console | Should -Match 'host pool hp-a not read: NoDiagnostics\.'
        $Run.Console | Should -Not -Match 'Collector FAILED'
        $Run.Queries.Count | Should -Be 0
    }

    It 'writes the count rows when the query is throttled once and then answered' {
        $Run = Invoke-AvdRouteRun -Scope 'SubscriptionA' -QueryFails 1
        $Run.ProcessExit | Should -Be 0 -Because $Run.Console
        $Run.Queries.Count | Should -Be 2
        @($Run.Inventory.AVDUsers | Where-Object { $_.Level -eq 'HostPool' }).Count | Should -Be 1
        @($Run.Inventory.AVDUsers | Where-Object { $_.Level -eq 'SessionHost' }).Count | Should -Be 1
        $Run.Console | Should -Not -Match 'not read: |INCOMPLETE'
    }

    It 'a direct run whose query is throttled on every try keeps the AVD rows, names AVDUsers incomplete, and exits 4' {
        $Run = Invoke-AvdRouteRun -Scope 'SubscriptionA' -QueryFails 99
        $Run.ProcessExit | Should -Be 4 -Because $Run.Console
        $Run.Queries.Count | Should -Be 4
        @($Run.Inventory.AVD).Count | Should -Be 1
        @($Run.Inventory.AVDUsers) | Where-Object { $null -ne $_ } | Should -BeNullOrEmpty
        $Run.Console | Should -Match 'host pool hp-a not read: Throttled\.'
        $Run.Console | Should -Match 'Collector INCOMPLETE: AVDUsers: AVD user counts: 1 of 1 host pool\(s\) not read after their retries \(Throttled\)\.'
    }

    It 'a direct run whose query gives a partial answer on every try keeps the AVD rows, writes no count row, names AVDUsers incomplete, and exits 4' {
        $Run = Invoke-AvdRouteRun -Scope 'SubscriptionA' -QueryFails 99 -QueryFailWith 'PartialError'
        $Run.ProcessExit | Should -Be 4 -Because $Run.Console
        $Run.Queries.Count | Should -Be 4
        @($Run.Inventory.AVD).Count | Should -Be 1
        @($Run.Inventory.AVDUsers) | Where-Object { $null -ne $_ } | Should -BeNullOrEmpty
        $Run.Console | Should -Match 'host pool hp-a not read: QueryFailed\.'
        $Run.Console | Should -Match 'Collector INCOMPLETE: AVDUsers: AVD user counts: 1 of 1 host pool\(s\) not read after their retries \(QueryFailed\)\.'
        # The wrapper keeps the subscription on its retry list for this entry (Get-IncompleteDataReason).
        @($Run.Failures).Count | Should -Be 1
        $Run.Failures[0].Module | Should -BeExactly 'AVDUsers'
        $Run.Failures[0].Incomplete | Should -BeTrue
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        Get-IncompleteDataReason -CollectorEntries @([pscustomobject]@{ Module = $Run.Failures[0].Module; Message = $Run.Failures[0].Message; Incomplete = $true }) | Should -BeExactly 'AVDUsers incomplete: AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).'
    }

    It 'writes the count rows of the answer that follows a partial answer' {
        $Run = Invoke-AvdRouteRun -Scope 'SubscriptionA' -QueryFails 1 -QueryFailWith 'PartialError'
        $Run.ProcessExit | Should -Be 0 -Because $Run.Console
        $Run.Queries.Count | Should -Be 2
        @($Run.Inventory.AVDUsers | Where-Object { $_.Level -eq 'HostPool' }).Count | Should -Be 1
        $Run.Console | Should -Not -Match 'not read: |INCOMPLETE'
    }

    It 'a direct run stops with exit 1 before any Azure call or file for <Case>' -ForEach @(
        @{ Case = 'a -Service list with a name that is no collector'; Service = 'AVD;Avdx'; Window = ''; Line = 'ERROR: -Service names that are no collector: [Avdx]. Requested: [AVD, Avdx]. The run stopped before it signed in or wrote a report.' }
        @{ Case = 'a window from a day to the same day'; Service = 'AVD'; Window = '2026-11-01/2026-11-01'; Line = 'ERROR: -ConsumptionWindowStart and -ConsumptionWindowEnd are the same day (2026-11-01). Pass an end day after the start day. The run stopped before it signed in or wrote a report.' }
    ) {
        $Run = Invoke-AvdRouteRun -Scope 'SubscriptionA' -Service $Service -Window $Window
        $Run.ProcessExit | Should -Be 1 -Because $Run.Console
        @($Run.Console -split "`n" | Where-Object { $_.Trim() -ceq $Line }).Count | Should -Be 1 -Because $Run.Console
        $Run.AzureCalls | Should -BeNullOrEmpty
        $Run.OutFiles | Should -BeNullOrEmpty
    }

    It 'a -RunAllSubs run given <Case> stops before any collector runs and writes no report' -ForEach @(
        @{ Case = 'a name that is no collector beside AVD'; Service = 'AVD;Avdx'; Line = '-Service names that are no collector: [Avdx]' }
        @{ Case = 'only a name that is no collector'; Service = 'Avdx'; Line = '-Service matched no collectors' }
    ) {
        # The wrapper checks the names before it signs in; this is the guard of a -RunAllSubs run started by hand.
        $Run = Invoke-AvdRouteRun -Scope 'All' -Service $Service
        $Run.ProcessExit | Should -Not -Be 0 -Because $Run.Console
        $Run.Console.Contains($Line, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Run.Console
        $Run.Inventory | Should -BeNullOrEmpty
        $Run.Queries.Count | Should -Be 0
        @($Run.OutFiles | Where-Object { $_ -like 'Inventory_*' -or $_ -like '*.zip' }) | Should -BeNullOrEmpty
    }

    It 'a masked run seeded with an earlier run''s dictionary gives the count rows that run''s AVD tokens' {
        $First = Invoke-AvdRouteRun -Scope 'SubscriptionA' -Obfuscate
        $First.ProcessExit | Should -Be 0 -Because $First.Console
        $First.Dictionary | Should -Not -BeNullOrEmpty
        $Avd1 = @($First.Inventory.AVD)[0]
        $Pool1 = @($First.Inventory.AVDUsers | Where-Object { $_.Level -eq 'HostPool' })[0]
        # One run: the count row joins its own AVD row.
        foreach ($Field in 'ID', 'Name', 'ResourceGroup', 'Subscription') { $Pool1.$Field | Should -BeExactly $Avd1.$Field -Because $Field }
        $Avd1.ID | Should -Not -Match 'hp-a|rg-avd|11111111'

        $Second = Invoke-AvdRouteRun -Scope 'SubscriptionA' -Obfuscate -Dictionary $First.Dictionary
        $Second.ProcessExit | Should -Be 0 -Because $Second.Console
        $Pool2 = @($Second.Inventory.AVDUsers | Where-Object { $_.Level -eq 'HostPool' })[0]
        $Host2 = @($Second.Inventory.AVDUsers | Where-Object { $_.Level -eq 'SessionHost' })[0]
        foreach ($Field in 'ID', 'Name', 'ResourceGroup', 'Subscription') { $Pool2.$Field | Should -BeExactly $Avd1.$Field -Because ('the seeded run keeps the earlier run''s {0} token' -f $Field) }
        $Host2.HostId | Should -BeExactly $Avd1.HostId
        $Host2.Hostname | Should -BeExactly $Avd1.Hostname
        $Flat = { param($Rows) @($Rows | ForEach-Object { (@($_.PSObject.Properties | Sort-Object Name | ForEach-Object { '{0}={1}' -f $_.Name, $_.Value }) -join '|') } | Sort-Object) }
        & $Flat $Second.Inventory.AVD | Should -Be (& $Flat $First.Inventory.AVD)

        # Unseeded, the tokens are new: the reason a masked recovery must be seeded.
        $Third = Invoke-AvdRouteRun -Scope 'SubscriptionA' -Obfuscate
        @($Third.Inventory.AVDUsers | Where-Object { $_.Level -eq 'HostPool' })[0].ID | Should -Not -Be $Avd1.ID
    }
}
