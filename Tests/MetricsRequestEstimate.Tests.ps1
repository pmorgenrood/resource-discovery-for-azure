# Requires -Modules Pester
# =============================================================================
# MetricsRequestEstimate.Tests.ps1
#
# The line Run-AllSubscriptions.ps1 prints beside its Parallelism line:
#   Metrics: about 1,230 Azure Monitor requests in 2 subscriptions (largest: 1,200). Add -UseBatchMetrics to send about 25.
# and the functions of Functions/Common.Functions.ps1 behind it.
#   - the line itself, for each case (under and over the threshold, the switch
#     given, another cloud, a subscription that cannot batch);
#   - one Resource Graph query for each 1,000 subscriptions, the resource
#     types it counts (held against the type lists of Extension/Metrics.ps1)
#     and the stand-in resources made from its rows;
#   - a count that cannot be made (the query throws, runs out of time, is
#     refused, returns nothing or something else): no line, one Write-Verbose
#     line, nothing thrown;
#   - the wrapper as its own process against stand-in Azure
#     (Tests/Helpers/WrapperProcessHarness.ps1): where the line stands, with
#     -UseBatchMetrics, -SkipMetrics and -PreflightOnly, on a run that
#     continues, and that a count that fails leaves the run as it is.
# That the numbers equal what the metrics step sends is in MetricsBatch.Tests.ps1,
# which runs the metrics step itself on one resource list.
# The wrapper writes to C:\InventoryReports on Windows, so the process tests do not run there.
#
# Run with:
#   Invoke-Pester ./Tests/MetricsRequestEstimate.Tests.ps1 -Output Detailed
# =============================================================================
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Variables set in BeforeAll and in a test are read in other blocks and in mocks.')]
param()

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:MetricsScript = Join-Path $script:RepoRoot 'Extension/Metrics.ps1'
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')

    # Stand-ins for the two Az commands the estimate uses; a test mocks them as it needs.
    function Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ Name = 'AzureCloud' } } }
    function Invoke-AzRestMethod { param([string]$Method, [string]$Path, [string]$Payload) throw 'stand-in: no answer was set for this call' }

    # A Resource Graph answer with these rows (subscription id -> its Rows).
    function script:New-GraphAnswer
    {
        param([System.Collections.IDictionary]$Rows, [int]$Status = 200)
        $Data = @(foreach ($SubId in $Rows.Keys) { @{ subscriptionId = $SubId; Rows = @($Rows[$SubId]) } })
        return [pscustomobject]@{ StatusCode = $Status; Content = (@{ data = $Data } | ConvertTo-Json -Depth 6) }
    }
    # What a call writes: its Write-Host lines and its Write-Verbose lines, with Write-Verbose shown or not.
    function script:Get-Written
    {
        param([scriptblock]$Call, [switch]$ShowVerbose)
        $VerbosePreference = if ($ShowVerbose) { 'Continue' } else { 'SilentlyContinue' }
        $Records = @(& $Call 4>&1 6>&1)
        return [pscustomobject]@{
            Host    = @($Records | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
            Verbose = @($Records | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] } | ForEach-Object { [string]$_.Message })
            Other   = @($Records | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] -and $_ -isnot [System.Management.Automation.VerboseRecord] })
        }
    }
    function script:New-Counted
    {
        param([string]$Id, [long]$Requests, [long]$BatchRequests)
        return [pscustomobject]@{ SubscriptionId = $Id; Requests = $Requests; BatchRequests = $BatchRequests }
    }
}

Describe 'The estimate line' {

    It 'counts the requests, the subscriptions that have them and the largest one, and suggests nothing at or under the threshold' {
        $Counted = @((New-Counted 'a' 1000 20), (New-Counted 'b' 30 1), (New-Counted 'c' 0 0))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 1,030 Azure Monitor requests in 2 subscriptions (largest: 1,000).'
    }

    It 'suggests -UseBatchMetrics, with the batch path''s count, when the largest subscription is over the threshold' {
        $Counted = @((New-Counted 'a' 1001 21), (New-Counted 'b' 30 1))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 1,031 Azure Monitor requests in 2 subscriptions (largest: 1,001). Add -UseBatchMetrics to send about 22.'
    }

    It 'has one named threshold: 1,000 requests in the largest subscription' {
        Get-RdaMetricsSuggestThreshold | Should -Be 1000
        # The sum is over it, no subscription is: nothing is suggested.
        $Counted = @((New-Counted 'a' 900 18), (New-Counted 'b' 900 18))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 1,800 Azure Monitor requests in 2 subscriptions (largest: 900).'
    }

    It 'names the batch path''s count and suggests nothing when the switch is given' {
        $Counted = @((New-Counted 'a' 6100 130), (New-Counted 'b' 5000 100), (New-Counted 'c' 700 10))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $true -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 240 Azure Monitor requests in 3 subscriptions (largest: 130).'
    }

    It 'counts the per-resource path for a subscription the preflight left without Microsoft.Insights, though the switch is given' {
        $Counted = @((New-Counted 'a' 6100 130), (New-Counted 'B' 5000 100))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $true -Cloud 'AzureCloud' -PerCallSubscriptionIds 'b' | Should -BeExactly 'Metrics: about 5,130 Azure Monitor requests in 2 subscriptions (largest: 5,000).'
    }

    It 'gives the plain count and no suggestion in a cloud other than AzureCloud, with and without the switch: <Cloud>' -ForEach @(
        @{ Cloud = 'AzureUSGovernment' }, @{ Cloud = 'AzureChinaCloud' }, @{ Cloud = '' }
    ) {
        $Counted = @((New-Counted 'a' 6100 130), (New-Counted 'b' 5000 100))
        $Want = 'Metrics: about 11,100 Azure Monitor requests in 2 subscriptions (largest: 6,100).'
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud $Cloud | Should -BeExactly $Want
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $true -Cloud $Cloud | Should -BeExactly $Want
    }

    It 'suggests nothing when the batch path would send no fewer' {
        $Counted = @((New-Counted 'a' 1500 1500))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 1,500 Azure Monitor requests in 1 subscription (largest: 1,500).'
    }

    It 'says how many of the run''s subscriptions have requests only when some have none' {
        $Counted = @((New-Counted 'a' 1200 24), (New-Counted 'b' 30 1))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' -SubscriptionCount 3 | Should -BeExactly 'Metrics: about 1,230 Azure Monitor requests in 2 of 3 subscriptions (largest: 1,200). Add -UseBatchMetrics to send about 25.'
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' -SubscriptionCount 2 | Should -BeExactly 'Metrics: about 1,230 Azure Monitor requests in 2 subscriptions (largest: 1,200). Add -UseBatchMetrics to send about 25.'
        Get-RdaMetricsEstimateLine -Subscriptions @((New-Counted 'a' 5 1)) -UseBatchMetrics $false -Cloud 'AzureCloud' -SubscriptionCount 3 | Should -BeExactly 'Metrics: about 5 Azure Monitor requests in 1 of 3 subscriptions (largest: 5).'
    }

    It 'says in a check-only run, with the switch, that the batch number holds if every subscription can send batch requests' {
        $Counted = @((New-Counted 'a' 1200 24), (New-Counted 'b' 30 1))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $true -Cloud 'AzureCloud' -CheckOnly $true | Should -BeExactly 'Metrics: about 25 Azure Monitor requests in 2 subscriptions (largest: 24). This holds if every subscription can send batch requests.'
        # Without the switch, and where no batch request is sent, nothing is assumed.
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' -CheckOnly $true | Should -BeExactly 'Metrics: about 1,230 Azure Monitor requests in 2 subscriptions (largest: 1,200). Add -UseBatchMetrics to send about 25.'
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $true -Cloud 'AzureUSGovernment' -CheckOnly $true | Should -BeExactly 'Metrics: about 1,230 Azure Monitor requests in 2 subscriptions (largest: 1,200).'
    }

    It 'writes one request and one subscription as one' {
        Get-RdaMetricsEstimateLine -Subscriptions @((New-Counted 'a' 1 1)) -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 1 Azure Monitor request in 1 subscription (largest: 1).'
    }

    It 'writes the numbers the same under the culture <Culture>' -ForEach @(
        @{ Culture = 'de-DE' }, @{ Culture = 'tr-TR' }, @{ Culture = 'fr-FR' }
    ) {
        $Before = [System.Globalization.CultureInfo]::CurrentCulture
        try
        {
            [System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $Counted = @((New-Counted 'a' 1234567 24692))
            Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 1,234,567 Azure Monitor requests in 1 subscription (largest: 1,234,567). Add -UseBatchMetrics to send about 24,692.'
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $Before }
    }

    It 'is described in the README with the threshold in use, and listed among the calls with a time limit' {
        $Readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw
        $Threshold = (Get-RdaMetricsSuggestThreshold).ToString('N0', [cultureinfo]::InvariantCulture)
        $Paragraph = 'Before it collects, `Run-AllSubscriptions.ps1` prints one `Metrics:` line beside its `Parallelism:` line (with `-PreflightOnly`, before `Every check passed.`): about how many Azure Monitor requests the run will send, in how many subscriptions, and the largest subscription''s count. ' +
        ('It names `-UseBatchMetrics`, with the number of requests the batch API would take, only when the largest subscription is over {0} requests (the tool''s own rule of thumb), the cloud is the Azure public cloud and the switch is not given; that number assumes Monitoring Reader on the subscription itself, `Microsoft.Insights` registered and a way out to `*.metrics.monitor.azure.com`, and with the switch given the line counts the requests the run sends with it (with `-PreflightOnly`, as if every subscription could send batch requests). ' -f $Threshold) +
        'It only tells: the switch stays off unless you pass it, and the numbers are about: retries are not counted, a batch request that Azure refuses, or that still fails after its retries, is sent again one resource at a time (a refused token is renewed and tried once first), and with the switch a function app on a Flex Consumption plan can make the count one request low in a subscription and region that also hold other function apps. The line is left out with `-SkipMetrics`, and when the count cannot be read or finds nothing to ask about (`-Verbose` then says why).'
        $Readme | Should -Match ([regex]::Escape($Paragraph))
        $Guide = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/network-resilience.md') -Raw
        $Guide | Should -Match ([regex]::Escape(('| Resource Graph count for the `Metrics:` line before collecting (one query for each 1,000 subscriptions, one attempt each; the line is left out when one fails) | {0} s | none |' -f (Get-RdaCallTimeoutSeconds -Kind Graph))))
    }

    It 'is said to be printed by a check-only run when the count can be made, in the help of -PreflightOnly and in its README row' {
        # The help of the switch as one text: the comment lines above the parameter, less their marks and line breaks.
        $Wrapper = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw) -replace '\r?\n\s*#\s?', ' '
        $Wrapper.Contains("and prints the Metrics: line (when the count can be made), about how many Azure Monitor requests the run would send (no line with -SkipMetrics), before 'Every check passed'.", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw
        $Readme.Contains('read access) and print the `Metrics:` line (when the count can be made), then stop: exit code `0` after `Every check passed.`', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'says in the code''s own account of the count how many subscriptions one query takes' {
        # The number is the count's own: the most subscriptions it puts in one query.
        $Size = [int](Get-Command -Name Get-RdaMetricsRequestEstimate).ScriptBlock.Ast.Body.ParamBlock.Parameters.Where({ $_.Name.VariablePath.UserPath -eq 'BatchSize' })[0].DefaultValue.Extent.Text
        $Size | Should -Be 1000
        # The account as one text: the comment lines, less their marks and line breaks.
        $Common = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1') -Raw) -replace '\r?\n\s*#\s?', ' '
        $Common.Contains(('one Resource Graph query for each {0} subscriptions counts the resources' -f $Size.ToString('N0', [cultureinfo]::InvariantCulture)), [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'says in the same words, in the README and in the code''s own account of the count, which batch requests are sent again one resource at a time' {
        $Clause = 'a batch request that Azure refuses, or that still fails after its retries, is sent again one resource at a time (a refused token is renewed and tried once first)'
        $Readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw
        $Readme.Contains(('the numbers are about: retries are not counted, {0}, and with the switch' -f $Clause), [System.StringComparison]::Ordinal) | Should -BeTrue
        $Common = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1') -Raw) -replace '\r?\n\s*#\s?', ' '
        $Common.Contains(('"About": what a run sends also depends on what the count cannot know (resources made or removed meanwhile, requests sent again one metric at a time); {0}; and a function app' -f $Clause), [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'is no line when no subscription has requests' {
        Get-RdaMetricsEstimateLine -Subscriptions @((New-Counted 'a' 0 0)) -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeNullOrEmpty
        Get-RdaMetricsEstimateLine -Subscriptions @() -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeNullOrEmpty
    }

    It 'holds numbers only: no subscription id' {
        $Counted = @((New-Counted '12345678-1234-1234-1234-123456789012' 2000 40))
        Get-RdaMetricsEstimateLine -Subscriptions $Counted -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -Not -Match '12345678'
    }
}

Describe 'The estimate query, its resource types and its stand-in resources' {

    It 'asks Resource Graph one row per subscription, counting by the fields the type lists read' {
        Get-RdaMetricsEstimateQuery | Should -BeExactly ("resources | where type in~ ('microsoft.compute/virtualmachines','microsoft.compute/disks','microsoft.sql/servers/databases','microsoft.web/sites','microsoft.dbformariadb/servers','microsoft.dbforpostgresql/servers','microsoft.dbformysql/servers','microsoft.dbformysql/flexibleservers','microsoft.dbforpostgresql/flexibleservers','microsoft.compute/virtualmachinescalesets','microsoft.documentdb/databaseaccounts','microsoft.containerregistry/registries')" +
            " | extend k = iff(type in~ ('microsoft.sql/servers/databases','microsoft.web/sites'), tolower(tostring(kind)), '')" +
            " | extend o = iff(type =~ 'microsoft.compute/disks' and isnotempty(managedBy), '1', '0')" +
            " | extend m = iff(type =~ 'microsoft.sql/servers/databases' and name =~ 'master', '1', '0')" +
            " | extend h = iff(tostring(sku.name) startswith 'HS_' or tostring(properties.currentSku.name) startswith 'HS_' or tostring(properties.currentServiceObjectiveName) startswith 'HS_', 'HS_', '')" +
            " | extend s = iff(type =~ 'microsoft.sql/servers/databases', strcat('|', tolower(tostring(sku.tier)), ';', tolower(tostring(properties.currentSku.tier)), ';', h), '')" +
            ' | summarize c = count() by subscriptionId, location, type, k, o, m, s' +
            " | summarize Rows = make_list(strcat(tostring(c), '|', location, '|', type, '|', o, '|', m, '|', k, s)) by subscriptionId")
    }

    It 'counts the resource types of the type lists of Extension/Metrics.ps1, and no other' {
        # Every list of the metrics step starts from the resources of one type: each type named on a line that reads
        # a resource's type, in any case, with any operator, alone or in a list.
        $Source = Get-Content -LiteralPath $script:MetricsScript
        $Listed = @($Source | Where-Object { $_ -match '\$_\.type\b' } | ForEach-Object { [regex]::Matches($_, '(?i)''(microsoft\.[^''/]+/[^'']+)''') } | ForEach-Object { $_.Groups[1].Value.ToLowerInvariant() } | Sort-Object -Unique)
        # The hosting plans are read for a function app's plan only; they get no definitions.
        $Listed = @($Listed | Where-Object { $_ -ne 'microsoft.web/serverfarms' })
        $Listed.Count | Should -Be 12
        @(Get-RdaMetricsResourceTypes | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object) | Should -Be $Listed
    }

    It 'gets requests from the metrics step for a resource of the type <Type>' -ForEach @(
        @{ Type = 'microsoft.compute/virtualmachines'; Kind = ''; Requests = 2 }
        @{ Type = 'microsoft.compute/disks'; Kind = ''; Requests = 1 }
        @{ Type = 'microsoft.sql/servers/databases'; Kind = 'v12.0,user'; Requests = 4 }
        @{ Type = 'microsoft.web/sites'; Kind = 'functionapp'; Requests = 1 }
        @{ Type = 'microsoft.dbformariadb/servers'; Kind = ''; Requests = 2 }
        @{ Type = 'microsoft.dbforpostgresql/servers'; Kind = ''; Requests = 2 }
        @{ Type = 'microsoft.dbformysql/servers'; Kind = ''; Requests = 2 }
        @{ Type = 'microsoft.dbformysql/flexibleservers'; Kind = ''; Requests = 2 }
        @{ Type = 'microsoft.dbforpostgresql/flexibleservers'; Kind = ''; Requests = 2 }
        @{ Type = 'microsoft.compute/virtualmachinescalesets'; Kind = ''; Requests = 2 }
        @{ Type = 'microsoft.documentdb/databaseaccounts'; Kind = ''; Requests = 4 }
        @{ Type = 'microsoft.containerregistry/registries'; Kind = ''; Requests = 1 }
    ) {
        Get-RdaMetricsResourceTypes | Should -Contain $Type
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @([pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @(('7|westeurope|{0}|1|0|{1}' -f $Type, $Kind)) })
        $Counted = @(& $script:MetricsScript -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray())
        $Counted.Count | Should -Be 1
        $Counted[0].SubscriptionId | Should -Be 'sub-a'
        $Counted[0].Requests | Should -Be (7 * $Requests)
        # Seven resources of one region fit one batch per group.
        $Counted[0].BatchRequests | Should -Be $Requests
    }

    It 'lets the metrics step decide what gets no request: a disk with no owner, the master database, a web app that is no function app' {
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @([pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @(
                    '9|westeurope|microsoft.compute/disks|0|0|', '1|westeurope|microsoft.sql/servers/databases|0|1|v12.0,system', '5|westeurope|microsoft.web/sites|0|0|app,linux'
                )
            })
        $StandIns.Count | Should -Be 3
        @(& $script:MetricsScript -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray()).Count | Should -Be 0
    }

    It 'keeps one request per resource, with -UseBatchMetrics too, for a group the batch call cannot express' {
        # The batch plan keeps a group in the region 'global' one request for each resource.
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @([pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('7|global|microsoft.containerregistry/registries|0|0|') })
        $Counted = @(& $script:MetricsScript -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray())
        $Counted[0].Requests | Should -Be 7
        $Counted[0].BatchRequests | Should -Be 7
    }

    It 'cuts batches at the batch plan''s own size, whatever it is' {
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @([pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('51|westeurope|microsoft.compute/disks|1|0|') })
        @(& $script:MetricsScript -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray())[0].BatchRequests | Should -Be 2
        # The same script with another size in its batch plan: the count follows it.
        $Source = Get-Content -LiteralPath $script:MetricsScript -Raw
        $Source | Should -Match ([regex]::Escape('[int]$MaxResources = 50'))
        $Other = Join-Path $TestDrive 'Metrics.OtherSize.ps1'
        Set-Content -LiteralPath $Other -Value $Source.Replace('[int]$MaxResources = 50', '[int]$MaxResources = 25') -Encoding utf8
        @(& $Other -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray())[0].BatchRequests | Should -Be 3
    }

    It 'counts the batches of each region apart' {
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @([pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('25|westeurope|microsoft.compute/disks|1|0|', '25|northeurope|microsoft.compute/disks|1|0|') })
        $Counted = @(& $script:MetricsScript -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray())
        $Counted[0].Requests | Should -Be 50
        $Counted[0].BatchRequests | Should -Be 2
    }

    It 'counts the resources of batch units that share a key together' {
        # 51 kinds of database in one region get the same definitions: the batch plan puts their
        # 51 stand-ins in two units of each of the four groups, which stand for 52 databases in all.
        $Rows = @(1..51 | ForEach-Object { '{0}|westeurope|microsoft.sql/servers/databases|0|0|v12.0,user,kind{1:D2}' -f $(if ($_ -eq 1) { 2 } else { 1 }), $_ })
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @([pscustomobject]@{ subscriptionId = 'sub-a'; Rows = $Rows })
        $Counted = @(& $script:MetricsScript -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray())
        $Counted[0].Requests | Should -Be (52 * 4)
        $Counted[0].BatchRequests | Should -Be (4 * 2)
    }

    It 'asks nothing of Azure when it counts' {
        Mock Get-AzContext { throw 'no Azure call is expected' }
        Mock Invoke-AzRestMethod { throw 'no Azure call is expected' }
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @([pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('120|westeurope|microsoft.compute/virtualmachines|0|0|') })
        $Counted = @(& $script:MetricsScript -Task 'Estimate' -Subscriptions @() -Resources $StandIns.ToArray())
        $Counted[0].Requests | Should -Be 240
        $Counted[0].BatchRequests | Should -Be 6
        Should -Invoke Get-AzContext -Times 0 -Exactly
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly
    }

    It 'makes one stand-in resource per row entry, with the fields the type lists read' {
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data @(
            [pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('600|westeurope|microsoft.compute/disks|1|0|', '3|northeurope|microsoft.sql/servers/databases|0|0|v12.0,user,vcore') }
            [pscustomobject]@{ subscriptionId = 'sub-b'; Rows = @('1|eastus|microsoft.sql/servers/databases|0|1|v12.0,system') }
        )
        $StandIns.Count | Should -Be 3
        $StandIns[0].type | Should -Be 'microsoft.compute/disks'
        $StandIns[0].subscriptionId | Should -Be 'sub-a'
        $StandIns[0].location | Should -Be 'westeurope'
        $StandIns[0].managedBy | Should -Not -BeNullOrEmpty
        $StandIns[0].EstimateWeight | Should -Be 600
        $StandIns[0].id | Should -Be '/subscriptions/sub-a/resourcegroups/estimate/providers/microsoft.compute/disks/estimate0'
        $StandIns[1].kind | Should -Be 'v12.0,user,vcore'
        $StandIns[1].managedBy | Should -BeNullOrEmpty
        $StandIns[1].id | Should -Be '/subscriptions/sub-a/resourcegroups/estimate/providers/microsoft.sql/servers/estimate/databases/estimate1'
        $StandIns[2].name | Should -Be 'master'
        $StandIns[2].subscriptionId | Should -Be 'sub-b'
        @($StandIns | ForEach-Object { $_.id } | Sort-Object -Unique).Count | Should -Be 3
    }

    It 'refuses a row that is not as the query writes it: <Name>' -ForEach @(
        @{ Name = 'no Rows'; Data = [pscustomobject]@{ subscriptionId = 'sub-a'; ResourceCount = 3 } }
        @{ Name = 'no subscription'; Data = [pscustomobject]@{ Rows = @('1|westeurope|microsoft.compute/disks|1|0|') } }
        @{ Name = 'too few parts'; Data = [pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('1|westeurope|microsoft.compute/disks') } }
        @{ Name = 'a count that is no number'; Data = [pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('many|westeurope|microsoft.compute/disks|1|0|') } }
        @{ Name = 'a part too many'; Data = [pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('1|westeurope|microsoft.sql/servers/databases|0|0|v12.0,user|standard;standard;|x') } }
        @{ Name = 'an SKU with a part too few'; Data = [pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('1|westeurope|microsoft.sql/servers/databases|0|0|v12.0,user|standard') } }
        @{ Name = 'a count of zero'; Data = [pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('0|westeurope|microsoft.compute/disks|1|0|') } }
        @{ Name = 'a type with no provider'; Data = [pscustomobject]@{ subscriptionId = 'sub-a'; Rows = @('1|westeurope|disks|1|0|') } }
    ) {
        { ConvertTo-RdaMetricsEstimateResource -Data @($Data) } | Should -Throw '*not as the query asks for it*'
    }
}

Describe 'The estimate, printed or skipped' {

    BeforeAll {
        $script:Rows = [ordered]@{
            'sub-a' = @('600|westeurope|microsoft.compute/virtualmachines|0|0|')
            'sub-b' = @('30|westeurope|microsoft.compute/disks|1|0|', '5|westeurope|microsoft.compute/disks|0|0|')
        }
        $script:Print = { Write-RdaMetricsEstimate -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -MetricsScript $script:MetricsScript -UseBatchMetrics $false }
        # The Write-Verbose line: its fixed words around why there is no line.
        $script:LeftOut = 'The "Metrics:" line is left out for the 3 subscription(s) of this run: {0}.'
        # The line of a count that could not be read, whole: fixed words and closed parts only.
        $script:ClosedLine = '\AThe "Metrics:" line is left out for the 3 subscription\(s\) of this run: its request count could not be read \([A-Za-z0-9_]+(, HTTP [0-9]{3})?(, [A-Za-z][A-Za-z0-9]{2,63})?(, AADSTS[0-9]{4,7})?\)\.\z'
        # What an error text of Azure's can hold: an id, an e-mail-shaped name, a tenant's display name,
        # a subscription's name, a resource path and a URL.
        $script:Held = [ordered]@{
            Id           = '12345678-1234-1234-1234-123456789012'
            Mail         = 'someone@example.com'
            Tenant       = 'Contoso Ltd'
            Subscription = 'Payroll Production'
            Path         = '/subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/rg-payroll/providers/Microsoft.Compute/virtualMachines/vm-payroll-01'
            Url          = 'https://login.microsoftonline.com/contoso.onmicrosoft.com/oauth2/v2.0/token'
        }
        $script:HeldText = "AADSTS50020: User account '{1}' from identity provider '{5}' does not exist in tenant '{2}' and cannot read subscription '{3}' ({0}) at {4}.`nTrace ID: {0}" -f @($script:Held.Values)
    }

    It 'prints one line and no Write-Verbose line when the count is made' {
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows $script:Rows }
        $Written = Get-Written -Call $script:Print -ShowVerbose
        $Written.Host | Should -Be @('Metrics: about 1,230 Azure Monitor requests in 2 of 3 subscriptions (largest: 1,200). Add -UseBatchMetrics to send about 25.')
        $Written.Verbose.Count | Should -Be 0
        $Written.Other.Count | Should -Be 0
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly -ParameterFilter { $Method -eq 'POST' -and $Path -eq '/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01' -and ($Payload | ConvertFrom-Json).query -eq (Get-RdaMetricsEstimateQuery) -and (($Payload | ConvertFrom-Json).subscriptions -join ',') -eq 'sub-a,sub-b,sub-c' -and ($Payload | ConvertFrom-Json).options.resultFormat -ceq 'objectArray' -and ($Payload | ConvertFrom-Json).options.'$top' -eq 1000 }
    }

    It 'gives its numbers per subscription' {
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows $script:Rows }
        $Estimate = Get-RdaMetricsRequestEstimate -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -MetricsScript $script:MetricsScript
        $Estimate.Skipped | Should -BeNullOrEmpty
        @($Estimate.Subscriptions | Sort-Object SubscriptionId | ForEach-Object { '{0}:{1}:{2}' -f $_.SubscriptionId, $_.Requests, $_.BatchRequests }) | Should -Be @('sub-a:1200:24', 'sub-b:30:1')
    }

    It 'counts under a caller''s Set-StrictMode too' {
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows $script:Rows }
        $Estimate = & { Set-StrictMode -Version Latest; Get-RdaMetricsRequestEstimate -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -MetricsScript $script:MetricsScript }
        $Estimate.Skipped | Should -BeNullOrEmpty
        @($Estimate.Subscriptions | Sort-Object SubscriptionId | ForEach-Object { '{0}:{1}:{2}' -f $_.SubscriptionId, $_.Requests, $_.BatchRequests }) | Should -Be @('sub-a:1200:24', 'sub-b:30:1')
        $Line = & { Set-StrictMode -Version Latest; Get-RdaMetricsEstimateLine -Subscriptions $Estimate.Subscriptions -UseBatchMetrics $false -Cloud 'AzureCloud' }
        $Line | Should -BeExactly 'Metrics: about 1,230 Azure Monitor requests in 2 subscriptions (largest: 1,200). Add -UseBatchMetrics to send about 25.'
    }

    It 'counts SQL databases under a caller''s Set-StrictMode too' {
        # The stand-in of a database has no SKU and no properties.currentSku.
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows ([ordered]@{ 'sub-a' = @('7|westeurope|microsoft.sql/servers/databases|0|0|v12.0,user', '3|northeurope|microsoft.sql/servers/databases|0|0|v12.0,user,vcore') }) }
        $Estimate = & { Set-StrictMode -Version Latest; Get-RdaMetricsRequestEstimate -SubscriptionIds 'sub-a' -MetricsScript $script:MetricsScript }
        $Estimate.Skipped | Should -BeNullOrEmpty
        @($Estimate.Subscriptions | ForEach-Object { '{0}:{1}:{2}' -f $_.SubscriptionId, $_.Requests, $_.BatchRequests }) | Should -Be @('sub-a:40:8')
    }

    It 'prints no line and one Write-Verbose line, and throws nothing, when the query <Name>' -ForEach @(
        @{ Name = 'throws'; Answer = { throw [System.InvalidOperationException]::new("the call failed`nwith a second line") }; Why = 'its request count could not be read (InvalidOperationException)' }
        @{ Name = 'throws a time-out error'; Answer = { throw [System.TimeoutException]::new('Invoke-AzRestMethod did not answer within 120 s') }; Why = 'its request count could not be read (TimeoutException)' }
        @{ Name = 'is refused (403)'; Answer = { [pscustomobject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed","message":"The client someone@example.com has no access."}}' } }; Why = 'its request count could not be read (HttpRequestException, HTTP 403, AuthorizationFailed)' }
        @{ Name = 'is throttled (429), with an answer that is no error answer'; Answer = { [pscustomobject]@{ StatusCode = 429; Content = '{}' } }; Why = 'its request count could not be read (HttpRequestException, HTTP 429)' }
        @{ Name = 'is answered with a status .NET has no name for (599) and no JSON'; Answer = { [pscustomobject]@{ StatusCode = 599; Content = '<html>busy</html>' } }; Why = 'its request count could not be read (HttpRequestException, HTTP 599)' }
        @{ Name = 'returns nothing'; Answer = { [pscustomobject]@{ StatusCode = 200; Content = '{"data":[]}' } }; Why = 'Resource Graph lists no resource of the metric types' }
        @{ Name = 'returns no data'; Answer = { [pscustomobject]@{ StatusCode = 200; Content = '{"count":0}' } }; Why = 'its request count could not be read (InvalidDataException)' }
        @{ Name = 'returns the rows of another query'; Answer = { [pscustomobject]@{ StatusCode = 200; Content = '{"data":[{"subscriptionId":"sub-a","ResourceCount":7}]}' } }; Why = 'its request count could not be read (InvalidDataException)' }
        @{ Name = 'returns a row it did not ask for'; Answer = { [pscustomobject]@{ StatusCode = 200; Content = '{"data":[{"subscriptionId":"sub-a","Rows":["x|westeurope|microsoft.compute/disks|1|0|"]}]}' } }; Why = 'its request count could not be read (InvalidDataException)' }
        @{ Name = 'is cut short (a JSON true)'; Answer = { [pscustomobject]@{ StatusCode = 200; Content = '{"resultTruncated":true,"data":[{"subscriptionId":"sub-a","Rows":["9|westeurope|microsoft.compute/disks|1|0|"]}]}' } }; Why = 'its request count could not be read (InvalidDataException)' }
        @{ Name = 'is cut short'; Answer = { [pscustomobject]@{ StatusCode = 200; Content = '{"resultTruncated":"true","data":[{"subscriptionId":"sub-a","Rows":["9|westeurope|microsoft.compute/disks|1|0|"]}]}' } }; Why = 'its request count could not be read (InvalidDataException)' }
        @{ Name = 'lists only resources the metrics step does not ask about'; Answer = { [pscustomobject]@{ StatusCode = 200; Content = '{"data":[{"subscriptionId":"sub-a","Rows":["9|westeurope|microsoft.compute/disks|0|0|"]}]}' } }; Why = 'Resource Graph lists no resource the metrics step asks Azure Monitor about' }
    ) {
        Mock Invoke-AzRestMethod $Answer
        $Shown = Get-Written -Call $script:Print -ShowVerbose
        $Shown.Host.Count | Should -Be 0
        $Shown.Verbose | Should -BeExactly @(($script:LeftOut -f $Why))
        $Shown.Other.Count | Should -Be 0
        # Without Write-Verbose shown, nothing is written at all.
        $Quiet = Get-Written -Call $script:Print
        ($Quiet.Host.Count + $Quiet.Verbose.Count + $Quiet.Other.Count) | Should -Be 0
        # The query is sent once and not again.
        Should -Invoke Invoke-AzRestMethod -Times 2 -Exactly
    }

    It 'asks through the bounded call, with the time limit of a Resource Graph call' {
        Mock Invoke-RdaBoundedCommand { New-GraphAnswer -Rows $script:Rows }
        (Get-Written -Call $script:Print).Host.Count | Should -Be 1
        Should -Invoke Invoke-RdaBoundedCommand -Times 1 -Exactly -ParameterFilter { $CommandName -eq 'Invoke-AzRestMethod' -and $TimeoutSeconds -eq (Get-RdaCallTimeoutSeconds -Kind Graph) -and $Parameters['Method'] -eq 'POST' }
    }

    It 'throws nothing and writes the one Write-Verbose line when the count itself fails' {
        Mock Get-RdaMetricsRequestEstimate { throw "the count broke for someone@example.com in 12345678-1234-1234-1234-123456789012`nwith a second line" }
        $Shown = Get-Written -Call $script:Print -ShowVerbose
        $Shown.Host.Count | Should -Be 0
        $Shown.Verbose | Should -BeExactly @(($script:LeftOut -f 'its request count could not be read (RuntimeException)'))
        $Shown.Other.Count | Should -Be 0
    }

    It 'gives up a count whose call blocks past the time limit: no line, one Write-Verbose line, nothing thrown, at the limit' -Skip:$IsWindows {
        # A real cmdlet that blocks for 5 s, in its own process with the limit lowered to 1 s: the bounded call is the only way out.
        $Dir = Join-Path $TestDrive 'slow'
        $Module = Join-Path $Dir 'modules/Rda.SlowRest/1.0.0'
        New-Item -ItemType Directory -Path $Module -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir 'probe.ps1') -Encoding utf8 -Value @'
param($Common, $MetricsScript, $Modules)
$env:PSModulePath = $Modules + [IO.Path]::PathSeparator + $env:PSModulePath
Import-Module Rda.SlowRest
. $Common
function Global:Get-RdaCallTimeoutSeconds { param([string]$Kind) return 1 }
$VerbosePreference = 'Continue'
$Clock = [System.Diagnostics.Stopwatch]::StartNew()
$Out = @(Write-RdaMetricsEstimate -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -MetricsScript $MetricsScript -UseBatchMetrics $false 6>&1 4>&1 | ForEach-Object { '{0}: {1}' -f $_.GetType().Name, $_ })
'SECONDS {0}' -f [math]::Floor($Clock.Elapsed.TotalSeconds)
$Out
'@
        Add-Type -OutputAssembly (Join-Path $Module 'Rda.SlowRest.dll') -OutputType Library -TypeDefinition 'using System.Management.Automation; [Cmdlet("Invoke", "AzRestMethod")] public class SlowRest : PSCmdlet { [Parameter] public string Method { get; set; } [Parameter] public string Path { get; set; } [Parameter] public string Payload { get; set; } protected override void ProcessRecord() { System.Threading.Thread.Sleep(5000); } }'
        Set-Content -LiteralPath (Join-Path $Module 'Rda.SlowRest.psd1') -Encoding utf8 -Value "@{ ModuleVersion = '1.0.0'; RootModule = 'Rda.SlowRest.dll'; CmdletsToExport = '*' }"
        $Result = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $Dir 'probe.ps1') (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1') $script:MetricsScript (Join-Path $Dir 'modules') 2>&1 | ForEach-Object { [string]$_ })
        $Result[-1] | Should -BeExactly ('VerboseRecord: ' + ($script:LeftOut -f 'its request count could not be read (TimeoutException)'))
        $Result.Count | Should -Be 2 -Because ($Result -join "`n")
        $Result[0] | Should -BeIn 'SECONDS 1', 'SECONDS 2'
    }

    It 'does not wait for the network, asks once and leaves the network state as it is when the query meets a network failure' {
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-AzRestMethod { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Shown = Get-Written -Call $script:Print -ShowVerbose
        $Shown.Host.Count | Should -Be 0
        $Shown.Verbose | Should -BeExactly @(($script:LeftOut -f 'its request count could not be read (HttpRequestException)'))
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        Should -Invoke Invoke-AzRestMethod -Times 1 -Exactly
        Test-RdaNetworkDown | Should -BeFalse
    }

    It 'writes a line of fixed words and closed parts only, with nothing of the error''s text: <Name>' -ForEach @(
        @{ Name = 'an error that is thrown'; Answer = { throw [System.InvalidOperationException]::new($script:HeldText) }; Why = 'its request count could not be read (InvalidOperationException, AADSTS50020)' }
        @{ Name = 'an error answer of Azure'; Answer = { [pscustomobject]@{ StatusCode = 403; Content = (@{ error = @{ code = 'AuthorizationFailed'; message = $script:HeldText; target = $script:HeldText; details = @(@{ code = 'Inner'; message = $script:HeldText }) } } | ConvertTo-Json -Depth 5) } }; Why = 'its request count could not be read (HttpRequestException, HTTP 403, AuthorizationFailed)' }
        @{ Name = 'an error answer of Azure whose code is its text'; Answer = { [pscustomobject]@{ StatusCode = 403; Content = (@{ error = @{ code = $script:HeldText; message = $script:HeldText } } | ConvertTo-Json -Depth 5) } }; Why = 'its request count could not be read (HttpRequestException, HTTP 403)' }
        @{ Name = 'an error with no status and no code'; Answer = { throw [System.InvalidOperationException]::new('plain') }; Why = 'its request count could not be read (InvalidOperationException)' }
    ) {
        Mock Invoke-AzRestMethod $Answer
        $Shown = Get-Written -Call $script:Print -ShowVerbose
        $Shown.Host.Count | Should -Be 0
        $Shown.Other.Count | Should -Be 0
        $Shown.Verbose.Count | Should -Be 1
        $Shown.Verbose[0] | Should -BeExactly ($script:LeftOut -f $Why)
        $Shown.Verbose[0] | Should -MatchExactly $script:ClosedLine
        foreach ($Text in @($script:Held.Values) + @('Contoso', 'Payroll', 'example', 'microsoftonline', 'Trace', 'User account')) { $Shown.Verbose[0] | Should -Not -Match ([regex]::Escape($Text)) }
    }

    It 'takes the code of Azure''s error answer only when the whole code is a letter and then letters and digits: <Name>' -ForEach @(
        @{ Name = 'a code'; AnswerBody = '{"error":{"code":"AuthorizationFailed"}}'; Code = 'AuthorizationFailed' }
        @{ Name = 'a code of 3'; AnswerBody = '{"error":{"code":"Abc"}}'; Code = 'Abc' }
        @{ Name = 'a code of 64'; AnswerBody = ('{{"error":{{"code":"A{0}"}}}}' -f ('b' * 63)); Code = ('A' + ('b' * 63)) }
        @{ Name = 'a code of 2'; AnswerBody = '{"error":{"code":"Ab"}}'; Code = '' }
        @{ Name = 'a code of 65'; AnswerBody = ('{{"error":{{"code":"A{0}"}}}}' -f ('b' * 64)); Code = '' }
        @{ Name = 'a code that starts with a digit'; AnswerBody = '{"error":{"code":"1Abc"}}'; Code = '' }
        @{ Name = 'a number'; AnswerBody = '{"error":{"code":403}}'; Code = '' }
        @{ Name = 'a name with a space'; AnswerBody = '{"error":{"code":"Payroll Production"}}'; Code = '' }
        @{ Name = 'a path'; AnswerBody = '{"error":{"code":"Microsoft.Compute/virtualMachines"}}'; Code = '' }
        @{ Name = 'an e-mail-shaped name'; AnswerBody = '{"error":{"code":"someone@example.com"}}'; Code = '' }
        @{ Name = 'a code with a line break at its end'; AnswerBody = '{"error":{"code":"AuthorizationFailed\n"}}'; Code = '' }
        @{ Name = 'a code with a line break in it'; AnswerBody = '{"error":{"code":"Authorization\nFailed"}}'; Code = '' }
        @{ Name = 'an object'; AnswerBody = '{"error":{"code":{"name":"Contoso"}}}'; Code = '' }
        @{ Name = 'an error that is a text'; AnswerBody = '{"error":"Contoso"}'; Code = '' }
        @{ Name = 'no code'; AnswerBody = '{"error":{"message":"Contoso"}}'; Code = '' }
        @{ Name = 'an answer that is no JSON'; AnswerBody = 'Contoso'; Code = '' }
        @{ Name = 'an empty answer'; AnswerBody = ''; Code = '' }
    ) {
        $script:AnswerBody = $AnswerBody
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 403; Content = $script:AnswerBody } }
        $Want = if ($Code) { 'its request count could not be read (HttpRequestException, HTTP 403, {0})' -f $Code } else { 'its request count could not be read (HttpRequestException, HTTP 403)' }
        $Shown = Get-Written -Call $script:Print -ShowVerbose
        $Shown.Verbose | Should -BeExactly @(($script:LeftOut -f $Want))
        $Shown.Verbose[0] | Should -MatchExactly $script:ClosedLine
        # The same under a caller's Set-StrictMode.
        $Strict = Get-Written -Call { Set-StrictMode -Version Latest; & $script:Print } -ShowVerbose
        $Strict.Verbose | Should -BeExactly @(($script:LeftOut -f $Want))
    }

    It 'names an error by its type, and by its HTTP status and Entra code only when it has them: <Name>' -ForEach @(
        @{ Name = 'a type only'; Make = { [System.TimeoutException]::new('Invoke-AzRestMethod did not answer within 120 s') }; Want = 'TimeoutException' }
        @{ Name = 'a status'; Make = { $E = [System.Net.Http.HttpRequestException]::new('no'); $E.Data['RdaStatusCode'] = 401; $E }; Want = 'HttpRequestException, HTTP 401' }
        @{ Name = 'no status'; Make = { [System.Net.Http.HttpRequestException]::new('no') }; Want = 'HttpRequestException' }
        @{ Name = 'a status under 100'; Make = { $E = [System.Net.Http.HttpRequestException]::new('no'); $E.Data['RdaStatusCode'] = 99; $E }; Want = 'HttpRequestException' }
        @{ Name = 'a status over 599'; Make = { $E = [System.Net.Http.HttpRequestException]::new('no'); $E.Data['RdaStatusCode'] = 600; $E }; Want = 'HttpRequestException' }
        @{ Name = 'a status property (an error of .NET 5 and later)'; Make = { $E = [System.InvalidOperationException]::new('no'); $E | Add-Member -NotePropertyName StatusCode -NotePropertyValue 403; $E }; Want = 'InvalidOperationException, HTTP 403' }
        @{ Name = 'a status in Data that is a text'; Make = { $E = [System.Net.Http.HttpRequestException]::new('no'); $E.Data['RdaStatusCode'] = 'Contoso'; $E }; Want = 'HttpRequestException' }
        @{ Name = 'a status that is a text'; Make = { $E = [System.InvalidOperationException]::new('no'); $E | Add-Member -NotePropertyName StatusCode -NotePropertyValue 'Contoso'; $E }; Want = 'InvalidOperationException' }
        @{ Name = 'an Entra code'; Make = { [System.InvalidOperationException]::new("AADSTS50076: Due to a configuration change made by your administrator you must use multi-factor authentication to access 'Contoso'.") }; Want = 'InvalidOperationException, AADSTS50076' }
        @{ Name = 'an Entra code of 7 digits, and the text after it'; Make = { [System.InvalidOperationException]::new('failed with AADSTS7000215Contoso') }; Want = 'InvalidOperationException, AADSTS7000215' }
        @{ Name = 'an Entra code of 3 digits'; Make = { [System.InvalidOperationException]::new('failed with AADSTS123: Contoso') }; Want = 'InvalidOperationException' }
        @{ Name = 'the letters of an Entra code in small letters'; Make = { [System.InvalidOperationException]::new('failed with aadsts50076: Contoso') }; Want = 'InvalidOperationException' }
        @{ Name = 'a code that is not Azure''s answer''s'; Make = { $E = [System.InvalidOperationException]::new('no'); $E.Data['Code'] = 'Contoso'; $E }; Want = 'InvalidOperationException' }
        @{ Name = 'a status, a code and an Entra code'; Make = { $E = [System.Net.Http.HttpRequestException]::new('AADSTS50020 for Contoso'); $E.Data['RdaStatusCode'] = 403; $E.Data['RdaErrorCode'] = 'AuthorizationFailed'; $E }; Want = 'HttpRequestException, HTTP 403, AuthorizationFailed, AADSTS50020' }
    ) {
        $Cause = Get-RdaMetricsEstimateCause -Exception (& $Make)
        $Cause | Should -BeExactly ('its request count could not be read ({0})' -f $Want)
        (& { Set-StrictMode -Version Latest; Get-RdaMetricsEstimateCause -Exception (& $Make) }) | Should -BeExactly $Cause
    }

    It 'writes one line whatever the error''s type is named' {
        # A type whose name holds a line break, a space and an e-mail-shaped name.
        $Module = [System.Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly([System.Reflection.AssemblyName]::new('RdaOddTypeNames'), [System.Reflection.Emit.AssemblyBuilderAccess]::Run).DefineDynamicModule('RdaOddTypeNames')
        $OddType = $Module.DefineType("Odd`nName of someone@example", [System.Reflection.TypeAttributes]::Public, [System.Exception]).CreateType()
        $OddType.Name | Should -BeExactly "Odd`nName of someone@example"
        $script:Odd = [System.Activator]::CreateInstance($OddType)
        Get-RdaMetricsEstimateCause -Exception $script:Odd | Should -BeExactly 'its request count could not be read (OddNameofsomeoneexample)'
        Mock Invoke-AzRestMethod { throw $script:Odd }
        $Shown = Get-Written -Call $script:Print -ShowVerbose
        $Shown.Verbose | Should -BeExactly @(($script:LeftOut -f 'its request count could not be read (OddNameofsomeoneexample)'))
        $Shown.Verbose[0] | Should -MatchExactly $script:ClosedLine
        $Shown.Verbose[0] | Should -Not -Match "[`r`n]"
    }

    It 'asks nothing and writes nothing when there is no subscription to count' {
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows $script:Rows }
        $Written = Get-Written -Call { Write-RdaMetricsEstimate -SubscriptionIds @() -MetricsScript $script:MetricsScript -UseBatchMetrics $false } -ShowVerbose
        ($Written.Host.Count + $Written.Verbose.Count + $Written.Other.Count) | Should -Be 0
        Should -Invoke Invoke-AzRestMethod -Times 0 -Exactly
    }

    It 'sends the query once per 1000 subscriptions, as the resource count query does' {
        $script:Asked = [System.Collections.Generic.List[int]]::new()
        Mock Invoke-AzRestMethod { $script:Asked.Add(@(($Payload | ConvertFrom-Json).subscriptions).Count); New-GraphAnswer -Rows ([ordered]@{}) }
        $Ids = @(1..1001 | ForEach-Object { 'sub-{0:D4}' -f $_ })
        $Estimate = Get-RdaMetricsRequestEstimate -SubscriptionIds $Ids -MetricsScript $script:MetricsScript
        @($script:Asked) | Should -Be @(1000, 1)
        $Estimate.Skipped | Should -Be 'Resource Graph lists no resource of the metric types'
    }

    It 'counts with the batch path, and suggests nothing, when the switch is given' {
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows $script:Rows }
        $Written = Get-Written -Call { Write-RdaMetricsEstimate -SubscriptionIds 'sub-a', 'sub-b' -MetricsScript $script:MetricsScript -UseBatchMetrics $true } -ShowVerbose
        $Written.Host | Should -Be @('Metrics: about 25 Azure Monitor requests in 2 subscriptions (largest: 24).')
    }

    It 'suggests nothing in another cloud' {
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows $script:Rows }
        Mock Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ Name = 'AzureUSGovernment' } } }
        $Written = Get-Written -Call $script:Print -ShowVerbose
        $Written.Host | Should -Be @('Metrics: about 1,230 Azure Monitor requests in 2 of 3 subscriptions (largest: 1,200).')
    }

    It 'suggests nothing when the cloud cannot be read' {
        Mock Invoke-AzRestMethod { New-GraphAnswer -Rows $script:Rows }
        Mock Get-AzContext { throw 'no context' }
        $Written = Get-Written -Call $script:Print -ShowVerbose
        $Written.Host | Should -Be @('Metrics: about 1,230 Azure Monitor requests in 2 of 3 subscriptions (largest: 1,200).')
        $Written.Verbose.Count | Should -Be 0
    }
}

Describe 'Run-AllSubscriptions.ps1 prints the estimate line' -Skip:$IsWindows {

    BeforeAll {
        $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
        $script:TestBase = Join-Path $TmpBase ('MetricsRequestEstimate_' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
        $script:Tenant = '12345678-1234-1234-1234-123456789012'
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        Add-Type -AssemblyName System.IO.Compression.FileSystem

        # Subscription A: 600 virtual machines (1,200 requests; 24 in batches of 50). B: 30 disks
        # with an owner (30; 1) and 5 without (none). C: nothing of the metric types.
        $script:Big = @{ 'sub-a' = @('600|westeurope|microsoft.compute/virtualmachines|0|0|'); 'sub-b' = @('30|westeurope|microsoft.compute/disks|1|0|', '5|westeurope|microsoft.compute/disks|0|0|') }
        $script:BigLine = 'Metrics: about 1,230 Azure Monitor requests in 2 of 3 subscriptions (largest: 1,200). Add -UseBatchMetrics to send about 25.'

        function script:New-CaseHome
        {
            $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
            New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
            return $CaseHome
        }
        # One run of the wrapper in $CaseHome: its exit code and lines, the ids the stand-in collected,
        # and the subscription ids of each estimate query it sent.
        function script:Invoke-Step
        {
            param([string]$CaseHome, [hashtable]$Scenario = @{}, [string[]]$ExtraArguments = @(), [object]$Tool = $script:Tool, [int]$TimeoutSeconds = 180)
            $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
            $Body = @{ Tenant = $script:Tenant; Subscriptions = @('A', 'B', 'C' | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Sub ' + $_) } }) }
            foreach ($Key in $Scenario.Keys) { $Body[$Key] = $Scenario[$Key] }
            Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 5)) -Encoding utf8
            $CalledFile = Join-Path $CaseHome 'called.txt'
            $QueryFile = Join-Path $CaseHome 'metric-queries.txt'
            $CalledBefore = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile }).Count
            $QueriesBefore = @(if (Test-Path -LiteralPath $QueryFile) { Get-Content -LiteralPath $QueryFile }).Count
            $Run = Invoke-RdaWrapperProcess -Tool $Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams 1 -TimeoutSeconds $TimeoutSeconds -ExtraArguments $ExtraArguments
            if (-not $Run.Ended) { throw ('The wrapper run did not end within {0} seconds.' -f $TimeoutSeconds) }
            $CalledAll = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile })
            $QueriesAll = @(if (Test-Path -LiteralPath $QueryFile) { Get-Content -LiteralPath $QueryFile })
            $Text = @($Run.Text | ForEach-Object { [string]$_ })
            [pscustomobject]@{
                ExitCode = $Run.ExitCode
                Text     = $Text
                Metrics  = @($Text | Where-Object { $_.StartsWith('Metrics:', [System.StringComparison]::Ordinal) })
                Called   = @($CalledAll | Select-Object -Skip $CalledBefore)
                Queries  = @($QueriesAll | Select-Object -Skip $QueriesBefore)
                Why      = ((@($Text) | Select-Object -Last 25) -join "`n")
            }
        }
        # The run summary log of the newest consolidated zip, and the wrapper's newest transcript.
        function script:Get-RunLogs
        {
            param([string]$CaseHome)
            $Root = Join-Path $CaseHome 'InventoryReports'
            $Zip = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' | Sort-Object LastWriteTime)[-1]
            $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip.FullName)
            try
            {
                $Entry = @($Archive.Entries | Where-Object { $_.Name -ceq 'RunSummary.log' })[0]
                $Reader = [System.IO.StreamReader]::new($Entry.Open())
                try { $Summary = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
            }
            finally { $Archive.Dispose() }
            $Transcript = @(Get-ChildItem -LiteralPath $Root -File -Filter 'RunAllSubscriptions_transcript_*.txt' | Sort-Object LastWriteTime)[-1]
            [pscustomobject]@{ Summary = $Summary; Transcript = (Get-Content -LiteralPath $Transcript.FullName -Raw); Files = @(Get-ChildItem -LiteralPath $Root -Recurse -File | ForEach-Object { $_.Name }) }
        }
    }

    AfterAll {
        if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'prints the line right after the Parallelism line, with a suggestion for a big estate, and changes nothing of the run' {
        $CaseHome = New-CaseHome
        $Run = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big }
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $At = [array]::IndexOf([string[]]$Run.Text, [string](@($Run.Text | Where-Object { $_.StartsWith('Parallelism:', [System.StringComparison]::Ordinal) })[0]))
        $At | Should -BeGreaterThan -1 -Because $Run.Why
        $Run.Text[$At + 1] | Should -BeExactly $script:BigLine
        $Run.Metrics.Count | Should -Be 1
        # One query, for the subscriptions the run collects; numbers only in the line.
        $Run.Queries | Should -Be @('sub-a,sub-b,sub-c')
        $Run.Metrics[0] | Should -Not -Match 'sub-|Sub '
        # A suggestion only: the switch stays off (its provider check does not run), and every subscription is collected.
        @($Run.Text | Where-Object { $_ -match '^-UseBatchMetrics:|Register Microsoft\.Insights' }).Count | Should -Be 0
        @($Run.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c')
        # The line is in the run's main log and not in the run summary log; no file is kept for it.
        $Logs = Get-RunLogs -CaseHome $CaseHome
        $Logs.Transcript | Should -Match ([regex]::Escape($script:BigLine))
        $Logs.Summary | Should -Not -Match 'Azure Monitor requests'
        @($Logs.Files | Where-Object { $_ -match '(?i)estimate|metric-|failures|diagnostics' }).Count | Should -Be 0
    }

    It 'suggests nothing under the threshold' {
        $Run = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricRows = @{ 'sub-a' = @('500|westeurope|microsoft.compute/virtualmachines|0|0|'); 'sub-b' = @('30|westeurope|microsoft.compute/disks|1|0|') } }
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Run.Metrics | Should -Be @('Metrics: about 1,030 Azure Monitor requests in 2 of 3 subscriptions (largest: 1,000).')
    }

    It 'names the batch path''s count and suggests nothing with -UseBatchMetrics' {
        $Run = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricRows = $script:Big } -ExtraArguments '-UseBatchMetrics'
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Run.Metrics | Should -Be @('Metrics: about 25 Azure Monitor requests in 2 of 3 subscriptions (largest: 24).')
    }

    It 'prints no line and asks Resource Graph nothing with -SkipMetrics' {
        $Run = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricRows = $script:Big } -ExtraArguments '-SkipMetrics'
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Run.Metrics.Count | Should -Be 0
        $Run.Queries.Count | Should -Be 0
        $Check = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricRows = $script:Big } -ExtraArguments '-PreflightOnly', '-SkipMetrics'
        $Check.ExitCode | Should -Be 0 -Because $Check.Why
        $Check.Metrics.Count | Should -Be 0
        $Check.Queries.Count | Should -Be 0
    }

    It 'counts the per-resource path for a subscription left without Microsoft.Insights, with -UseBatchMetrics' {
        # Nobody can answer the offer to register it here, so subscription A keeps the per-resource path this run.
        $Run = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricRows = $script:Big; InsightsNotRegisteredIds = @('sub-a') } -ExtraArguments '-UseBatchMetrics'
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Run.Metrics | Should -Be @('Metrics: about 1,201 Azure Monitor requests in 2 of 3 subscriptions (largest: 1,200).')
    }

    It 'says under -PreflightOnly, with the switch, that its number holds if every subscription can send batch requests, and reads no provider' {
        $Run = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricRows = $script:Big; InsightsNotRegisteredIds = @('sub-a') } -ExtraArguments '-PreflightOnly', '-UseBatchMetrics'
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Run.Metrics | Should -Be @('Metrics: about 25 Azure Monitor requests in 2 of 3 subscriptions (largest: 24). This holds if every subscription can send batch requests.')
        # The provider check does not run in a check-only run: no check line, no offer to register.
        @($Run.Text | Where-Object { $_ -match '^-UseBatchMetrics:|Register Microsoft\.Insights' }).Count | Should -Be 0
    }

    It 'removes the private copy of old resume files in the statement right before the passing exit of a check-only run' {
        # After an Azure call that was given up the exit ends the process directly, and the finally of the check-only block does not run.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Try = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $N.Finally -and $N.Finally.Extent.Text -match 'PfCopy' }, $true))
        $Try.Count | Should -Be 1
        $Texts = @($Try[0].Body.Statements | ForEach-Object { $_.Extent.Text })
        $Exit = @(0..($Texts.Count - 1) | Where-Object { $Texts[$_] -ceq '& $PfDone 0' })
        $Exit.Count | Should -Be 1
        $Texts[$Exit[0] - 1] | Should -Match 'Remove-Item -LiteralPath \$PfCopy'
    }

    It 'leaves no private copy of old resume files behind when a check-only run passes with its count given up' {
        # A tool of this test alone. Its Invoke-AzRestMethod is a real cmdlet, so the count's call runs under its time
        # limit, as an Az cmdlet does: it never answers the count's query and hands every other call to the stand-in
        # function. The count is given up at the time limit of a Resource Graph call (about two minutes), and the
        # check-only run then ends the process directly.
        $Stalled = New-RdaWrapperProcessTool -TestBase (Join-Path $script:TestBase 'stalled')
        $Accounts = Join-Path $Stalled.Modules 'Az.Accounts/99.0.0'
        $StandIn = Get-Content -LiteralPath (Join-Path $Accounts 'Az.Accounts.psm1') -Raw
        $StandIn.Contains('function Invoke-AzRestMethod') | Should -BeTrue
        Set-Content -LiteralPath (Join-Path $Accounts 'Az.Accounts.psm1') -Value $StandIn.Replace('function Invoke-AzRestMethod', 'function Invoke-RdaStandInRest') -Encoding utf8
        $Hand = 'param($M, $P, $B) if (-not (Get-Command -Name Invoke-RdaStandInRest -ErrorAction SilentlyContinue)) { Import-Module -Name Az.Accounts }; Invoke-RdaStandInRest -Method $M -Path $P -Payload $B'
        Add-Type -OutputAssembly (Join-Path $Accounts 'Rda.StalledRest.dll') -OutputType Library -TypeDefinition ('using System.Management.Automation; [Cmdlet("Invoke", "AzRestMethod")] public class StalledRest : PSCmdlet { [Parameter] public string Method { get; set; } [Parameter] public string Path { get; set; } [Parameter] public string Payload { get; set; } protected override void ProcessRecord() { if ((Payload ?? "").Contains("make_list")) { System.Threading.Thread.Sleep(System.Threading.Timeout.Infinite); } foreach (var Item in InvokeCommand.InvokeScript("' + $Hand + '", false, System.Management.Automation.Runspaces.PipelineResultTypes.None, null, Method ?? "GET", Path, Payload)) { WriteObject(Item); } } }')
        Set-Content -LiteralPath (Join-Path $Accounts 'Az.Accounts.psd1') -Value "@{ ModuleVersion = '99.0.0'; RootModule = 'Az.Accounts.psm1'; NestedModules = @('Rda.StalledRest.dll'); FunctionsToExport = '*'; CmdletsToExport = '*' }" -Encoding utf8

        # A run that stops at Sub B leaves its resume state; an earlier version named that file with the tenant id.
        $CaseHome = New-CaseHome
        $Root = Join-Path $CaseHome 'InventoryReports'
        $First = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big; NetDownNoZipIds = @('sub-b') }
        $First.ExitCode | Should -Be 2 -Because $First.Why
        $State = @(Get-ChildItem -LiteralPath $Root -File -Force -Filter '.resume-state-*.json')
        $State.Count | Should -Be 1
        Rename-Item -LiteralPath $State[0].FullName -NewName ('.resume-state-{0}.json' -f $script:Tenant)
        $Before = @(Get-ChildItem -LiteralPath $Root -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object)
        # The check-only run makes its private copy in the temp folder: this run gets a temp folder of its own.
        $Temp = Join-Path $CaseHome 'temp'
        New-Item -ItemType Directory -Path $Temp -Force | Out-Null
        $TempBefore = $env:TMPDIR
        try
        {
            $env:TMPDIR = $Temp
            $Check = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big } -ExtraArguments '-PreflightOnly', '-Verbose' -Tool $Stalled -TimeoutSeconds 300
        }
        finally { $env:TMPDIR = $TempBefore }
        $Check.ExitCode | Should -Be 0 -Because $Check.Why
        # The copy was made, the count was given up at its time limit, and the run passed and ended the process directly.
        @($Check.Text | Where-Object { $_ -match 'this check reads a copy renamed the same way' }).Count | Should -Be 1 -Because $Check.Why
        @($Check.Text | Where-Object { $_ -match 'line is left out' }) | Should -BeExactly @('VERBOSE: The "Metrics:" line is left out for the 2 subscription(s) of this run: its request count could not be read (TimeoutException).')
        $Check.Metrics.Count | Should -Be 0
        $Check.Text | Should -Contain 'Every check passed.'
        @($Check.Text | Where-Object { $_ -match 'given up while still waiting; ending this process directly' }).Count | Should -Be 1 -Because $Check.Why
        # Nothing of the copy is left, and the inventory folder is as it was.
        @(Get-ChildItem -LiteralPath $Temp -Force -Filter 'rda-preflight-*').Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $Root -Recurse -Force | ForEach-Object { $_.FullName } | Sort-Object) | Should -Be $Before
    }

    It 'prints the line under -PreflightOnly, before its last line, and writes nothing' {
        $CaseHome = New-CaseHome
        $Run = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big } -ExtraArguments '-PreflightOnly'
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Last = [array]::IndexOf([string[]]$Run.Text, 'Every check passed.')
        $Last | Should -BeGreaterThan 0 -Because $Run.Why
        $Run.Text[$Last - 1] | Should -BeExactly $script:BigLine
        $Run.Queries | Should -Be @('sub-a,sub-b,sub-c')
        $Run.Called.Count | Should -Be 0
        @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Recurse -Force).Count | Should -Be 0
    }

    It 'leaves the run as it is when the count cannot be made: <Name>' -ForEach @(
        @{ Name = 'the query is refused'; Scenario = @{ MetricQuery = 'Refused' } }
        @{ Name = 'the query throws'; Scenario = @{ MetricQuery = 'Throws' } }
        @{ Name = 'the query throws a time-out error'; Scenario = @{ MetricQuery = 'Timeout' } }
        @{ Name = 'the query returns nothing'; Scenario = @{} }
    ) {
        # The same run with the count made, to hold this one against.
        $WithHome = New-CaseHome
        $With = Invoke-Step -CaseHome $WithHome -Scenario @{ MetricRows = $script:Big }
        $CaseHome = New-CaseHome
        $Run = Invoke-Step -CaseHome $CaseHome -Scenario $Scenario
        $Run.Metrics.Count | Should -Be 0
        $Run.Queries | Should -Be @('sub-a,sub-b,sub-c')
        $Run.ExitCode | Should -Be $With.ExitCode -Because $Run.Why
        $Run.ExitCode | Should -Be 0
        @($Run.Called | Sort-Object) | Should -Be @($With.Called | Sort-Object)
        @($Run.Text | Where-Object { $_ -match 'line is left out|request count could not be read|stand-in: the query' }).Count | Should -Be 0 -Because $Run.Why
        # The run prints the lines it prints with the count made, less the one line (numbers, times and ids aside:
        # a number reads the same whatever its length, as a process id of three or of five digits).
        # The progress bar's own text is left out: its 'Processing subscriptions' lines, and the blanks that clear the
        # bar in front of a line (a console row of 80 or more).
        $Plain = { param([string[]]$Lines) @($Lines | ForEach-Object { $_ -replace '^ {80,}', '' } | Where-Object { -not $_.StartsWith('Metrics:', [System.StringComparison]::Ordinal) -and $_ -cnotmatch 'Processing subscriptions' } | ForEach-Object { $_ -replace '[0-9a-fA-F]{4,}', '#' -replace '\d+', '#' }) }
        (& $Plain $Run.Text) | Should -Be (& $Plain $With.Text)
        # The same files, by kind: no failures or diagnostics log is made for it.
        $Kind = { param([string[]]$Names) @($Names | ForEach-Object { $_ -replace '[0-9]', '0' -replace '_[0-9a-f]{4}\.', '_0000.' } | Sort-Object) }
        (& $Kind (Get-RunLogs -CaseHome $CaseHome).Files) | Should -Be (& $Kind (Get-RunLogs -CaseHome $WithHome).Files)
        @((Get-RunLogs -CaseHome $CaseHome).Files | Where-Object { $_ -match '(?i)failures|diagnostics' }).Count | Should -Be 0
    }

    It 'says why with Write-Verbose, and only when the run is started with -Verbose' {
        $Shown = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricQuery = 'Refused' } -ExtraArguments '-Verbose'
        $Shown.ExitCode | Should -Be 0 -Because $Shown.Why
        @($Shown.Text | Where-Object { $_ -match 'line is left out' }) | Should -BeExactly @('VERBOSE: The "Metrics:" line is left out for the 3 subscription(s) of this run: its request count could not be read (HttpRequestException, HTTP 403, AuthorizationFailed).')
        $Shown.Metrics.Count | Should -Be 0
        # Nothing of the error's text: the stand-in's answer and error name a person, an id and a path.
        @($Shown.Text | Where-Object { $_ -match 'stand-in: the query|someone@example|rg-payroll' }).Count | Should -Be 0
        $Thrown = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricQuery = 'Throws' } -ExtraArguments '-Verbose'
        @($Thrown.Text | Where-Object { $_ -match 'line is left out' }) | Should -BeExactly @('VERBOSE: The "Metrics:" line is left out for the 3 subscription(s) of this run: its request count could not be read (InvalidOperationException).')
        @($Thrown.Text | Where-Object { $_ -match 'stand-in: the query|someone@example|rg-payroll|its second line' }).Count | Should -Be 0
        $Late = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricQuery = 'Timeout' } -ExtraArguments '-Verbose'
        @($Late.Text | Where-Object { $_ -match 'line is left out' }) | Should -BeExactly @('VERBOSE: The "Metrics:" line is left out for the 3 subscription(s) of this run: its request count could not be read (TimeoutException).')
        $Empty = Invoke-Step -CaseHome (New-CaseHome) -ExtraArguments '-Verbose'
        @($Empty.Text | Where-Object { $_ -match 'line is left out' }) | Should -BeExactly @('VERBOSE: The "Metrics:" line is left out for the 3 subscription(s) of this run: Resource Graph lists no resource of the metric types.')
        $Quiet = Invoke-Step -CaseHome (New-CaseHome) -Scenario @{ MetricQuery = 'Refused' }
        @($Quiet.Text | Where-Object { $_ -match 'line is left out|request count could not be read' }).Count | Should -Be 0
    }

    It 'counts only the subscriptions a run that continues collects' {
        $CaseHome = New-CaseHome
        # Sub A completes; the network stops Sub B, so Sub C is not reached.
        $First = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big; NetDownNoZipIds = @('sub-b') }
        $First.ExitCode | Should -Be 2 -Because $First.Why
        $First.Metrics | Should -Be @($script:BigLine)
        $First.Queries | Should -Be @('sub-a,sub-b,sub-c')
        # A check-only run in the same folder counts what the run that goes on would collect: B and C, and collects nothing.
        $Check = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big } -ExtraArguments '-PreflightOnly'
        $Check.ExitCode | Should -Be 0 -Because $Check.Why
        $Check.Queries | Should -Be @('sub-b,sub-c')
        $Check.Metrics | Should -Be @('Metrics: about 30 Azure Monitor requests in 1 of 2 subscriptions (largest: 30).')
        $Check.Called.Count | Should -Be 0
        # The run goes on with B and C: A, with its 1,200 requests, is not counted.
        $Second = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big }
        $Second.ExitCode | Should -Be 0 -Because $Second.Why
        @($Second.Called | Sort-Object) | Should -Be @('sub-b', 'sub-c')
        $Second.Queries | Should -Be @('sub-b,sub-c')
        $Second.Metrics | Should -Be @('Metrics: about 30 Azure Monitor requests in 1 of 2 subscriptions (largest: 30).')
    }

    It 'keeps no state: the next run and the one after it count again and print the same line' {
        $CaseHome = New-CaseHome
        $Runs = @(1..3 | ForEach-Object { Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = $script:Big } })
        foreach ($Run in $Runs)
        {
            $Run.ExitCode | Should -Be 0 -Because $Run.Why
            $Run.Metrics | Should -Be @($script:BigLine)
            $Run.Queries | Should -Be @('sub-a,sub-b,sub-c')
        }
        # A run after those, with other resources, prints their numbers: nothing was kept.
        $Other = Invoke-Step -CaseHome $CaseHome -Scenario @{ MetricRows = @{ 'sub-c' = @('7|westeurope|microsoft.containerregistry/registries|0|0|') } }
        $Other.Metrics | Should -Be @('Metrics: about 7 Azure Monitor requests in 1 of 3 subscriptions (largest: 7).')
        @((Get-RunLogs -CaseHome $CaseHome).Files | Where-Object { $_ -match '(?i)estimate|metric-' }).Count | Should -Be 0
    }
}
