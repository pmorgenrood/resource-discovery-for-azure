# Requires -Modules Pester
# =============================================================================
# MarketplaceRightCheck.Tests.ps1
#
# The warning at the start of a run when Azure refuses the Marketplace usage of
# a subscription.
#
# WHY THIS TEST EXISTS
# --------------------
# The consumption phase reads the Marketplace usage of each subscription, which
# needs Microsoft.Consumption/marketplaces/read. An identity without that right
# passes the usage check, so the run collects everything and only its end says
# that the consumption is incomplete (exit code 3). After the usage check the
# run asks once per subscription and warns, in one block, when Azure answers
# HTTP 403. It goes on either way, and any other answer prints nothing.
#
# The first two parts call the functions against a stand-in Invoke-AzRestMethod;
# the last runs Run-AllSubscriptions.ps1 as its own pwsh process
# (Tests/Helpers/WrapperProcessHarness.ps1). A direct run of
# ResourceInventory.ps1 is held in DirectRunConsumptionFailure.Tests.ps1.
#
# Run with:
#   Invoke-Pester ./Tests/MarketplaceRightCheck.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:TestBase = Join-Path ([System.IO.Path]::GetTempPath()) ('MarketplaceRightCheck_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Window = Get-ConsumptionWindow -Now ([datetime]'2026-10-26T10:00:00')
    $script:RightLines = @(
        '  The identity needs Microsoft.Consumption/marketplaces/read on each subscription above. The built-in Reader role includes it: add that role to the identity at the subscription (Azure portal: Access control (IAM), Add role assignment).'
        '  The run goes on. While Azure refuses this usage, the Marketplace rows of these subscriptions (for example Claude in Microsoft Foundry) are missing from the report, their consumption is marked incomplete, and the run ends with exit code 3 if nothing else fails.'
    )
    $script:MixedRightLine = $script:RightLines[0].Replace('each subscription above.', 'each subscription above that shows AuthorizationFailed or no code.')
    $script:OtherCodeLine = '  A code other than AuthorizationFailed names another reason, which the Reader role may not settle: see https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/cost-management-error-codes'
    $script:NotCheckedLine = '  {0} other subscription(s) were not checked: Azure gave no clear answer, or the time for this check ran out. The consumption phase reads each one.'
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Write-MarketplaceRightReport, one subscription at a time' {
    BeforeAll {
        # The answer per subscription id: a scriptblock, run for each call.
        function Invoke-AzRestMethod
        {
            [CmdletBinding()] param($Method, $Path)
            $script:Asked.Add(('{0} {1}' -f $Method, $Path))
            $Id = if ($Path -match '^/subscriptions/([^/?]+)') { $Matches[1] } else { '' }
            return (& $script:Answers[$Id])
        }
        function script:New-Answer { param([int]$Status, [string]$Content = '') [pscustomobject]@{ StatusCode = $Status; Content = $Content } }
        $script:Empty = { script:New-Answer 200 '{"value":[]}' }
        $script:Refusal = { script:New-Answer 403 '{"error":{"code":"AuthorizationFailed","message":"stand-in: the client does not have authorization"}}' }
        function script:New-Sub { param([string]$Letter) [pscustomobject]@{ Id = 'id-' + $Letter; Name = 'Sub ' + $Letter } }
    }

    BeforeEach {
        $script:SavedNetworkDown = Get-Variable -Name RdaNetworkDown -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $Global:RdaNetworkDown = $false
        $script:Asked = [System.Collections.Generic.List[string]]::new()
        $script:Answers = @{}
        $script:Printed = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Printed.Add(('{0}|{1}' -f $ForegroundColor, [string]$Object)) }
        Mock Start-Sleep { }
    }

    AfterEach {
        $Global:RdaNetworkDown = $script:SavedNetworkDown
    }

    It 'names every refused subscription in one yellow block, with the right, the role and what is missing without it' {
        $script:Answers = @{ 'id-A' = $script:Refusal; 'id-B' = $script:Empty; 'id-C' = { script:New-Answer 403 'not JSON' }; 'id-D' = $script:Refusal }

        Write-MarketplaceRightReport -Subscriptions @('A', 'B', 'C', 'D' | ForEach-Object { script:New-Sub $_ }) -Window $script:Window -ThrottleLimit 1

        $script:Printed | Should -BeExactly @(@(
                'WARNING: Azure refused the Marketplace usage of 3 of 4 subscription(s) to this identity (HTTP 403):'
                '  - Sub A (id-A): AuthorizationFailed'
                '  - Sub C (id-C)'
                '  - Sub D (id-D): AuthorizationFailed'
            ) + $script:RightLines | ForEach-Object { 'Yellow|' + $_ })
    }

    It 'asks once per subscription, for at most one record of the window the consumption phase reads' {
        $script:Answers = @{ 'id-A' = $script:Refusal; 'id-B' = $script:Empty }

        Write-MarketplaceRightReport -Subscriptions @((script:New-Sub 'A'), (script:New-Sub 'B')) -Window $script:Window -ThrottleLimit 1

        $Filter = [uri]::EscapeDataString("properties/usageStart ge '2026-09-25T00:00:00Z' and properties/usageEnd le '2026-10-25T00:00:00Z'")
        $script:Asked | Should -BeExactly @('A', 'B' | ForEach-Object { 'GET /subscriptions/id-{0}/providers/Microsoft.Consumption/marketplaces?api-version=2024-08-01&$filter={1}&$top=1' -f $_, $Filter })
    }

    It 'prints nothing and asks once when the answer is <Case>' -ForEach @(
        @{ Case = 'the list, empty'; Answer = { script:New-Answer 200 '{"value":[]}' } }
        @{ Case = 'no content (204)'; Answer = { script:New-Answer 204 } }
        @{ Case = 'a sign-in that is not taken (401)'; Answer = { script:New-Answer 401 '{"error":{"code":"InvalidAuthenticationToken"}}' } }
        @{ Case = 'an internal error (500)'; Answer = { script:New-Answer 500 '{"error":{"code":"InternalServerError"}}' } }
        @{ Case = 'throttling (429)'; Answer = { script:New-Answer 429 '{"error":{"code":"TooManyRequests"}}' } }
        @{ Case = 'a failed request (503)'; Answer = { script:New-Answer 503 '{"error":{"code":"ServiceUnavailable"}}' } }
        @{ Case = 'not found (404)'; Answer = { script:New-Answer 404 '{"error":{"code":"NotFound"}}' } }
        @{ Case = 'a bad request (400)'; Answer = { script:New-Answer 400 '{"error":{"code":"BadRequest"}}' } }
        @{ Case = 'an offer without this list, with HTTP 403'; Answer = { script:New-Answer 403 '{"error":{"code":"SubscriptionTypeNotSupported"}}' } }
        @{ Case = 'an offer without this list, named in the details of an HTTP 403'; Answer = { script:New-Answer 403 '{"error":{"code":"Forbidden","details":[{"code":"DisallowedOperation"}]}}' } }
        @{ Case = 'a lost network'; Answer = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) } }
        @{ Case = 'a call that ran out of time'; Answer = { throw [System.TimeoutException]::new('Invoke-AzRestMethod did not answer within 30 s') } }
        @{ Case = 'nothing'; Answer = { } }
    ) {
        $script:Answers = @{ 'id-A' = $Answer }

        Write-MarketplaceRightReport -Subscriptions @(script:New-Sub 'A') -Window $script:Window -ThrottleLimit 1

        $script:Printed | Should -BeNullOrEmpty
        $script:Asked.Count | Should -Be 1
        $Global:RdaNetworkDown | Should -BeFalse -Because 'only the calls the run needs may mark the network down'
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'sends only a refusal for want of the right to the Reader role: <Case>' -ForEach @(
        @{ Case = 'another code'; Codes = @('AccountCostDisabled'); Shown = @('AccountCostDisabled'); Role = 'none' }
        @{ Case = 'another code beside a missing right'; Codes = @('AuthorizationFailed', 'IndirectCostDisabled'); Shown = @('AuthorizationFailed', 'IndirectCostDisabled'); Role = 'mixed' }
        @{ Case = 'a missing right named in the details'; Codes = @('Forbidden","details":[{"code":"AuthorizationFailed"}],"x":"'); Shown = @('AuthorizationFailed'); Role = 'all' }
    ) {
        $Letters = @('A', 'B')[0..($Codes.Count - 1)]
        $script:Contents = @{}
        for ($At = 0; $At -lt $Codes.Count; $At++)
        {
            # The stand-in runs the answer where its own $Id is the subscription asked for.
            $script:Contents['id-' + $Letters[$At]] = '{"error":{"code":"' + $Codes[$At] + '"}}'
            $script:Answers['id-' + $Letters[$At]] = { script:New-Answer 403 $script:Contents[$Id] }
        }

        Write-MarketplaceRightReport -Subscriptions @($Letters | ForEach-Object { script:New-Sub $_ }) -Window $script:Window -ThrottleLimit 1

        $Named = @(for ($At = 0; $At -lt $Shown.Count; $At++) { '  - Sub {0} (id-{0}): {1}' -f $Letters[$At], $Shown[$At] })
        $Advice = switch ($Role)
        {
            'none' { $script:OtherCodeLine }
            'mixed' { $script:MixedRightLine; $script:OtherCodeLine }
            'all' { $script:RightLines[0] }
        }
        $script:Printed | Should -BeExactly @(@('WARNING: Azure refused the Marketplace usage of {0} of {0} subscription(s) to this identity (HTTP 403):' -f $Shown.Count) + $Named + @($Advice) + $script:RightLines[1] | ForEach-Object { 'Yellow|' + $_ })
    }

    It 'names no subscription whose billing agreement is <Agreement>: Microsoft gives no Marketplace usage list for it' -ForEach @(
        @{ Agreement = 'MicrosoftCustomerAgreement' }
        @{ Agreement = 'MicrosoftPartnerAgreement' }
    ) {
        $script:Agreement = $Agreement
        $script:Answers = @{
            'id-A' = $script:Refusal
            'id-B' = { if ($Path -like '*/billingProperty/*') { script:New-Answer 200 ('{"properties":{"billingAccountAgreementType":"' + $script:Agreement + '"}}') } else { script:New-Answer 403 '{"error":{"code":"IndirectCostDisabled"}}' } }
        }

        Write-MarketplaceRightReport -Subscriptions @((script:New-Sub 'A'), (script:New-Sub 'B')) -Window $script:Window -ThrottleLimit 1

        $script:Printed | Should -BeExactly @(@(
                'WARNING: Azure refused the Marketplace usage of 1 of 2 subscription(s) to this identity (HTTP 403):'
                '  - Sub A (id-A): AuthorizationFailed'
            ) + $script:RightLines | ForEach-Object { 'Yellow|' + $_ })
        $script:Asked.Count | Should -Be 3
        $script:Asked[2] | Should -BeExactly 'GET /subscriptions/id-B/providers/Microsoft.Billing/billingProperty/default?api-version=2024-04-01'
    }

    It 'names a refused subscription when its billing agreement is <Case>' -ForEach @(
        @{ Case = 'an Enterprise Agreement'; Billing = { script:New-Answer 200 '{"properties":{"billingAccountAgreementType":"EnterpriseAgreement"}}' } }
        @{ Case = 'not in the answer'; Billing = { script:New-Answer 200 '{"properties":{}}' } }
        @{ Case = 'refused too'; Billing = { script:New-Answer 403 '{"error":{"code":"AuthorizationFailed"}}' } }
        @{ Case = 'not answered'; Billing = { throw [System.TimeoutException]::new('Invoke-AzRestMethod did not answer within 30 s') } }
    ) {
        $script:Billing = $Billing
        $script:Answers = @{ 'id-A' = { if ($Path -like '*/billingProperty/*') { & $script:Billing } else { script:New-Answer 403 '{"error":{"code":"IndirectCostDisabled"}}' } } }

        Write-MarketplaceRightReport -Subscriptions @(script:New-Sub 'A') -Window $script:Window -ThrottleLimit 1

        $script:Printed[1] | Should -BeExactly 'Yellow|  - Sub A (id-A): IndirectCostDisabled'
        $script:Asked.Count | Should -Be 2
        $Global:RdaNetworkDown | Should -BeFalse
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'does not ask for the billing agreement after <Case>' -ForEach @(
        @{ Case = 'a refusal for want of the right'; Content = '{"error":{"code":"AuthorizationFailed"}}' }
        @{ Case = 'a refusal for want of the right, named in the details'; Content = '{"error":{"code":"Forbidden","details":[{"code":"AuthorizationFailed"}]}}' }
        @{ Case = 'a refusal with no code'; Content = 'not JSON' }
    ) {
        $script:Content = $Content
        $script:Answers = @{ 'id-A' = { if ($Path -like '*/billingProperty/*') { script:New-Answer 200 '{"properties":{"billingAccountAgreementType":"MicrosoftCustomerAgreement"}}' } else { script:New-Answer 403 $script:Content } } }

        Write-MarketplaceRightReport -Subscriptions @(script:New-Sub 'A') -Window $script:Window -ThrottleLimit 1

        $script:Asked.Count | Should -Be 1
        $script:Printed[0] | Should -BeExactly 'Yellow|WARNING: Azure refused the Marketplace usage of 1 of 1 subscription(s) to this identity (HTTP 403):'
    }

    It 'says how many subscriptions it could not check when it names a refused one' {
        # The third call waits past the time for this check, so the last two are not asked.
        $script:Answers = @{
            'id-A' = $script:Refusal
            'id-B' = { script:New-Answer 500 }
            'id-C' = { while ([datetime]::UtcNow -lt $script:PastCheck) { $null = 1 }; script:New-Answer 200 '{"value":[]}' }
            'id-D' = $script:Refusal
            'id-E' = $script:Refusal
        }
        $script:PastCheck = [datetime]::UtcNow.AddSeconds(3)

        Write-MarketplaceRightReport -Subscriptions @('A', 'B', 'C', 'D', 'E' | ForEach-Object { script:New-Sub $_ }) -Window $script:Window -ThrottleLimit 1 -BudgetSeconds 2

        $script:Asked.Count | Should -Be 3
        $script:Printed | Should -BeExactly @(@(
                'WARNING: Azure refused the Marketplace usage of 1 of 5 subscription(s) to this identity (HTTP 403):'
                '  - Sub A (id-A): AuthorizationFailed'
            ) + ($script:NotCheckedLine -f 3) + $script:RightLines | ForEach-Object { 'Yellow|' + $_ })
    }

    It 'counts a subscription as checked when Azure answers <Case>' -ForEach @(
        @{ Case = 'with no content (204)'; Answer = { script:New-Answer 204 } }
        @{ Case = 'that its offer has no such list (HTTP 403)'; Answer = { script:New-Answer 403 '{"error":{"code":"SubscriptionTypeNotSupported"}}' } }
        @{ Case = 'that its offer has no such list (HTTP 400)'; Answer = { script:New-Answer 400 '{"error":{"code":"DisallowedOperation"}}' } }
    ) {
        $script:Answers = @{ 'id-A' = $script:Refusal; 'id-B' = $Answer }

        Write-MarketplaceRightReport -Subscriptions @((script:New-Sub 'A'), (script:New-Sub 'B')) -Window $script:Window -ThrottleLimit 1

        $script:Printed[0] | Should -BeExactly 'Yellow|WARNING: Azure refused the Marketplace usage of 1 of 2 subscription(s) to this identity (HTTP 403):'
        @($script:Printed | Where-Object { $_ -like '*not checked*' }) | Should -BeNullOrEmpty
    }

    It 'asks no subscription whose turn comes after the time for this check has run out' {
        $script:Answers = @{ 'id-A' = $script:Refusal; 'id-B' = $script:Refusal }

        Write-MarketplaceRightReport -Subscriptions @((script:New-Sub 'A'), (script:New-Sub 'B')) -Window $script:Window -ThrottleLimit 1 -BudgetSeconds 0

        $script:Asked | Should -BeNullOrEmpty
        $script:Printed | Should -BeNullOrEmpty
    }

    It 'waits at most 30 seconds for a call and starts none later than 60 seconds after the first, unless told otherwise' {
        $Defaults = @{}
        foreach ($Parameter in (Get-Command Write-MarketplaceRightReport).ScriptBlock.Ast.Body.ParamBlock.Parameters) { $Defaults[$Parameter.Name.VariablePath.UserPath] = [string]$Parameter.DefaultValue }
        $Defaults['TimeoutSeconds'] | Should -Be '30'
        $Defaults['BudgetSeconds'] | Should -Be '60'
        $Defaults['ThrottleLimit'] | Should -Be '8'
    }
}

Describe 'Write-MarketplaceRightReport, 8 subscriptions at a time' {
    BeforeAll {
        # A cmdlet in a module on the module path, as a runspace of the check loads it (only a cmdlet has the
        # time limit). The id says the answer; a call for an id with 'hang' stays open for 60 seconds, as one on
        # a dead connection does. Each call writes its id to a file of its own.
        $script:ModuleRoot = Join-Path $script:TestBase 'modules'
        $ModuleDir = Join-Path $script:ModuleRoot 'RdaRightStandIn'
        New-Item -ItemType Directory -Path $ModuleDir -Force | Out-Null
        $Source = @'
using System;
using System.IO;
using System.Management.Automation;
using System.Threading;
namespace RdaRightStandIn
{
    [Cmdlet(VerbsLifecycle.Invoke, "AzRestMethod")]
    public class InvokeAzRestMethodStandIn : PSCmdlet
    {
        [Parameter] public string Method { get; set; }
        [Parameter] public string Path { get; set; }
        protected override void ProcessRecord()
        {
            string Id = Path.Split('/')[2];
            string Calls = Environment.GetEnvironmentVariable("RDA_TEST_CALL_DIR");
            File.WriteAllText(System.IO.Path.Combine(Calls, Guid.NewGuid().ToString("N") + ".txt"), Id);
            if (Id.StartsWith("hang-")) { Thread.Sleep(60000); }
            if (Id.StartsWith("slow-")) { Thread.Sleep(1500); }
            bool Refused = Id.Contains("refused");
            var Result = new PSObject();
            Result.Properties.Add(new PSNoteProperty("StatusCode", Refused ? 403 : 200));
            Result.Properties.Add(new PSNoteProperty("Content", Refused ? "{\"error\":{\"code\":\"AuthorizationFailed\"}}" : "{\"value\":[]}"));
            WriteObject(Result);
        }
    }
}
'@
        Add-Type -TypeDefinition $Source -OutputAssembly (Join-Path $ModuleDir 'RdaRightStandIn.dll') -OutputType Library
        Set-Content -LiteralPath (Join-Path $ModuleDir 'RdaRightStandIn.psd1') -Value "@{ ModuleVersion = '1.0.0'; RootModule = 'RdaRightStandIn.dll'; CmdletsToExport = @('Invoke-AzRestMethod') }" -Encoding utf8
        $script:SavedModulePath = $env:PSModulePath
        $env:PSModulePath = $script:ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath
        $script:SavedCalls = $env:RDA_BOUNDED_CALLS
        $env:RDA_BOUNDED_CALLS = $null
    }

    AfterAll {
        $env:PSModulePath = $script:SavedModulePath
        $env:RDA_BOUNDED_CALLS = $script:SavedCalls
        Remove-Item Env:\RDA_TEST_CALL_DIR -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $env:RDA_TEST_CALL_DIR = Join-Path $script:TestBase ('calls-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $env:RDA_TEST_CALL_DIR -Force | Out-Null
        $script:Printed = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Printed.Add([string]$Object) }
    }

    It 'prints one block, in the order given, when an earlier subscription answers last' {
        $Subs = @(@('slow-refused-1') + @(foreach ($N in 2..9) { 'ok-{0}' -f $N }) + @('refused-10') | ForEach-Object { [pscustomobject]@{ Id = $_; Name = 'Sub ' + $_ } })

        Write-MarketplaceRightReport -Subscriptions $Subs -Window $script:Window

        $script:Printed | Should -BeExactly @(@(
                'WARNING: Azure refused the Marketplace usage of 2 of 10 subscription(s) to this identity (HTTP 403):'
                '  - Sub slow-refused-1 (slow-refused-1): AuthorizationFailed'
                '  - Sub refused-10 (refused-10): AuthorizationFailed'
            ) + $script:RightLines)
        @(Get-ChildItem -LiteralPath $env:RDA_TEST_CALL_DIR | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw).Trim() } | Sort-Object) | Should -Be @($Subs.Id | Sort-Object)
    }

    It 'gives up a call that does not answer, counts it as not checked, and names the refused one' {
        $Subs = @('hang-1', 'refused-2', 'hang-3' | ForEach-Object { [pscustomobject]@{ Id = $_; Name = 'Sub ' + $_ } })
        $Timer = [System.Diagnostics.Stopwatch]::StartNew()

        Write-MarketplaceRightReport -Subscriptions $Subs -Window $script:Window -TimeoutSeconds 2

        $Timer.Elapsed.TotalSeconds | Should -BeLessThan 30
        $script:Printed[0] | Should -BeExactly 'WARNING: Azure refused the Marketplace usage of 1 of 3 subscription(s) to this identity (HTTP 403):'
        @($script:Printed | Where-Object { $_ -like '*hang-*' }) | Should -BeNullOrEmpty
        $script:Printed | Should -Contain ($script:NotCheckedLine -f 2)
    }
}

Describe 'The report record of a subscription whose plan has no Marketplace usage list' {
    BeforeAll {
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        $script:RecordRoot = Join-Path $TestDrive 'inv'
        $script:RecordZip = Join-Path $script:RecordRoot 'ResourcesReport_1/ResourcesReport_1.zip'
        New-Item -ItemType Directory -Path (Split-Path $script:RecordZip) -Force | Out-Null
        Set-Content -LiteralPath $script:RecordZip -Value 'x'
    }

    BeforeEach { $script:SavedList = Get-Variable -Name MarketplaceNotOfferedSubs -Scope Global -ValueOnly -ErrorAction SilentlyContinue }

    AfterEach { $Global:MarketplaceNotOfferedSubs = $script:SavedList }

    It 'has NoMarketplace only for that subscription, and keeps the shape of a record without it' {
        $With = New-CompletedReportRecord -InventoryRoot $script:RecordRoot -Id 'sub-a' -Name 'Sub A' -ZipPath $script:RecordZip -Obfuscated $false -NoMarketplace $false
        @($With.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'Zip', 'Obfuscated')
        $Without = New-CompletedReportRecord -InventoryRoot $script:RecordRoot -Id 'sub-b' -Name 'Sub B' -ZipPath $script:RecordZip -Obfuscated $false -NoMetrics $true -NoMarketplace $true
        @($Without.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'Zip', 'Obfuscated', 'NoMetrics', 'NoMarketplace')
        $Without.NoMarketplace | Should -BeTrue
    }

    It 'reads the list of the run, by id, also under Set-StrictMode: <Case>' -ForEach @(
        @{ Case = 'the list names it'; List = @([pscustomobject]@{ Name = 'Other'; Id = 'sub-x'; Plan = '' }, [pscustomobject]@{ Name = 'Sub A'; Id = 'SUB-A'; Plan = 'Microsoft Customer Agreement' }); Expected = $true }
        @{ Case = 'the list names another'; List = @([pscustomobject]@{ Name = 'Other'; Id = 'sub-x'; Plan = '' }); Expected = $false }
        @{ Case = 'an empty list'; List = @(); Expected = $false }
        @{ Case = 'no list'; List = $null; Expected = $false }
    ) {
        if ($null -eq $List) { Remove-Variable -Name MarketplaceNotOfferedSubs -Scope Global -ErrorAction SilentlyContinue }
        else { $Global:MarketplaceNotOfferedSubs = $List }
        $Found = & { Set-StrictMode -Version Latest; Test-MarketplaceNotOffered -Id 'sub-a' }
        $Found | Should -BeOfType [bool]
        $Found | Should -Be $Expected
    }
}

Describe 'Run-AllSubscriptions.ps1 and the Marketplace right' -Skip:$IsWindows {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/MaskedRunText.ps1')
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        $script:Tenant = '12345678-1234-1234-1234-123456789012'
        $script:SubList = @('a', 'b', 'c', 'd' | ForEach-Object { [pscustomobject]@{ Id = '{0}{0}{0}{0}{0}{0}{0}{0}-0000-0000-0000-000000000000' -f $_; Name = 'Sub ' + $_ } })

        function Invoke-RightCase
        {
            param([string[]]$Refused = @(), [int]$Streams = 1, [string[]]$ExtraArguments = @())
            $CaseHome = Join-Path $script:TestBase ('case-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
            $File = Join-Path $CaseHome 'scenario.json'
            $Json = [pscustomobject]@{ Tenant = $script:Tenant; Subscriptions = $script:SubList; MarketplaceRefusedIds = @($Refused) } | ConvertTo-Json -Depth 4
            Set-Content -LiteralPath $File -Value ([string]$Json) -Encoding utf8
            $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -ExtraArguments $ExtraArguments
            [pscustomobject]@{
                Exit   = $Run.ExitCode
                Ended  = $Run.Ended
                # A masked run prints tokens: read its lines with the names and ids they stand for.
                Text   = if ($ExtraArguments -contains '-Obfuscate') { @(ConvertFrom-RdaMaskedRunText -Text $Run.Text -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -HomeFolder $CaseHome) } else { $Run.Text }
                Why    = ([string[]]$Run.Text -join "`n") + "`n" + $Run.Error
                Asked  = @(Get-ChildItem -LiteralPath $CaseHome -Filter 'marketplace-asked-*.txt' -File | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw).Trim() } | Sort-Object)
                Called = @(if (Test-Path -LiteralPath (Join-Path $CaseHome 'called.txt')) { Get-Content -LiteralPath (Join-Path $CaseHome 'called.txt') })
            }
        }
    }

    It 'warns once at the start, collects every subscription and ends with exit code 3: <Case>' -ForEach @(
        @{ Case = 'one after another'; Streams = 1; Extra = @() }
        @{ Case = 'two streams'; Streams = 2; Extra = @() }
        @{ Case = 'with -Obfuscate, by token as the usage check names them'; Streams = 1; Extra = @('-Obfuscate') }
    ) {
        $Ids = @($script:SubList.Id)
        $Run = Invoke-RightCase -Refused @($Ids[1], $Ids[3]) -Streams $Streams -ExtraArguments $Extra

        $Run.Ended | Should -BeTrue -Because $Run.Why
        $At = [array]::IndexOf($Run.Text, 'WARNING: Azure refused the Marketplace usage of 2 of 4 subscription(s) to this identity (HTTP 403):')
        $At | Should -BeGreaterThan 0 -Because $Run.Why
        $Run.Text[($At + 1)..($At + 4)] | Should -BeExactly @(@(('  - Sub b ({0}): AuthorizationFailed' -f $Ids[1]), ('  - Sub d ({0}): AuthorizationFailed' -f $Ids[3])) + $script:RightLines)
        @($Run.Text | Where-Object { $_ -like 'WARNING: Azure refused the Marketplace usage*' }).Count | Should -Be 1 -Because $Run.Why
        # The usage check names the same subscriptions, ahead of the warning.
        $Check = @($Run.Text | Where-Object { $_ -like '*`[Pass`] Sub b - *' })
        $Check.Count | Should -BeGreaterThan 0 -Because $Run.Why
        [array]::LastIndexOf($Run.Text, $Check[-1]) | Should -BeLessThan $At
        # One question per subscription, none from a stream or a subscription's own run.
        $Run.Asked | Should -Be @($Ids | Sort-Object)
        @($Run.Called | Sort-Object) | Should -Be @($Ids | Sort-Object)
        $Run.Exit | Should -Be 3 -Because $Run.Why
    }

    It 'prints no such line and ends with exit code 0 when no subscription is refused' {
        $Run = Invoke-RightCase

        $Run.Asked | Should -Be @($script:SubList.Id | Sort-Object)
        @($Run.Text | Where-Object { $_ -match 'Marketplace usage|marketplaces/read' }) | Should -BeNullOrEmpty
        $Run.Exit | Should -Be 0 -Because $Run.Why
    }

    It 'keeps in the record of a report that its plan has no Marketplace usage list, in the next run and the one after: <Case>' -ForEach @(
        @{ Case = 'one after another'; Streams = 1 }
        @{ Case = 'two streams'; Streams = 2 }
    ) {
        $Ids = @($script:SubList.Id)
        $CaseHome = Join-Path $script:TestBase ('case-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        $File = Join-Path $CaseHome 'scenario.json'
        # The last subscription loses the network in every run, so the state stays.
        $Json = [pscustomobject]@{ Tenant = $script:Tenant; Subscriptions = $script:SubList; MarketplaceRefusedIds = @(); MarketplaceNotOfferedIds = @($Ids[0]); NetDownIds = @($Ids[3]) } | ConvertTo-Json -Depth 4
        Set-Content -LiteralPath $File -Value ([string]$Json) -Encoding utf8
        foreach ($Round in 1..3)
        {
            Remove-Item -LiteralPath (Join-Path $CaseHome 'called.txt') -Force -ErrorAction SilentlyContinue
            $Extra = @(if ($Round -gt 1) { '-Resume' })
            $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -ExtraArguments $Extra
            $Why = "run $Round`n" + ([string[]]$Run.Text -join "`n") + "`n" + $Run.Error
            $Called = @(Get-Content -LiteralPath (Join-Path $CaseHome 'called.txt'))
            if ($Round -gt 1) { $Called | Should -Not -Contain $Ids[0] -Because $Why }
            $State = Get-Content -LiteralPath @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Filter '.resume-state-*.json' -File -Force)[0].FullName -Raw | ConvertFrom-Json
            $Without = @($State.CompletedReports | Where-Object { $_.Id -eq $Ids[0] })
            $Without.Count | Should -Be 1 -Because $Why
            $Without[0].NoMarketplace | Should -BeTrue -Because $Why
            $With = @($State.CompletedReports | Where-Object { $_.Id -ne $Ids[0] })
            $With.Count | Should -BeGreaterThan 0 -Because $Why
            foreach ($Record in $With) { @($Record.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'Zip', 'Obfuscated') -Because $Why }
        }
    }

    It 'does not ask with <Switch>' -ForEach @(
        @{ Switch = '-SkipConsumption' }
        @{ Switch = '-PreflightOnly' }
    ) {
        $Run = Invoke-RightCase -Refused @($script:SubList.Id) -ExtraArguments @($Switch)

        $Run.Ended | Should -BeTrue -Because $Run.Why
        $Run.Asked | Should -BeNullOrEmpty
        @($Run.Text | Where-Object { $_ -match 'Marketplace usage of' }) | Should -BeNullOrEmpty
    }
}
