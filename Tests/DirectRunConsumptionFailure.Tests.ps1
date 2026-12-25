# End of a direct run whose consumption could not be collected for a subscription
# Run with: Invoke-Pester ./Tests/DirectRunConsumptionFailure.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# A direct ResourceInventory.ps1 run over several subscriptions records a
# subscription whose billing pull failed, and says so in a warning when the
# call fails and in the Diagnostics log. The end of the run said nothing, so a
# report missing that subscription's cost data ended like a complete one.
# Run-AllSubscriptions.ps1 prints a 'Consumption Failures' block at its end;
# a direct run now prints the same block after 'Reporting Time:', ahead of
# 'Reporting Data File:'.
#
# Such a run now ends with the FAILED (consumption) lines and exit 3, as
# Run-AllSubscriptions.ps1 does; a run with no failure still exits 0. So does
# a run whose consumption phase was skipped because the sign-in could not be
# refreshed: it lists every subscription of the run.
#
# The test copies the scripts to a temp folder and runs the REAL
# ResourceInventory.ps1 directly in a child pwsh with HOME pointed at a temp
# folder and offline stand-ins for the Az cmdlets: the up-front role and
# consumption checks pass for both subscriptions, and the first
# subscription's billing call fails on every attempt. The metrics phase is
# skipped (-SkipMetrics); retry waits are skipped by a Start-Sleep stand-in.
# With -RefuseMarketplaceIds the billing calls work and Azure refuses the
# Marketplace usage of those subscriptions (HTTP 403): the run warns at its
# start, goes on, and ends the same way.
# With -CutIds the pull of those subscriptions lacks a row that Azure has of the
# last reported day, and Azure refuses that day when it is asked for again.
# Placeholder ids only; no live Azure.
#
# Not run on Windows, as the other child-process harnesses.

BeforeDiscovery {
    $script:SkipReason = $IsWindows
}

BeforeAll {
    $script:RepoRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' | Resolve-Path | Select-Object -ExpandProperty Path
    $script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('DirectRunConsumptionFailure_' + [guid]::NewGuid().ToString('N'))
    $script:Tree = Join-Path $script:WorkDir 'tree'
    New-Item -ItemType Directory -Path $script:Tree -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -Path (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
    }
    $script:StandIns = Join-Path $PSScriptRoot 'Helpers/AzPsStandIns.ps1'

    $script:Harness = Join-Path $script:WorkDir 'run.ps1'
    @'
param([string]$Tree, [string]$StandIns, [string]$Out, [string]$FailIds = '', [switch]$SignInLapse, [string]$RefuseMarketplaceIds = '', [string]$NotOfferedIds = '', [string]$CutIds = '', [switch]$SkipConsumption, [string]$ResourceGroup = '', [switch]$RunAllSubs)
$PSStyle.OutputRendering = 'PlainText'
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$Tenant = '12345678-1234-1234-1234-123456789012'
$Global:StandInSubs = @(
    [pscustomobject]@{ Id = '12345678-1234-1234-1234-123456789012'; Name = 'Sub A' },
    [pscustomobject]@{ Id = 'placeholder-subscription-b'; Name = 'Sub B' })
$Global:StandInFailIds = @($FailIds -split ',' | Where-Object { $_ })
$Global:StandInCutIds = @($CutIds -split ',' | Where-Object { $_ })
$Global:StandInDayAsked = @()
# -SignInLapse: the token cannot be refreshed when the consumption phase checks
# the sign-in (Test-DataPlaneAuthReady), so the phase is skipped for the sign-in.
$Global:StandInSignInLapse = $SignInLapse.IsPresent
$Global:StandInContextSub = $Global:StandInSubs[0].Id
# The stand-ins below are functions of this runspace, so the up-front checks
# run one subscription at a time here.
$Global:PSDefaultParameterValues['Test-SubscriptionRoleAccessAll:ThrottleLimit'] = 1
$Global:PSDefaultParameterValues['Invoke-ConsumptionDataCheck:ThrottleLimit'] = 1
$Global:PSDefaultParameterValues['Write-MarketplaceRightReport:ThrottleLimit'] = 1
$Global:StandInRefuseMarketplaceIds = @($RefuseMarketplaceIds -split ',' | Where-Object { $_ })
$Global:StandInNotOfferedIds = @($NotOfferedIds -split ',' | Where-Object { $_ })
# What an earlier run in the same window left: this run must not name it.
$Global:MarketplaceNotOfferedSubs = @([pscustomobject]@{ Name = 'Earlier'; Id = 'earlier-run'; Plan = '' })

function global:New-StandInUsageRow
{
    param([string]$Sub)
    $Uri = '/subscriptions/{0}/resourceGroups/rg-demo/providers/Microsoft.Network/publicIPAddresses/pip-demo' -f $Sub
    $Instance = @{ 'Microsoft.Resources' = @{ resourceUri = $Uri; location = 'eastus'; additionalInfo = @{} } } | ConvertTo-Json -Depth 5 -Compress
    [pscustomobject]@{ InstanceData = $Instance; MeterCategory = 'Virtual Network'; MeterId = 'meter-1'; MeterName = 'Static Public IP'; MeterRegion = 'US East'; MeterSubCategory = 'IP Addresses'; Quantity = 24; Unit = '1 Hour'; UsageStartTime = (Get-Date).AddDays(-2).Date; UsageEndTime = (Get-Date).AddDays(-1).Date }
}
function global:Invoke-StandInGraph
{
    $Joined = $args -join ' '
    $global:LASTEXITCODE = 0
    if ($Joined -like 'graph*')
    {
        $Subs = @()
        for ($i = 0; $i -lt $args.Count - 1; $i++) { if ([string]$args[$i] -eq '--subscriptions') { $j = $i + 1; while ($j -lt $args.Count -and [string]$args[$j] -notlike '--*') { $Subs += [string]$args[$j]; $j++ } } }
        if ($Joined -match 'desktopvirtualizationresources') { return '{"data":[{"count_":0}],"count":1}' }
        if ($Joined -match 'summarize count\(\)') { return ('{{"data":[{{"count_":{0}}}],"count":1}}' -f $Subs.Count) }
        if ($Joined -match '--skip [1-9]') { return '{"data":[],"count":0}' }
        $Rows = foreach ($Sub in $Subs)
        {
            @{ id = "/subscriptions/$Sub/resourceGroups/rg-demo/providers/Microsoft.Network/publicIPAddresses/pip-demo"; name = 'pip-demo'; type = 'microsoft.network/publicipaddresses'; location = 'eastus'; subscriptionId = $Sub; resourceGroup = 'rg-demo'
                sku = @{ name = 'Standard' }; properties = @{ publicIPAllocationMethod = 'Static'; publicIPAddressVersion = 'IPv4'; provisioningState = 'Succeeded' } }
        }
        return (@{ data = @($Rows); count = @($Rows).Count } | ConvertTo-Json -Depth 8 -Compress)
    }
    return $null
}
function global:Get-AzContext { [CmdletBinding()] param() [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = '12345678-1234-1234-1234-123456789012' }; Subscription = [pscustomobject]@{ Id = $Global:StandInContextSub; Name = 'stand-in' }; Account = [pscustomobject]@{ Id = 'tester' } } }
function global:Set-AzContext { [CmdletBinding()] param($Subscription, $Scope, $Context, $Tenant) if ($Subscription) { $Global:StandInContextSub = [string]$Subscription }; $null }
function global:Get-AzAccessToken { [CmdletBinding()] param($ResourceUrl, $TenantId) if ($Global:StandInSignInLapse -and @(Get-PSCallStack | Where-Object { $_.FunctionName -eq 'Test-DataPlaneAuthReady' }).Count -gt 0) { throw 'stand-in: the token cannot be refreshed' }; [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Import-AzContext { [CmdletBinding()] param($Path) }
function global:Disable-AzContextAutosave { [CmdletBinding()] param($Scope) }
function global:Get-AzContextAutosaveSetting { [CmdletBinding()] param($Scope) [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
# Up-front checks: Reader on each subscription, one usage row above zero, one resource each.
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri)
    $Target = if ($Path) { $Path } else { $Uri }
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10) } }
    $Sub = if ($Target -match '^/subscriptions/([^/?]+)') { $Matches[1] } else { '' }
    if ($Target -match 'Microsoft\.ResourceGraph/resources') { return (& $Json @{ data = @(@(($Payload | ConvertFrom-Json).subscriptions) | ForEach-Object { @{ subscriptionId = $_; ResourceCount = 1 } }) }) }
    if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = "/subscriptions/$Sub/providers/Microsoft.Authorization/roleDefinitions/reader"; scope = "/subscriptions/$Sub"; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) }) }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    if ($Target -match 'Microsoft\.Commerce/UsageAggregates')
    {
        $Row = New-StandInUsageRow -Sub $Sub
        return (& $Json @{ value = @(@{ properties = @{ instanceData = $Row.InstanceData; meterCategory = $Row.MeterCategory; quantity = 24 } }) })
    }
    if ($Target -match 'Microsoft\.Consumption/marketplaces\?')
    {
        # The question at the start asks for one record; the consumption phase reads the whole list.
        Add-Content -LiteralPath (Join-Path $env:HOME 'marketplace-asked.txt') -Value ('{0} {1}' -f $Sub, $(if ($Target -match 'top=1$') { 'start' } else { 'phase' }))
        if ($Global:StandInRefuseMarketplaceIds -contains $Sub) { return [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"stand-in: the client does not have authorization"}}' } }
        if ($Global:StandInNotOfferedIds -contains $Sub) { return [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"IndirectCostDisabled","message":"stand-in"}}' } }
        return (& $Json @{ value = @() })
    }
    if ($Target -match 'Microsoft\.Billing/billingProperty/default\?') { return (& $Json @{ properties = @{ billingAccountAgreementType = 'MicrosoftCustomerAgreement' } }) }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}
# The billing phase: Get-UsageAggregates reads the subscription of the current
# context; it fails on every attempt for the subscriptions in -FailIds.
function global:Get-AzUsageAggregate
{
    [CmdletBinding()] param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken)
    if ($Global:StandInFailIds -contains $Global:StandInContextSub) { throw 'stand-in: the usage service returned an error for this page' }
    if (($ReportedEndTime - $ReportedStartTime).Days -eq 1 -and $Global:StandInCutIds -contains $Global:StandInContextSub)
    {
        if ($Global:StandInDayAsked -contains $Global:StandInContextSub) { throw 'stand-in: not now (429 Too Many Requests)' }
        $Global:StandInDayAsked += $Global:StandInContextSub
        $Row = New-StandInUsageRow -Sub $Global:StandInContextSub
        $Row.MeterId = 'meter-2'
        return [pscustomobject]@{ UsageAggregations = @([pscustomobject]@{ Properties = $Row }); ContinuationToken = $null }
    }
    [pscustomobject]@{ UsageAggregations = @([pscustomobject]@{ Properties = (New-StandInUsageRow -Sub $Global:StandInContextSub) }); ContinuationToken = $null }
}
function global:Get-UsageAggregates { Get-AzUsageAggregate @args }
function global:Start-Sleep { param($Seconds, $Milliseconds) }

. $StandIns
Set-Location $Tree
$global:LASTEXITCODE = 0
$More = @{}
if ($SkipConsumption) { $More.SkipConsumption = $true }
# As Run-AllSubscriptions.ps1 and its streams run it for one subscription.
if ($RunAllSubs) { $More.RunAllSubs = $true; $More.SubscriptionID = $Global:StandInSubs[0].Id }
if ($ResourceGroup) { $More.ResourceGroup = $ResourceGroup; $More.SubscriptionID = $Global:StandInSubs[0].Id }
& (Join-Path $Tree 'ResourceInventory.ps1') -TenantID $Tenant -SkipMetrics -OutputDirectory $Out -Service PublicIP @More
exit $LASTEXITCODE
'@ | Set-Content -Path $script:Harness -Encoding utf8

    function Invoke-DirectRun
    {
        param([string]$FailIds = '', [switch]$SignInLapse, [string]$RefuseMarketplaceIds = '', [string]$NotOfferedIds = '', [string]$CutIds = '', [switch]$SkipConsumption, [string]$ResourceGroup = '', [switch]$RunAllSubs)
        $CaseHome = Join-Path $script:WorkDir ('home_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Out = Join-Path $CaseHome 'out'
        New-Item -ItemType Directory -Path $Out -Force | Out-Null
        $SavedHome = $env:HOME
        try
        {
            $env:HOME = $CaseHome
            $Console = @(& pwsh -NoProfile -NonInteractive -File $script:Harness -Tree $script:Tree -StandIns $script:StandIns -Out $Out -FailIds $FailIds -SignInLapse:$SignInLapse -RefuseMarketplaceIds $RefuseMarketplaceIds -NotOfferedIds $NotOfferedIds -CutIds $CutIds -SkipConsumption:$SkipConsumption -ResourceGroup $ResourceGroup -RunAllSubs:$RunAllSubs 2>&1 | ForEach-Object { [string]$_ })
            $ExitCode = $LASTEXITCODE
        }
        finally
        {
            $env:HOME = $SavedHome
        }
        $Text = $Console -join "`n"
        $At = $Text.IndexOf('Reporting Time:')
        return [pscustomobject]@{
            Console = $Text
            Exit    = $ExitCode
            Out     = $Out
            End     = $(if ($At -ge 0) { $Text.Substring($At) } else { '' })
            Zip     = @(Get-ChildItem -Path $Out -Filter 'ResourcesReport_*.zip' -File)
            Asked   = @(if (Test-Path -LiteralPath (Join-Path $CaseHome 'marketplace-asked.txt')) { Get-Content -LiteralPath (Join-Path $CaseHome 'marketplace-asked.txt') })
        }
    }
}

AfterAll {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir)) { Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Direct run whose billing pull failed for one subscription' -Skip:$script:SkipReason {
    BeforeAll {
        $script:Failed = Invoke-DirectRun -FailIds '12345678-1234-1234-1234-123456789012'
    }

    It 'writes the report and its zip' {
        $script:Failed.Zip.Count | Should -Be 1 -Because $script:Failed.Console
    }

    It 'names the subscription and the reason at the end of the run' {
        $script:Failed.End | Should -Match 'Consumption Failures:\s+1 subscription\(s\)'
        $script:Failed.End | Should -Match '(?m)^  - Sub A \(12345678-1234-1234-1234-123456789012\)$'
        $script:Failed.End | Should -Match 'stand-in: the usage service returned an error for this page \(stopped at consumption page 1'
        $script:Failed.End | Should -Not -Match 'Sub B \('
    }

    It 'ends with FAILED (consumption), naming the subscription and the command that collects it again' {
        $Lines = @($script:Failed.Console -split "`n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ })
        $At = [array]::LastIndexOf($Lines, '================= FAILED (consumption) =================')
        $At | Should -BeGreaterThan 0 -Because $script:Failed.Console
        $Lines[($At + 1)..($Lines.Count - 1)] | Should -Be @(
            'Consumption (billing) data is missing or incomplete for 1 subscription(s):'
            '  - Sub A (12345678-1234-1234-1234-123456789012)'
            'To collect one again, run:'
            # The run's -Service and -OutputDirectory, quoted, then its switches.
            ("  ./ResourceInventory.ps1 -TenantID 12345678-1234-1234-1234-123456789012 -SubscriptionID 12345678-1234-1234-1234-123456789012 -Service 'PublicIP' -OutputDirectory '{0}' -SkipMetrics" -f $script:Failed.Out)
            '========================================================'
        )
    }

    It 'exits 3' {
        $script:Failed.Exit | Should -Be 3
    }
}

Describe 'Direct run whose consumption phase was skipped for the sign-in' -Skip:$script:SkipReason {
    BeforeAll {
        $script:Skipped = Invoke-DirectRun -SignInLapse
    }

    It 'writes the report and its zip' {
        $script:Skipped.Zip.Count | Should -Be 1 -Because $script:Skipped.Console
        $script:Skipped.Console | Should -Match 'Consumption: SKIPPED'
    }

    It 'says at the end that the consumption of both subscriptions is missing, and names each' {
        $script:Skipped.End | Should -Match 'Consumption Failures:\s+2 subscription\(s\)'
        $script:Skipped.End | Should -Match '(?m)^  - Sub A \(12345678-1234-1234-1234-123456789012\)$'
        $script:Skipped.End | Should -Match '(?m)^  - Sub B \(placeholder-subscription-b\)$'
        $script:Skipped.End | Should -Not -Match '\(all subscriptions\)'
    }

    It 'ends with FAILED (consumption), naming every subscription of the run and the command that collects it again' {
        $Lines = @($script:Skipped.Console -split "`n" | ForEach-Object { $_.TrimEnd() } | Where-Object { $_ })
        $At = [array]::LastIndexOf($Lines, '================= FAILED (consumption) =================')
        $At | Should -BeGreaterThan 0 -Because $script:Skipped.Console
        $Lines[($At + 1)..($Lines.Count - 1)] | Should -Be @(
            'Consumption (billing) data is missing or incomplete for 2 subscription(s):'
            '  - Sub A (12345678-1234-1234-1234-123456789012)'
            '  - Sub B (placeholder-subscription-b)'
            'The consumption phase was skipped: no usable Azure context/token after one reconnect attempt. Sign in again (Connect-AzAccount), then collect it again.'
            'To collect one again, run:'
            ("  ./ResourceInventory.ps1 -TenantID 12345678-1234-1234-1234-123456789012 -SubscriptionID 12345678-1234-1234-1234-123456789012 -Service 'PublicIP' -OutputDirectory '{0}' -SkipMetrics" -f $script:Skipped.Out)
            ("  ./ResourceInventory.ps1 -TenantID 12345678-1234-1234-1234-123456789012 -SubscriptionID placeholder-subscription-b -Service 'PublicIP' -OutputDirectory '{0}' -SkipMetrics" -f $script:Skipped.Out)
            '========================================================'
        )
    }

    It 'exits 3' {
        $script:Skipped.Exit | Should -Be 3
    }
}

Describe 'Direct run whose Marketplace usage Azure refuses' -Skip:$script:SkipReason {
    BeforeAll {
        $script:SubA = '12345678-1234-1234-1234-123456789012'
        $script:WarningLike = 'WARNING: Azure refused the Marketplace usage of *'
    }

    It 'warns at the start, collects, and ends with FAILED (consumption) and exit 3' {
        $Run = Invoke-DirectRun -RefuseMarketplaceIds $script:SubA
        $Lines = @($Run.Console -split "`n" | ForEach-Object { $_.TrimEnd() })
        $At = [array]::IndexOf($Lines, 'WARNING: Azure refused the Marketplace usage of 1 of 2 subscription(s) to this identity (HTTP 403):')
        $At | Should -BeGreaterThan 0 -Because $Run.Console
        $Lines[$At + 1] | Should -BeExactly '  - Sub A (12345678-1234-1234-1234-123456789012): AuthorizationFailed'
        $Lines[$At + 2] | Should -BeLike '  The identity needs Microsoft.Consumption/marketplaces/read on each subscription above.*'
        $Lines[$At + 3] | Should -BeLike '  The run goes on. *the run ends with exit code 3 if nothing else fails.'
        @($Lines | Where-Object { $_ -like $script:WarningLike }).Count | Should -Be 1
        $At | Should -BeLessThan ([array]::LastIndexOf($Lines, '================= FAILED (consumption) ================='))
        $Run.Asked | Select-Object -First 2 | Should -Be @("$script:SubA start", 'placeholder-subscription-b start')
        @($Run.Asked | Where-Object { $_ -like '* start' }).Count | Should -Be 2
        $Run.Zip.Count | Should -Be 1
        $Run.End | Should -Match 'Consumption Failures:\s+1 subscription\(s\)'
        $Run.Exit | Should -Be 3
    }

    It 'warns the same way for a run of one resource group' {
        $Run = Invoke-DirectRun -RefuseMarketplaceIds $script:SubA -ResourceGroup 'rg-demo'
        $Run.Console | Should -Match '(?m)^WARNING: Azure refused the Marketplace usage of 1 of 1 subscription\(s\) to this identity \(HTTP 403\):' -Because $Run.Console
        @($Run.Asked | Where-Object { $_ -like '* start' }) | Should -Be @("$script:SubA start")
        $Run.Exit | Should -Be 3
    }

    It 'does not ask when Run-AllSubscriptions.ps1 or a stream runs it: that run has asked' {
        $Run = Invoke-DirectRun -RefuseMarketplaceIds $script:SubA -RunAllSubs
        # The consumption phase reads the list, and it alone.
        $Run.Asked | Should -Not -BeNullOrEmpty -Because $Run.Console
        @($Run.Asked | Where-Object { $_ -notlike '* phase' }) | Should -BeNullOrEmpty
        $Run.Console | Should -Not -Match 'Azure refused the Marketplace usage'
    }

    It 'does not ask with -SkipConsumption' {
        $Run = Invoke-DirectRun -RefuseMarketplaceIds $script:SubA -SkipConsumption
        $Run.Asked | Should -BeNullOrEmpty
        $Run.Console | Should -Not -Match 'Marketplace'
        $Run.Exit | Should -Be 0 -Because $Run.Console
    }
}

Describe 'Direct run whose usage pull lacks a row of the last reported day' -Skip:$script:SkipReason {
    It 'writes the report, says what is missing and that Azure did not confirm it, and exits 3' {
        $Run = Invoke-DirectRun -CutIds '12345678-1234-1234-1234-123456789012'
        $Run.Zip.Count | Should -Be 1 -Because $Run.Console
        $Run.End | Should -Match 'Consumption Failures:\s+1 subscription\(s\)'
        $Run.End | Should -Match 'the newest usage is missing, 1 usage row\(s\) for 1 resource and meter pair\(s\), reported on \d{4}-\d\d-\d\d, the last day of the window; Azure did not confirm it, as it gave no clear answer when asked for that day again \('
        $Run.End | Should -Not -Match 'Sub B \('
        $Run.Exit | Should -Be 3 -Because $Run.Console
    }
}

Describe 'Direct run of a subscription whose plan has no Marketplace usage list' -Skip:$script:SkipReason {
    It 'names it at the end of the run, warns of nothing at the start, and exits 0' {
        $Run = Invoke-DirectRun -NotOfferedIds 'placeholder-subscription-b'
        $Run.Zip.Count | Should -Be 1 -Because $Run.Console
        $Lines = @($Run.End -split "`n" | ForEach-Object { $_.TrimEnd() })
        $At = [array]::IndexOf($Lines, 'Marketplace Not Included: 1 subscription(s) - Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports:')
        $At | Should -BeGreaterThan 0 -Because $Run.Console
        $Lines[$At + 1] | Should -BeExactly '  - Sub B (placeholder-subscription-b)'
        @($Lines | Where-Object { $_ -like 'Marketplace Not Included*' }).Count | Should -Be 1
        $Run.Console | Should -Match 'Microsoft gives no Marketplace usage list for the plan of Sub B \(Microsoft Customer Agreement\), so its Marketplace usage is not in the file\.'
        $Run.Console | Should -Not -Match 'Azure refused the Marketplace usage'
        $Run.Console | Should -Not -Match 'Earlier'
        $Run.Exit | Should -Be 0 -Because $Run.Console
    }

    It 'leaves the line to the run that started it, under -RunAllSubs' {
        $Run = Invoke-DirectRun -NotOfferedIds '12345678-1234-1234-1234-123456789012' -RunAllSubs
        $Run.Console | Should -Match 'Microsoft gives no Marketplace usage list for the plan of Sub A'
        $Run.Console | Should -Not -Match 'Marketplace Not Included'
    }
}

Describe 'Direct run whose billing pull succeeded for every subscription' -Skip:$script:SkipReason {
    It 'prints no consumption failure block' {
        $Clean = Invoke-DirectRun
        $Clean.Zip.Count | Should -Be 1 -Because $Clean.Console
        $Clean.End | Should -Not -BeNullOrEmpty
        $Clean.End | Should -Not -Match 'Consumption Failures'
        $Clean.Console | Should -Not -Match 'FAILED \(consumption\)'
        $Clean.Console | Should -Not -Match 'Azure refused the Marketplace usage'
        $Clean.Console | Should -Not -Match 'Marketplace Not Included'
        @($Clean.Asked | Where-Object { $_ -like '* start' }).Count | Should -Be 2
        $Clean.Exit | Should -Be 0
    }
}
