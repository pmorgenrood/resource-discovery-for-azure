# Requires -Modules Pester
# =============================================================================
# PreCollectionNetwork.Tests.ps1
#
# Network loss in the calls that run outside the shared Graph, usage-page and
# VM-size paths: the up-front role and usage checks (Invoke-ConsumptionCallWithRetry),
# the metrics data plane token (Get-RdaMetricsToken in Extension/Metrics.ps1)
# and the Fabric REST calls (Services/Analytics/FabricCapacities.ps1).
#
# WHY THIS TEST EXISTS
# --------------------
# The failure shapes before collection: up-front checks that end the run on a
# short DNS or VPN drop because they have only their 2/4/8-second retries; a
# token call on a dead connection with no time limit; checks that still send
# their calls after the network wait gave up; and a Fabric call that fails for
# network loss giving an ApiUnavailable row in a subscription counted complete.
# These tests prove:
#   - an up-front check that fails for network loss waits for Azure
#     (Wait-RdaNetworkRecovery) and makes the same call again, using no attempt;
#     once the wait gives up, it fails at once without its retries, and once the
#     network is marked down it sends nothing;
#   - the metrics token goes through Invoke-RdaBoundedCommand;
#   - a Fabric call waits the same way, and a call that only ran out of its own
#     time limit waits once; when the wait gives up, the network is marked down,
#     so the subscription's report is incomplete
#     (Get-NetworkStopIncompleteReason) and is collected again.
#
# The seam: the network wait's own health check (Test-RdaAzureEndpoint) and
# Start-Sleep are mocked, so the real Wait-RdaNetworkRecovery runs at once.
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/PreCollectionNetwork.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
    # A stand-in on a host without Az.Accounts, so the cases below can mock the command. Only when this file
    # made it ($script:MadeRestStandIn) is it taken away in AfterAll, so the test files that follow in the
    # session find what was there at the start.
    $script:MadeRestStandIn = $false
    if (-not (Get-Command -Name Invoke-AzRestMethod -ErrorAction SilentlyContinue))
    {
        function global:Invoke-AzRestMethod { param($Uri, $ResourceId, $Path, $Method) }
        $script:MadeRestStandIn = $true
    }
    function script:New-DnsFailure
    {
        [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
    }
    $script:SubId = '00000000-1111-2222-3333-444444444444'
    $script:Collector = Join-Path $script:RepoRoot 'Services/Analytics/FabricCapacities.ps1'
    $script:Capacity = [pscustomobject]@{
        id             = "/subscriptions/$script:SubId/resourceGroups/rg-data-dev/providers/Microsoft.Fabric/capacities/capdatadev01"
        NAME           = 'capdatadev01'
        TYPE           = 'microsoft.fabric/capacities'
        LOCATION       = 'northeurope'
        RESOURCEGROUP  = 'rg-data-dev'
        subscriptionId = $script:SubId
        SKU            = [pscustomobject]@{ name = 'F64'; tier = 'Fabric' }
        PROPERTIES     = [pscustomobject]@{ state = 'Active' }
    }
}

AfterAll {
    $Global:RdaNetworkDown = $false
    Remove-Variable -Name RdaTestFabricDown, RdaTestFabricCalls -Scope Global -ErrorAction SilentlyContinue
    if ($script:MadeRestStandIn) { Remove-Item -Path 'Function:\Invoke-AzRestMethod' -ErrorAction SilentlyContinue }
}

Describe 'An up-front check that fails for network loss' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        Mock Start-Sleep { }
        Mock Write-Log { }
        $script:Calls = 0
    }

    It 'waits for Azure and makes the same call again, using no attempt' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 200; Failure = $null } }
        $Result = Invoke-ConsumptionCallWithRetry -Argument 'x' -Operation { param($A) $script:Calls++; if ($script:Calls -eq 1) { throw (New-DnsFailure) }; 'value-' + $A }
        $Result.Error | Should -BeNullOrEmpty
        $Result.Value | Should -Be 'value-x'
        $Result.Attempts | Should -Be 1
        $script:Calls | Should -Be 2
        # The network wait's first check (15 s), not the retry backoff (2 s).
        Should -Invoke Start-Sleep -Times 0 -Exactly -ParameterFilter { $Seconds -eq 2 }
        Should -Invoke Test-RdaAzureEndpoint -Times 1 -Exactly
    }

    It 'fails at once, without its retries, once the wait gives up' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        $Result = Invoke-ConsumptionCallWithRetry -Argument 'x' -Operation { param($A) $script:Calls++; throw (New-DnsFailure) }
        $Result.Error | Should -Not -BeNullOrEmpty
        $Result.Attempts | Should -Be 1
        $script:Calls | Should -Be 1
        $Global:RdaNetworkDown | Should -BeTrue
    }

    It 'waits at most 5 times while each wait ends well and the call keeps failing for network loss, then ends on its retries' {
        # Past 20 waits the wait gives up, so a check with no cap still ends here.
        $Global:RdaTestWaits = 0
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
        $Result = Invoke-ConsumptionCallWithRetry -Argument 'x' -Operation { param($A) $script:Calls++; throw (New-DnsFailure) }
        $Result.Error | Should -Not -BeNullOrEmpty
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        # 5 made again after a wait, then 1 + 3 retries.
        $script:Calls | Should -Be 9
    }

    It 'sends nothing once the network is marked down' {
        $Global:RdaNetworkDown = $true
        $Result = Invoke-ConsumptionCallWithRetry -Argument 'x' -Operation { param($A) $script:Calls++; 'value-' + $A }
        $script:Calls | Should -Be 0
        $Result.Attempts | Should -Be 0
        $Result.Value | Should -BeNullOrEmpty
        $Result.Error.Message | Should -BeExactly 'Not sent: Azure could not be reached for the whole network wait earlier in this run.'
    }

    It 'keeps its retries for a failure that is not network loss' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 200; Failure = $null } }
        $Result = Invoke-ConsumptionCallWithRetry -Argument 'x' -Operation { param($A) $script:Calls++; throw 'stand-in: the service is busy' }
        $Result.Attempts | Should -Be 4
        Should -Invoke Test-RdaAzureEndpoint -Times 0 -Exactly
    }
}

Describe 'Up-front role checks in parallel runspaces when the network wait gives up' {

    BeforeAll {
        # The checks run in ForEach-Object -Parallel runspaces, which Pester mocks do
        # not reach: Az.Accounts is a stand-in module first on PSModulePath. Every REST
        # call lets the network wait give up at once (a 1 s budget: no health check,
        # no sleep, no request) and then fails as DNS does.
        $Mods = Join-Path $TestDrive 'upfront-modules'
        $Dir = Join-Path $Mods 'Az.Accounts/99.0.0'
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir 'Az.Accounts.psm1') -Encoding utf8 -Value @'
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Payload, $Uri)
    # Each call it is sent, one line in RDA_TEST_CALLS when a case sets it.
    if ($env:RDA_TEST_CALLS) { Add-Content -LiteralPath $env:RDA_TEST_CALLS -Value ([string]$Path) }
    $null = Wait-RdaNetworkRecovery -Activity 'a stand-in role check' -BudgetSeconds 1
    throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
}
function Get-AzAccessToken
{
    [CmdletBinding()] param($ResourceUrl, $TenantId, [switch]$AsSecureString)
    [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig'); ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1) }
}
function Get-AzContext { [CmdletBinding()] param() $null }
'@
        Set-Content -LiteralPath (Join-Path $Dir 'Az.Accounts.psd1') -Encoding utf8 -Value "@{ ModuleVersion = '99.0.0'; RootModule = 'Az.Accounts.psm1'; FunctionsToExport = '*' }"
        $script:SavedModulePath = $env:PSModulePath
        $env:PSModulePath = $Mods + [System.IO.Path]::PathSeparator + $env:PSModulePath
        # The file's own main-thread stand-in would hide the module's, and a real
        # Az.Accounts loaded in this session would answer the main thread's token call.
        # A function of that name that was in the session before this file (not the file's own stand-in) is
        # kept here and put back in AfterAll.
        $script:RestBefore = if (-not $script:MadeRestStandIn) { Get-Item -Path 'Function:\Invoke-AzRestMethod' -ErrorAction SilentlyContinue } else { $null }
        Remove-Item -Path 'Function:\Invoke-AzRestMethod' -ErrorAction SilentlyContinue
        Remove-Module -Name Az.Accounts -Force -ErrorAction SilentlyContinue
        Import-Module (Join-Path $Dir 'Az.Accounts.psd1') -Force -Global
    }

    AfterAll {
        $env:PSModulePath = $script:SavedModulePath
        Remove-Module -Name Az.Accounts -Force -ErrorAction SilentlyContinue
        $Global:RdaDirectRun = $false
        $Global:RdaNetworkDown = $false
        # Back for the cases below, which mock it: the function that was there before, else the file's own stand-in.
        if ($null -ne $script:RestBefore) { Set-Item -Path 'Function:\global:Invoke-AzRestMethod' -Value $script:RestBefore.ScriptBlock }
        elseif (-not (Get-Command -Name Invoke-AzRestMethod -ErrorAction SilentlyContinue))
        {
            function global:Invoke-AzRestMethod { param($Uri, $ResourceId, $Path, $Method) }
            $script:MadeRestStandIn = $true
        }
    }

    It 'gives a direct run its own advice in every runspace, and marks the caller''s network down' {
        $Global:RdaNetworkDown = $false
        $Global:RdaDirectRun = $true
        $Subs = @(1..3 | ForEach-Object { [pscustomobject]@{ Id = ('aaaaaaaa-0000-0000-0000-00000000000{0}' -f [string]($_)); Name = ('Sub {0}' -f [string]($_)) } })
        $Out = @(Test-SubscriptionRoleAccessAll -Subscriptions $Subs -ThrottleLimit 2 6>&1)
        $Lines = @($Out | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        $Records = @($Out | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
        $Why = [string[]]$Lines -join "`n"
        @($Lines | Where-Object { ([string]$_).Contains('-Resume', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0 -Because $Why
        @($Lines | Where-Object { ([string]$_).Contains('run the same ResourceInventory.ps1 command again', [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -BeGreaterThan 0 -Because $Why
        Test-RdaNetworkDown | Should -BeTrue
        $Records | Should -HaveCount 3
    }

    It 'waits for the network only in the first check of each runspace once one wait gave up (six subscriptions, two at a time)' {
        # A reused runspace starts each item from the shared mark: without it, every later
        # subscription would wait out its own network wait again.
        $Global:RdaNetworkDown = $false
        $Global:RdaDirectRun = $true
        $Subs = @(1..6 | ForEach-Object { [pscustomobject]@{ Id = ('aaaaaaaa-0000-0000-0000-00000000000' + [string]$_); Name = ('Sub ' + [string]$_) } })
        $Out = @(Test-SubscriptionRoleAccessAll -Subscriptions $Subs -ThrottleLimit 2 6>&1)
        $Lines = @($Out | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        $Why = [string[]]$Lines -join "`n"
        $Waits = @($Lines | Where-Object { ([string]$_).Contains('Azure could not be reached during a stand-in role check; pausing', [System.StringComparison]::Ordinal) })
        $Waits.Count | Should -BeGreaterThan 0 -Because $Why
        $Waits.Count | Should -BeLessOrEqual 2 -Because $Why
        @($Out | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }) | Should -HaveCount 6
        Test-RdaNetworkDown | Should -BeTrue
    }

    It 'waits for the network in no runspace and sends no call when the run was marked down before the checks' {
        $Global:RdaNetworkDown = $true
        $Global:RdaDirectRun = $true
        $Subs = @(1..3 | ForEach-Object { [pscustomobject]@{ Id = ('aaaaaaaa-0000-0000-0000-00000000000' + [string]$_); Name = ('Sub ' + [string]$_) } })
        $env:RDA_TEST_CALLS = Join-Path $TestDrive 'upfront-calls.txt'
        try { $Out = @(Test-SubscriptionRoleAccessAll -Subscriptions $Subs -ThrottleLimit 2 6>&1) }
        finally { $CallsFile = $env:RDA_TEST_CALLS; $env:RDA_TEST_CALLS = $null }
        @(Get-Content -LiteralPath $CallsFile -ErrorAction SilentlyContinue | Where-Object { $_ }) | Should -HaveCount 0
        $Lines = @($Out | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
        $Why = [string[]]$Lines -join "`n"
        @($Lines | Where-Object { ([string]$_).Contains('Azure could not be reached during', [System.StringComparison]::Ordinal) }) | Should -HaveCount 0 -Because $Why
        @($Out | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }) | Should -HaveCount 3
    }

    It 'tells a run that the up-front checks stopped it, with no -Resume for a direct run' {
        $Global:RdaDirectRun = $true
        Get-RdaUpFrontNetworkStopLine | Should -Be 'Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything (exit 1). Once Azure can be reached, run the same ResourceInventory.ps1 command again.'
        $Global:RdaDirectRun = $false
        Get-RdaUpFrontNetworkStopLine | Should -Be 'Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything (exit 1). Once Azure can be reached, run the same command again.'
    }
}

Describe 'The metrics data plane token' {

    It 'is asked for through Invoke-RdaBoundedCommand, with a time limit' {
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Metrics.ps1')
        Mock Invoke-RdaBoundedCommand { [pscustomobject]@{ Token = 't'; ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1) } }
        $Token = Get-RdaMetricsToken -TokenArgs @{ ResourceUrl = 'https://metrics.monitor.azure.com' }
        $Token.Token | Should -Be 't'
        Should -Invoke Invoke-RdaBoundedCommand -Times 1 -Exactly -ParameterFilter { $CommandName -eq 'Get-AzAccessToken' -and $TimeoutSeconds -gt 0 -and $Parameters['ResourceUrl'] -eq 'https://metrics.monitor.azure.com' }
        # Every token call of the phase goes through it.
        $Src = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Extension/Metrics.ps1') -Raw
        # Only the helper's own line for a caller without Invoke-RdaBoundedCommand.
        ([regex]::Matches($Src, '(?m)^[^#\r\n]*\bGet-AzAccessToken\s+@')).Count | Should -Be 1
        ([regex]::Matches($Src, 'Get-RdaMetricsToken -TokenArgs')).Count | Should -Be 3
    }
}

Describe 'A Fabric call that fails for network loss' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        $Global:RdaTestFabricCalls = [System.Collections.Generic.List[string]]::new()
        Mock Start-Sleep { }
        Mock Write-Log { }
        # The capacity list fails for network loss while RdaTestFabricDown is above 0;
        # it lists the capacity, with one workspace that holds no Airflow job; every
        # other call is a 404.
        Mock Invoke-AzRestMethod {
            $Target = if ($Uri) { [string]$Uri } else { [string]$Path }
            $Global:RdaTestFabricCalls.Add($Target)
            if ($Target -cmatch '/v1/capacities$')
            {
                if ($Global:RdaTestFabricDown -gt 0) { $Global:RdaTestFabricDown--; throw (New-DnsFailure) }
                # RdaTestFabricSlow: the call runs out of the tool's own time limit, every time.
                if ($Global:RdaTestFabricSlow)
                {
                    $Timeout = [System.TimeoutException]::new('Invoke-AzRestMethod did not answer within 120 s')
                    $Timeout.Data['RdaBoundedTimeout'] = $true
                    $Timeout.Data['RdaBoundedTimeoutSeconds'] = 120
                    throw $Timeout
                }
                return [pscustomobject]@{ StatusCode = 200; Content = (@{ value = @(@{ id = 'aaaaaaaa-0000-0000-0000-000000000001'; displayName = 'capdatadev01'; sku = 'F64'; region = 'North Europe'; state = 'Active' }) } | ConvertTo-Json -Depth 5 -Compress); Headers = $null }
            }
            if ($Target -match '/v1/workspaces$') { return [pscustomobject]@{ StatusCode = 200; Content = '{"value":[{"id":"bbbbbbbb-0000-0000-0000-000000000001","capacityId":"aaaaaaaa-0000-0000-0000-000000000001"}]}'; Headers = $null } }
            if ($Target -cmatch '/apacheAirflowJobs$') { return [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = $null } }
            [pscustomobject]@{ StatusCode = 404; Content = ''; Headers = $null }
        }
    }

    It 'waits for Azure and asks for the same list again, so the capacity row is read' {
        $Global:RdaTestFabricDown = 1
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 200; Failure = $null } }
        $Row = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Analytics/FabricCapacities.ps1') -Sub @([pscustomobject]@{ id = $script:SubId; Name = 's' }) -Resources @($script:Capacity) -Task 'Processing' -ResourceIdDictionary $null)[0]
        $Row.AirflowStatus | Should -Be 'NoAirflowJobs'
        @($Global:RdaTestFabricCalls | Where-Object { $_ -cmatch '/v1/capacities$' }) | Should -HaveCount 2
        # One check: it asks Azure Resource Manager and then the Fabric host.
        Should -Invoke Test-RdaAzureEndpoint -Times 2 -Exactly
        Should -Invoke Test-RdaAzureEndpoint -Times 1 -Exactly -ParameterFilter { -not $AnyAnswer }
        Should -Invoke Test-RdaAzureEndpoint -Times 1 -Exactly -ParameterFilter { $AnyAnswer -and [string]$Uri -ceq 'https://api.fabric.microsoft.com/' }
        $Global:RdaNetworkDown | Should -BeFalse
    }

    It 'waits at most 5 times while each wait ends well and the list keeps failing for network loss, then gives ApiUnavailable' {
        $Global:RdaTestFabricDown = 99
        # Past 20 waits the wait gives up, so a collector with no cap still ends here.
        $Global:RdaTestWaits = 0
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
        $Row = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Analytics/FabricCapacities.ps1') -Sub @([pscustomobject]@{ id = $script:SubId; Name = 's' }) -Resources @($script:Capacity) -Task 'Processing' -ResourceIdDictionary $null)[0]
        $Row.AirflowStatus | Should -Be 'ApiUnavailable'
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        @($Global:RdaTestFabricCalls | Where-Object { $_ -cmatch '/v1/capacities$' }) | Should -HaveCount 6
        $Global:RdaNetworkDown | Should -BeFalse
    }

    It 'asks once more, after one wait, for a call that only ran out of its own time limit, then gives ApiUnavailable' {
        $Global:RdaTestFabricDown = 0
        $Global:RdaTestFabricSlow = $true
        $Global:RdaTestWaits = 0
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
        try { $Row = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Analytics/FabricCapacities.ps1') -Sub @([pscustomobject]@{ id = $script:SubId; Name = 's' }) -Resources @($script:Capacity) -Task 'Processing' -ResourceIdDictionary $null)[0] }
        finally { $Global:RdaTestFabricSlow = $false }
        $Row.AirflowStatus | Should -Be 'ApiUnavailable'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        @($Global:RdaTestFabricCalls | Where-Object { $_ -cmatch '/v1/capacities$' }) | Should -HaveCount 2
        $Global:RdaNetworkDown | Should -BeFalse
    }

    It 'marks the network down when the wait gives up, so the report is incomplete' {
        $Global:RdaTestFabricDown = 99
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        $Row = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Analytics/FabricCapacities.ps1') -Sub @([pscustomobject]@{ id = $script:SubId; Name = 's' }) -Resources @($script:Capacity) -Task 'Processing' -ResourceIdDictionary $null)[0]
        $Row.AirflowStatus | Should -Be 'ApiUnavailable'
        @($Global:RdaTestFabricCalls | Where-Object { $_ -cmatch '/v1/capacities$' }) | Should -HaveCount 1
        $Global:RdaNetworkDown | Should -BeTrue
        Get-NetworkStopIncompleteReason -IncompleteReason $null -ReportWritten $true | Should -Not -BeNullOrEmpty
    }
}
