# Requires -Modules Pester
# =============================================================================
# DirectRunNetworkStop.Tests.ps1
#
# How a direct ResourceInventory.ps1 run stops once Azure cannot be reached.
#
# WHY THIS TEST EXISTS
# --------------------
# A direct run without -SubscriptionID collects the usage of every subscription
# in one process. Once the network wait had given up, each later subscription
# still had its context switched and one usage page asked for, and on a silent
# link each such page waited out its 180 s limit and left one more given-up
# call behind: a run over 100 subscriptions took about five hours to end. And a
# direct run whose resource discovery failed ended with a plain `exit 1`, which
# a given-up Azure call keeps waiting for good, so the process never ended.
# These tests prove that no later subscription sends a call once the network is
# marked down, that each one is still recorded as incomplete, and that the real
# script, started as `pwsh -File` with a call still stuck, ends its own process
# when discovery fails and when it has written its report.
#
# The seam: the consumption phase (GetResorceConsumption) lifted from
# ResourceInventory.ps1 with Pester mocks; and the whole script run as the
# startup script of a child pwsh whose private profile loads offline Az
# stand-ins (Tests/Helpers/AzPsStandIns.ps1), with a thread job that never
# returns as the given-up call. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/DirectRunNetworkStop.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1')
    function Get-UsageAggregates { param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken) }
    function Set-AzContext { param($Subscription, $Context, $Scope) }
    function Get-AzContext { param() }
    function Test-DataPlaneAuthReady { param($Phase) $true }

    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
    foreach ($Name in @('GetResorceConsumption', 'Get-ReportFolderName'))
    {
        $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $true))
        if ($Fn.Count -ne 1) { throw ('{0} was not found in ResourceInventory.ps1.' -f $Name) }
        . ([scriptblock]::Create($Fn[0].Extent.Text))
    }
}

Describe 'The consumption phase of a direct run over every subscription after network loss' {

    BeforeEach {
        $script:SavedGlobals = @{}
        foreach ($Name in @('Subscriptions', 'ConsumptionFileCsv', 'ConsumptionRecordCount', 'ConsumptionFailedSubs', 'RdaNetworkDown'))
        {
            $script:SavedGlobals[$Name] = Get-Variable -Name $Name -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        }
        $Global:Subscriptions = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'Bravo' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'Charlie' }
        )
        $Global:ConsumptionFileCsv = Join-Path $TestDrive ('consumption-{0}.csv' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Global:ConsumptionRecordCount = $null
        $Global:ConsumptionFailedSubs = $null
        $Global:RdaNetworkDown = $false
        $script:SubscriptionID = ''
        $script:ResourceGroup = $null
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $script:LastContext } } }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        Mock Get-UsageAggregates { throw [System.Net.Http.HttpRequestException]::new('Name or service not known (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
    }

    AfterEach {
        foreach ($Name in $script:SavedGlobals.Keys) { Set-Variable -Name $Name -Scope Global -Value $script:SavedGlobals[$Name] }
        Remove-Variable -Name SubscriptionID, ResourceGroup, ConsumptionWindow -Scope Script -ErrorAction SilentlyContinue
    }

    It 'asks Azure for the first subscription only, and records every subscription as incomplete' {
        Mock Set-AzContext { $script:LastContext = $Subscription; [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        GetResorceConsumption
        $Global:RdaNetworkDown | Should -BeTrue
        Should -Invoke Set-AzContext -Times 1 -Exactly
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        @($Gaps | ForEach-Object { $_.Id }) | Should -Be @('sub-a', 'sub-b', 'sub-c')
        @($Gaps | Where-Object { $_.Complete -ne $false }).Count | Should -Be 0
        @(Get-ConsumptionIncompleteEntries -Entries $Gaps).Count | Should -Be 3
        @($Gaps | Where-Object { $_.Id -ne 'sub-a' } | ForEach-Object { $_.Message }) | Should -Match 'Azure could not be reached for the whole network wait'
    }

    It 'sends no call at all when the network was marked down before the phase' {
        $Global:RdaNetworkDown = $true
        GetResorceConsumption
        Should -Invoke Set-AzContext -Times 0 -Exactly
        Should -Invoke Get-UsageAggregates -Times 0 -Exactly
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 3
    }
}

Describe 'A direct run started with pwsh -File with a call still stuck' -Skip:$IsWindows {

    BeforeAll {
        $script:PwshPath = (Get-Process -Id $PID).Path
        $script:Work = Join-Path $TestDrive 'direct'
        $script:Tree = Join-Path $script:Work 'tree'
        New-Item -ItemType Directory -Path $script:Tree -Force | Out-Null
        foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
        {
            Copy-Item -Path (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
        }
        # One collector that writes one row from the resource it is given, for the
        # run that writes its report (-Service StandInWorking).
        $StandInServices = Join-Path $script:Tree 'Services/StandIn'
        New-Item -ItemType Directory -Path $StandInServices -Force | Out-Null
        @'
param($Sub, $Resources, $Task, $ResourceIdDictionary)
if ($Task -eq 'Processing')
{
    foreach ($1 in $Resources)
    {
        @{ 'ID' = $1.id; 'Subscription' = 'Demo Subscription'; 'ResourceGroup' = $1.resourcegroup; 'Name' = $1.name; 'Location' = $1.location }
    }
}
'@ | Set-Content -Path (Join-Path $StandInServices 'StandInWorking.ps1') -Encoding utf8
        # The child's own HOME, so its profile (the one PowerShell loads for the
        # current user before the -File script) holds the stand-ins and nothing else.
        $script:ChildHome = Join-Path $script:Work 'home'
        $ProfileDir = Join-Path $script:ChildHome '.config/powershell'
        New-Item -ItemType Directory -Path $ProfileDir -Force | Out-Null
        $ProfileText = @'
$PSStyle.OutputRendering = 'PlainText'
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$Global:StandInSubs = @([pscustomobject]@{ id = '12345678-1234-1234-1234-123456789012'; name = 'Demo Subscription'; tenantId = 'tenant-demo'; state = 'Enabled' })
# Leaves, once, a call that never returns in the list of given-up calls, as a
# page given up after the network wait does; a plain exit then waits for it for good.
function global:New-StandInStuckCall
{
    if ($Global:StuckCallLeft) { return }
    $Global:StuckCallLeft = $true
    $Stuck = Start-ThreadJob -ScriptBlock { [System.Threading.Thread]::Sleep(600000) }
    (Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue($Stuck)
    [Console]::WriteLine('STAND-IN: a call is stuck')
}
# The first Resource Graph request leaves the stuck call. Every request fails,
# or, with RDA_TEST_GRAPH_ANSWERS=1, is answered with one resource.
function global:Invoke-StandInGraph
{
    $Joined = $args -join ' '
    $global:LASTEXITCODE = 0
    if ($Joined -like 'account show*') { return '{"user":{"name":"tester"},"tenantId":"tenant-demo"}' }
    if ($Joined -like 'account list*') { return (ConvertTo-Json -InputObject @($Global:StandInSubs) -Compress) }
    if ($Joined -like 'graph*')
    {
        New-StandInStuckCall
        if ($env:RDA_TEST_GRAPH_ANSWERS -eq '1')
        {
            if ($Joined -match 'desktopvirtualizationresources') { return '{"data":[{"count_":0}],"count":1}' }
            if ($Joined -match 'summarize count\(\)') { return '{"data":[{"count_":1}],"count":1}' }
            $Row = @{ id = '/subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/rg-demo/providers/Microsoft.Network/networkSecurityGroups/nsg-demo'; name = 'nsg-demo'; type = 'microsoft.network/networksecuritygroups'; location = 'eastus'; subscriptionId = '12345678-1234-1234-1234-123456789012'; resourceGroup = 'rg-demo'; properties = @{} }
            return (@{ data = @($Row); count = 1 } | ConvertTo-Json -Depth 5 -Compress)
        }
        $global:LASTEXITCODE = 1
        return 'stand-in Resource Graph failure'
    }
    return $null
}
function global:Start-Sleep { param($Seconds, $Milliseconds) }
function global:Get-AzContext { [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = 'tenant-demo' }; Subscription = [pscustomobject]@{ Id = '12345678-1234-1234-1234-123456789012'; Name = 'Demo Subscription' }; Account = [pscustomobject]@{ Id = 'tester' } } }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri)
    $Target = if ($Path) { $Path } else { $Uri }
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10) } }
    # RDA_TEST_ACCESS=denied: no role and no permission, so the up-front access
    # check stops the run; the stuck call is left before, whatever ran first.
    if ($env:RDA_TEST_ACCESS -eq 'denied')
    {
        New-StandInStuckCall
        if ($Target -match '/roleAssignments\?|/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @() }) }
    }
    # RDA_TEST_ACCESS=permissions-only: only Azure's permissions answer grants the
    # usage permission and the usage has no values, so the up-front consumption
    # check stops the run.
    if ($env:RDA_TEST_ACCESS -eq 'permissions-only')
    {
        New-StandInStuckCall
        if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @() }) }
    }
    if ($Target -match '/providers/Microsoft\.Commerce/UsageAggregates\?') { return (& $Json @{ value = @() }) }
    if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = '/subscriptions/12345678-1234-1234-1234-123456789012/providers/Microsoft.Authorization/roleDefinitions/reader'; scope = '/subscriptions/12345678-1234-1234-1234-123456789012'; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) }) }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}
. $env:RDA_AZPS_STANDINS
'@
        Set-Content -LiteralPath (Join-Path $ProfileDir 'Microsoft.PowerShell_profile.ps1') -Value $ProfileText -Encoding utf8

        # Starts the real script as the startup script of a child pwsh (so the run
        # owns its process) and waits at most 120 s for it to end.
        $script:StartDirectRun = {
            param([string]$Name, [string[]]$ExtraArguments = @(), [string]$GraphAnswers = '0', [string]$Access = '', [switch]$WithConsumption)
            $Out = Join-Path $script:Work $Name
            New-Item -ItemType Directory -Path $Out -Force | Out-Null
            $Start = [System.Diagnostics.ProcessStartInfo]::new($script:PwshPath)
            # No -NoProfile: the profile is the seam.
            $Skip = if ($WithConsumption) { @('-SkipMetrics') } else { @('-SkipMetrics', '-SkipConsumption') }
            foreach ($Arg in @('-NonInteractive', '-File', (Join-Path $script:Tree 'ResourceInventory.ps1'), '-SubscriptionID', '12345678-1234-1234-1234-123456789012') + $Skip + @('-OutputDirectory', $Out) + $ExtraArguments) { $Start.ArgumentList.Add($Arg) }
            $Start.WorkingDirectory = $script:Tree
            $Start.Environment['HOME'] = $script:ChildHome
            $Start.Environment['XDG_CONFIG_HOME'] = Join-Path $script:ChildHome '.config'
            $Start.Environment['RDA_AZPS_STANDINS'] = Join-Path $script:RepoRoot 'Tests/Helpers/AzPsStandIns.ps1'
            $Start.Environment['RDA_TEST_GRAPH_ANSWERS'] = $GraphAnswers
            $Start.Environment['RDA_TEST_ACCESS'] = $Access
            $Start.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
            $Start.RedirectStandardOutput = $true
            $Start.RedirectStandardError = $true
            $Start.UseShellExecute = $false
            $Child = [System.Diagnostics.Process]::Start($Start)
            $StdOut = $Child.StandardOutput.ReadToEndAsync()
            $StdErr = $Child.StandardError.ReadToEndAsync()
            $Ended = $Child.WaitForExit(120000)
            if (-not $Ended)
            {
                $Child.Kill($true)
                $Child.WaitForExit()
            }
            [pscustomobject]@{
                Ended    = $Ended
                ExitCode = $Child.ExitCode
                # Colour codes out, so a failure message stays readable text.
                Text     = ($StdOut.GetAwaiter().GetResult() + $StdErr.GetAwaiter().GetResult()) -replace "\x1b\[[0-9;]*[A-Za-z]", ''
                Zip      = @(Get-ChildItem -Path $Out -Filter 'ResourcesReport_*.zip' -File -ErrorAction SilentlyContinue)
            }
        }
    }

    It 'ends its own pwsh process with exit 1 when its resource discovery fails' {
        $Run = & $script:StartDirectRun -Name 'out-discovery-fails'
        $Run.Text | Should -Match 'STAND-IN: a call is stuck'
        $Run.Text | Should -Match 'Resource discovery failed'
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 1
        $Run.Text | Should -Match 'ending this process directly'
    }

    It 'ends its own pwsh process with exit 1 when its up-front access check stops it' {
        $Run = & $script:StartDirectRun -Name 'out-access-denied' -GraphAnswers '1' -Access 'denied'
        $Run.Text | Should -Match 'STAND-IN: a call is stuck'
        $Run.Zip.Count | Should -Be 0
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 1
        $Run.Text | Should -Match 'ending this process directly'
    }

    It 'ends its own pwsh process with exit 1 when its up-front consumption check stops it' {
        $Run = & $script:StartDirectRun -Name 'out-consumption-check' -GraphAnswers '1' -Access 'permissions-only' -WithConsumption
        $Run.Text | Should -Match 'STAND-IN: a call is stuck'
        $Run.Zip.Count | Should -Be 0
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 1
        $Run.Text | Should -Match 'ending this process directly'
    }

    It 'ends its own pwsh process with its exit code once it has written its report' {
        $Run = & $script:StartDirectRun -Name 'out-report' -ExtraArguments @('-Service', 'StandInWorking') -GraphAnswers '1'
        $Run.Text | Should -Match 'STAND-IN: a call is stuck'
        $Run.Zip.Count | Should -Be 1
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 0
        $Run.Text | Should -Match 'ending this process directly'
    }
}
