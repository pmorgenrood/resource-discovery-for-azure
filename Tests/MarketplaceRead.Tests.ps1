#Requires -Version 7.2
# =============================================================================
# MarketplaceRead.Tests.ps1
#
# The Marketplace usage read (Get-MarketplaceConsumptionRows and the GETs it
# makes, Functions/ResourceInventory.Functions.ps1) and how the billing phase
# (GetResorceConsumption in ResourceInventory.ps1) counts it:
# - every GET has a time limit (Invoke-RdaBoundedCommand), waits for a lost
#   network, waits out a Retry-After, follows only the path and query of a
#   next-page link, stops on a link it has already read and at a page cap,
#   and throws an answer other than 200 or 204 with its status and error
#   code, on PowerShell 7.0 too;
# - a failed read leaves the subscription's consumption incomplete, as a
#   failed usage page does; an offer without the Marketplace usage API does not;
# - which records are kept (-ResourceGroup by its segment), which accounts are
#   read (Foundry accounts only, after that filter), the filter's dates in any
#   culture, and which bare usage rows are left out (same resource, meter and day);
# - a record without a meter id: written in place of the bare usage row of its
#   resource, day and amount, each used once, over several pages, a pull that
#   stops, the check after a full page and -Obfuscate;
# - the consumption file: the header of an empty one, and the exact path.
#
# Offline: Azure is replaced by Pester mocks and by a stand-in
# Invoke-AzRestMethod cmdlet built here (only a real cmdlet runs with a time
# limit; a function or a mock runs inline). Placeholder ids only.
#
# Run with: Invoke-Pester ./Tests/MarketplaceRead.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/StatusHttpException.ps1')

    # The kill switch would run the stand-in inline; the time limit needs the pool.
    $script:SavedBoundedCalls = $env:RDA_BOUNDED_CALLS
    $env:RDA_BOUNDED_CALLS = $null

    # A stand-in Invoke-AzRestMethod that blocks until the test opens its gate
    # (at most 20 s), as a GET on a dead connection does. Each build gets its own
    # namespace (a loaded type cannot be built twice), in its own temp folder.
    $Namespace = 'RdaMarketplaceRead{0}' -f [guid]::NewGuid().ToString('N')
    $Source = @'
using System.Management.Automation;
using System.Threading;
namespace RDA_NAMESPACE
{
    [Cmdlet(VerbsLifecycle.Invoke, "AzRestMethod")]
    public class InvokeAzRestMethodStandIn : PSCmdlet
    {
        public static readonly ManualResetEventSlim Gate = new ManualResetEventSlim(false);
        public static readonly ManualResetEventSlim Entered = new ManualResetEventSlim(false);
        [Parameter] public string Method { get; set; }
        [Parameter] public string Path { get; set; }
        [Parameter] public string Uri { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord()
        {
            Entered.Set();
            Gate.Wait(20000);
            var Result = new PSObject();
            Result.Properties.Add(new PSNoteProperty("StatusCode", 200));
            Result.Properties.Add(new PSNoteProperty("Content", "{\"value\":[]}"));
            WriteObject(Result);
        }
    }
}
'@
    $script:StandInDirectory = Join-Path ([IO.Path]::GetTempPath()) ('rda-marketplace-read-{0}' -f [guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $script:StandInDirectory -ItemType Directory
    $DllPath = Join-Path $script:StandInDirectory ('{0}.dll' -f $Namespace)
    Add-Type -TypeDefinition $Source.Replace('RDA_NAMESPACE', $Namespace) -OutputAssembly $DllPath -OutputType Library
    $script:StandInModule = Import-Module -Name $DllPath -PassThru -Force
    $script:StandInType = (Get-Command -Name 'Invoke-AzRestMethod' -CommandType Cmdlet | Where-Object { $_.Module -eq $script:StandInModule }).ImplementingType

    # The bounded helper hands the context to the cmdlet; a made-up one.
    function Get-AzContext { [pscustomobject]@{ Name = 'made-up context'; Subscription = [pscustomobject]@{ Id = $script:SubId } } }

    $script:SubId = '00000000-0000-0000-0000-000000000001'
    $script:AccountId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-ai/providers/Microsoft.CognitiveServices/accounts/foundry-1'
    $script:MarketplacePath = '*Microsoft.Consumption/marketplaces*'

    # One Marketplace usage record as the API writes it; $InstanceId '' asks no
    # account, and $Deployment names the model deployment in its tags.
    function script:New-RecordJson([string]$InstanceId = '', [string]$Deployment = '')
    {
        $DeploymentTag = if ($Deployment) { '"deployment":"' + $Deployment + '",' } else { '' }
        '{"tags":{' + $DeploymentTag + '"model":"claude-sonnet-5","usage_type":"input-tokens"},"properties":{"meterId":"claude-consumption-units","offerName":"Claude in Microsoft Foundry (Anthropic hosted)","planName":"claude-ccu-anthropic-hosted-plan","unitOfMeasure":"per 1 ccu","consumedQuantity":12.5,"usageStart":"2026-11-21T00:00:00.0000000Z","usageEnd":"2026-11-21T23:59:59.0000000Z","instanceId":"' + $InstanceId + '"}}'
    }
    function script:New-Page([string[]]$Records, [string]$NextLink)
    {
        $Next = if ($NextLink) { ',"nextLink":"' + $NextLink + '"' } else { '' }
        [pscustomobject]@{ StatusCode = 200; Content = ('{"value":[' + ($Records -join ',') + ']' + $Next + '}') }
    }
    # The rows of a read, one by one: the function returns its list as one
    # object, which @() of a call would count as one.
    function script:Read-Marketplace
    {
        $Rows = Get-MarketplaceConsumptionRows -SubscriptionId $script:SubId -SubscriptionName 'Test' -Start '2026-11-01' -End '2026-12-01'
        $Rows
    }

    # The billing phase function, lifted out of ResourceInventory.ps1 (running the
    # script would sign in and collect), with Get-ReportFolderName, which it calls.
    $Tokens = $null
    $ParseErrors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$Tokens, [ref]$ParseErrors)
    $script:PhaseText = (@($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -in @('GetResorceConsumption', 'Get-ReportFolderName') }, $true)) | ForEach-Object { $_.Extent.Text }) -join "`n"
    $script:ScriptAst = $Ast

    # A usage row as Get-UsageAggregates gives Marketplace usage: a meter id and no
    # category, name or unit, for the Foundry account, on usage day $Day.
    function script:New-BareUsageRow([datetime]$Day)
    {
        [pscustomobject]@{ Properties = [pscustomobject]@{
                InstanceData = ('{"Microsoft.Resources":{"resourceUri":"' + $script:AccountId + '","location":"westus3"}}')
                MeterCategory = ''; MeterId = 'claude-consumption-units'; MeterName = ''; MeterRegion = ''; MeterSubCategory = ''
                Quantity = 12.5; Unit = ''; UsageStartTime = $Day; UsageEndTime = $Day.AddDays(1)
            }
        }
    }
    # Answers for the Marketplace list ($Records) and, for every other path, an
    # empty list or an account in westus3.
    function script:Get-StandInAnswer([string]$Path, [string[]]$Records)
    {
        if ($Path -like $script:MarketplacePath) { return (New-Page -Records $Records) }
        if ($Path -like '*/deployments?*') { return (New-Page -Records @()) }
        [pscustomobject]@{ StatusCode = 200; Content = '{"location":"westus3"}' }
    }
}

AfterAll {
    if ($null -ne $script:StandInType) { $script:StandInType::Gate.Set() }
    if ($null -ne $script:StandInModule) { Remove-Module -ModuleInfo $script:StandInModule -Force -ErrorAction SilentlyContinue }
    # Windows keeps a loaded DLL until the process ends.
    if (-not $IsWindows -and $null -ne $script:StandInDirectory) { Remove-Item -LiteralPath $script:StandInDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    $env:RDA_BOUNDED_CALLS = $script:SavedBoundedCalls
    $Global:RdaNetworkDown = $false
}

Describe 'Marketplace usage read: limits on each GET' {
    BeforeEach {
        $script:ResourceIdDictionary = @{}
        $Global:RdaNetworkDown = $false
        $script:Calls = 0
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Wait-RdaNetworkRecovery { $false }
    }

    It 'gives up a page that does not answer within its time limit' {
        (Get-Command -Name 'Invoke-AzRestMethod').CommandType | Should -Be 'Cmdlet' -Because 'only a cmdlet runs with a time limit'
        Mock Get-RdaCallTimeoutSeconds { 1 }
        $script:StandInType::Gate.Reset()
        $script:StandInType::Entered.Reset()
        try
        {
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            $Rows = Read-Marketplace
            $Clock.Stop()
        }
        finally
        {
            $script:StandInType::Gate.Set()
        }

        $script:StandInType::Entered.IsSet | Should -BeTrue -Because 'the GET was sent and did not answer'
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 15
        @($Rows).Count | Should -Be 0
        Should -Invoke Wait-RdaNetworkRecovery -ParameterFilter { Test-RdaBoundedTimeout -Exception $Exception }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -like '*could not read Marketplace usage for ''Test''*did not answer within 1 s*' }
    }

    It 'sends the Marketplace, account and deployment GETs through the time limit' {
        Mock Invoke-RdaBoundedCommand { & $CommandName @Parameters }
        Mock Invoke-AzRestMethod -ParameterFilter { $Path -like $script:MarketplacePath } { New-Page -Records @(New-RecordJson $script:AccountId 'claude-sonnet-5') }
        Mock Invoke-AzRestMethod -ParameterFilter { $Path -like '*/deployments?*' } { New-Page -Records @('{"name":"claude-sonnet-5","sku":{"name":"GlobalStandard"}}') }
        Mock Invoke-AzRestMethod -ParameterFilter { $Path -like '*/accounts/foundry-1?api-version*' } { [pscustomobject]@{ StatusCode = 200; Content = '{"location":"westus3"}' } }

        $Rows = Read-Marketplace

        @($Rows).Count | Should -Be 1
        $Rows[0].ResourceLocation | Should -Be 'westus3'
        $Rows[0].DeploymentSku | Should -Be 'GlobalStandard'
        Should -Invoke Invoke-AzRestMethod -Times 3 -Exactly
        Should -Invoke Invoke-RdaBoundedCommand -Times 3 -Exactly -ParameterFilter { $CommandName -eq 'Invoke-AzRestMethod' -and $Parameters['Method'] -eq 'GET' -and $TimeoutSeconds -gt 0 }
        Should -Invoke Invoke-RdaBoundedCommand -Times 1 -Exactly -ParameterFilter { $Parameters['Path'] -like $script:MarketplacePath -and $TimeoutSeconds -eq (Get-RdaCallTimeoutSeconds -Kind Consumption) }
    }

    It 'waits for a lost network and reads the same page again' {
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-AzRestMethod {
            $script:Calls++
            if ($script:Calls -eq 1) { throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) }
            New-Page -Records @(New-RecordJson)
        }

        $Rows = Read-Marketplace

        @($Rows).Count | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly -ParameterFilter { $Path -like $script:MarketplacePath }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Severity -eq 'Warning' }
    }

    It 'sends nothing once the network wait has given up in this run' {
        $Global:RdaNetworkDown = $true
        Mock Invoke-AzRestMethod { New-Page -Records @(New-RecordJson) }

        @(Read-Marketplace).Count | Should -Be 0

        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -like '*Not sent: Azure could not be reached for the whole network wait*' }
    }

    It 'waits out the Retry-After of a throttled page, then reads it' {
        Mock Invoke-AzRestMethod {
            $script:Calls++
            if ($script:Calls -eq 1) { return [pscustomobject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests","message":"stand-in"}}'; Headers = @{ 'Retry-After' = '7' } } }
            New-Page -Records @(New-RecordJson)
        }

        $Rows = Read-Marketplace

        @($Rows).Count | Should -Be 1
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 7 }
        Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly
    }

    It 'stops at once when the Retry-After is more than the wait budget left' {
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 429; Content = '{"error":{"code":"TooManyRequests","message":"stand-in"}}'; Headers = @{ 'Retry-After' = '900' } } }

        @(Read-Marketplace).Count | Should -Be 0

        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -like '*returned HTTP 429*' }
    }

    It 'asks a server error again at most 4 times in all' {
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 503; Content = '{"error":{"code":"ServiceUnavailable","message":"stand-in"}}' } }

        @(Read-Marketplace).Count | Should -Be 0

        Should -Invoke Invoke-AzRestMethod -Times 4 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -like '*returned HTTP 503*' }
    }

    It 'stops on a next-page link that names a page already read' {
        # The 50th page ends the list, so a read that follows the link without end still stops.
        $script:Loop = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.Consumption/marketplaces?api-version=2024-08-01&$skiptoken=same'
        Mock Invoke-AzRestMethod {
            $script:Calls++
            if ($script:Calls -ge 50) { return (New-Page -Records @(New-RecordJson)) }
            New-Page -Records @(New-RecordJson) -NextLink $script:Loop
        }

        $Rows = Read-Marketplace

        @($Rows).Count | Should -Be 0
        Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -like '*names a page already read*' }
    }

    It 'follows only the path and query of a next-page link' {
        Mock Invoke-AzRestMethod {
            $script:Calls++
            if ($script:Calls -ge 2) { return (New-Page -Records @(New-RecordJson)) }
            New-Page -Records @(New-RecordJson) -NextLink 'https://other.example/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.Consumption/marketplaces?api-version=2024-08-01&$skiptoken=b'
        }

        @(Read-Marketplace).Count | Should -Be 2

        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Path -ceq '/subscriptions/00000000-0000-0000-0000-000000000001/providers/Microsoft.Consumption/marketplaces?api-version=2024-08-01&$skiptoken=b' -and [string]::IsNullOrEmpty($Uri) }
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly -ParameterFilter { -not [string]::IsNullOrEmpty($Uri) }
    }

    It 'stops at the page cap when the list offers more pages' {
        Mock Invoke-AzRestMethod {
            $script:Calls++
            New-Page -Records @(New-RecordJson) -NextLink ('https://management.azure.com/x/list?$skiptoken={0}' -f $script:Calls)
        }

        { Invoke-ArmGetAllPages -Path '/x/list' -MaxPages 3 } | Should -Throw '*more than 3 pages*'

        Should -Invoke Invoke-AzRestMethod -Times 3 -Exactly
    }

    It 'reads a 204 answer as no Marketplace usage' {
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 204; Content = '' } }

        @(Read-Marketplace).Count | Should -Be 0

        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Severity -eq 'Warning' }
    }

    # The HttpRequestException constructor that takes a status is on .NET 5 and
    # later only; on PowerShell 7.0 (.NET Core 3.1) the failure must still be built.
    It 'throws an answer of HTTP <Status> as an HttpRequestException with its status and error code' -ForEach @(
        @{ Status = 400; Code = 'SubscriptionTypeNotSupported'; Unsupported = $true }
        @{ Status = 403; Code = 'AuthorizationFailed'; Unsupported = $false }
        @{ Status = 503; Code = 'ServiceUnavailable'; Unsupported = $false }
    ) {
        $script:Answer = [pscustomobject]@{ StatusCode = $Status; Content = ('{"error":{"code":"' + $Code + '","message":"stand-in"}}') }
        Mock Invoke-AzRestMethod { $script:Answer }
        $Thrown = $null
        try { $null = Invoke-ArmGetAllPages -Path '/x/list' -TimeoutKind 'Consumption' } catch { $Thrown = $_.Exception }

        $Thrown | Should -BeOfType [System.Net.Http.HttpRequestException]
        $Thrown.Message | Should -BeLike "GET /x/list returned HTTP $($Status):*"
        Get-ConsumptionErrorStatusCode -Exception $Thrown | Should -Be $Status
        @($Thrown.Data['RdaArmErrorCodes']) | Should -Contain $Code
        Test-MarketplaceOfferUnsupported -Exception $Thrown | Should -Be $Unsupported
    }
}

Describe 'Marketplace usage read: records, accounts and the filter' {
    BeforeEach {
        $script:ResourceIdDictionary = @{}
        $Global:RdaNetworkDown = $false
        $script:ResourceGroup = $null
        $script:Records = @(New-RecordJson $script:AccountId)
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Wait-RdaNetworkRecovery { $false }
        Mock Invoke-AzRestMethod { Get-StandInAnswer -Path $Path -Records $script:Records }
    }

    AfterEach {
        $script:ResourceGroup = $null
    }

    It 'keeps a record under -ResourceGroup <Group> by its resource group segment only: <Rows> row(s)' -ForEach @(
        @{ Group = 'rg-ai'; Rows = 1 }
        @{ Group = 'RG-AI'; Rows = 1 }
        @{ Group = 'accounts'; Rows = 0 }
        @{ Group = 'providers'; Rows = 0 }
        @{ Group = 'Microsoft.CognitiveServices'; Rows = 0 }
        @{ Group = '00000000-0000-0000-0000-000000000001'; Rows = 0 }
    ) {
        $script:ResourceGroup = $Group

        @(Read-Marketplace).Count | Should -Be $Rows
    }

    It 'reads the region and deployments of a Foundry account only' {
        $script:Records = @((New-RecordJson '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-web/providers/Microsoft.Web/sites/site-1'), (New-RecordJson $script:AccountId))

        $Rows = @(Read-Marketplace)

        $Rows.Count | Should -Be 2
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly -ParameterFilter { $Path -like '*Microsoft.Web/sites*' }
        Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly -ParameterFilter { $Path -like '*/accounts/foundry-1*' }
        @($Rows | Where-Object { $_.ResourceLocation -ceq 'westus3' }).Count | Should -Be 1
    }

    It 'reads no account whose records the -ResourceGroup leaves out' {
        $script:ResourceGroup = 'rg-other'

        @(Read-Marketplace).Count | Should -Be 0

        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Path -like $script:MarketplacePath }
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly -ParameterFilter { $Path -like '*/accounts/*' }
    }

    It 'writes the dates of the filter as Gregorian ones in culture <Culture>' -ForEach @(
        @{ Culture = 'th-TH' }
        @{ Culture = 'ar-SA' }
        @{ Culture = 'fa-IR' }
    ) {
        $script:Records = @()
        $Filter = [uri]::EscapeDataString("properties/usageStart ge '2026-11-01T00:00:00Z' and properties/usageEnd le '2026-12-01T00:00:00Z'")
        $script:ExpectedPath = '/subscriptions/{0}/providers/Microsoft.Consumption/marketplaces?api-version=2024-08-01&$filter={1}' -f $script:SubId, $Filter
        $Saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $null = Read-Marketplace
        }
        finally
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $Saved
        }

        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Path -ceq $script:ExpectedPath }
    }
}

Describe 'Marketplace usage read: the consumption file' {
    It 'writes the header of an empty consumption file with the columns of the rows' {
        $If = @($script:ScriptAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.IfStatementAst] -and $N.Clauses[0].Item1.Extent.Text -match '\$ConsumptionEmpty' }, $true))
        $If.Count | Should -Be 1
        $Saved = $Global:ConsumptionFileCsv
        try
        {
            $Global:ConsumptionFileCsv = Join-Path $TestDrive 'EmptyConsumption.csv'
            & ([scriptblock]::Create((@($If[0].Clauses[0].Item2.Statements | ForEach-Object { $_.Extent.Text }) -join "`n")))
            (Get-Content -LiteralPath $Global:ConsumptionFileCsv -TotalCount 1).TrimStart([char]0xFEFF) |
                Should -BeExactly 'InstanceData,MeterCategory,MeterId,MeterName,MeterRegion,MeterSubCategory,Quantity,Unit,UsageStartTime,UsageEndTime,ResourceId,ResourceLocation,ConsumptionMeter,ReservationId,ReservationOrderId,Tags,DeploymentSku'
        }
        finally
        {
            $Global:ConsumptionFileCsv = $Saved
        }
    }

    It 'appends the Marketplace rows to the file at its exact path, wildcard characters and all' {
        $Saved = $Global:ConsumptionFileCsv
        try
        {
            $Folder = Join-Path $TestDrive 'brackets'
            $null = New-Item -ItemType Directory -Path $Folder
            # The file a wildcard path 'Consumption[1].csv' would name instead.
            $Decoy = Join-Path $Folder 'Consumption1.csv'
            [System.IO.File]::WriteAllText($Decoy, 'decoy')
            $Global:ConsumptionFileCsv = Join-Path $Folder 'Consumption[1].csv'
            $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-RecordJson | ConvertFrom-Json)

            Export-MarketplaceConsumption -Rows @($Row) | Should -Be 1

            [System.IO.File]::ReadAllText($Decoy) | Should -BeExactly 'decoy'
            @([System.IO.File]::ReadAllLines($Global:ConsumptionFileCsv)).Count | Should -Be 2
        }
        finally
        {
            $Global:ConsumptionFileCsv = $Saved
        }
    }
}

Describe 'Marketplace usage read: consumption complete or not' {
    BeforeAll {
        . ([scriptblock]::Create($script:PhaseText))
        function Test-DataPlaneAuthReady { param([string]$Phase) $null = $Phase; $true }
        function Set-AzContext { param($Subscription, $Context, $Scope) $null = $Subscription, $Context, $Scope }
        function Get-UsageAggregates { param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken, $DefaultProfile) $null = $ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken, $DefaultProfile }
    }

    BeforeEach {
        $script:SavedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $script:SavedUICulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        $Global:RdaNetworkDown = $false
        $Global:Subscriptions = @([pscustomobject]@{ Id = $script:SubId; Name = 'Alpha' })
        $Global:ConsumptionFileCsv = Join-Path $TestDrive ('consumption-{0}.csv' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Global:ConsumptionRecordCount = $null
        $Global:ConsumptionFailedSubs = $null
        $Global:MarketplaceNotOfferedSubs = $null
        $script:SubscriptionID = $script:SubId
        $script:ConsumptionWindow = [pscustomobject]@{ Start = [datetime]'2026-11-01'; End = [datetime]'2026-12-01' }
        $script:ResourceGroup = $null
        $script:Obfuscate = [switch]$false
        $script:ResourceIdDictionary = @{}
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Wait-RdaNetworkRecovery { $false }
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null } }
        # No usage in the last reported day read on its own (ConsumptionDataCheck.Tests.ps1 covers it).
        Mock Read-ConsumptionDay { [pscustomobject]@{ Settled = $true; Reason = ''; RowSum = New-ConsumptionRowSum; Days = 1 } } -ParameterFilter { $RetryOnce }
    }

    AfterEach {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $script:SavedCulture
        [System.Threading.Thread]::CurrentThread.CurrentUICulture = $script:SavedUICulture
    }

    It 'marks the consumption incomplete when the read fails for <Case>' -ForEach @(
        @{ Case = 'a server error after its retries'; Status = 503; Facts = 'exception=System.Net.Http.HttpRequestException status=503' }
        @{ Case = 'a refused call'; Status = 403; Facts = 'exception=System.Net.Http.HttpRequestException status=403' }
        @{ Case = 'a bad request with another error code'; Status = 400; Facts = 'exception=System.Net.Http.HttpRequestException status=400' }
    ) {
        $script:Status = $Status
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = $script:Status; Content = '{"error":{"code":"BadRequest","message":"stand-in"}}' } }

        GetResorceConsumption

        $Entries = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Entries.Count | Should -Be 1
        $Entries[0].Id | Should -Be $script:SubId
        $Entries[0].Complete | Should -BeFalse
        $Entries[0].Message | Should -BeLike "Marketplace usage could not be read: GET /subscriptions/*returned HTTP $Status*(this subscription's consumption is INCOMPLETE)"
        $Entries[0].Facts | Should -BeExactly $Facts
        # The list a direct run's exit code 3 and the wrapper's retry list are read from.
        (@(Get-ConsumptionMissingEntries -Entries $Global:ConsumptionFailedSubs -RunSubscriptions $Global:Subscriptions) | ForEach-Object { [string]$_.Id }) -join ',' | Should -BeExactly $script:SubId
    }

    It 'marks the consumption incomplete when the sign-in is lost' {
        Mock Invoke-AzRestMethod { throw [System.Management.Automation.PSInvalidOperationException]::new('Run Connect-AzAccount to login.') }

        GetResorceConsumption

        $Entries = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Entries.Count | Should -Be 1
        $Entries[0].Message | Should -BeLike '*Run Connect-AzAccount to login.*INCOMPLETE*'
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -Because 'a sign-in that cannot be used fails the same way again'
    }

    It 'keeps a failed usage page and a failed Marketplace read in one entry' {
        Mock Get-UsageAggregates { throw (New-TestStatusHttpException -Message 'stand-in: usage refused' -Status Forbidden) }
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 503; Content = '{"error":{"code":"ServiceUnavailable","message":"stand-in"}}' } }

        GetResorceConsumption

        $Entries = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Entries.Count | Should -Be 1
        $Entries[0].Message | Should -BeLike 'stand-in: usage refused (stopped at consumption page 1*; Marketplace usage could not be read: *HTTP 503*'
        $Entries[0].Facts | Should -BeExactly 'exception=System.Net.Http.HttpRequestException status=403'
    }

    It 'does not mark an offer without the Marketplace usage API incomplete (<Case>)' -ForEach @(
        @{ Case = 'SubscriptionTypeNotSupported'; Content = '{"error":{"code":"SubscriptionTypeNotSupported","message":"stand-in"}}' }
        @{ Case = 'DisallowedOperation in the details'; Content = '{"error":{"code":"BadRequest","message":"stand-in","details":[{"code":"DisallowedOperation","message":"stand-in"}]}}' }
    ) {
        $script:Content = $Content
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 400; Content = $script:Content } }

        GetResorceConsumption

        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -like 'Marketplace consumption: the offer of Alpha has no Marketplace usage API (Azure answered HTTP 400)*' }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Severity -eq 'Warning' }
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace consumption: Microsoft gives no Marketplace usage list for the plan of Alpha, so its Marketplace usage is not in the file.' }
        @($Global:MarketplaceNotOfferedSubs | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.Id, $_.Plan }) | Should -Be @('Alpha|{0}|' -f $script:SubId)
    }

    It 'does not mark a refused subscription incomplete when its billing agreement is <Agreement> (HTTP <Status>)' -ForEach @(
        @{ Status = 403; Agreement = 'MicrosoftCustomerAgreement'; Plan = 'Microsoft Customer Agreement' }
        @{ Status = 400; Agreement = 'MicrosoftPartnerAgreement'; Plan = 'Microsoft Partner Agreement' }
        @{ Status = 404; Agreement = 'MicrosoftCustomerAgreement'; Plan = 'Microsoft Customer Agreement' }
    ) {
        $script:Status, $script:Agreement, $script:Plan = $Status, $Agreement, $Plan
        Mock Invoke-AzRestMethod {
            if ($Path -like '*/billingProperty/*') { return [pscustomobject]@{ StatusCode = 200; Content = ('{"properties":{"billingAccountAgreementType":"' + $script:Agreement + '"}}') } }
            [pscustomobject]@{ StatusCode = $script:Status; Content = '{"error":{"code":"IndirectCostDisabled","message":"stand-in"}}' }
        }

        # PowerShell writes an error that leaves a function into a running transcript, also when it is caught. This refusal is no failure.
        $Transcript = Join-Path $TestDrive ('transcript-{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $null = Start-Transcript -LiteralPath $Transcript -UseMinimalHeader
        try { GetResorceConsumption }
        finally { $null = Stop-Transcript }
        [System.IO.File]::ReadAllText($Transcript) | Should -Not -Match 'TerminatingError'

        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        @($Global:MarketplaceNotOfferedSubs | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.Id, $_.Plan }) | Should -Be @('Alpha|{0}|{1}' -f $script:SubId, $Plan)
        Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'GET' -and $Path -ceq ('/subscriptions/{0}/providers/Microsoft.Billing/billingProperty/default?api-version=2024-04-01' -f $script:SubId) }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq ('Marketplace consumption: the offer of Alpha has no Marketplace usage API (Azure answered HTTP {0}), so it has no Marketplace rows; this is not a failed read.' -f $script:Status) }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq ('Marketplace consumption: Microsoft gives no Marketplace usage list for the plan of Alpha ({0}), so its Marketplace usage is not in the file.' -f $script:Plan) }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Severity -eq 'Warning' }
    }

    It 'marks a refused subscription incomplete when its billing agreement <Case>' -ForEach @(
        @{ Case = 'is an Enterprise Agreement'; BillingStatus = 200; Billing = '{"properties":{"billingAccountAgreementType":"EnterpriseAgreement"}}' }
        @{ Case = 'is one of the pay-as-you-go plans'; BillingStatus = 200; Billing = '{"properties":{"billingAccountAgreementType":"MicrosoftOnlineServicesProgram"}}' }
        @{ Case = 'is another'; BillingStatus = 200; Billing = '{"properties":{"billingAccountAgreementType":"Other"}}' }
        @{ Case = 'is not in the answer'; BillingStatus = 200; Billing = '{"properties":{}}' }
        @{ Case = 'comes in an answer that is not JSON'; BillingStatus = 200; Billing = 'MicrosoftCustomerAgreement' }
        @{ Case = 'comes with a refusal'; BillingStatus = 403; Billing = '{"properties":{"billingAccountAgreementType":"MicrosoftCustomerAgreement"}}' }
        @{ Case = 'gets no answer'; BillingStatus = 0; Billing = '' }
    ) {
        $script:BillingStatus, $script:Billing = $BillingStatus, $Billing
        Mock Invoke-AzRestMethod {
            if ($Path -like '*/billingProperty/*')
            {
                if ($script:BillingStatus -eq 0) { throw [System.Management.Automation.PSInvalidOperationException]::new('Run Connect-AzAccount to login.') }
                return [pscustomobject]@{ StatusCode = $script:BillingStatus; Content = $script:Billing }
            }
            [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"IndirectCostDisabled","message":"stand-in"}}' }
        }

        GetResorceConsumption

        $Entries = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Entries.Count | Should -Be 1
        $Entries[0].Message | Should -BeLike "Marketplace usage could not be read: GET /subscriptions/*/marketplaces*returned HTTP 403*(this subscription's consumption is INCOMPLETE)"
        @($Global:MarketplaceNotOfferedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly
    }

    It 'does not ask for the billing agreement when the read ends with <Case>' -ForEach @(
        @{ Case = 'a refusal for want of the right'; Status = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"stand-in"}}'; Calls = 1 }
        @{ Case = 'a refusal for want of the right, named in the details'; Status = 403; Content = '{"error":{"code":"Forbidden","message":"stand-in","details":[{"code":"AuthorizationFailed"}]}}'; Calls = 1 }
        @{ Case = 'a refusal with no code'; Status = 403; Content = 'not JSON'; Calls = 1 }
        @{ Case = 'a sign-in that is not taken'; Status = 401; Content = '{"error":{"code":"InvalidAuthenticationToken","message":"stand-in"}}'; Calls = 1 }
        @{ Case = 'throttling'; Status = 429; Content = '{"error":{"code":"TooManyRequests","message":"stand-in"}}'; Calls = 4 }
        @{ Case = 'Azure is busy (503)'; Status = 503; Content = '{"error":{"code":"ServiceUnavailable","message":"stand-in"}}'; Calls = 4 }
    ) {
        $script:Status, $script:Content = $Status, $Content
        Mock Invoke-AzRestMethod {
            if ($Path -like '*/billingProperty/*') { return [pscustomobject]@{ StatusCode = 200; Content = '{"properties":{"billingAccountAgreementType":"MicrosoftCustomerAgreement"}}' } }
            [pscustomobject]@{ StatusCode = $script:Status; Content = $script:Content }
        }

        GetResorceConsumption

        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 1
        @($Global:MarketplaceNotOfferedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        Should -Invoke Invoke-AzRestMethod -Times $Calls -Exactly
    }

    It 'writes the header and row bytes of a good read, and marks nothing incomplete' {
        Mock Invoke-AzRestMethod { New-Page -Records @(New-RecordJson) }

        GetResorceConsumption

        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $Global:ConsumptionRecordCount | Should -Be 1
        $Lines = @(Get-Content -LiteralPath $Global:ConsumptionFileCsv)
        $Lines.Count | Should -Be 2
        $Lines[0] | Should -BeExactly '"InstanceData","MeterCategory","MeterId","MeterName","MeterRegion","MeterSubCategory","Quantity","Unit","UsageStartTime","UsageEndTime","ResourceId","ResourceLocation","ConsumptionMeter","ReservationId","ReservationOrderId","Tags","DeploymentSku"'
        $Lines[1] | Should -BeExactly '"{""Microsoft.Resources"":{""ResourceUri"":"""",""Location"":"""",""additionalInfo"":{}}}","SaaS","claude-consumption-units","Claude in Microsoft Foundry (Anthropic hosted) - claude-ccu-anthropic-hosted-plan - claude-consumption-units","","Claude in Microsoft Foundry (Anthropic hosted)","12.5","per 1 ccu","11/21/2026 12:00:00 AM","11/21/2026 11:59:59 PM","","","","","","{""model"":""claude-sonnet-5"",""usage_type"":""input-tokens""}",""'
    }

    It 'says in the log how many Marketplace records are an estimate, and writes the file as without the mark (<Case>)' -ForEach @(
        @{ Case = 'a whole pull'; Refused = $false; Written = ' written.' }
        @{ Case = 'a pull that stops'; Refused = $true; Written = ' written before the usage pull stopped.' }
    ) {
        $script:Page = New-Page -Records @(New-RecordJson)
        Mock Invoke-AzRestMethod { $script:Page }
        if ($Refused) { Mock Get-UsageAggregates { throw (New-TestStatusHttpException -Message 'stand-in: usage refused' -Status Forbidden) } }
        GetResorceConsumption
        $Plain = [string](Get-Content -LiteralPath $Global:ConsumptionFileCsv -Raw -ErrorAction SilentlyContinue)
        Remove-Item -LiteralPath $Global:ConsumptionFileCsv -ErrorAction SilentlyContinue
        $script:Page.Content = $script:Page.Content.Replace('"properties":{', '"properties":{"isEstimated":true,')

        GetResorceConsumption

        [string](Get-Content -LiteralPath $Global:ConsumptionFileCsv -Raw -ErrorAction SilentlyContinue) | Should -BeExactly $Plain
        $script:Like = 'Marketplace usage of Alpha: 1 record(s) read, *{0} Azure marks 1 of these records as an estimate, which can still change.' -f $Written
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -like $script:Like }
        Should -Invoke Write-Log -Times 2 -Exactly -ParameterFilter { $Message -like 'Marketplace usage of Alpha: *' }
    }

    It 'leaves out a bare usage row of the day a Marketplace row covers, and keeps one of a day it does not' {
        Mock Invoke-AzRestMethod { Get-StandInAnswer -Path $Path -Records @(New-RecordJson $script:AccountId) }
        Mock Get-UsageAggregates { [pscustomobject]@{ UsageAggregations = @((New-BareUsageRow ([datetime]'2026-11-20')), (New-BareUsageRow ([datetime]'2026-11-21'))); ContinuationToken = $null } }

        GetResorceConsumption

        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $Rows = @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv)
        $Rows.Count | Should -Be 2
        $Bare = @($Rows | Where-Object { $_.MeterCategory -ceq '' })
        $Bare.Count | Should -Be 1
        $Bare[0].UsageStartTime | Should -BeExactly '11/20/2026 12:00:00 AM'
        @($Rows | Where-Object { $_.MeterCategory -ceq 'SaaS' }).Count | Should -Be 1
        $Global:ConsumptionRecordCount | Should -Be 2
    }

    # Each record holds 12.5. The usage rows a record covers are left out for it, so what they hold on top of the records is in the file in no form.
    It 'names the usage that Azure sent on top of what the Marketplace records of its resource, meter and day hold: <Case>' -ForEach @(
        @{ Case = 'the usage row has as much'; Bare = @(12.5); Records = 1; Over = '' }
        @{ Case = 'two usage rows add up to as much'; Bare = @(12.2, 0.3); Records = 1; Over = '' }
        @{ Case = 'the usage row has less, as on a day that is there in part'; Bare = @(10); Records = 1; Over = '' }
        @{ Case = 'the last digits differ'; Bare = @(12.500000000001); Records = 1; Over = '' }
        @{ Case = 'two records for two usage rows'; Bare = @(20, 5); Records = 2; Over = '' }
        @{ Case = 'no usage row'; Bare = @(); Records = 1; Over = '' }
        @{ Case = 'a usage row has no record'; Bare = @(12.5, 3.25); Records = 1; Over = '1 resource and day pair(s), 3.25 of meter claude-consumption-units' }
        @{ Case = 'the same in a masked run'; Bare = @(12.5, 3.25); Records = 1; Over = '1 resource and day pair(s), 3.25 of meter claude-consumption-units'; Masked = $true }
        @{ Case = 'on two days'; Bare = @(13, 14); Records = 1; Days = 2; Over = '2 resource and day pair(s), 2 of meter claude-consumption-units' }
        @{ Case = 'the pull stops, so the rows are not all known'; Bare = @(12.5, 3.25); Records = 1; Over = ''; Stops = $true }
    ) {
        function Get-ObfuscatedResourceId { param([string]$ResourceId) 'masked-{0}' -f $ResourceId.Length }
        $script:Obfuscate = [switch][bool]$Masked
        $script:List = @(foreach ($Number in 1..$Records) { New-RecordJson $script:AccountId })
        if ($Days) { $script:List += (New-RecordJson $script:AccountId).Replace('2026-11-21', '2026-11-22') }
        Mock Invoke-AzRestMethod { Get-StandInAnswer -Path $Path -Records $script:List }
        $script:Usage = @(foreach ($Quantity in $Bare) { $Row = New-BareUsageRow ([datetime]'2026-11-21'); $Row.Properties.Quantity = $Quantity; $Row })
        if ($Days) { $script:Usage[1].Properties.UsageStartTime = [datetime]'2026-11-22' }
        $script:Stops = [bool]$Stops
        Mock Get-UsageAggregates {
            if ($ContinuationToken) { throw (New-TestStatusHttpException -Message 'stand-in: usage refused' -Status Forbidden) }
            [pscustomobject]@{ UsageAggregations = $script:Usage; ContinuationToken = $(if ($script:Stops) { 'page-2' }) }
        }

        GetResorceConsumption

        # The file is the same with the line as without it: the records, and no row of their usage rows.
        @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv | ForEach-Object { '{0} {1}' -f $_.MeterCategory, $_.Quantity }) | Should -Be (@('SaaS 12.5') * $script:List.Count)
        @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count | Should -Be ([int][bool]$Stops)
        $script:Told = 'Marketplace usage: Azure sent more usage than its Marketplace records hold, and the rest is not in the file: {0}.' -f $Over
        Should -Invoke Write-Log -Times ([int]($Over -ne '')) -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq $script:Told }
        Should -Invoke Write-Log -Times ([int]($Over -ne '')) -Exactly -ParameterFilter { $Message -like 'Marketplace usage: *' }
    }

    It 'marks the consumption incomplete, and reads the usage pages, when a Marketplace row cannot be built' {
        Mock Invoke-AzRestMethod { New-Page -Records @(New-RecordJson) }
        Mock ConvertTo-MarketplaceConsumptionRow { throw 'stand-in: the row could not be built' }

        GetResorceConsumption

        $Entries = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Entries.Count | Should -Be 1
        $Entries[0].Message | Should -BeLike "Marketplace usage could not be read: stand-in: the row could not be built (this subscription's consumption is INCOMPLETE)"
        Should -Invoke Get-UsageAggregates -Times 1 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -like '*could not read Marketplace usage for ''Alpha''*' }
    }

    It 'marks the consumption incomplete when the Marketplace read itself stops' {
        Mock Get-MarketplaceConsumptionRows { throw 'stand-in: the read stopped' }

        GetResorceConsumption

        $Entries = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ })
        $Entries.Count | Should -Be 1
        $Entries[0].Message | Should -BeLike "stand-in: the read stopped (stopped at consumption page 0, after 0 record(s); this subscription's consumption is INCOMPLETE)"
        $Entries[0].Complete | Should -BeFalse
    }
}

Describe 'Marketplace usage read: records without a meter id' {
    BeforeAll {
        . ([scriptblock]::Create($script:PhaseText))
        function Test-DataPlaneAuthReady { param([string]$Phase) $null = $Phase; $true }
        function Set-AzContext { param($Subscription, $Context, $Scope) $null = $Subscription, $Context, $Scope }
        function Get-UsageAggregates { param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken, $DefaultProfile) $null = $ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken, $DefaultProfile }

        # A record as Azure sends it without a meter id or tags. The amount is JSON text.
        function script:New-NoMeterRecordJson([string]$Amount, [string]$Resource = $script:AccountId, [string]$Start = '2026-11-21T00:00:00.0000000Z', [string]$End = '2026-11-21T23:59:59.0000000Z')
        {
            '{"properties":{"offerName":"Claude in Microsoft Foundry (Anthropic hosted)","planName":"claude-ccu-anthropic-hosted-plan","unitOfMeasure":"per 1 ccu","consumedQuantity":' + $Amount + ',"isRecurringCharge":false,"usageStart":"' + $Start + '","usageEnd":"' + $End + '","instanceId":"' + $Resource + '"}}'
        }
        $script:PlanCharge = '{"properties":{"planName":"claude-ccu-anthropic-hosted-plan","consumedQuantity":1,"isRecurringCharge":true,"usageStart":"2026-11-21T00:00:00.0000000Z","usageEnd":"2026-11-21T23:59:59.0000000Z","instanceId":"/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-ai/providers/Microsoft.SaaS/resources/saas-1"}}'

        # Usage rows as Get-UsageAggregates gives them, times of kind Utc: the bare row of
        # Marketplace usage, and a row of a virtual machine.
        function script:New-UsageRow([decimal]$Quantity, [string]$Category = '', [string]$Day = '2026-11-21')
        {
            $Start = [datetime]::SpecifyKind([datetime]::ParseExact($Day, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture), [System.DateTimeKind]::Utc)
            $Row = New-BareUsageRow $Start
            $Row.Properties.Quantity = $Quantity
            if ($Category)
            {
                $Row.Properties.InstanceData = '{"Microsoft.Resources":{"resourceUri":"/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-ai/providers/Microsoft.Compute/virtualMachines/vm-1","location":"westus3"}}'
                $Row.Properties.MeterCategory = $Category; $Row.Properties.MeterId = 'meter-vm'; $Row.Properties.MeterName = 'D2s v3'; $Row.Properties.Unit = '1 Hour'
            }
            $Row
        }
        # The file, row by row: category (or 'bare') and quantity.
        function script:Get-FileRows
        {
            @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv | ForEach-Object { '{0} {1}' -f $(if ($_.MeterCategory) { $_.MeterCategory } else { 'bare' }), $_.Quantity }) -join ', '
        }
        function script:Get-FailedEntries { @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }) }
        $script:SaasLine = '"{""Microsoft.Resources"":{""ResourceUri"":""' + $script:AccountId + '"",""Location"":""westus3"",""additionalInfo"":{}}}","SaaS","claude-consumption-units","Claude in Microsoft Foundry (Anthropic hosted) - claude-ccu-anthropic-hosted-plan - claude-consumption-units","","Claude in Microsoft Foundry (Anthropic hosted)","{0}","per 1 ccu","11/21/2026 12:00:00 AM","11/22/2026 12:00:00 AM","' + $script:AccountId + '","westus3","","","","",""'
    }

    BeforeEach {
        $script:SavedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $script:SavedUICulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        $Global:RdaNetworkDown = $false
        $Global:Subscriptions = @([pscustomobject]@{ Id = $script:SubId; Name = 'Alpha' })
        $Global:ConsumptionFileCsv = Join-Path $TestDrive ('nometer-{0}.csv' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Global:ConsumptionRecordCount = $null
        $Global:ConsumptionFailedSubs = $null
        $Global:MarketplaceNotOfferedSubs = $null
        $script:SubscriptionID = $script:SubId
        $script:ConsumptionWindow = [pscustomobject]@{ Start = [datetime]'2026-11-01'; End = [datetime]'2026-12-01' }
        $script:ResourceGroup = $null
        $script:Obfuscate = [switch]$false
        $script:ResourceIdDictionary = @{}
        $script:Records = @(New-NoMeterRecordJson '12.5')
        # The usage pages in order; each but the last carries a next-page marker.
        $script:Pages = @()
        $script:PageAt = 0
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Wait-RdaNetworkRecovery { $false }
        Mock Invoke-AzRestMethod { Get-StandInAnswer -Path $Path -Records $script:Records }
        # No usage in the last reported day read on its own (ConsumptionDataCheck.Tests.ps1 covers it).
        Mock Read-ConsumptionDay { [pscustomobject]@{ Settled = $true; Reason = ''; RowSum = New-ConsumptionRowSum; Days = 1 } } -ParameterFilter { $RetryOnce }
        Mock Get-UsageAggregates {
            $Page = $script:Pages[$script:PageAt]
            $script:PageAt++
            [pscustomobject]@{ UsageAggregations = @($Page); ContinuationToken = $(if ($script:PageAt -lt $script:Pages.Count) { 'marker-{0}' -f $script:PageAt } else { $null }) }
        }
    }

    AfterEach {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $script:SavedCulture
        [System.Threading.Thread]::CurrentThread.CurrentUICulture = $script:SavedUICulture
        $script:ResourceGroup = $null
        $script:Obfuscate = [switch]$false
    }

    It 'writes the record in place of its bare usage row, with the meter id, quantity and times of that row' {
        $script:Records = @((New-NoMeterRecordJson '12.5'), $script:PlanCharge)
        $Bare = New-UsageRow 0
        # The usage row's own digits stay: 12.50, where the list has 12.5.
        $Bare.Properties.Quantity = [decimal]::Parse('12.50', [cultureinfo]::InvariantCulture)
        $script:Pages = @(, @((New-UsageRow 1 'Virtual Machines'), $Bare, (New-UsageRow 2 'Virtual Machines')))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'Virtual Machines 1, Virtual Machines 2, SaaS 12.50'
        $Global:ConsumptionRecordCount | Should -Be 3
        @(Get-Content -LiteralPath $Global:ConsumptionFileCsv)[3] | Should -BeExactly $script:SaasLine.Replace('{0}', '12.50')
        $Rows = @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv)
        $Rows[2].UsageStartTime | Should -BeExactly $Rows[0].UsageStartTime
        $Rows[2].UsageEndTime | Should -BeExactly $Rows[0].UsageEndTime
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace records found: 2...' }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace usage of Alpha: 2 record(s) read, 1 written, 1 not written: 1 monthly plan charge(s), 0 with no matching usage row.' }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Severity -eq 'Warning' }
    }

    It 'finds the bare row of a record on the last of three pages, and writes it after them' {
        $script:Pages = @(@(New-UsageRow 1 'Virtual Machines'), @(New-UsageRow 2 'Virtual Machines'), @((New-UsageRow 12.5), (New-UsageRow 3 'Virtual Machines')))

        GetResorceConsumption

        Should -Invoke Get-UsageAggregates -Times 3 -Exactly
        Get-FileRows | Should -BeExactly 'Virtual Machines 1, Virtual Machines 2, Virtual Machines 3, SaaS 12.5'
        $Global:ConsumptionRecordCount | Should -Be 4
    }

    It 'takes the row of the meter the plan has on its other days when two rows differ only in their meter: <Case>' -ForEach @(
        @{ Case = 'the other day has a record with no meter id'; OtherDay = 'waiting'; Day = '2026-11-22'; Meters = @('meter-x', 'claude-consumption-units'); Taken = 'claude-consumption-units'; Left = 'meter-x' }
        @{ Case = 'the other day comes first'; OtherDay = 'waiting'; Day = '2026-11-20'; Meters = @('meter-x', 'claude-consumption-units'); Taken = 'claude-consumption-units'; Left = 'meter-x' }
        @{ Case = 'the other day has a record with a meter id'; OtherDay = 'metered'; Day = '2026-11-22'; Meters = @('meter-x', 'claude-consumption-units'); Taken = 'claude-consumption-units'; Left = 'meter-x' }
        @{ Case = 'the row of the plan is the first'; OtherDay = 'waiting'; Day = '2026-11-22'; Meters = @('claude-consumption-units', 'meter-x'); Taken = 'claude-consumption-units'; Left = 'meter-x' }
        @{ Case = 'no other day of the plan: the first row'; OtherDay = 'none'; Day = ''; Meters = @('meter-x', 'claude-consumption-units'); Taken = 'meter-x'; Left = 'claude-consumption-units' }
        @{ Case = 'another plan has the meter: the first row'; OtherDay = 'another'; Day = '2026-11-22'; Meters = @('meter-x', 'claude-consumption-units'); Taken = 'meter-x'; Left = 'claude-consumption-units' }
        @{ Case = 'the plan has both meters: the first row'; OtherDay = 'both'; Day = '2026-11-22'; Meters = @('meter-x', 'claude-consumption-units'); Taken = 'meter-x'; Left = 'claude-consumption-units' }
        @{ Case = 'the plan has two of three meters: the first row'; OtherDay = 'both'; Day = '2026-11-22'; Meters = @('meter-y', 'meter-x', 'claude-consumption-units'); Taken = 'meter-y'; Left = 'meter-x', 'claude-consumption-units' }
        @{ Case = 'the plan has the meter on the same day only: the first row'; OtherDay = 'metered'; Day = '2026-11-21'; Meters = @('meter-x', 'claude-consumption-units'); Taken = 'meter-x'; Left = 'claude-consumption-units' }
    ) {
        $script:Records = @(New-NoMeterRecordJson '12.5')
        $Rows = @(foreach ($Meter in $Meters) { $Row = New-UsageRow 12.5; $Row.Properties.MeterId = $Meter; $Row })
        $Start = $Day + 'T00:00:00Z'
        $End = $Day + 'T23:59:59Z'
        $OtherRow = if ($Day) { New-UsageRow 8 -Day $Day }
        switch ($OtherDay)
        {
            'waiting' { $script:Records += New-NoMeterRecordJson '8' -Start $Start -End $End }
            'both'
            {
                $script:Records += New-NoMeterRecordJson '8' -Start $Start -End $End
                $script:Records += New-NoMeterRecordJson '9' -Start $Start -End $End
                $Row = New-UsageRow 9 -Day $Day
                $Row.Properties.MeterId = 'meter-x'
                $OtherRow = @($OtherRow, $Row)
            }
            'another' { $script:Records += (New-NoMeterRecordJson '8' -Start $Start -End $End).Replace('claude-ccu-anthropic-hosted-plan', 'another-plan') }
            'metered'
            {
                $script:Records += (New-NoMeterRecordJson '8' -Start $Start -End $End).Replace('"consumedQuantity"', '"meterId":"claude-consumption-units","consumedQuantity"')
            }
        }
        $script:Pages = @(, @($Rows + @($OtherRow | Where-Object { $null -ne $_ })))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        $Written = @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv | Where-Object { $_.Quantity -ceq '12.5' })
        $Written.Count | Should -Be $Meters.Count
        @($Written | Where-Object { $_.MeterCategory -ceq 'SaaS' }).MeterId | Should -BeExactly $Taken
        @($Written | Where-Object { $_.MeterCategory -ceq '' }).MeterId | Should -BeExactly $Left
        $Global:ConsumptionRecordCount | Should -Be ($Meters.Count + @($OtherRow | Where-Object { $null -ne $_ }).Count)
    }

    It 'matches with the rows read so far when it holds <Limit> row(s), and writes each usage once' -ForEach @(
        @{ Limit = 1; File = 'Virtual Machines 1, SaaS 12.5, bare 12.5, Virtual Machines 2, bare 12.5, Virtual Machines 3' }
        @{ Limit = 2; File = 'Virtual Machines 1, Virtual Machines 2, SaaS 12.5, bare 12.5, bare 12.5, Virtual Machines 3' }
        @{ Limit = 100; File = 'Virtual Machines 1, Virtual Machines 2, Virtual Machines 3, SaaS 12.5, bare 12.5, bare 12.5' }
    ) {
        $script:Pages = @(1..3 | ForEach-Object { , @((New-UsageRow 12.5), (New-UsageRow $_ 'Virtual Machines')) })

        GetResorceConsumption -MaxHeldRows $Limit

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly $File
        $Global:ConsumptionRecordCount | Should -Be 6
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace usage of Alpha: 1 record(s) read, 1 written.' }
    }

    It 'writes a held row that no record takes as it writes every bare row: <Case>' -ForEach @(
        @{ Case = 'plain'; Masked = $false }
        @{ Case = 'masked'; Masked = $true }
    ) {
        function Get-ObfuscatedResourceId { param([string]$ResourceId) 'masked-{0}' -f $ResourceId.Length }
        . ([scriptblock]::Create((@($script:ScriptAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Protect-RdaUsageRow' }, $true)) | ForEach-Object { $_.Extent.Text }) -join "`n"))
        $script:Obfuscate = [switch]$Masked
        # The row of the day before has no record, so it is written with its page.
        $script:Pages = @(, @((New-UsageRow 12.5), (New-UsageRow 12.5), (New-UsageRow 12.5 -Day '2026-11-20')))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'bare 12.5, SaaS 12.5, bare 12.5'
        $Lines = @(Get-Content -LiteralPath $Global:ConsumptionFileCsv)
        $Lines[3] | Should -BeExactly $Lines[1].Replace('11/21/2026', '11/22/2026').Replace('11/20/2026', '11/21/2026')
        if ($Masked) { $Lines -join "`n" | Should -Not -Match 'foundry-1|rg-ai' }
    }

    It 'uses each record once over the pages: a second bare row of its amount stays' {
        $script:Pages = @(@(New-UsageRow 12.5), @(New-UsageRow 12.5))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'SaaS 12.5, bare 12.5'
        $Global:ConsumptionRecordCount | Should -Be 2
    }

    It 'writes one usage once when a record with a meter id lists more than its usage row and a waiting record lists that row''s amount: <Case>' -ForEach @(
        @{ Case = 'the record with a meter id first'; Turn = $false }
        @{ Case = 'the record without a meter id first'; Turn = $true }
    ) {
        $script:Records = @((New-RecordJson $script:AccountId).Replace('12.5', '1.1'), (New-NoMeterRecordJson '1.0'))
        if ($Turn) { [array]::Reverse($script:Records) }
        $script:Pages = @(, @(New-UsageRow 1))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'SaaS 1'
        $Global:ConsumptionRecordCount | Should -Be 1
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like 'Marketplace usage of Alpha: 2 record(s) read, 1 written, 1 not written: 0 monthly plan charge(s), 1 with no matching usage row.*' }
    }

    It 'writes only the record of the bare row when a day has two records with a meter id and one without: <Case>' -ForEach @(
        @{ Case = 'the record of the bare row first'; Turn = $false }
        @{ Case = 'the record of the bare row last'; Turn = $true }
    ) {
        $script:Records = @((New-RecordJson $script:AccountId).Replace('12.5', '5'), (New-RecordJson $script:AccountId).Replace('12.5', '6'), (New-NoMeterRecordJson '7'))
        if ($Turn) { [array]::Reverse($script:Records) }
        $script:Pages = @(, @(New-UsageRow 5))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'SaaS 5'
        $Global:ConsumptionRecordCount | Should -Be 1
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like 'Marketplace usage of Alpha: 3 record(s) read, 1 written, 2 not written: 0 monthly plan charge(s), 2 with no matching usage row.*' }
    }

    It 'counts a refund written in place of its bare row in the negative Quantity warning' {
        $script:Records = @((New-NoMeterRecordJson '-2.5'), (New-NoMeterRecordJson '7'))
        $script:Pages = @(, @((New-UsageRow -2.5), (New-UsageRow 7), (New-UsageRow -1 'Virtual Machines')))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'Virtual Machines -1, SaaS -2.5, SaaS 7'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -like 'Consumption for Alpha: 2 written row(s) have a negative Quantity, 0 an empty MeterId and 0 an empty ResourceId.*' }
    }

    It 'writes a tag that looks like a date as Azure sent it: <Value>' -ForEach @(
        @{ Value = '2025-01-02T03:04:05Z' }
        @{ Value = '2025-01-02T03:04:05.1234567+05:30' }
        @{ Value = '2025-01-02T00:00:00' }
    ) {
        # The second record has the tag; the first and the third have none that looks like a date.
        $Dated = (New-RecordJson $script:AccountId).Replace('"tags":{', '"tags":{"created":"' + $Value + '",').Replace('12.5', '7')
        $script:Records = @((New-RecordJson $script:AccountId), $Dated, (New-NoMeterRecordJson '3' -Start '2026-11-22T00:00:00Z' -End '2026-11-22T23:59:59Z'))
        $script:Pages = @(, @(New-UsageRow 1 'Virtual Machines'))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'Virtual Machines 1, SaaS 12.5, SaaS 7'
        $Rows = @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv)
        $Rows[1].Tags | Should -BeExactly '{"model":"claude-sonnet-5","usage_type":"input-tokens"}'
        # Read as text: ConvertFrom-Json would turn the value into a date again.
        $Rows[2].Tags | Should -BeExactly ('{"created":"' + $Value + '","model":"claude-sonnet-5","usage_type":"input-tokens"}')
        $Rows[2].UsageStartTime | Should -BeExactly '11/21/2026 12:00:00 AM'
    }

    It 'finds the deployment type of a deployment whose name looks like a date' {
        $Name = '2025-01-02T03:04:05Z'
        $Tags = [pscustomobject]@{ value = @([pscustomobject]@{ tags = [pscustomobject]@{ deployment = $Name; model = 'm' } }) } | ConvertTo-Json -Depth 5 -Compress
        $Body = $Tags | ConvertFrom-Json
        $Body.value[0].tags.deployment | Should -BeOfType [datetime]
        Restore-ArmTagText -Body $Body -Content $Tags
        $Body.value[0].tags.deployment | Should -BeExactly $Name
        $Body.value[0].tags.model | Should -BeExactly 'm'
    }

    It 'keeps the day of a record whose time names an offset, on a host in <Zone>' -Skip:$IsWindows -ForEach @(
        @{ Zone = 'America/Los_Angeles' }
        @{ Zone = 'Pacific/Auckland' }
        @{ Zone = 'Etc/UTC' }
    ) {
        # ConvertFrom-Json gives a time with an offset as one of kind Local.
        $script:Records = @(New-NoMeterRecordJson '12.5' -Start '2026-11-21T00:00:00+00:00' -End '2026-11-21T23:59:59+00:00')
        $script:Pages = @(, @((New-UsageRow 12.5), (New-UsageRow 12.5 -Day '2026-11-20'), (New-UsageRow 1 'Virtual Machines')))
        $Saved = $env:TZ
        try
        {
            $env:TZ = $Zone
            [System.TimeZoneInfo]::ClearCachedData()
            ($script:Records[0] | ConvertFrom-Json).properties.usageStart.Kind | Should -Be 'Local'
            GetResorceConsumption
        }
        finally
        {
            if ($null -eq $Saved) { Remove-Item -Path 'Env:TZ' -ErrorAction SilentlyContinue } else { $env:TZ = $Saved }
            [System.TimeZoneInfo]::ClearCachedData()
        }

        Get-FileRows | Should -BeExactly 'bare 12.5, Virtual Machines 1, SaaS 12.5'
        @(Get-Content -LiteralPath $Global:ConsumptionFileCsv)[3] | Should -BeExactly $script:SaasLine.Replace('{0}', '12.5')
        $Rows = @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv)
        $Rows[2].UsageStartTime | Should -BeExactly $Rows[1].UsageStartTime
        $Rows[2].UsageEndTime | Should -BeExactly $Rows[1].UsageEndTime
        $Rows[0].UsageStartTime | Should -BeExactly '11/20/2026 12:00:00 AM'
    }

    It 'finds the bare row whose times are the local times of the host with no zone, in <Zone>: <Case>' -Skip:$IsWindows -ForEach @(
        foreach ($Zone in 'America/Los_Angeles', 'Asia/Kolkata', 'Pacific/Auckland', 'Etc/UTC')
        {
            @{ Zone = $Zone; Case = 'a record with a meter id'; Metered = $true; Expected = 'Virtual Machines 1, SaaS 12.5' }
            @{ Zone = $Zone; Case = 'a record without one'; Metered = $false; Expected = 'Virtual Machines 1, SaaS 12.5' }
        }
    ) {
        $script:Records = @(if ($Metered) { New-RecordJson $script:AccountId } else { New-NoMeterRecordJson '12.5' })
        $Saved = $env:TZ
        try
        {
            $env:TZ = $Zone
            [System.TimeZoneInfo]::ClearCachedData()
            $Row = New-UsageRow 12.5
            foreach ($Column in 'UsageStartTime', 'UsageEndTime')
            {
                $Row.Properties.$Column = [datetime]::SpecifyKind($Row.Properties.$Column.ToLocalTime(), [System.DateTimeKind]::Unspecified)
            }
            $script:Pages = @(, @($Row, (New-UsageRow 1 'Virtual Machines')))
            GetResorceConsumption
        }
        finally
        {
            if ($null -eq $Saved) { Remove-Item -Path 'Env:TZ' -ErrorAction SilentlyContinue } else { $env:TZ = $Saved }
            [System.TimeZoneInfo]::ClearCachedData()
        }

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly $Expected
    }

    It 'takes a time with no zone as UTC when it is no midnight of UTC either way' {
        Get-ConsumptionUsageDay -Value ([datetime]::SpecifyKind([datetime]'2026-11-21T13:17:00', [System.DateTimeKind]::Unspecified)) | Should -BeExactly '2026-11-21'
        Get-ConsumptionUsageDay -Value ([datetime]::SpecifyKind([datetime]'2026-11-21', [System.DateTimeKind]::Unspecified)) | Should -BeExactly '2026-11-21'
    }

    It 'counts a refund of a record with a meter id, written after the last page, in the negative Quantity warning' {
        $script:Records = @((New-RecordJson $script:AccountId).Replace('12.5', '-2.5'), (New-RecordJson $script:AccountId).Replace('12.5', '3').Replace('claude-consumption-units', 'other-units'))
        $script:Pages = @(, @((New-UsageRow 2 'Virtual Machines'), (New-UsageRow -1 'Virtual Machines')))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'Virtual Machines 2, Virtual Machines -1, SaaS -2.5, SaaS 3'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -ceq 'Consumption for Alpha: 2 written row(s) have a negative Quantity, 0 an empty MeterId and 0 an empty ResourceId. They are written as Azure gave them, but their usage is not counted.' }
    }

    It 'does not count a refund of a record with a meter id that is not written' {
        # The bare row of its meter and day stays, as another record of that day has no meter id.
        $script:Records = @((New-RecordJson $script:AccountId).Replace('12.5', '-2.5'), (New-NoMeterRecordJson '7'))
        $script:Pages = @(, @((New-UsageRow 5), (New-UsageRow 7)))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'bare 5, SaaS 7'
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Severity -eq 'Warning' }
    }

    It 'says of a record with no matching usage row what is true of its day: <Case>' -ForEach @(
        @{ Case = 'no usage row was sent, on a day in the window'; Day = '2026-11-21'; Bare = @(); File = 'Virtual Machines 1'; Words = ' 1 of an earlier day with no usage row left for it, so that usage is not in the file.' }
        @{ Case = 'no usage row was sent, on the last day but one'; Day = '2026-11-29'; Bare = @(); File = 'Virtual Machines 1'; Words = ' 1 of an earlier day with no usage row left for it, so that usage is not in the file.' }
        @{ Case = 'a usage row of another day of the resource'; Day = '2026-11-21'; Bare = @('2026-11-20'); File = 'bare 5, Virtual Machines 1'; Words = ' 1 of an earlier day with no usage row left for it, so that usage is not in the file.' }
        @{ Case = 'a usage row of another quantity, on a day in the window'; Day = '2026-11-21'; Bare = @('2026-11-21'); File = 'bare 5, Virtual Machines 1'; Words = ' 1 of an earlier day for which Azure sent usage rows of the same resource, but none that can be matched: those rows stay in the file as they came.' }
        @{ Case = 'no usage row yet, on the last day'; Day = '2026-11-30'; Bare = @(); File = 'Virtual Machines 1'; Words = ' This is normal on the last day, when the usage rows can hold only part of the day: a usage row Azure sent for such a record stays in the file as it came.' }
        @{ Case = 'a part of the last day'; Day = '2026-11-30'; Bare = @('2026-11-30'); File = 'bare 5, Virtual Machines 1'; Words = ' This is normal on the last day, when the usage rows can hold only part of the day: a usage row Azure sent for such a record stays in the file as it came.' }
    ) {
        $script:Records = @(New-NoMeterRecordJson '12.5' -Start ($Day + 'T00:00:00.0000000Z') -End ($Day + 'T23:59:59.0000000Z'))
        $script:Pages = @(, @(@($Bare | ForEach-Object { New-UsageRow 5 -Day $_ }) + @(New-UsageRow 1 'Virtual Machines')))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly $File
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq ('Marketplace usage of Alpha: 1 record(s) read, 0 written, 1 not written: 0 monthly plan charge(s), 1 with no matching usage row.' + $Words) }
    }

    It 'says that no usage row is left for the second of two records alike when Azure sent one' {
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '12.5'))
        $script:Pages = @(, @(New-UsageRow 12.5))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'SaaS 12.5'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace usage of Alpha: 2 record(s) read, 1 written, 1 not written: 0 monthly plan charge(s), 1 with no matching usage row. 1 of an earlier day with no usage row left for it, so that usage is not in the file.' }
    }

    It 'gives only the count for a record that names <Case>' -ForEach @(
        @{ Case = 'no day'; Old = '"usageStart":"2026-11-21T00:00:00.0000000Z"'; New = '"usageStart":null' }
        @{ Case = 'no resource'; Old = '"instanceId":'; New = '"otherId":' }
    ) {
        $Record = New-NoMeterRecordJson '12.5' -Start '2026-11-21T00:00:00.0000000Z' -End '2026-11-21T23:59:59.0000000Z'
        $Record.Contains($Old) | Should -BeTrue -Because $Record
        $script:Records = @($Record.Replace($Old, $New))
        $script:Pages = @(, @(New-UsageRow 1 'Virtual Machines'))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'Virtual Machines 1'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace usage of Alpha: 1 record(s) read, 0 written, 1 not written: 0 monthly plan charge(s), 1 with no matching usage row.' }
    }

    It 'writes two records that differ only in their plan when Azure sent as many usage rows, all of one meter' {
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '12.5').Replace('claude-ccu-anthropic-hosted-plan', 'another-plan'))
        $script:Pages = @(@(New-UsageRow 12.5), @((New-UsageRow 1 'Virtual Machines'), (New-UsageRow 12.5)))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'Virtual Machines 1, SaaS 12.5, SaaS 12.5'
        $Rows = @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv)
        $Rows[1].MeterName | Should -BeExactly 'Claude in Microsoft Foundry (Anthropic hosted) - claude-ccu-anthropic-hosted-plan - claude-consumption-units'
        $Rows[2].MeterName | Should -BeExactly 'Claude in Microsoft Foundry (Anthropic hosted) - another-plan - claude-consumption-units'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace usage of Alpha: 2 record(s) read, 2 written.' }
    }

    It 'leaves the usage rows of two records that differ only in their plan as they came when <Case>' -ForEach @(
        @{ Case = 'the rows name two meters'; Meters = @('claude-consumption-units', 'meter-x'); Limit = 100; Stop = $false }
        @{ Case = 'there is one row more'; Meters = @('claude-consumption-units', 'claude-consumption-units', 'claude-consumption-units'); Limit = 100; Stop = $false }
        @{ Case = 'there is one row less'; Meters = @('claude-consumption-units'); Limit = 100; Stop = $false }
        @{ Case = 'more rows than it holds, and one row more after them'; Meters = @('claude-consumption-units', 'claude-consumption-units', 'claude-consumption-units'); Limit = 2; Stop = $false }
        @{ Case = 'the pull stops after them'; Meters = @('claude-consumption-units', 'claude-consumption-units'); Limit = 100; Stop = $true }
    ) {
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '12.5').Replace('claude-ccu-anthropic-hosted-plan', 'another-plan'))
        $script:Pages = @(foreach ($Meter in $Meters) { $Row = New-UsageRow 12.5; $Row.Properties.MeterId = $Meter; , @($Row) })
        $script:Stop = $Stop
        Mock Get-UsageAggregates {
            if ($script:PageAt -ge $script:Pages.Count) { throw (New-TestStatusHttpException -Message 'stand-in: usage refused' -Status Forbidden) }
            $Page = $script:Pages[$script:PageAt]
            $script:PageAt++
            [pscustomobject]@{ UsageAggregations = @($Page); ContinuationToken = $(if ($script:Stop -or $script:PageAt -lt $script:Pages.Count) { 'marker-{0}' -f $script:PageAt } else { $null }) }
        }

        GetResorceConsumption -MaxHeldRows $Limit

        (Get-FailedEntries).Count | Should -Be ([int]$Stop)
        Get-FileRows | Should -BeExactly (@($Meters | ForEach-Object { 'bare 12.5' }) -join ', ')
        $Global:ConsumptionRecordCount | Should -Be $Meters.Count
    }

    It 'says that the usage rows stay when two records differ only in their plan, and that a record of the last day is normal' {
        $script:Records = @(
            (New-NoMeterRecordJson '12.5')
            (New-NoMeterRecordJson '12.5').Replace('claude-ccu-anthropic-hosted-plan', 'another-plan')
            (New-NoMeterRecordJson '3' -Start '2026-11-30T00:00:00.0000000Z' -End '2026-11-30T23:59:59.0000000Z')
        )
        $script:Pages = @(, @((New-UsageRow 12.5), (New-UsageRow 12.5), (New-UsageRow 12.5)))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'bare 12.5, bare 12.5, bare 12.5'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace usage of Alpha: 3 record(s) read, 0 written, 3 not written: 0 monthly plan charge(s), 3 with no matching usage row. 1 of the last day: this is normal, as the usage rows can hold only part of that day, and a usage row Azure sent for such a record stays in the file as it came. 2 of an earlier day for which Azure sent usage rows of the same resource, but none that can be matched: those rows stay in the file as they came.' }
    }

    It 'says that the usage rows stay when every record waits for one of two plans, with no other record' {
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '12.5').Replace('claude-ccu-anthropic-hosted-plan', 'another-plan'))
        $script:Pages = @(, @((New-UsageRow 12.5), (New-UsageRow 12.5), (New-UsageRow 12.5)))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'bare 12.5, bare 12.5, bare 12.5'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -clike 'Marketplace usage of Alpha: 2 record(s) read, 0 written, 2 not written: * 2 of an earlier day for which Azure sent usage rows of the same resource, but none that can be matched: those rows stay in the file as they came.' }
    }

    It 'says of a record with a meter id that is not written that the usage rows of its day stay' {
        $script:Records = @((New-RecordJson $script:AccountId).Replace('12.5', '5'), (New-NoMeterRecordJson '7'))
        $script:Pages = @(, @((New-UsageRow 4), (New-UsageRow 7)))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'bare 4, SaaS 7'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace usage of Alpha: 2 record(s) read, 1 written, 1 not written: 0 monthly plan charge(s), 1 with no matching usage row. 1 of an earlier day for which Azure sent usage rows of the same resource, but none that can be matched: those rows stay in the file as they came.' }
    }

    It 'keeps the bare row of a day the usage pages hold only in part, and says the record was not written' {
        $script:Records = @(New-NoMeterRecordJson '868.081')
        $script:Pages = @(, @(New-UsageRow 342.012))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Get-FileRows | Should -BeExactly 'bare 342.012'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace usage of Alpha: 1 record(s) read, 0 written, 1 not written: 0 monthly plan charge(s), 1 with no matching usage row. 1 of an earlier day for which Azure sent usage rows of the same resource, but none that can be matched: those rows stay in the file as they came.' }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Severity -eq 'Warning' }
    }

    It 'holds each usage once when the pull stops after its first page' {
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '7'))
        Mock Get-UsageAggregates {
            if ($ContinuationToken) { throw (New-TestStatusHttpException -Message 'stand-in: usage refused' -Status Forbidden) }
            [pscustomobject]@{ UsageAggregations = @((New-UsageRow 12.5), (New-UsageRow 3)); ContinuationToken = 'marker-1' }
        }

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'bare 3, SaaS 12.5'
        $Entries = Get-FailedEntries
        $Entries.Count | Should -Be 1
        $Entries[0].Complete | Should -BeFalse
        $Entries[0].RecordsCollected | Should -Be 2
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace usage of Alpha: 2 record(s) read, 1 written before the usage pull stopped.' }
    }

    It 'writes the record whose bare row was left out before the pull stopped, once: <Case>' -ForEach @(
        @{ Case = 'a day of records with a meter id only'; Others = @(); First = @(12.5, 3); File = 'SaaS 12.5'; Written = 1; Negative = 0 }
        @{ Case = 'a day with both kinds of record'; Others = @('7'); First = @(12.5, 3); File = 'bare 3, SaaS 12.5'; Written = 1; Negative = 0 }
        @{ Case = 'a refund'; Others = @(); First = @(-2.5); Amount = '-2.5'; File = 'SaaS -2.5'; Written = 1; Negative = 1 }
        @{ Case = 'no bare row read yet'; Others = @(); First = @(); File = 'Virtual Machines 1'; Written = 0; Negative = 0 }
    ) {
        $script:Records = @((New-RecordJson $script:AccountId).Replace('12.5', $(if ($Amount) { $Amount } else { '12.5' }))) + @($Others | ForEach-Object { New-NoMeterRecordJson $_ })
        $script:First = @($First | ForEach-Object { New-UsageRow $_ })
        if ($script:First.Count -eq 0) { $script:First = @(New-UsageRow 1 'Virtual Machines') }
        Mock Get-UsageAggregates {
            if ($ContinuationToken) { throw (New-TestStatusHttpException -Message 'stand-in: usage refused' -Status Forbidden) }
            [pscustomobject]@{ UsageAggregations = $script:First; ContinuationToken = 'marker-1' }
        }

        GetResorceConsumption

        Get-FileRows | Should -BeExactly $File
        $Entries = Get-FailedEntries
        $Entries.Count | Should -Be 1
        $Entries[0].Complete | Should -BeFalse
        $Count = @($File -split ', ').Count
        $Entries[0].RecordsCollected | Should -Be $Count
        $Entries[0].Message | Should -BeLike "stand-in: usage refused (stopped at consumption page 2, after $Count record(s); this subscription's consumption is INCOMPLETE)"
        $script:Summary = 'Marketplace usage of Alpha: {0} record(s) read, {1} written before the usage pull stopped.' -f $script:Records.Count, $Written
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq $script:Summary }
        Should -Invoke Write-Log -Times $Negative -Exactly -ParameterFilter { $Message -like 'Consumption for Alpha: 1 written row(s) have a negative Quantity*' }
    }

    It 'keeps the reason of the stop when the records cannot be written after it' {
        $script:Records = @(New-RecordJson $script:AccountId)
        Mock Get-UsageAggregates {
            if ($ContinuationToken) { throw (New-TestStatusHttpException -Message 'stand-in: usage refused' -Status Forbidden) }
            [pscustomobject]@{ UsageAggregations = @((New-UsageRow 12.5), (New-UsageRow 1 'Virtual Machines')); ContinuationToken = 'marker-1' }
        }
        Mock Export-MarketplaceConsumption { throw 'stand-in: disk full' }

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'Virtual Machines 1'
        $Entries = Get-FailedEntries
        $Entries[0].Message | Should -BeLike 'stand-in: usage refused (stopped at consumption page 2, after 1 record(s); *'
        $Entries[0].Facts | Should -BeExactly 'exception=System.Net.Http.HttpRequestException status=403'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -ceq 'Consumption for Alpha: the Marketplace rows of the usage pages read could not be written: stand-in: disk full' }
    }

    It 'counts nothing of a page that could not be written' {
        $script:Pages = @(, @(New-UsageRow 12.5))
        Mock Export-CsvRow { throw 'stand-in: disk full' }

        GetResorceConsumption

        (Get-FailedEntries)[0].RecordsCollected | Should -Be 0
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace usage of Alpha: 1 record(s) read, 0 written before the usage pull stopped.' }
    }

    It 'writes nothing of the check after a full last page' {
        $script:LastDay = @((New-UsageRow 12.5), (New-UsageRow 4 'Virtual Machines'))
        $script:FullPage = @(@(for ($I = 0; $I -lt 998; $I++) { New-UsageRow 1 'Virtual Machines' '2026-11-20' }) + $script:LastDay)
        # The check gives the rows of the last day read once more; the record has a twin
        # that the check must not use up or write.
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '12.5'))
        Mock Get-UsageAggregates {
            $Rows = if ($ReportedStartTime -eq $script:ConsumptionWindow.Start) { $script:FullPage } else { $script:LastDay }
            [pscustomobject]@{ UsageAggregations = @($Rows); ContinuationToken = $null }
        }

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        Should -Invoke Get-UsageAggregates -Times 2 -Exactly
        $Rows = @(Import-Csv -LiteralPath $Global:ConsumptionFileCsv)
        $Rows.Count | Should -Be 1000
        @($Rows | Where-Object { $_.Quantity -ceq '12.5' }).Count | Should -Be 1
        $Rows[999].MeterCategory | Should -BeExactly 'SaaS'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like 'Marketplace usage of Alpha: 2 record(s) read, 1 written, 1 not written: *' }
    }

    It 'takes the usage and the records of the -ResourceGroup only' {
        $script:ResourceGroup = 'rg-ai'
        $Other = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-other/providers/Microsoft.CognitiveServices/accounts/foundry-2'
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '8' -Resource $Other))
        $OtherRow = New-UsageRow 8
        $OtherRow.Properties.InstanceData = '{"Microsoft.Resources":{"resourceUri":"' + $Other + '","location":"westus3"}}'
        $script:Pages = @(, @($OtherRow, (New-UsageRow 12.5)))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'SaaS 12.5'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace usage of Alpha: 1 record(s) read, 1 written.' }
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly -ParameterFilter { $Path -like '*foundry-2*' }
    }

    It 'takes the region of the usage row when the account gives none' {
        Mock Invoke-AzRestMethod -ParameterFilter { $Path -like '*/accounts/*' } { [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"stand-in"}}' } }
        $script:Pages = @(, @(New-UsageRow 12.5))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        @(Get-Content -LiteralPath $Global:ConsumptionFileCsv)[1] | Should -BeExactly $script:SaasLine.Replace('{0}', '12.5')
    }

    It 'masks the row under -Obfuscate, and adds no name of a record that is not written' {
        function Get-ObfuscatedResourceId { param([string]$ResourceId) 'masked-{0}' -f $ResourceId.Length }
        $script:Obfuscate = [switch]$true
        $NotWritten = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-ai/providers/Microsoft.CognitiveServices/accounts/foundry-not-in-the-bill'
        $script:Records = @((New-NoMeterRecordJson '12.5'), (New-NoMeterRecordJson '9' -Resource $NotWritten))
        $script:Pages = @(, @(New-UsageRow 12.5))

        GetResorceConsumption

        (Get-FailedEntries).Count | Should -Be 0
        $Text = Get-Content -LiteralPath $Global:ConsumptionFileCsv -Raw
        $Text | Should -Not -Match 'foundry-1|rg-ai'
        $Rows = @($Text | ConvertFrom-Csv)
        $Rows.Count | Should -Be 1
        $Masked = 'masked-{0}' -f $script:AccountId.Length
        $Rows[0].ResourceId | Should -BeExactly $Masked
        ($Rows[0].InstanceData | ConvertFrom-Json).'Microsoft.Resources'.ResourceUri | Should -BeExactly $Masked
        @($script:ResourceIdDictionary.Keys) | Should -Be @($script:AccountId)
    }

    It 'says nothing more of a subscription with no Marketplace record' {
        $script:Records = @()
        $script:Pages = @(, @(New-UsageRow 12.5))

        GetResorceConsumption

        Get-FileRows | Should -BeExactly 'bare 12.5'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace records found: 0...' }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like 'Marketplace usage of*' }
    }
}

Describe 'Marketplace usage read: records with a meter id only' {
    BeforeAll {
        . ([scriptblock]::Create($script:PhaseText))
        function Test-DataPlaneAuthReady { param([string]$Phase) $null = $Phase; $true }
        function Set-AzContext { param($Subscription, $Context, $Scope) $null = $Subscription, $Context, $Scope }
        function Get-UsageAggregates { param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken, $DefaultProfile) $null = $ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken, $DefaultProfile }
    }

    It 'writes these bytes: the bare rows of a covered day left out whatever their amount, the records after the last page' {
        $SavedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $SavedUICulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        $Global:RdaNetworkDown = $false
        $Global:Subscriptions = @([pscustomobject]@{ Id = $script:SubId; Name = 'Alpha' })
        $Global:ConsumptionFileCsv = Join-Path $TestDrive 'metered-only.csv'
        $Global:ConsumptionRecordCount = $null
        $Global:ConsumptionFailedSubs = $null
        $Global:MarketplaceNotOfferedSubs = $null
        $script:SubscriptionID = $script:SubId
        $script:ConsumptionWindow = [pscustomobject]@{ Start = [datetime]'2026-11-01'; End = [datetime]'2026-12-01' }
        $script:ResourceGroup = $null
        $script:Obfuscate = [switch]$false
        $script:ResourceIdDictionary = @{}
        Mock Write-Log { }
        Mock Invoke-AzRestMethod { Get-StandInAnswer -Path $Path -Records @((New-RecordJson $script:AccountId), (New-RecordJson $script:AccountId 'dep-1').Replace('12.5', '30')) }
        Mock Get-UsageAggregates {
            $Partial = New-BareUsageRow ([datetime]'2026-11-21')
            $Partial.Properties.Quantity = [decimal]3.25
            [pscustomobject]@{ UsageAggregations = @((New-BareUsageRow ([datetime]'2026-11-20')), $Partial, (New-BareUsageRow ([datetime]'2026-11-21'))); ContinuationToken = $null }
        }
        try { GetResorceConsumption }
        finally
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $SavedCulture
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = $SavedUICulture
        }

        $Info = '{""ConsumptionMeter"":"""",""ImageType"":"""",""AHB"":"""",""vCores"":0,""VCPUs"":0,""ServiceType"":"""",""ResourceCategory"":"""",""Edition"":"""",""LicenseType"":"""",""HostLicenseType"":"""",""OS"":"""",""IsVM"":"""",""NumberOfCores"":0,""NumberOfLogicalProcessors"":0,""SLO"":"""",""ServerSku"":"""",""ServerEdition"":"""",""IsHAEnabled"":""""}'
        $Id = $script:AccountId
        $Lower = $Id.ToLowerInvariant()
        $Saas = '"{""Microsoft.Resources"":{""ResourceUri"":""' + $Id + '"",""Location"":""westus3"",""additionalInfo"":{}}}","SaaS","claude-consumption-units","Claude in Microsoft Foundry (Anthropic hosted) - claude-ccu-anthropic-hosted-plan - claude-consumption-units","","Claude in Microsoft Foundry (Anthropic hosted)","<amount>","per 1 ccu","11/21/2026 12:00:00 AM","11/21/2026 11:59:59 PM","' + $Id + '","westus3","","","","{<tag>""model"":""claude-sonnet-5"",""usage_type"":""input-tokens""}",""'
        $Expected = @(
            '"InstanceData","MeterCategory","MeterId","MeterName","MeterRegion","MeterSubCategory","Quantity","Unit","UsageStartTime","UsageEndTime","ResourceId","ResourceLocation","ConsumptionMeter","ReservationId","ReservationOrderId","Tags","DeploymentSku"'
            '"{""Microsoft.Resources"":{""ResourceUri"":""' + $Lower + '"",""Location"":""westus3"",""additionalInfo"":' + $Info + '}}","","claude-consumption-units","","","","12.5","","11/20/2026 12:00:00 AM","11/21/2026 12:00:00 AM","' + $Lower + '","westus3",,,,,'
            $Saas.Replace('<amount>', '12.5').Replace('<tag>', '')
            $Saas.Replace('<amount>', '30').Replace('<tag>', '""deployment"":""dep-1"",')
        )
        [System.IO.File]::ReadAllText($Global:ConsumptionFileCsv) | Should -BeExactly (($Expected -join [Environment]::NewLine) + [Environment]::NewLine)
        $Global:ConsumptionRecordCount | Should -Be 3
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -ceq 'Marketplace records found: 2...' }
    }
}
