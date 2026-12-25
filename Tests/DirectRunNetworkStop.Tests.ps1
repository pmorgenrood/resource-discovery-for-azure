# Requires -Modules Pester
# =============================================================================
# DirectRunNetworkStop.Tests.ps1
#
# How a direct ResourceInventory.ps1 run stops once Azure cannot be reached.
#
# WHY THIS TEST EXISTS
# --------------------
# The failure shapes this file guards in a direct ResourceInventory.ps1 run:
#   - once the network wait has given up, each later subscription still has its
#     context switched and a usage page asked for, each waiting out its 180 s
#     limit on a silent link (about five hours over 100 subscriptions);
#   - a plain `exit` while a given-up Azure call still waits, so the process
#     never ends;
#   - a -RunAllSubs run whose subscription list could not be read, or does not
#     hold its subscription, which reads no usage and records no gap;
#   - a sign-in or reconnect started after the network wait gave up, which has
#     no time limit of its own.
# These tests prove that no later subscription sends a call once the network is
# marked down and each is recorded as incomplete; that a -RunAllSubs run records
# its subscription's consumption as not collected, with the reason, whenever the
# list does not hold it; that no sign-in or reconnect starts after the network
# wait gave up; and that the real script, started as `pwsh -File` with a call
# still stuck, ends its own process on each of its exits.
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
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')
    function Get-UsageAggregates { param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken) }
    function Set-AzContext { param($Subscription, $Context, $Scope) }
    function Get-AzContext { param() }
    function Test-DataPlaneAuthReady { param($Phase) $true }
    # Nothing is masked here (Functions/MaskedScreen.Functions.ps1 is not loaded).
    function Add-RdaMaskedTenant { }
    function Add-RdaMaskedSubscription { }
    function Write-RdaTypedTokenLine { }

    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
    foreach ($Name in @('GetResorceConsumption', 'Get-ReportFolderName', 'LoginSession'))
    {
        $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $true))
        if ($Fn.Count -ne 1) { throw ('{0} was not found in ResourceInventory.ps1.' -f [string]($Name)) }
        . ([scriptblock]::Create($Fn[0].Extent.Text))
    }
}

Describe 'The consumption phase of a direct run over every subscription after network loss' {

    BeforeEach {
        $script:SavedGlobals = @{}
        foreach ($Name in @('Subscriptions', 'ConsumptionFileCsv', 'ConsumptionRecordCount', 'ConsumptionFailedSubs', 'RdaNetworkDown', 'RdaTestWaitsEndingWell'))
        {
            $Saved = Get-Variable -Scope Global | Where-Object { $_.Name -eq $Name }
            $script:SavedGlobals[$Name] = if ($null -ne $Saved) { $Saved.Value } else { $null }
        }
        $Global:Subscriptions = @(
            [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }
            [pscustomobject]@{ Id = 'sub-b'; Name = 'Bravo' }
            [pscustomobject]@{ Id = 'sub-c'; Name = 'Charlie' }
        )
        $Global:ConsumptionFileCsv = Join-Path $TestDrive ('consumption-{0}.csv' -f [string]([guid]::NewGuid().ToString('N').Substring(0, 8)))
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
        # No Marketplace usage: these cases are about the usage pages
        # (MarketplaceRead.Tests.ps1 covers the Marketplace read).
        Mock Get-MarketplaceConsumptionRows { , [System.Collections.Generic.List[object]]::new() }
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
        # The last reported day on its own, then the first usage page.
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        @($Gaps | ForEach-Object { $_.Id }) | Should -Be @('sub-a', 'sub-b', 'sub-c')
        @($Gaps | Where-Object { $_.Complete -ne $false }).Count | Should -Be 0
        @(Get-ConsumptionIncompleteEntries -Entries $Gaps).Count | Should -Be 3
        @($Gaps | Where-Object { $_.Id -ne 'sub-a' } | ForEach-Object { $_.Message }) | Should -MatchExactly 'Azure could not be reached for the whole network wait'
    }

    It 'reads no usage page in another subscription''s context when the context moves after the switch, and records the subscription incomplete' {
        # Only Bravo. The switch lands on Bravo; after Bravo's first page the context
        # reads Alpha, as a switch given up earlier and still running would leave it.
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-b'; Name = 'Bravo' })
        $script:Moved = $false
        $script:PagesAsked = 0
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $(if ($script:Moved) { 'sub-a' } else { 'sub-b' }) } } }
        Mock Get-UsageAggregates {
            $script:PagesAsked++
            $script:Moved = $true
            [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = 'next-page' }
        }
        GetResorceConsumption
        $script:PagesAsked | Should -Be 1
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        @($Gaps | ForEach-Object { $_.Id }) | Should -Be @('sub-b')
        $Gaps[0].Complete | Should -BeFalse
        $Gaps[0].Message | Should -MatchExactly 'the\ Azure\ context\ is\ on\ subscription\ sub\-a,\ not\ this\ one'
    }

    It 'waits at most 5 times for one usage page while each wait ends well, then ends on its retries (9 requests of that page)' {
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        # Past 20 waits the wait gives up, so a page with no cap still ends here.
        $Global:RdaTestWaits = 0
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
        Mock Set-AzContext { $script:LastContext = $Subscription; [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        GetResorceConsumption
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly -ParameterFilter { $Activity -ceq 'consumption page 1 of Alpha' }
        # 5 asked again after a wait, then 1 + 3 retries.
        Should -Invoke Get-UsageAggregates -Times 9 -Exactly -ParameterFilter { $ReportedStartTime -eq $script:ConsumptionWindow.Start }
        # The last reported day, asked for on its own before that page: one wait, and asked for again once.
        Should -Invoke Wait-RdaNetworkRecovery -Times 6 -Exactly
        Should -Invoke Get-UsageAggregates -Times 11 -Exactly
        $Global:RdaNetworkDown | Should -BeFalse
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-a' -and $_.Complete -eq $false }).Count | Should -Be 1
    }

    It 'waits at most 5 times for the switch to a subscription while each wait ends well, then records it skipped (6 switches)' {
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        $Global:RdaTestWaits = 0
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
        Mock Set-AzContext { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        GetResorceConsumption
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        Should -Invoke Set-AzContext -Times 6 -Exactly
        Should -Invoke Get-UsageAggregates -Times 0 -Exactly
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-a' -and $_.Complete -eq $false }).Count | Should -Be 1
    }

    It 'switches once more, after one wait, when the switch only ran out of its own time limit, then records it skipped (2 switches)' {
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        $Global:RdaTestWaits = 0
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
        Mock Set-AzContext {
            $Timeout = [System.TimeoutException]::new('Set-AzContext did not answer within 120 s')
            $Timeout.Data['RdaBoundedTimeout'] = $true
            $Timeout.Data['RdaBoundedTimeoutSeconds'] = 120
            throw $Timeout
        }
        GetResorceConsumption
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Set-AzContext -Times 2 -Exactly
        Should -Invoke Get-UsageAggregates -Times 0 -Exactly
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-a' -and $_.Complete -eq $false }).Count | Should -Be 1
    }

    It 'names the network, not access, when the switch to a subscription failed because <Case>' -ForEach @(
        @{ Case = 'its name could not be looked up after each of the 5 waits'; Waits = 20; Throw = 'dns' }
        @{ Case = 'the network wait gave up'; Waits = 0; Throw = 'dns' }
        @{ Case = 'it only ran out of its own time limit, twice'; Waits = 20; Throw = 'timeout' }
    ) {
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        $Global:RdaTestWaits = 0
        $Global:RdaTestWaitsEndingWell = $Waits
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; if ($Global:RdaTestWaits -gt $Global:RdaTestWaitsEndingWell) { $Global:RdaNetworkDown = $true; return $false }; $true }
        $script:SwitchThrows = $Throw
        Mock Set-AzContext {
            if ($script:SwitchThrows -eq 'timeout')
            {
                $Timeout = [System.TimeoutException]::new('Set-AzContext did not answer within 120 s')
                $Timeout.Data['RdaBoundedTimeout'] = $true
                $Timeout.Data['RdaBoundedTimeoutSeconds'] = 120
                throw $Timeout
            }
            throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
        }
        GetResorceConsumption
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-a' })
        $Gaps | Should -HaveCount 1
        $Gaps[0].Message | Should -BeLike 'Consumption SKIPPED: could not switch the Azure context to this subscription (*). The cause is the network (Azure could not be reached, or did not answer in time), not missing access. Skipped to avoid*'
        $Gaps[0].Message | Should -Not -BeLike '*lacks access*'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Error' -and ([string]$Message).StartsWith('Consumption: Alpha - Consumption SKIPPED: ', [System.StringComparison]::Ordinal) -and ([string]$Message).Contains('The cause is the network', [System.StringComparison]::Ordinal) }
    }

    It 'names access when <Case>' -ForEach @(
        @{ Case = 'Azure refuses the switch'; Refuse = $true }
        @{ Case = 'the context does not match the subscription after the switch'; Refuse = $false }
    ) {
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        $script:Refuse = $Refuse
        Mock Set-AzContext {
            if ($script:Refuse) { throw [System.InvalidOperationException]::new('stand-in: The client does not have authorization to perform this action.') }
            [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-other' } }
        }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-other' } } }
        Mock Wait-RdaNetworkRecovery { $true }
        GetResorceConsumption
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ -and $_.Id -eq 'sub-a' })
        $Gaps | Should -HaveCount 1
        $Gaps[0].Message | Should -BeLike 'Consumption SKIPPED: could not switch the Azure context to this subscription (*). The signed-in identity likely lacks access to it. Skipped to avoid*'
        $Gaps[0].Message | Should -Not -BeLike '*network*'
    }

    It 'sends no call at all when the network was marked down before the phase' {
        $Global:RdaNetworkDown = $true
        GetResorceConsumption
        Should -Invoke Set-AzContext -Times 0 -Exactly
        Should -Invoke Get-UsageAggregates -Times 0 -Exactly
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 3
    }
}

Describe 'A -RunAllSubs run whose subscription list does not hold its subscription' {

    BeforeEach {
        $script:SavedGlobals = @{}
        foreach ($Name in @('Subscriptions', 'ConsumptionFileCsv', 'ConsumptionRecordCount', 'ConsumptionFailedSubs', 'RdaNetworkDown', 'RdaTenantSubscriptionCache', 'RdaSessionInitialized'))
        {
            $Saved = Get-Variable -Scope Global | Where-Object { $_.Name -eq $Name }
            $script:SavedGlobals[$Name] = if ($null -ne $Saved) { $Saved.Value } else { $null }
        }
        $Global:ConsumptionFileCsv = Join-Path $TestDrive ('consumption-{0}.csv' -f [string]([guid]::NewGuid().ToString('N').Substring(0, 8)))
        $Global:ConsumptionRecordCount = $null
        $Global:ConsumptionFailedSubs = $null
        $Global:RdaNetworkDown = $false
        $Global:RdaTenantSubscriptionCache = $null
        $Global:RdaSessionInitialized = $true
        $script:RunAllSubs = [switch]$true
        $script:TenantID = 'tenant-a'
        $script:ResourceGroup = $null
        $script:ConsumptionWindow = Get-ConsumptionWindow -Now ([datetime]'2026-10-27T10:00:00')
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'user' }; Tenant = [pscustomobject]@{ Id = 'tenant-a' }; Subscription = [pscustomobject]@{ Id = 'sub-x' } } }
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null } }
        # No Marketplace usage (MarketplaceRead.Tests.ps1 covers the Marketplace read).
        Mock Get-MarketplaceConsumptionRows { , [System.Collections.Generic.List[object]]::new() }
        # The list times out, as a bounded Get-AzSubscription given up on its limit does.
        Mock Get-RdaTenantSubscriptions { if ($null -ne $Problems) { $Problems.Add('Get-AzSubscription did not answer within 120 s') }; @() }
    }

    AfterEach {
        foreach ($Name in $script:SavedGlobals.Keys) { Set-Variable -Name $Name -Scope Global -Value $script:SavedGlobals[$Name] }
        Remove-Variable -Name SubscriptionID, ResourceGroup, ConsumptionWindow, RunAllSubs, TenantID, RdaSubscriptionListProblem -Scope Script -ErrorAction SilentlyContinue
    }

    It 'records each subscription''s consumption as not collected with the list error, and lists again for each, in one process (<Case>)' -ForEach @(
        @{ Case = 'the list timed out'; Down = $false; Reason = 'the subscription list could not be read: Get-AzSubscription did not answer within 120 s' }
        @{ Case = 'the network wait gave up'; Down = $true; Reason = 'Azure could not be reached for the whole network wait earlier in this run' }
    ) {
        foreach ($Sub in 'sub-x', 'sub-y')
        {
            $script:SubscriptionID = $Sub
            if ($Down) { $Global:RdaNetworkDown = $true }
            LoginSession
            GetResorceConsumption
        }
        Should -Invoke Get-RdaTenantSubscriptions -Times 2 -Exactly
        $Global:RdaTenantSubscriptionCache | Should -BeNullOrEmpty
        Should -Invoke Get-UsageAggregates -Times 0 -Exactly
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        @($Gaps | ForEach-Object { $_.Id }) | Should -Be @('sub-x', 'sub-y')
        @($Gaps | Where-Object { $_.Complete -ne $false }) | Should -HaveCount 0
        @(Get-ConsumptionIncompleteEntries -Entries $Gaps) | Should -HaveCount 2
        foreach ($Gap in $Gaps) { $Gap.Message.Contains($Reason, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Gap.Message }
    }

    It 'lists again for each subscription when the list went on past an error, so a partial list is not kept' {
        Mock Get-RdaTenantSubscriptions { if ($null -ne $Problems) { $Problems.Add('stand-in: one page of the list failed') }; @([pscustomobject]@{ id = 'sub-other'; name = 'Other'; tenantId = 'tenant-a'; homeTenantId = 'tenant-a'; state = 'Enabled' }) }
        foreach ($Sub in 'sub-x', 'sub-y')
        {
            $script:SubscriptionID = $Sub
            LoginSession
            GetResorceConsumption
        }
        Should -Invoke Get-RdaTenantSubscriptions -Times 2 -Exactly
        $Global:RdaTenantSubscriptionCache | Should -BeNullOrEmpty
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        @($Gaps | ForEach-Object { $_.Id }) | Should -Be @('sub-x', 'sub-y')
        foreach ($Gap in $Gaps) { $Gap.Message.Contains('the subscription list could not be read: stand-in: one page of the list failed', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Gap.Message }
    }

    It 'records it not collected when the list was read but does not hold it' {
        Mock Get-RdaTenantSubscriptions { @([pscustomobject]@{ id = 'sub-other'; name = 'Other'; tenantId = 'tenant-a'; homeTenantId = 'tenant-a'; state = 'Enabled' }) }
        $script:SubscriptionID = 'sub-x'
        LoginSession
        GetResorceConsumption
        $Gaps = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        @($Gaps | ForEach-Object { $_.Id }) | Should -Be @('sub-x')
        $Gaps[0].Message | Should -BeExactly 'Consumption not collected: the subscription list of the tenant does not hold this subscription, so no usage page was asked for.'
        Should -Invoke Get-UsageAggregates -Times 0 -Exactly
    }

    It 'reads the usage when the list holds it' {
        Mock Get-RdaTenantSubscriptions { @([pscustomobject]@{ id = 'sub-x'; name = 'X'; tenantId = 'tenant-a'; homeTenantId = 'tenant-a'; state = 'Enabled' }) }
        $script:SubscriptionID = 'sub-x'
        LoginSession
        GetResorceConsumption
        # The last reported day on its own, then the window.
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }) | Should -HaveCount 0
        $Global:RdaTenantSubscriptionCache.Tenant | Should -Be 'tenant-a'
    }
}

Describe 'The sign-in checks of a direct run once the network wait has given up' {

    BeforeAll {
        foreach ($Name in @('Test-DataPlaneAuthReady', 'Invoke-AzPsSignIn'))
        {
            $SignInFn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $true))
            if ($SignInFn.Count -ne 1) { throw ('{0} was not found in ResourceInventory.ps1.' -f [string]($Name)) }
            . ([scriptblock]::Create($SignInFn[0].Extent.Text))
        }
        function Connect-AzAccount { [CmdletBinding()] param([switch]$ServicePrincipal, [pscredential]$Credential, $Tenant, $Scope, [switch]$Identity, [switch]$UseDeviceAuthentication) }
        function Get-AzContext { [CmdletBinding()] param() }
    }

    BeforeEach {
        $Global:RdaNetworkDown = $false
        Mock Write-Log { }
        Mock Connect-AzAccount { }
        Mock Test-RdaInteractiveSession { $true }
        Mock Exit-RdaProcess { throw ('exit ' + [string]$Code) }
        Mock Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'user' }; Tenant = [pscustomobject]@{ Id = 'tenant-a' } } }
        # The token check whose network wait gives up: the wait leaves the mark.
        Mock Invoke-RdaBoundedAzCall { $Global:RdaNetworkDown = $true; throw [System.Net.Http.HttpRequestException]::new('No such host is known. (login.microsoftonline.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        Mock Test-AzPsTokenSilent { $false }
        $script:RunAllSubs = [switch]$false
        $script:TenantID = 'tenant-a'
        $script:RdaReconnectTried = $false
        $script:RdaUserSignInMade = $false
    }

    AfterEach {
        $Global:RdaNetworkDown = $false
        Remove-Variable -Name RunAllSubs, TenantID, RdaReconnectTried, RdaUserSignInMade -Scope Script -ErrorAction SilentlyContinue
    }

    It 'makes no reconnect before a phase, and lets the phase record its own network stop' {
        Test-DataPlaneAuthReady -Phase 'Consumption' | Should -BeTrue
        Should -Invoke Connect-AzAccount -Times 0 -Exactly
        Should -Invoke Test-AzPsTokenSilent -Times 0 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).StartsWith('Consumption: Azure could not be reached for the whole network wait earlier in this run; no token check or reconnect is made.', [System.StringComparison]::Ordinal) }
    }

    It 'makes no token check and no reconnect when the network was marked down before the phase' {
        $Global:RdaNetworkDown = $true
        Test-DataPlaneAuthReady -Phase 'Metrics' | Should -BeTrue
        Should -Invoke Invoke-RdaBoundedAzCall -Times 0 -Exactly
        Should -Invoke Connect-AzAccount -Times 0 -Exactly
    }

    It 'starts no sign-in, and stops with exit 1 and the network line' {
        $Global:RdaNetworkDown = $true
        $Global:RdaDirectRun = $true
        try { ({ Invoke-AzPsSignIn -SignInArgs @{ Tenant = 'tenant-a' } -What 'sign-in' -Advice 'a' } | Should -Throw -PassThru).Exception.Message | Should -BeExactly 'exit 1' }
        finally { $Global:RdaDirectRun = $false }
        Should -Invoke Connect-AzAccount -Times 0 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).StartsWith('Azure could not be reached for the whole network wait during the up-front checks', [System.StringComparison]::Ordinal) }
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
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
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
'@ | Set-Content -LiteralPath (Join-Path $StandInServices 'StandInWorking.ps1') -Encoding utf8
        # The same row, from a collector whose network wait gave up, as the Fabric
        # collector's does: Wait-RdaNetworkRecovery marks the network down
        # ($Global:RdaNetworkDown) and the collector returns its rows with no gap of
        # its own recorded (-Service StandInNetworkStop).
        @'
param($Sub, $Resources, $Task, $ResourceIdDictionary)
if ($Task -eq 'Processing')
{
    $Global:RdaNetworkDown = $true
    foreach ($1 in $Resources)
    {
        @{ 'ID' = $1.id; 'Subscription' = 'Demo Subscription'; 'ResourceGroup' = $1.resourcegroup; 'Name' = $1.name; 'Location' = $1.location }
    }
}
'@ | Set-Content -LiteralPath (Join-Path $StandInServices 'StandInNetworkStop.ps1') -Encoding utf8
        # The same row, from a collector after which the output folder is read-only
        # (RDA_TEST_OUT), so the report and its zip cannot be written
        # (-Service StandInNoZip).
        @'
param($Sub, $Resources, $Task, $ResourceIdDictionary)
if ($Task -eq 'Processing')
{
    & chmod -R a-w $env:RDA_TEST_OUT
    foreach ($1 in $Resources)
    {
        @{ 'ID' = $1.id; 'Subscription' = 'Demo Subscription'; 'ResourceGroup' = $1.resourcegroup; 'Name' = $1.name; 'Location' = $1.location }
    }
}
'@ | Set-Content -LiteralPath (Join-Path $StandInServices 'StandInNoZip.ps1') -Encoding utf8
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
        # RDA_TEST_TOKEN_QUERY=fail: the -Obfuscate id query for the skipped network
        # types (its query keeps those types: 'where type in~') fails.
        if ($env:RDA_TEST_TOKEN_QUERY -eq 'fail' -and $Joined -match 'where type in~')
        {
            $global:LASTEXITCODE = 1
            return 'stand-in Resource Graph failure'
        }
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
    # RDA_TEST_ACCESS=network-down: the up-front role check meets network loss after
    # the network wait gave up (the mark the wait leaves), as on a link that is gone.
    if ($env:RDA_TEST_ACCESS -eq 'network-down' -and $Target -match '/roleAssignments\?')
    {
        New-StandInStuckCall
        $Global:RdaNetworkDown = $true
        throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
    }
    # RDA_TEST_ACCESS=usage-network-down: the up-front usage check meets network
    # loss after the network wait gave up.
    if ($env:RDA_TEST_ACCESS -eq 'usage-network-down' -and $Target -match '/providers/Microsoft\.Commerce/UsageAggregates\?')
    {
        New-StandInStuckCall
        $Global:RdaNetworkDown = $true
        throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
    }
    if ($Target -match '/providers/Microsoft\.Commerce/UsageAggregates\?') { return (& $Json @{ value = @() }) }
    if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = '/subscriptions/12345678-1234-1234-1234-123456789012/providers/Microsoft.Authorization/roleDefinitions/reader'; scope = '/subscriptions/12345678-1234-1234-1234-123456789012'; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) }) }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}
. $env:RDA_AZPS_STANDINS
'@
        Set-Content -LiteralPath (Join-Path $ProfileDir 'Microsoft.PowerShell_profile.ps1') -Value ([string]$ProfileText) -Encoding utf8

        # Starts the real script as the startup script of a child pwsh (so the run
        # owns its process) and waits at most 120 s for it to end.
        function script:Start-DirectRun
        {
            param([string]$Name, [string[]]$ExtraArguments = @(), [string]$GraphAnswers = '0', [string]$Access = '', [switch]$WithConsumption, [string]$TokenQuery = '')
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
            $Start.Environment['RDA_TEST_TOKEN_QUERY'] = $TokenQuery
            $Start.Environment['RDA_TEST_OUT'] = $Out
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
                Text     = ($StdOut.GetAwaiter().GetResult() + $StdErr.GetAwaiter().GetResult()) -creplace "\x1b\[[0-9;]*[A-Za-z]", ''
                Zip      = @(Get-ChildItem -LiteralPath $Out -Filter 'ResourcesReport_*.zip' -File -ErrorAction SilentlyContinue)
            }
        }
    }

    It 'ends its own pwsh process with exit 1 when its resource discovery fails' {
        $Run = script:Start-DirectRun -Name 'out-discovery-fails'
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        $Run.Text | Should -MatchExactly 'Resource discovery failed'
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 1
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    It 'ends its own pwsh process with exit 1 when its up-front access check stops it' {
        $Run = script:Start-DirectRun -Name 'out-access-denied' -GraphAnswers '1' -Access 'denied'
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        $Run.Zip.Count | Should -Be 0
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 1
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    It 'ends its own pwsh process with exit 1 when its up-front consumption check stops it' {
        $Run = script:Start-DirectRun -Name 'out-consumption-check' -GraphAnswers '1' -Access 'permissions-only' -WithConsumption
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        $Run.Zip.Count | Should -Be 0
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 1
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    It 'ends its own pwsh process with its exit code once it has written its report' {
        $Run = script:Start-DirectRun -Name 'out-report' -ExtraArguments @('-Service', 'StandInWorking') -GraphAnswers '1'
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        $Run.Zip.Count | Should -Be 1
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 0
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    AfterAll {
        # The no-zip case leaves its output folder read-only; TestDrive removes it.
        if (-not $IsWindows) { & chmod -R u+w $script:Work }
    }

    It 'ends its own pwsh process with exit 1 when the -Obfuscate id query of its skipped network types fails' {
        $Run = script:Start-DirectRun -Name 'out-token-query' -ExtraArguments @('-Obfuscate') -GraphAnswers '1' -TokenQuery 'fail'
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        # The id query (its fields only: id, name, resource group, subscription) stops
        # the run as a failed pull does.
        $Run.Text | Should -MatchExactly 'Resource discovery failed'
        $Run.Text | Should -MatchExactly 'where type in~ .*\| project id,name,resourceGroup,subscriptionId \|'
        $Run.Zip.Count | Should -Be 0
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 1 -Because $Run.Text
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    It 'ends its own pwsh process with exit 2 when it could write no report' {
        $Run = script:Start-DirectRun -Name 'out-no-zip' -ExtraArguments @('-Service', 'StandInNoZip') -GraphAnswers '1'
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        $Run.Text | Should -MatchExactly 'No report was written'
        $Run.Zip.Count | Should -Be 0
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be 2 -Because $Run.Text
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    It 'stops with exit 1 and the network wording, not an access verdict, when the network wait gave up during its up-front role check' {
        $Run = script:Start-DirectRun -Name 'out-upfront-network' -GraphAnswers '1' -Access 'network-down'
        $Run.Ended | Should -BeTrue
        $Run.Zip.Count | Should -Be 0
        $Run.Text | Should -MatchExactly 'Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything'
        $Run.Text | Should -Not -Match '-Resume'
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        $Run.ExitCode | Should -Be 1 -Because $Run.Text
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    It 'stops with exit 1 and the network wording, not a usage verdict, when the network wait gave up during its up-front usage check' {
        $Run = script:Start-DirectRun -Name 'out-usage-network' -GraphAnswers '1' -Access 'usage-network-down' -WithConsumption
        $Run.Ended | Should -BeTrue
        $Run.Zip.Count | Should -Be 0
        $Run.Text | Should -MatchExactly 'Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything'
        $Run.Text | Should -MatchExactly 'STAND-IN: a call is stuck'
        $Run.ExitCode | Should -Be 1 -Because $Run.Text
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }

    It 'ends with exit 3, not 0, when a network wait gave up and no phase recorded a gap (-SkipConsumption)' {
        $Run = script:Start-DirectRun -Name 'out-network-stop' -ExtraArguments @('-Service', 'StandInNetworkStop') -GraphAnswers '1'
        $Run.Zip.Count | Should -Be 1
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.Text | Should -MatchExactly 'Azure could not be reached for the whole network wait, so this report is incomplete'
        $Run.ExitCode | Should -Be 3 -Because $Run.Text
    }
}
