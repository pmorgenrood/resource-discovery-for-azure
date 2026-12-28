# Requires -Modules Pester
# =============================================================================
# MetricsBatch.Tests.ps1
#
# Tests for -UseBatchMetrics in Extension/Metrics.ps1 (the Azure Monitor batch
# API, metrics:getBatch) and for the Microsoft.Insights provider preflight in
# Functions/Common.Functions.ps1:
#   - work items: grouped by subscription, region, namespace, metric names,
#     time window, time grain and aggregation, at most 50 resources each;
#     what the batch call cannot express keeps the per-resource path;
#   - the switch off: no batch request, no provider read, no token;
#   - the records are the same as the per-resource path's on the same data,
#     with and without -Obfuscate;
#   - answers map back to resources whatever the case of the returned id;
#   - a metric with an errorCode other than Success, a resource missing from
#     the answer, a failed request and a refused request (403) all fall back
#     to the per-resource path, never dropped;
#   - a subscription where Microsoft.Insights is not registered is not batched;
#   - the preflight registers only on a "y", says what to run otherwise, and
#     waits on one bounded deadline.
#
# The batch requests run inside ForEach-Object -Parallel runspaces, which
# Pester mocks do not reach, so the batch endpoint is a local HttpListener
# (Metrics.ps1's internal -MetricsBatchEndpointFormat points at it). It writes
# every request to a file and answers from the same deterministic data as the
# stand-in Get-AzMetric, so the two paths can be compared record by record. It
# answers the way the live API does (seen on the sandbox, 2026-11-05): no
# errorCode on an answered metric, and only the asked aggregation in a point.
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/MetricsBatch.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:MetricsScript = Join-Path $script:RepoRoot 'Extension/Metrics.ps1'
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/MetricsProgress.Functions.ps1')

    $script:SubscriptionId = '12345678-1234-1234-1234-123456789012'
    $script:OtherSubscriptionId = '87654321-4321-4321-4321-210987654321'
    $script:TenantId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
    $script:Subscriptions = @(
        [PSCustomObject]@{ id = $script:SubscriptionId; Name = 'test-subscription'; tenantId = $script:TenantId },
        [PSCustomObject]@{ id = $script:OtherSubscriptionId; Name = 'other-subscription'; tenantId = $script:TenantId }
    )

    # The data both paths return for a resource id and metric name: 30 points,
    # every 7th one without a value. Seeded on the lower-case id, since the
    # batch body carries ids in lower case. Some values are whole numbers, which
    # JSON carries without a fraction.
    $script:PointSource = @'
function Get-TestPoints([string]$ResourceId, [string]$Name)
{
    $Seed = 0
    foreach ($Char in ($ResourceId.ToLowerInvariant() + '|' + $Name).ToCharArray()) { $Seed = ($Seed * 31 + [int]$Char) % 100003 }
    for ($P = 0; $P -lt 30; $P++)
    {
        $Value = if ($P % 7 -eq 3) { $null } else { [double](($Seed + $P * 37) % 1000) / 10 }
        [ordered]@{
            Average = $Value
            Minimum = if ($null -ne $Value) { $Value - 0.5 } else { $null }
            Maximum = if ($null -ne $Value) { [math]::Floor($Value) } else { $null }
            Total   = if ($null -ne $Value) { $Value * 3 } else { $null }
            Count   = if ($null -ne $Value) { [double](($Seed + $P) % 50) } else { $null }
        }
    }
}
'@

    $script:ModuleRoot = Join-Path $TestDrive 'modules'
    $FakeModuleDir = Join-Path $script:ModuleRoot 'Az.Monitor'
    New-Item -ItemType Directory -Path $FakeModuleDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $FakeModuleDir 'Az.Monitor.psm1') -Encoding utf8 -Value ($script:PointSource + @'

function Get-AzMetric
{
    [CmdletBinding()]
    param([string]$ResourceId, [string[]]$MetricName, [datetime]$StartTime, [datetime]$EndTime, [timespan]$TimeGrain, [string]$AggregationType, $DefaultProfile)

    $Names = @($MetricName)
    $CallFile = Join-Path $env:RDA_TEST_METRIC_CALL_DIR ([guid]::NewGuid().ToString() + '.json')
    [ordered]@{ ResourceId = $ResourceId; MetricName = $Names; AggregationType = $AggregationType } | ConvertTo-Json -Compress | Set-Content -LiteralPath $CallFile -Encoding utf8
    # RDA_TEST_METRIC_NOTFOUND lists resource names (';') Azure Monitor answers with 404, as Get-AzMetric reports it.
    if (@($env:RDA_TEST_METRIC_NOTFOUND -split ';' | Where-Object { $_ }) -contains ($ResourceId -split '/')[-1]) { throw "Operation returned an invalid status code 'NotFound'" }
    foreach ($Name in $Names)
    {
        $Start = $StartTime
        $Data = [System.Collections.Generic.List[object]]::new()
        $Hour = 0
        foreach ($Fields in (Get-TestPoints -ResourceId $ResourceId -Name $Name))
        {
            $Point = [ordered]@{ TimeStamp = $Start.AddHours($Hour++) }
            foreach ($Key in $Fields.Keys) { $Point[$Key] = $Fields[$Key] }
            $Data.Add([PSCustomObject]$Point)
        }
        [PSCustomObject]@{ Id = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name; Name = [PSCustomObject]@{ Value = $Name; LocalizedValue = $Name }; Data = $Data }
    }
}
Export-ModuleMember -Function Get-AzMetric
'@)

    $script:OriginalModulePath = $env:PSModulePath
    $script:OriginalDebugLogFile = $Global:DebugLogFile
    $env:PSModulePath = $script:ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath

    # The batch endpoint: a local HttpListener in a thread job. Control.json says
    # how to answer: Status (an HTTP status for every request), FailFirst (fail
    # the first N requests with Status), OmitNames (resource names left out of
    # every answer), ErrorMetrics ('name|metric' answered with an error code),
    # UpperIds (return resource ids in upper case).
    $script:ServerDir = Join-Path $TestDrive 'server'
    New-Item -ItemType Directory -Path (Join-Path $script:ServerDir 'calls') -Force | Out-Null
    $script:ControlFile = Join-Path $script:ServerDir 'control.json'
    '{}' | Set-Content -LiteralPath $script:ControlFile -Encoding utf8
    $Probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $Probe.Start(); $script:Port = $Probe.LocalEndpoint.Port; $Probe.Stop()
    $script:Endpoint = 'http://127.0.0.1:{0}/{{0}}' -f $script:Port
    $script:Listener = Start-ThreadJob -ArgumentList $script:Port, $script:ServerDir, $script:PointSource -ScriptBlock {
        param($Port, $ServerDir, $PointSource)
        . ([scriptblock]::Create($PointSource))
        $Http = [System.Net.HttpListener]::new()
        $Http.Prefixes.Add(('http://127.0.0.1:{0}/' -f $Port))
        $Http.Start()
        $Seen = 0
        $LastControlText = ''
        while ($Http.IsListening)
        {
            $Context = $Http.GetContext()
            $Request = $Context.Request
            if ($Request.Url.AbsolutePath -eq '/stop') { $Context.Response.Close(); $Http.Stop(); break }
            $Reader = [System.IO.StreamReader]::new($Request.InputStream)
            $BodyText = $Reader.ReadToEnd()
            $ControlText = Get-Content -LiteralPath (Join-Path $ServerDir 'control.json') -Raw
            # Each run writes its own control (with a run id), so FailFirst counts that run's requests.
            if ($ControlText -ne $LastControlText) { $Seen = 0; $LastControlText = $ControlText }
            $Control = $ControlText | ConvertFrom-Json -AsHashtable
            $Query = [System.Web.HttpUtility]::ParseQueryString($Request.Url.Query)
            $Record = [ordered]@{ Path = $Request.Url.AbsolutePath; Names = [string]$Query['metricnames']; Namespace = [string]$Query['metricnamespace']; Aggregation = [string]$Query['aggregation']; Interval = [string]$Query['interval']; Authorization = [string]$Request.Headers['Authorization']; Body = $BodyText }
            $Record | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $ServerDir ('calls/{0}.json' -f [guid]::NewGuid())) -Encoding utf8
            $Seen++
            $Status = 200
            $Out = $null
            $FailFirst = if ($Control.ContainsKey('FailFirst')) { [int]$Control['FailFirst'] } else { [int]::MaxValue }
            $Sequence = @($Control['StatusSequence'])
            if ($Control.ContainsKey('StatusSequence') -and $Seen -le $Sequence.Count -and [int]$Sequence[$Seen - 1] -ne 0)
            {
                # StatusSequence: the status of the run's nth request (0: answer it).
                $Status = [int]$Sequence[$Seen - 1]
                $Out = @{ error = @{ code = 'TestError'; message = 'test failure' } }
            }
            elseif ($Control.ContainsKey('Status') -and $Seen -le $FailFirst)
            {
                $Status = [int]$Control['Status']
                $Out = @{ error = @{ code = 'TestError'; message = 'test failure' } }
            }
            else
            {
                $Ids = @(($BodyText | ConvertFrom-Json).resourceids)
                $Names = @(([string]$Query['metricnames']) -split ',' | ForEach-Object { [uri]::UnescapeDataString($_) })
                $Values = foreach ($Id in $Ids)
                {
                    $ResName = ($Id -split '/')[-1]
                    if (@($Control['OmitNames']) -contains $ResName) { continue }
                    $Metrics = foreach ($Name in $Names)
                    {
                        if (@($Control['ErrorMetrics']) -contains ($ResName + '|' + $Name))
                        {
                            @{ name = @{ value = $Name; localizedValue = $Name }; errorCode = 'InvalidMetric'; errorMessage = 'not supported'; timeseries = @() }
                            continue
                        }
                        $Points = foreach ($Fields in (Get-TestPoints -ResourceId $Id -Name $Name))
                        {
                            $Json = [ordered]@{ timeStamp = '2026-01-01T00:00:00Z' }
                            # As the live API answers: only the asked aggregation, and no field for a point without a value.
                            $Asked = [string]$Query['aggregation']
                            foreach ($Key in $Fields.Keys) { if ($null -ne $Fields[$Key] -and $Key -eq $Asked) { $Json[$Key.ToLowerInvariant()] = $Fields[$Key] } }
                            $Json
                        }
                        $Answer = @{ name = @{ value = $Name; localizedValue = $Name }; unit = 'Count'; timeseries = @(@{ metadatavalues = @(); data = @($Points) }) }
                        # The live API leaves errorCode out of an answered metric; the doc's sample has 'Success'.
                        if ($Control['WithErrorCode']) { $Answer['errorCode'] = 'Success' }
                        $Answer
                    }
                    $ReturnId = if ($Control['UpperIds']) { $Id.ToUpperInvariant() } else { $Id }
                    @{ resourceid = $ReturnId; resourceregion = 'westeurope'; namespace = [string]$Query['metricnamespace']; value = @($Metrics) }
                }
                $Out = @{ values = @($Values) }
            }
            $Text = if ($Control['BadJson'] -and $Status -eq 200) { '{"values":[ not json' } else { $Out | ConvertTo-Json -Depth 12 -Compress }
            if ($Control['DuplicateMaximum'])
            {
                # A second "Maximum" key after each "maximum", with another value: the first must win.
                $Text = [regex]::Replace($Text, '"maximum":(-?[0-9.Ee+-]+)', { param($M) '"maximum":' + $M.Groups[1].Value + ',"Maximum":-1' })
            }
            if ($Control['PascalKeys'])
            {
                # Keys in another case than the doc's, to show they are read without case.
                $Text = [regex]::Replace($Text, '"(values|resourceid|value|name|errorCode|timeseries|data|average|minimum|maximum|total|count)":', { param($M) '"' + $M.Groups[1].Value.Substring(0, 1).ToUpperInvariant() + $M.Groups[1].Value.Substring(1) + '":' })
            }
            $Bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
            $Context.Response.StatusCode = $Status
            if ($Status -eq 429 -and $Control.ContainsKey('RetryAfter')) { $Context.Response.AddHeader('Retry-After', [string]$Control['RetryAfter']) }
            if ($Status -eq 429 -and $Control.ContainsKey('RetryAfterDateSeconds')) { $Context.Response.AddHeader('Retry-After', [DateTimeOffset]::UtcNow.AddSeconds([int]$Control['RetryAfterDateSeconds']).ToString('r')) }
            $Context.Response.ContentType = 'application/json'
            if ($Control['StallBodySeconds'] -and $Status -eq 200)
            {
                # Headers and half the body, then a stall: only a timeout on the whole request ends it.
                $Context.Response.ContentLength64 = $Bytes.Length
                $Half = [int]($Bytes.Length / 2)
                $Context.Response.OutputStream.Write($Bytes, 0, $Half)
                $Context.Response.OutputStream.Flush()
                Start-Sleep -Seconds ([int]$Control['StallBodySeconds'])
                try { $Context.Response.OutputStream.Write($Bytes, $Half, $Bytes.Length - $Half) } catch { }
            }
            else
            {
                $Context.Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
            }
            try { $Context.Response.Close() } catch { }
        }
    }
    # Wait for the listener to answer.
    $Ready = $false
    for ($Try = 0; $Try -lt 50 -and -not $Ready; $Try++)
    {
        try { $null = Invoke-WebRequest -Uri ('http://127.0.0.1:{0}/ping' -f $script:Port) -Method Post -Body '{"resourceids":[]}' -SkipHttpErrorCheck -TimeoutSec 2; $Ready = $true } catch { Start-Sleep -Milliseconds 100 }
    }
    if (-not $Ready) { throw 'the test listener did not start' }

    # Main-thread stand-ins: the Az context (AzureCloud), the data plane token,
    # and the ARM reads and writes of the provider state.
    $Global:RdaTestBatchEnvironment = 'AzureCloud'
    function Get-AzContext { return [PSCustomObject]@{ Environment = [PSCustomObject]@{ Name = $Global:RdaTestBatchEnvironment } } }
    $Global:RdaTestBatchTokenCalls = [System.Collections.Generic.List[object]]::new()
    # Token options: RdaTestBatchTokenMinutes (lifetime), RdaTestBatchTokenSecure (a SecureString, as Az.Accounts 5 gives).
    $Global:RdaTestBatchTokenMinutes = 60
    $Global:RdaTestBatchTokenSecure = $false
    function Get-AzAccessToken
    {
        param([string]$ResourceUrl, [string]$TenantId)
        $Global:RdaTestBatchTokenCalls.Add([PSCustomObject]@{ ResourceUrl = $ResourceUrl; TenantId = $TenantId })
        $Value = if ($Global:RdaTestBatchTokenSecure) { ConvertTo-SecureString -String 'test-token' -AsPlainText -Force } else { 'test-token' }
        return [PSCustomObject]@{ Token = $Value; ExpiresOn = [DateTimeOffset]::UtcNow.AddMinutes($Global:RdaTestBatchTokenMinutes) }
    }
    $Global:RdaTestBatchProviderStates = @{}
    $Global:RdaTestBatchArmCalls = [System.Collections.Generic.List[object]]::new()
    function Invoke-AzRestMethod
    {
        param([string]$Method, [string]$Path, [string]$Payload)
        $Global:RdaTestBatchArmCalls.Add([PSCustomObject]@{ Method = $Method; Path = $Path })
        $Sub = ($Path -split '/')[2]
        $State = if ($Global:RdaTestBatchProviderStates.ContainsKey($Sub)) { $Global:RdaTestBatchProviderStates[$Sub] } else { 'Registered' }
        return [PSCustomObject]@{ StatusCode = 200; Content = (@{ namespace = 'Microsoft.Insights'; registrationState = $State } | ConvertTo-Json) }
    }

    function New-TestResource
    {
        param([string]$Type, [string]$Provider, [string]$Name, [string]$Kind = '', [string]$ManagedBy = '', [string]$SubscriptionId = $script:SubscriptionId, [string]$Location = 'westeurope')

        return [PSCustomObject]@{
            TYPE           = $Type
            Id             = '/subscriptions/{0}/resourceGroups/RG-Metrics-Test/providers/{1}/{2}' -f $SubscriptionId, $Provider, $Name
            subscriptionId = $SubscriptionId
            ResourceGroup  = 'RG-Metrics-Test'
            Name           = $Name
            Location       = $Location
            kind           = $Kind
            ManagedBy      = $ManagedBy
        }
    }

    function New-TestDisk
    {
        param([string]$Name, [string]$SubscriptionId = $script:SubscriptionId, [string]$Location = 'westeurope')
        return New-TestResource -Type 'microsoft.compute/disks' -Provider 'Microsoft.Compute/disks' -Name $Name -SubscriptionId $SubscriptionId -Location $Location -ManagedBy '/subscriptions/x/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm-owner'
    }

    function Get-MixedResources
    {
        return @(
            (New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'VM-01'),
            (New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-02'),
            (New-TestDisk -Name 'Disk-01'),
            (New-TestDisk -Name 'disk-02'),
            (New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-dtu' -Kind 'v12.0,user'),
            (New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-vcore' -Kind 'v12.0,user,vcore,serverless'),
            (New-TestResource -Type 'microsoft.web/sites' -Provider 'Microsoft.Web/sites' -Name 'func-01' -Kind 'functionapp,linux'),
            (New-TestResource -Type 'microsoft.compute/virtualmachinescalesets' -Provider 'Microsoft.Compute/virtualMachineScaleSets' -Name 'vmss-01'),
            (New-TestResource -Type 'microsoft.documentdb/databaseaccounts' -Provider 'Microsoft.DocumentDB/databaseAccounts' -Name 'cosmos-01'),
            (New-TestResource -Type 'microsoft.containerregistry/registries' -Provider 'Microsoft.ContainerRegistry/registries' -Name 'acr01')
        )
    }

    # Runs Metrics.ps1 and returns the Get-AzMetric calls, the batch requests,
    # the records and the debug log lines.
    function Invoke-MetricsRun
    {
        param([object[]]$Resources, [string]$RunName, [switch]$Batch, [string]$BatchName = 'UseBatchMetrics', [hashtable]$Control = @{}, [int]$Concurrency = 16, [switch]$Obfuscate, [hashtable]$Dictionaries, [string[]]$PerCallSubscriptions = @(), [object[]]$Subscriptions = $script:Subscriptions, [int]$CallTimeout = 120, [string]$Endpoint = $script:Endpoint, [switch]$KeepOffRegions, $Progress = $null)

        # Each run starts as a new run does, with no region whose batch endpoint did
        # not answer; -KeepOffRegions runs it as the next subscription of the same run.
        if (-not $KeepOffRegions) { $Global:RdaMetricsBatchOffRegions = $null }

        $RunDir = Join-Path $TestDrive $RunName
        $CallDir = Join-Path $RunDir 'calls'
        New-Item -ItemType Directory -Path $CallDir -Force | Out-Null
        Get-ChildItem -LiteralPath (Join-Path $script:ServerDir 'calls') -File | Remove-Item -Force
        $RunControl = @{ RunId = $RunName } + $Control
        ($RunControl | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $script:ControlFile -Encoding utf8
        $env:RDA_TEST_METRIC_CALL_DIR = $CallDir
        $Global:DebugLogFile = Join-Path $RunDir 'debug.log'
        $Global:RdaTestBatchTokenCalls.Clear()
        $Global:RdaTestBatchArmCalls.Clear()

        $Arguments = @{
            Subscriptions              = $Subscriptions
            Resources                  = $Resources
            Task                       = 'Processing'
            ConcurrencyLimit           = $Concurrency
            FilePath                   = (Join-Path $RunDir 'Metrics_test')
            Obfuscate                  = [bool]$Obfuscate
            MetricsBatchEndpointFormat = $Endpoint
            MetricsCallTimeoutSeconds  = $CallTimeout
        }
        $Arguments[$BatchName] = [bool]$Batch
        if ($null -ne $Progress) { $Arguments['MetricsProgress'] = $Progress }
        if ($PerCallSubscriptions.Count -gt 0) { $Arguments['MetricsBatchPerCallSubscriptionIds'] = $PerCallSubscriptions }
        if ($Obfuscate)
        {
            $Arguments['ResourceIdDictionary'] = $Dictionaries.Id
            $Arguments['ResourceNameDictionary'] = $Dictionaries.Name
            $Arguments['ResourceSubDictionary'] = $Dictionaries.Sub
            $Arguments['ResourceGroupDictionary'] = $Dictionaries.Rg
            # Metrics.ps1 -Obfuscate stops unless ResourceInventory.ps1's
            # Get-ObfuscatedResourceId is defined. Every resource here is in the
            # dictionaries, so this stand-in must never be called.
            function Get-ObfuscatedResourceId { param($ResourceId) throw "stand-in: Get-ObfuscatedResourceId was called for $ResourceId" }
        }
        $Global:MetricsFailedSubs = @()
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Output = @()
        try
        {
            $Output = @(& $script:MetricsScript @Arguments *>&1)
        }
        finally
        {
            $Global:DebugLogFile = $script:OriginalDebugLogFile
        }

        $Files = @(Get-ChildItem -LiteralPath $RunDir -Filter 'Metrics_test_*.json')
        return [PSCustomObject]@{
            Calls        = @(Get-ChildItem -LiteralPath $CallDir -Filter '*.json' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json })
            Posts        = @(Get-ChildItem -LiteralPath (Join-Path $script:ServerDir 'calls') -Filter '*.json' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json })
            Records      = @($Files | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).Metrics })
            RawJson      = @($Files | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })
            DebugLines   = @(if (Test-Path -LiteralPath (Join-Path $RunDir 'debug.log')) { Get-Content -LiteralPath (Join-Path $RunDir 'debug.log') })
            TokenCalls   = @($Global:RdaTestBatchTokenCalls)
            ArmCalls     = @($Global:RdaTestBatchArmCalls)
            FailedSubs   = @($Global:MetricsFailedSubs)
            Seconds      = $Clock.Elapsed.TotalSeconds
            Output       = @($Output | ForEach-Object { [string]$_ })
        }
    }

    # 'ID|Metric' -> the record as canonical JSON (sorted names), types kept.
    function ConvertTo-RecordMap
    {
        param([object[]]$Records)
        $Map = @{}
        foreach ($Record in $Records)
        {
            $Sorted = [ordered]@{}
            foreach ($Property in ($Record.PSObject.Properties | Sort-Object Name)) { $Sorted[$Property.Name] = $Property.Value }
            $Map[('{0}|{1}' -f $Record.ID, $Record.Metric)] = ($Sorted | ConvertTo-Json -Depth 5 -Compress)
        }
        return $Map
    }

    function Assert-SameRecords
    {
        param($Expected, $Actual)
        $Want = ConvertTo-RecordMap -Records $Expected.Records
        $Got = ConvertTo-RecordMap -Records $Actual.Records
        $Got.Count | Should -Be $Want.Count
        @($Got.Keys | Sort-Object) | Should -Be @($Want.Keys | Sort-Object)
        foreach ($Key in $Want.Keys) { $Got[$Key] | Should -Be $Want[$Key] -Because $Key }
    }
}

AfterAll {
    try { $null = Invoke-WebRequest -Uri ('http://127.0.0.1:{0}/stop' -f $script:Port) -TimeoutSec 5 } catch { }
    $script:Listener | Stop-Job -ErrorAction SilentlyContinue
    $script:Listener | Remove-Job -Force -ErrorAction SilentlyContinue
    $env:PSModulePath = $script:OriginalModulePath
    $Global:DebugLogFile = $script:OriginalDebugLogFile
    Remove-Item -Path 'Env:RDA_TEST_METRIC_CALL_DIR', 'Env:RDA_TEST_METRIC_NOTFOUND' -ErrorAction SilentlyContinue
    Remove-Variable -Scope Global -Name RdaTestBatchEnvironment, RdaTestBatchTokenCalls, RdaTestBatchProviderStates, RdaTestBatchArmCalls, RdaTestBatchTokenMinutes, RdaTestBatchTokenSecure, RdaMetricsBatchOffRegions -ErrorAction SilentlyContinue
}

Describe 'Metrics.ps1 batch work items' {

    BeforeAll {
        # With no -Task the script only defines its functions.
        . $script:MetricsScript
        $script:Start = (Get-Date).AddDays(-31)
        $script:End = Get-Date
        function New-Def([string]$Id, [string]$Name = 'm1', [string]$Location = 'westeurope', [string]$Aggregation = 'Maximum', [string]$Interval = '1:00:00')
        {
            [PSCustomObject]@{ MetricName = $Name; Id = $Id; StartTime = $script:Start; EndTime = $script:End; Interval = $Interval; Aggregation = $Aggregation; Location = $Location }
        }
        function Get-DiskId([int]$N, [string]$Sub = $script:SubscriptionId) { '/subscriptions/{0}/resourceGroups/rg/providers/Microsoft.Compute/disks/disk-{1:d3}' -f $Sub, $N }
    }

    It 'reads the subscription and the namespace of a nested resource id' {
        $Target = Get-MetricBatchTarget -Id '/subscriptions/ABC/resourceGroups/rg/providers/Microsoft.Sql/servers/s1/databases/db1'
        $Target.SubscriptionId | Should -Be 'abc'
        $Target.Namespace | Should -Be 'microsoft.sql/servers/databases'
    }

    It 'gives no target for ids the batch call cannot express' {
        Get-MetricBatchTarget -Id '/subscriptions/abc/providers/Microsoft.Capacity/reservationOrders/x' | Should -BeNullOrEmpty
        Get-MetricBatchTarget -Id '/subscriptions/abc/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm/providers/Microsoft.Insights/x/y' | Should -BeNullOrEmpty
        Get-MetricBatchTarget -Id '/subscriptions/abc/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines' | Should -BeNullOrEmpty
        Get-MetricBatchTarget -Id '' | Should -BeNullOrEmpty
    }

    It 'writes time grains the ISO 8601 way' {
        ConvertTo-MetricBatchInterval -Interval '1:00:00' | Should -Be 'PT1H'
        ConvertTo-MetricBatchInterval -Interval '01:00:00' | Should -Be 'PT1H'
        ConvertTo-MetricBatchInterval -Interval '1.00:00:00' | Should -Be 'P1D'
        ConvertTo-MetricBatchInterval -Interval '00:01:00' | Should -Be 'PT1M'
        ConvertTo-MetricBatchInterval -Interval 'soon' | Should -BeNullOrEmpty
    }

    It 'puts at most 50 resources in one request and keeps their order' {
        $Groups = [System.Collections.Generic.List[object]]::new()
        foreach ($N in 1..120) { $Groups.Add([object[]]@(New-Def -Id (Get-DiskId $N))) }

        $Items = New-MetricBatchPlan -MetricGroups $Groups -AllowedSubscriptionIds @($script:SubscriptionId)

        $Items.Count | Should -Be 3
        @($Items | ForEach-Object { $_.ResourceIds.Count }) | Should -Be @(50, 50, 20)
        $Items[0].ResourceIds[0] | Should -Be (Get-DiskId 1).ToLowerInvariant()
        $Items[2].ResourceIds[19] | Should -Be (Get-DiskId 120).ToLowerInvariant()
        @($Items | ForEach-Object { $_.DefCount }) | Should -Be @(50, 50, 20)
    }

    It 'splits by subscription, region, metric names, time grain and aggregation' {
        $Groups = [System.Collections.Generic.List[object]]::new()
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 1)))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 2 $script:OtherSubscriptionId)))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 3) -Location 'eastus'))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 4) -Name 'm2'))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 5) -Aggregation 'Minimum'))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 6) -Interval '1.00:00:00'))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 7)))

        $Items = New-MetricBatchPlan -MetricGroups $Groups -AllowedSubscriptionIds @($script:SubscriptionId, $script:OtherSubscriptionId)

        $Items.Count | Should -Be 6
        $Items[0].ResourceIds.Count | Should -Be 2
        $Items[0].Groups.Count | Should -Be 2
        @($Items | ForEach-Object { $_.Aggregation }) | Should -Be @('Maximum', 'Maximum', 'Maximum', 'Maximum', 'Minimum', 'Maximum')
        $Items[5].Interval | Should -Be 'P1D'
        $Items[2].Region | Should -Be 'eastus'
    }

    It 'joins a resource whose id differs only in case to the same request' {
        $Groups = [System.Collections.Generic.List[object]]::new()
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 1)))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 1).ToUpperInvariant().Replace('SUBSCRIPTIONS', 'subscriptions')))

        $Items = New-MetricBatchPlan -MetricGroups $Groups -AllowedSubscriptionIds @($script:SubscriptionId)

        $Items.Count | Should -Be 1
        $Items[0].ResourceIds.Count | Should -Be 1
        $Items[0].Groups.Count | Should -Be 2
    }

    It 'keeps a global resource on the per-resource path' {
        $Groups = [System.Collections.Generic.List[object]]::new()
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 1) -Location 'global'))

        $Items = New-MetricBatchPlan -MetricGroups $Groups -AllowedSubscriptionIds @($script:SubscriptionId)

        $Items[0] -is [System.Array] | Should -BeTrue
    }

    It 'asks for a metric name once when two definitions differ only in its case' {
        $Groups = [System.Collections.Generic.List[object]]::new()
        $Groups.Add([object[]]@((New-Def -Id (Get-DiskId 1) -Name 'cpu_percent'), (New-Def -Id (Get-DiskId 1) -Name 'CPU_Percent')))

        $Items = New-MetricBatchPlan -MetricGroups $Groups -AllowedSubscriptionIds @($script:SubscriptionId)

        @($Items[0].MetricNames) | Should -Be @('cpu_percent')
    }

    It 'keeps the per-resource path for what it cannot express or may not batch' {
        $Groups = [System.Collections.Generic.List[object]]::new()
        $Groups.Add([object[]]@(New-Def -Id '/subscriptions/abc/providers/Microsoft.Capacity/reservationOrders/x'))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 1 $script:OtherSubscriptionId)))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 2) -Location ''))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 3) -Location 'East US'))
        $Groups.Add([object[]]@(New-Def -Id (Get-DiskId 4)))

        $Items = New-MetricBatchPlan -MetricGroups $Groups -AllowedSubscriptionIds @($script:SubscriptionId)

        $Items.Count | Should -Be 5
        @($Items | Where-Object { $_ -is [System.Array] }).Count | Should -Be 4
        $Items[4].RdaBatchUnit | Should -BeTrue
    }
}

Describe 'Metrics.ps1 without -UseBatchMetrics' {

    It 'makes no batch request, reads no provider state and gets no token' {
        $Run = Invoke-MetricsRun -Resources (Get-MixedResources) -RunName 'off'

        $Run.Posts.Count | Should -Be 0
        $Run.ArmCalls.Count | Should -Be 0
        $Run.TokenCalls.Count | Should -Be 0
        $Run.Calls.Count | Should -BeGreaterThan 0
        @($Run.DebugLines | Where-Object { $_ -match 'Metrics batch|\[batch\]' }).Count | Should -Be 0
    }
}

Describe 'Metrics.ps1 with -UseBatchMetrics' {

    BeforeAll {
        $script:Mixed = Get-MixedResources
        $script:PerResource = Invoke-MetricsRun -Resources $script:Mixed -RunName 'per-resource'
    }

    It 'writes the same records as the per-resource path, with no Get-AzMetric call' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-same' -Batch

        $Run.Calls.Count | Should -Be 0
        $Run.Posts.Count | Should -BeGreaterThan 0
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }

    It 'also takes an answer that carries errorCode Success, as the doc shows it' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-doc-shape' -Batch -Control @{ WithErrorCode = $true }

        $Run.Calls.Count | Should -Be 0
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
    }

    It 'keeps whole numbers as JSON numbers with a fraction, as the per-resource path writes them' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-numbers' -Batch
        $PerCall = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'per-numbers'
        $Run.Posts.Count | Should -Be 1
        $Run.Calls.Count | Should -Be 0

        $Strip = { param($Text) ([regex]::Matches(($Text -join ''), '"MetricSeries":\[[^\]]*\]') | ForEach-Object { $_.Value } | Sort-Object) -join ';' }
        (& $Strip $Run.RawJson) | Should -Be (& $Strip $PerCall.RawJson)
    }

    It 'asks for lower-case ids, the namespace and one aggregation per request, with the token' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-shape' -Batch

        foreach ($Post in $Run.Posts)
        {
            $Ids = @(($Post.Body | ConvertFrom-Json).resourceids)
            foreach ($Id in $Ids) { $Id | Should -BeExactly $Id.ToLowerInvariant() }
            $Post.Aggregation | Should -Not -Match ','
            $Post.Authorization | Should -Be 'Bearer test-token'
            $Post.Path | Should -Match '^/westeurope/subscriptions/12345678-1234-1234-1234-123456789012/metrics:getBatch$'
        }
        @($Run.Posts | Where-Object { $_.Namespace -eq 'microsoft.sql/servers/databases' }).Count | Should -BeGreaterThan 0
        $Run.TokenCalls.Count | Should -Be 1
        $Run.TokenCalls[0].ResourceUrl | Should -Be 'https://metrics.monitor.azure.com'
        $Run.TokenCalls[0].TenantId | Should -Be $script:TenantId
    }

    It 'sends 120 disks in 3 requests of at most 50' {
        $Disks = @(1..120 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-120' -Batch

        $Run.Posts.Count | Should -Be 3
        @($Run.Posts | ForEach-Object { @(($_.Body | ConvertFrom-Json).resourceids).Count } | Sort-Object) | Should -Be @(20, 50, 50)
        $Run.Records.Count | Should -Be 480
        $Run.Calls.Count | Should -Be 0
    }

    It 'keeps the answers of batch requests, and a later start sends batch requests only for the rest' {
        $Disks = @(1..120 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Folder = Join-Path $TestDrive ('kept/.metrics-progress-0123456789ab-{0}' -f [guid]::NewGuid())
        $New = { New-RdaMetricsProgress -Folder $Folder -SubscriptionId $script:SubscriptionId -LookbackDays 31 }
        $Whole = Invoke-MetricsRun -Resources $Disks -RunName 'batch-kept' -Batch -Progress (& $New)
        $Parts = @(Get-ChildItem -LiteralPath $Folder -Recurse -File -Filter 'part-*')
        $Parts.Count | Should -Be 2
        $Lost = [int]($Parts[0].Name -split '-')[1]
        $Parts[0].Delete()
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-kept-next' -Batch -Progress (& $New)

        $Run.Calls.Count | Should -Be 0
        @($Run.Posts | ForEach-Object { ($_.Body | ConvertFrom-Json).resourceids } | Select-Object -Unique).Count | Should -Be $Lost
        Assert-SameRecords -Expected $Whole -Actual $Run
    }

    It 'maps answers back whatever the case of the returned id, and keeps the original id' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-upper' -Batch -Control @{ UpperIds = $true }

        $Run.Calls.Count | Should -Be 0
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
        @($Run.Records | Where-Object { $_.ID -cmatch 'VM-01' }).Count | Should -Be 2
    }

    It 'asks Get-AzMetric for one metric the answer marks with an error, and keeps the rest' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-metric-error' -Batch -Control @{ ErrorMetrics = @('disk-02|Composite Disk Read Bytes/sec') }

        $Run.Calls.Count | Should -Be 1
        @($Run.Calls[0].MetricName) | Should -Be @('Composite Disk Read Bytes/sec')
        $Run.Calls[0].ResourceId | Should -Match 'disk-02$'
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
    }

    It 'asks Get-AzMetric for a resource missing from the answer, as one grouped call' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-missing' -Batch -Control @{ OmitNames = @('disk-02') }

        $Run.Calls.Count | Should -Be 1
        @($Run.Calls[0].MetricName).Count | Should -Be 4
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
    }

    It 'falls back to Get-AzMetric after the retries of a failing request, and loses nothing' {
        $Disks = @(1..3 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Expected = Invoke-MetricsRun -Resources $Disks -RunName 'per-fail'
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-fail' -Batch -Control @{ Status = 500 }

        $Run.Posts.Count | Should -Be 4
        $Run.Calls.Count | Should -Be 3
        Assert-SameRecords -Expected $Expected -Actual $Run
        $Run.FailedSubs.Count | Should -Be 0
        @($Run.DebugLines | Where-Object { $_ -match 'Batch request failed after 4 attempt' }).Count | Should -Be 1
    }

    It 'gives a 404 batch request 1 attempt and its Get-AzMetric fallback 1 attempt too (<Case>)' -ForEach @(
        @{ Case = 'the batch request answers 404'; Tag = 'status404'; Control = @{ Status = 404 }; Posts = 1 }
        @{ Case = 'the batch answer leaves the gone resource out'; Tag = 'omitted'; Control = @{ OmitNames = @('disk-002') }; Posts = 1 }
    ) {
        $Disks = @(1..3 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $env:RDA_TEST_METRIC_NOTFOUND = 'disk-002'
        try
        {
            $Run = Invoke-MetricsRun -Resources $Disks -RunName ('batch-notfound-' + $Tag) -Batch -Control $Control
        }
        finally
        {
            Remove-Item -Path 'Env:RDA_TEST_METRIC_NOTFOUND' -ErrorAction SilentlyContinue
        }

        $Run.Posts.Count | Should -Be $Posts -Because 'a 404 batch request is not retried'
        # The gone disk's 4 metrics go to Get-AzMetric as one grouped request: 1 attempt, not 4.
        @($Run.Calls | Where-Object { $_.ResourceId -like '*/disk-002' }).Count | Should -Be 1
        $Gone = @($Run.Records | Where-Object { $_.ID -like '*/disk-002' })
        $Gone.Count | Should -Be 4
        foreach ($Record in $Gone)
        {
            $Record.MetricError | Should -BeTrue
            $Record.MetricValue | Should -Be 0
            $Record.MetricCount | Should -Be 0
            $Record.MetricPercentile | Should -Be 0
        }
        @($Run.Records | Where-Object { $_.ID -notlike '*/disk-002' -and $_.MetricError }).Count | Should -Be 0
        # Gone since discovery, not failed: the subscription is not metrics incomplete for it.
        $Run.FailedSubs.Count | Should -Be 0
        @($Run.DebugLines | Where-Object { $_ -match 'disk-002/.* attempts=1 .*Get-AzMetric failed after 1 attempt\(s\)' }).Count | Should -Be 4
    }

    It 'records the subscription as metrics incomplete when none of its resources is found, counting resources (<Case>)' -ForEach @(
        @{ Case = 'the batch request answers 404'; Tag = 'status404'; Control = @{ Status = 404 } }
        @{ Case = 'the batch answer leaves the resources out'; Tag = 'omitted'; Control = @{ OmitNames = @('disk-001', 'disk-002') } }
    ) {
        $Disks = @(1..2 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $env:RDA_TEST_METRIC_NOTFOUND = 'disk-001;disk-002'
        try
        {
            $Run = Invoke-MetricsRun -Resources $Disks -RunName ('batch-none-found-' + $Tag) -Batch -Control $Control
        }
        finally
        {
            Remove-Item -Path 'Env:RDA_TEST_METRIC_NOTFOUND' -ErrorAction SilentlyContinue
        }

        $Run.FailedSubs.Count | Should -Be 1
        $Run.FailedSubs[0].Complete | Should -BeFalse
        # 8 metrics of 2 resources.
        $Run.FailedSubs[0].Message | Should -Be 'Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.'
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 8
    }

    It 'retries a throttled request and then uses its answer' {
        $Disks = @(New-TestDisk -Name 'disk-001')
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-throttle' -Batch -Control @{ Status = 429; FailFirst = 1 }

        $Run.Posts.Count | Should -Be 2
        $Run.Calls.Count | Should -Be 0
        $Run.Records.Count | Should -Be 4
    }

    It 'turns batch off for a subscription that refuses it (403) and uses Get-AzMetric for all of it' {
        $Disks = @(1..60 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Expected = Invoke-MetricsRun -Resources $Disks -RunName 'per-403'
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-403' -Batch -Control @{ Status = 403 } -Concurrency 1

        # One refused request, no retry; the second request of the subscription is not sent.
        $Run.Posts.Count | Should -Be 1
        $Run.Calls.Count | Should -Be 60
        Assert-SameRecords -Expected $Expected -Actual $Run
        @($Run.DebugLines | Where-Object { $_ -match 'Batch turned off for subscription' }).Count | Should -Be 1
    }

    It 'does not batch a subscription where Microsoft.Insights is not registered' {
        $Global:RdaTestBatchProviderStates[$script:SubscriptionId] = 'NotRegistered'
        try
        {
            $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-unregistered' -Batch
        }
        finally
        {
            $Global:RdaTestBatchProviderStates.Remove($script:SubscriptionId)
        }

        $Run.Posts.Count | Should -Be 0
        @($Run.ArmCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
        @($Run.DebugLines | Where-Object { $_ -match "Microsoft.Insights is 'NotRegistered'" }).Count | Should -Be 1
    }

    It 'sends no token to an endpoint that is not Azure Monitor' {
        $Saved = $script:Endpoint
        $script:Endpoint = 'https://{0}.example.com'
        try
        {
            $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-bad-endpoint' -Batch
        }
        finally
        {
            $script:Endpoint = $Saved
        }

        $Run.TokenCalls.Count | Should -Be 0
        $Run.Calls.Count | Should -Be 1
        @($Run.DebugLines | Where-Object { $_ -cmatch '\[batch\] -UseBatchMetrics: the batch endpoint is not the Azure Monitor one' }).Count | Should -Be 1
    }

    It 'uses the per-resource path outside AzureCloud' {
        $Global:RdaTestBatchEnvironment = 'AzureUSGovernment'
        try
        {
            $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-gov' -Batch
        }
        finally
        {
            $Global:RdaTestBatchEnvironment = 'AzureCloud'
        }

        $Run.Posts.Count | Should -Be 0
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
        @($Run.DebugLines | Where-Object { $_ -cmatch "\[batch\] -UseBatchMetrics: the Azure environment is 'AzureUSGovernment', not AzureCloud" }).Count | Should -Be 1
    }

    It 'keeps a subscription the preflight left unregistered on the per-resource path, even once registered' {
        # The provider reads Registered now, but the preflight decided per call for this run.
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-preflight-percall' -Batch -PerCallSubscriptions @($script:SubscriptionId)

        $Run.Posts.Count | Should -Be 0
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
        @($Run.DebugLines | Where-Object { $_ -match 'was left without Microsoft.Insights at the start of the run' }).Count | Should -Be 1
    }

    It 'renews a token that ends within 10 minutes before a batch' {
        $Global:RdaTestBatchTokenMinutes = 5
        try
        {
            $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-renew' -Batch
        }
        finally
        {
            $Global:RdaTestBatchTokenMinutes = 60
        }

        $Run.TokenCalls.Count | Should -Be 2
        $Run.Posts.Count | Should -Be 1
        $Run.Calls.Count | Should -Be 0
    }

    It 'sends a SecureString token as plain text in the header' {
        $Global:RdaTestBatchTokenSecure = $true
        try
        {
            $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-secure' -Batch
        }
        finally
        {
            $Global:RdaTestBatchTokenSecure = $false
        }

        $Run.Posts[0].Authorization | Should -Be 'Bearer test-token'
        $Run.Calls.Count | Should -Be 0
    }

    It 'gets one token per tenant' {
        $Subs = @(
            [PSCustomObject]@{ id = $script:SubscriptionId; Name = 'a'; tenantId = 'tenant-a' },
            [PSCustomObject]@{ id = $script:OtherSubscriptionId; Name = 'b'; tenantId = 'tenant-b' }
        )
        $Resources = @((New-TestDisk -Name 'disk-a'), (New-TestDisk -Name 'disk-b' -SubscriptionId $script:OtherSubscriptionId))
        $Run = Invoke-MetricsRun -Resources $Resources -RunName 'batch-tenants' -Batch -Subscriptions $Subs

        @($Run.TokenCalls | ForEach-Object { $_.TenantId } | Sort-Object) | Should -Be @('tenant-a', 'tenant-b')
        $Run.Posts.Count | Should -Be 2
    }

    It 'renews a refused token (401) once, then stops batching that tenant' {
        $Disks = @(1..130 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Expected = Invoke-MetricsRun -Resources $Disks -RunName 'per-401'
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-401' -Batch -Control @{ Status = 401 }

        # First Metrics file batch: 2 requests refused; the token is renewed once and both
        # are sent again, refused again, and batch stops for the tenant: the second file
        # batch sends nothing.
        $Run.Posts.Count | Should -Be 4
        $Run.TokenCalls.Count | Should -Be 2
        Assert-SameRecords -Expected $Expected -Actual $Run
        @($Run.DebugLines | Where-Object { $_ -match 'renewing the token of 1 tenant' }).Count | Should -Be 1
        @($Run.DebugLines | Where-Object { $_ -match 'refused a renewed token' }).Count | Should -Be 1
        @($Run.DebugLines | Where-Object { $_ -match 'Batch turned off for subscription' }).Count | Should -Be 0
    }

    It 'renews a refused token at once and uses the answer of the request sent again' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-401-once' -Batch -Control @{ Status = 401; FailFirst = 1 }

        $Run.Posts.Count | Should -Be 2
        $Run.TokenCalls.Count | Should -Be 2
        $Run.Calls.Count | Should -Be 0
        $Run.Records.Count | Should -Be 4
    }

    It 'gives a token renewed before a batch its own renewal on a 401' {
        # File batch 1: both requests refused (401), the token renewed, both sent again
        # and failing (500, 4 attempts each) so the renewal never worked. File batch 2:
        # the near-expiry renewal makes a new token; its 401 is renewed again and the
        # request sent again works.
        $Disks = @(1..130 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Sequence = @(401, 401) + @(500) * 8 + @(401, 0)
        $Global:RdaTestBatchTokenMinutes = 5
        try
        {
            $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-401-generation' -Batch -Control @{ StatusSequence = $Sequence } -Concurrency 1
        }
        finally
        {
            $Global:RdaTestBatchTokenMinutes = 60
        }

        $Run.Posts.Count | Should -Be 12
        # Only the 100 disks of the first file batch go per call.
        @($Run.Calls | ForEach-Object { $_.ResourceId } | Sort-Object -Unique).Count | Should -Be 100
        @($Run.DebugLines | Where-Object { $_ -match 'refused a renewed token' }).Count | Should -Be 0
    }

    It 'counts a request sent again after a 401 once' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-401-count' -Batch -Control @{ Status = 401; FailFirst = 1 }

        @($Run.DebugLines | Where-Object { $_ -match 'Metrics batch \(-UseBatchMetrics\): 1 getBatch request\(s\) \(2 attempt\(s\)\) for 1 resource\(s\)' }).Count | Should -Be 1
    }

    It 'names the switch -UseBatchMetrics in every debug line it writes' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-switch-name' -Batch

        # Case for case, in the two lines a batch run writes.
        @($Run.DebugLines | Where-Object { $_ -cmatch '\[batch\] -UseBatchMetrics: \d+ batch request\(s\) planned for \d+ subscription\(s\)' }).Count | Should -Be 1
        @($Run.DebugLines | Where-Object { $_ -cmatch 'Metrics batch \(-UseBatchMetrics\): \d+ getBatch request' }).Count | Should -Be 1
        @($Run.DebugLines | Where-Object { $_ -match 'UseMetricsBatch' }).Count | Should -Be 0
        # And in the text of every debug line that names a switch: five lines, each with this one name.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:MetricsScript, [ref]$null, [ref]$null)
        $Texts = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -ceq 'Write-MetricsDiag' }, $true) | ForEach-Object { $_.Extent.Text } | Where-Object { $_ -match '-Use\w+' })
        $Texts.Count | Should -Be 5
        foreach ($Text in $Texts) { @([regex]::Matches($Text, '(?i)-Use\w+') | ForEach-Object { $_.Value } | Where-Object { $_ -cne '-UseBatchMetrics' }).Count | Should -Be 0 -Because $Text }
    }

    It 'takes the alias -UseMetricsBatch as the same switch: the same requests, records and debug lines' {
        $Named = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-name-new' -Batch
        $Alias = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-name-alias' -Batch -BatchName 'UseMetricsBatch'

        $Alias.Posts.Count | Should -BeGreaterThan 0
        $Alias.Posts.Count | Should -Be $Named.Posts.Count
        $Alias.Calls.Count | Should -Be $Named.Calls.Count
        Assert-SameRecords -Expected $Named -Actual $Alias
        @($Alias.DebugLines | Where-Object { $_ -match 'Metrics batch \(-UseBatchMetrics\): \d+ getBatch request' }).Count | Should -Be 1
        @($Alias.DebugLines | Where-Object { $_ -match 'UseMetricsBatch' }).Count | Should -Be 0
    }

    It 'reads the answer''s keys without regard to case' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-pascal' -Batch -Control @{ PascalKeys = $true }

        $Run.Calls.Count | Should -Be 0
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
    }

    It 'reads an error code in another key case as an error, not as an answer' {
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-pascal-error' -Batch -Control @{ PascalKeys = $true; ErrorMetrics = @('disk-02|Composite Disk Read Bytes/sec') }

        $Run.Calls.Count | Should -Be 1
        @($Run.Calls[0].MetricName) | Should -Be @('Composite Disk Read Bytes/sec')
        Assert-SameRecords -Expected $script:PerResource -Actual $Run
    }

    It 'takes the first of two point keys that differ only in case' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-dup-keys' -Batch -Control @{ DuplicateMaximum = $true }
        $PerCall = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'per-dup-keys'

        $Run.Calls.Count | Should -Be 0
        Assert-SameRecords -Expected $PerCall -Actual $Run
    }

    It 'uses the per-resource path when the batch point type cannot be loaded' {
        # A fresh process, where the type is not loaded yet, with Add-Type failing as it
        # does under Constrained Language Mode.
        $Child = Join-Path $TestDrive 'no-add-type.ps1'
        Set-Content -LiteralPath $Child -Encoding utf8 -Value @'
param($RepoRoot, $ModuleRoot, $Endpoint, $Out)
$env:PSModulePath = $ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath
. (Join-Path $RepoRoot 'Functions/Common.Functions.ps1')
function Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ Name = 'AzureCloud' } } }
function Get-AzAccessToken { [pscustomobject]@{ Token = 'test-token'; ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1) } }
function Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 200; Content = '{"registrationState":"Registered"}' } }
function Add-Type { throw 'Cannot add type. Definition of new types is not supported in this language mode.' }
$env:RDA_TEST_METRIC_CALL_DIR = Join-Path $Out 'calls'
New-Item -ItemType Directory -Path $env:RDA_TEST_METRIC_CALL_DIR -Force | Out-Null
$Global:DebugLogFile = Join-Path $Out 'debug.log'
$Disk = [pscustomobject]@{ TYPE = 'microsoft.compute/disks'; Id = '/subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/rg/providers/Microsoft.Compute/disks/disk-x'; subscriptionId = '12345678-1234-1234-1234-123456789012'; ResourceGroup = 'rg'; Name = 'disk-x'; Location = 'westeurope'; ManagedBy = '/subscriptions/x/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm' }
$null = & (Join-Path $RepoRoot 'Extension/Metrics.ps1') -Subscriptions @([pscustomobject]@{ id = '12345678-1234-1234-1234-123456789012'; Name = 's'; tenantId = 't' }) -Resources @($Disk) -Task 'Processing' -ConcurrencyLimit 4 -FilePath (Join-Path $Out 'Metrics_test') -Obfuscate $false -UseBatchMetrics -MetricsBatchEndpointFormat $Endpoint *>&1
'@
        $Out = Join-Path $TestDrive 'no-add-type'
        New-Item -ItemType Directory -Path $Out -Force | Out-Null
        Get-ChildItem -LiteralPath (Join-Path $script:ServerDir 'calls') -File | Remove-Item -Force
        $Pwsh = (Get-Process -Id $PID).Path
        & $Pwsh -NoProfile -NonInteractive -File $Child -RepoRoot $script:RepoRoot -ModuleRoot $script:ModuleRoot -Endpoint $script:Endpoint -Out $Out | Out-Null

        @(Get-ChildItem -LiteralPath (Join-Path $script:ServerDir 'calls') -File).Count | Should -Be 0
        @(Get-ChildItem -LiteralPath (Join-Path $Out 'calls') -File).Count | Should -Be 1
        @((Get-Content -LiteralPath (Join-Path $Out 'Metrics_test_1.json') -Raw | ConvertFrom-Json).Metrics).Count | Should -Be 4
        @(Get-Content -LiteralPath (Join-Path $Out 'debug.log') | Where-Object { $_ -cmatch '\[batch\] -UseBatchMetrics: could not load the batch point type' }).Count | Should -Be 1
    }

    It 'asks Get-AzMetric for every resource of an answer that is not readable JSON' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2], $script:Mixed[3]) -RunName 'batch-bad-json' -Batch -Control @{ BadJson = $true }

        $Run.Posts.Count | Should -Be 1
        $Run.Calls.Count | Should -Be 2
        $Run.Records.Count | Should -Be 8
        @($Run.DebugLines | Where-Object { $_ -match 'could not be read' }).Count | Should -Be 1
    }

    It 'times out a batch answer whose body stalls, and falls back' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-stall' -Batch -Control @{ StallBodySeconds = 4 } -CallTimeout 2

        $Run.Calls.Count | Should -Be 1
        $Run.Records.Count | Should -Be 4
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
        # The region's batch endpoint gave no answer in time and had not answered before: not retried.
        @($Run.DebugLines | Where-Object { $_ -match 'Batch request failed after 1 attempt\(s\) \(Timed out after 2s\)' }).Count | Should -Be 1
    }

    Context 'a region whose batch endpoint does not answer' {

        BeforeAll {
            # A port that takes connections and never answers, as when a firewall
            # drops the packets to the batch endpoint: each request waits out its
            # time limit. The per-resource path (the stand-in Get-AzMetric) works.
            $script:Silent = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $script:Silent.Start()
            $script:SilentEndpoint = 'http://127.0.0.1:{0}/{{0}}' -f $script:Silent.LocalEndpoint.Port
            # A request whose own time limit ends first is taken as lost by the
            # network: the wait for the network finds Azure at once.
            Mock Wait-RdaNetworkRecovery { $Global:RdaTestSilentWaits++; $true }
        }

        AfterAll {
            $script:Silent.Stop()
            $Global:RdaMetricsBatchOffRegions = $null
            Remove-Variable -Name RdaTestSilentWaits -Scope Global -ErrorAction SilentlyContinue
        }

        It 'sends no more batch requests to that region after the first batch of requests, and says so once' {
            # 130 disks: getBatch requests of 50, 50 and 30 disks; the first two
            # make the first batch of requests (400 definitions), the third the second.
            $Disks = @(1..130 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
            $Expected = Invoke-MetricsRun -Resources $Disks -RunName 'per-silent'
            $Global:RdaTestSilentWaits = 0
            $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-silent' -Batch -Endpoint $script:SilentEndpoint -CallTimeout 2

            $Text = $Run.DebugLines -join "`n"
            # The first two were sent, each once; the third was not sent. An attempt ends
            # on the first of two time limits of 2 s: the one of its thread job starts
            # first, so it ends first and the attempt timed out. Should the request's own
            # limit end first, the request was lost by the network and is sent once more
            # after the wait, which finds Azure at once: 3 or 4 attempts in all.
            # -match here, not Should -Match, so $Matches is set in this scope.
            $Text -match 'Metrics batch \(-UseBatchMetrics\): 2 getBatch request\(s\) \((\d+) attempt\(s\)\)' | Should -BeTrue -Because $Text
            [int]$Matches[1] | Should -BeIn $(if ($Global:RdaTestSilentWaits -eq 0) { @(2) } else { @(3, 4) }) -Because $Text
            @($Run.DebugLines | Where-Object { $_ -match 'Batch request failed after 1 attempt\(s\)' }).Count | Should -Be 2 -Because $Text
            # Every metric still collected, on the per-resource path.
            Assert-SameRecords -Expected $Expected -Actual $Run
            @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
            $Run.FailedSubs.Count | Should -Be 0
            # One line on the console and in the debug log, naming the region and the endpoint.
            $Line = 'the Azure Monitor batch endpoint for region westeurope \(http://127\.0\.0\.1:\d+/westeurope\) did not answer'
            @($Run.Output | Where-Object { $_ -match $Line }).Count | Should -Be 1 -Because ($Run.Output -join "`n")
            @($Run.DebugLines | Where-Object { $_ -match $Line }).Count | Should -Be 1
        }

        It 'keeps that region on the per-resource path for the next subscription of the run, and tries it again in a new run' {
            $Disks = @(1..3 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
            $null = Invoke-MetricsRun -Resources $Disks -RunName 'batch-silent-first' -Batch -Endpoint $script:SilentEndpoint -CallTimeout 2
            # The next subscription of the same run: the endpoint answers again, but is not asked.
            $Next = Invoke-MetricsRun -Resources $Disks -RunName 'batch-silent-next' -Batch -KeepOffRegions
            $Next.Posts.Count | Should -Be 0
            $Next.Calls.Count | Should -Be 3
            $Next.Records.Count | Should -Be 12
            @($Next.Output | Where-Object { $_ -match 'did not answer' }).Count | Should -Be 0
            # A new run (the wrapper and a direct run call Reset-RdaNetworkState as they start) asks it again.
            Reset-RdaNetworkState
            $NewRun = Invoke-MetricsRun -Resources $Disks -RunName 'batch-silent-new-run' -Batch -KeepOffRegions
            $NewRun.Posts.Count | Should -Be 1
            $NewRun.Calls.Count | Should -Be 0
            $NewRun.Records.Count | Should -Be 12
        }

        It 'retries a request that timed out in a region that answered before, and keeps batching it' {
            # A 500 first: the region has answered. The next two attempts get no answer
            # in time (the body stalls): the first of them is retried, the second is not.
            $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-answered-then-stall' -Batch -Control @{ StatusSequence = @(500); StallBodySeconds = 4 } -CallTimeout 2
            @($Run.DebugLines | Where-Object { $_ -match 'Batch request failed after 3 attempt\(s\) \(Timed out after 2s\)' }).Count | Should -Be 1 -Because ($Run.DebugLines -join "`n")
            @($Run.Output | Where-Object { $_ -match 'did not answer' }).Count | Should -Be 0
            $Run.Records.Count | Should -Be 4
        }

        It 'keeps batching a region that answered in an earlier subscription of the run when a request there then gets no answer in time' {
            $Global:RdaMetricsBatchOffRegions = $null
            # The first subscription's request is answered.
            $First = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-answered-first-sub' -Batch -KeepOffRegions
            $First.Posts.Count | Should -Be 1
            # In the next one each attempt gets no answer in time (the body stalls): the
            # region answered in this run, so the first time-out is retried and the
            # second ends the request; its metrics go one resource at a time.
            $Next = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-answered-next-sub' -Batch -Control @{ StallBodySeconds = 4 } -CallTimeout 2 -KeepOffRegions
            @($Next.Output | Where-Object { $_ -match 'did not answer' }).Count | Should -Be 0 -Because ($Next.Output -join "`n")
            @($Next.DebugLines | Where-Object { $_ -match 'Batch request failed after 2 attempt\(s\) \(Timed out after 2s\)' }).Count | Should -Be 1 -Because ($Next.DebugLines -join "`n")
            $Next.Records.Count | Should -Be 4
            # The subscription after it still sends its batch request there.
            $Third = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-answered-third-sub' -Batch -KeepOffRegions
            $Third.Posts.Count | Should -Be 1
            $Third.Calls.Count | Should -Be 0
            $Global:RdaMetricsBatchOffRegions = $null
        }
    }

    It 'waits for a batch answer whose body stalls until it ends when RDA_BOUNDED_CALLS is 0' {
        # The switch turns every time limit off, the batch request's too: the stalled
        # answer is read in full, not given up after the 2 s limit.
        $Saved = $env:RDA_BOUNDED_CALLS
        try
        {
            $env:RDA_BOUNDED_CALLS = '0'
            $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-stall-unbounded' -Batch -Control @{ StallBodySeconds = 4 } -CallTimeout 2
        }
        finally
        {
            $env:RDA_BOUNDED_CALLS = $Saved
        }
        $Run.Posts.Count | Should -Be 1
        $Run.Calls.Count | Should -Be 0
        $Run.Records.Count | Should -Be 4
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
        @($Run.DebugLines | Where-Object { $_ -cmatch 'Timed out after' }).Count | Should -Be 0
        $Run.Seconds | Should -BeGreaterOrEqual 4
    }

    It 'does not retry a request Azure rejects (400) and does not turn batch off' {
        $Disks = @(1..60 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Expected = Invoke-MetricsRun -Resources $Disks -RunName 'per-400'
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batch-400' -Batch -Control @{ Status = 400 } -Concurrency 1

        $Run.Posts.Count | Should -Be 2
        Assert-SameRecords -Expected $Expected -Actual $Run
        @($Run.DebugLines | Where-Object { $_ -match 'Batch turned off for subscription' }).Count | Should -Be 0
    }

    It 'waits at least what Retry-After asks before retrying a throttled request' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-retry-after' -Batch -Control @{ Status = 429; FailFirst = 1; RetryAfter = 6 }

        $Run.Posts.Count | Should -Be 2
        $Run.Calls.Count | Should -Be 0
        $Run.Seconds | Should -BeGreaterOrEqual 6
    }

    It 'waits until a Retry-After date before retrying a throttled request' {
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-retry-after-date' -Batch -Control @{ Status = 429; FailFirst = 1; RetryAfterDateSeconds = 7 }

        $Run.Posts.Count | Should -Be 2
        $Run.Calls.Count | Should -Be 0
        $Run.Seconds | Should -BeGreaterOrEqual 5
    }

    It 'does not send a throttled request again before a Retry-After longer than its wait budget ends' {
        # Azure does not serve a request sent before its Retry-After ends. An hour is
        # more than the request's whole wait, so it is not sent again early (at 60 s
        # or any other time): its metrics go to the per-resource path at once.
        $Expected = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'per-retry-after-long'
        $Run = Invoke-MetricsRun -Resources @($script:Mixed[2]) -RunName 'batch-retry-after-long' -Batch -Control @{ Status = 429; FailFirst = 1; RetryAfter = 3600 }

        $Run.Posts.Count | Should -Be 1
        $Run.Calls.Count | Should -BeGreaterThan 0
        $Run.Seconds | Should -BeLessThan 30
        Assert-SameRecords -Expected $Expected -Actual $Run
    }

    It 'writes the same masked records under -Obfuscate' {
        $Dict = {
            $D = @{ Id = @{}; Name = @{}; Sub = @{}; Rg = @{} }
            $N = 0
            foreach ($R in $script:Mixed)
            {
                $N++
                $D.Id[$R.Id] = '/subscriptions/prod_sub_t/resourcegroups/prod_rg_t/providers/x/y/prod_{0}' -f $N
                $D.Name[$R.Id] = 'prod_{0}' -f $N
                $D.Sub[$R.Id] = 'prod_sub_t'
                $D.Rg[$R.Id] = 'prod_rg_t'
            }
            $D
        }
        $Plain = Invoke-MetricsRun -Resources $script:Mixed -RunName 'per-masked' -Obfuscate -Dictionaries (& $Dict)
        $Run = Invoke-MetricsRun -Resources $script:Mixed -RunName 'batch-masked' -Batch -Obfuscate -Dictionaries (& $Dict)

        $Run.Posts.Count | Should -BeGreaterThan 0
        $Run.Calls.Count | Should -Be 0
        Assert-SameRecords -Expected $Plain -Actual $Run
        @($Run.Records | Where-Object { $_.ID -notmatch '/prod_\d+$' }).Count | Should -Be 0
    }
}

Describe 'Invoke-RdaInsightsProviderPreflight' {

    BeforeEach {
        $script:States = @{ 'sub-a' = 'Registered'; 'sub-b' = 'NotRegistered'; 'sub-c' = 'NotRegistered' }
        $script:Registered = [System.Collections.Generic.List[string]]::new()
        $script:Prompts = [System.Collections.Generic.List[string]]::new()
        Mock Get-RdaInsightsProviderState { [pscustomobject]@{ SubscriptionId = $SubscriptionId; State = $script:States[$SubscriptionId]; Error = $null } }
        Mock Register-RdaInsightsProvider { $script:Registered.Add($SubscriptionId); $script:States[$SubscriptionId] = 'Registered'; $null }
        Mock Write-Host { }
        Mock Start-Sleep { }
    }

    It 'asks nothing and registers nothing when every subscription is registered' {
        $script:States['sub-b'] = 'Registered'; $script:States['sub-c'] = 'Registered'
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' }

        $script:Prompts.Count | Should -Be 0
        Should -Invoke Register-RdaInsightsProvider -Times 0 -Exactly
        @($Result.Registered) | Should -Be @('sub-a', 'sub-b', 'sub-c')
    }

    It 'names the switch -UseBatchMetrics in the line it prints first' {
        $null = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' }

        Should -Invoke Write-Host -ParameterFilter { $Object -ceq '-UseBatchMetrics: checking the Microsoft.Insights resource provider on 1 subscription(s)...' } -Times 1 -Exactly
        Should -Invoke Write-Host -ParameterFilter { [string]$Object -match 'UseMetricsBatch' } -Times 0 -Exactly
    }

    It 'registers the missing ones on y, after one prompt that names their count' {
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'Y' }

        @($script:Prompts) | Should -Be @('Register Microsoft.Insights on these 2 subscription(s) now? [Y/N]')
        @($script:Registered | Sort-Object) | Should -Be @('sub-b', 'sub-c')
        @($Result.Registered | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c')
        $Result.NotRegistered.Count | Should -Be 0
    }

    It 'checks, asks and registers on y in a cloud other than AzureCloud too, as the README says' {
        $Global:RdaTestBatchEnvironment = 'AzureUSGovernment'
        try
        {
            (Get-AzContext).Environment.Name | Should -Be 'AzureUSGovernment'
            $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'Y' }
        }
        finally
        {
            $Global:RdaTestBatchEnvironment = 'AzureCloud'
        }

        Should -Invoke Write-Host -ParameterFilter { $Object -ceq '-UseBatchMetrics: checking the Microsoft.Insights resource provider on 3 subscription(s)...' } -Times 1 -Exactly
        @($script:Prompts) | Should -Be @('Register Microsoft.Insights on these 2 subscription(s) now? [Y/N]')
        @($script:Registered | Sort-Object) | Should -Be @('sub-b', 'sub-c')
        @($Result.Registered | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c')
        # The README says what the switch does there; that no batch request is sent there is shown by 'uses the per-resource path outside AzureCloud'.
        $Readme = (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw) -replace '\s+', ' '
        $Readme.Contains('- Azure public cloud (`AzureCloud`). In other clouds no batch request is sent and metrics are collected one resource at a time; the `Microsoft.Insights` check above still runs with the switch, and still registers on a `Y`.', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Readme.Contains('the switch has no effect', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeFalse
    }

    It 'registers nothing on n and prints the register command per subscription' {
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) 'n' }

        Should -Invoke Register-RdaInsightsProvider -Times 0 -Exactly
        @($Result.NotRegistered | Sort-Object) | Should -Be @('sub-b', 'sub-c')
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*Set-AzContext -Subscription sub-b; Register-AzResourceProvider -ProviderNamespace Microsoft.Insights*' } -Times 1 -Exactly
    }

    It 'registers nothing and does not prompt when no one can answer' {
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b' -Interactive $false -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' }

        $script:Prompts.Count | Should -Be 0
        Should -Invoke Register-RdaInsightsProvider -Times 0 -Exactly
        $Result.Asked | Should -BeFalse
        @($Result.NotRegistered) | Should -Be @('sub-b')
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*Register-AzResourceProvider -ProviderNamespace Microsoft.Insights*' } -Times 1 -Exactly
    }

    It 'names the permission needed when a register is refused, and keeps that subscription per call' {
        Mock Register-RdaInsightsProvider { 'HTTP 403 AuthorizationFailed' } -ParameterFilter { $SubscriptionId -eq 'sub-b' }
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) 'y' }

        @($Result.NotRegistered) | Should -Be @('sub-b')
        @($Result.Registered | Sort-Object) | Should -Be @('sub-a', 'sub-c')
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*sub-b*/register/action*Contributor and Owner*' } -Times 1 -Exactly
    }

    It 'stops waiting at the deadline for a registration that never completes' {
        Mock Register-RdaInsightsProvider { $null }
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-b' -Interactive $true -ReadAnswer { param($P) 'y' } -DeadlineSeconds 0 -PollSeconds 0

        @($Result.NotRegistered) | Should -Be @('sub-b')
        $Result.Registered.Count | Should -Be 0
        # One read before asking, and no poll once the deadline has passed.
        Should -Invoke Get-RdaInsightsProviderState -Times 1 -Exactly
    }

    It 'shares one wait between several registrations' {
        $script:Polls = 0
        Mock Register-RdaInsightsProvider { $null }
        Mock Get-RdaInsightsProviderState {
            $State = $script:States[$SubscriptionId]
            if ($script:Registered.Count -eq 0 -and $State -eq 'NotRegistered' -and $script:Polls -ge 2) { $State = 'Registered' }
            if ($script:Prompts.Count -gt 0) { $script:Polls++ }
            [pscustomobject]@{ SubscriptionId = $SubscriptionId; State = $State; Error = $null }
        }
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' } -DeadlineSeconds 60 -PollSeconds 10

        @($Result.Registered | Sort-Object) | Should -Be @('sub-b', 'sub-c')
        Should -Invoke Start-Sleep -Times 1 -Exactly
    }

    It 'on the next run, finds them registered and does not ask again' {
        $null = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' }
        $Second = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-a', 'sub-b', 'sub-c' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' }

        $script:Prompts.Count | Should -Be 1
        $Second.NotRegistered.Count | Should -Be 0
        Should -Invoke Register-RdaInsightsProvider -Times 2 -Exactly
    }

    It 'ends the wait at the deadline even when each read is slow' {
        $Subs = @(1..6 | ForEach-Object { 'sub-slow-{0}' -f $_ })
        foreach ($Sub in $Subs) { $script:States[$Sub] = 'NotRegistered' }
        Mock Register-RdaInsightsProvider { $null }
        $script:PollReads = 0
        $script:Answered = $false
        Mock Get-RdaInsightsProviderState {
            # The reads after the answer (the wait) are slow.
            if ($script:Answered) { $script:PollReads++; [System.Threading.Thread]::Sleep(400) }
            [pscustomobject]@{ SubscriptionId = $SubscriptionId; State = 'NotRegistered'; Error = $null }
        }
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds $Subs -Interactive $true -ReadAnswer { param($P) $script:Answered = $true; 'y' } -DeadlineSeconds 1 -PollSeconds 10
        $Clock.Stop()

        @($Result.NotRegistered).Count | Should -Be 6
        # 6 reads of 0.4 s would take 2.4 s; the deadline stops them after 1 s.
        $script:PollReads | Should -BeLessOrEqual 3
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 2
    }

    It 'never sleeps past the deadline' {
        $script:Slept = [System.Collections.Generic.List[double]]::new()
        Mock Register-RdaInsightsProvider { $null }
        Mock Start-Sleep { $script:Slept.Add([double]$Milliseconds + 1000 * [double]$Seconds) }
        $null = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-b' -Interactive $true -ReadAnswer { param($P) 'y' } -DeadlineSeconds 1 -PollSeconds 10

        $script:Slept.Count | Should -BeGreaterThan 0
        foreach ($Ms in $script:Slept) { $Ms | Should -BeLessOrEqual 1000 }
    }

    It 'reads a prompt that cannot be shown (pwsh -NonInteractive) as no one there to answer' {
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-b' -Interactive $true -ReadAnswer { param($P) Write-Error 'PowerShell is in NonInteractive mode. Read and Prompt functionality is not available.' }

        Should -Invoke Register-RdaInsightsProvider -Times 0 -Exactly
        @($Result.NotRegistered) | Should -Be @('sub-b')
        Should -Invoke Write-Host -ParameterFilter { $Object -like '*No one can answer a prompt*' } -Times 1 -Exactly
    }

    It 'waits for a subscription already being registered, without asking' {
        $script:States['sub-b'] = 'Registering'
        $script:Reads = 0
        Mock Get-RdaInsightsProviderState { $script:Reads++; $State = if ($script:Reads -gt 1) { 'Registered' } else { $script:States[$SubscriptionId] }; [pscustomobject]@{ SubscriptionId = $SubscriptionId; State = $State; Error = $null } }
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-b' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' }

        $script:Prompts.Count | Should -Be 0
        Should -Invoke Register-RdaInsightsProvider -Times 0 -Exactly
        @($Result.Registered) | Should -Be @('sub-b')
    }

    It 'lets the batch call decide for a subscription whose state cannot be read' {
        $script:States['sub-b'] = 'Unknown'
        $Result = Invoke-RdaInsightsProviderPreflight -SubscriptionIds 'sub-b' -Interactive $true -ReadAnswer { param($P) $script:Prompts.Add($P); 'y' }

        $script:Prompts.Count | Should -Be 0
        @($Result.Registered) | Should -Be @('sub-b')
    }
}

Describe 'A direct run hands its preflight result to the metrics phase' -Skip:$IsWindows {

    It 'checks Microsoft.Insights on a direct run in a cloud other than AzureCloud too' {
        $Harness = Join-Path $PSScriptRoot 'Helpers/InnerRunHarness.ps1'
        $Work = Join-Path $TestDrive 'direct-run-other-cloud'
        $Tree = Join-Path $Work 'tree'
        $Out = Join-Path $Work 'out'
        New-Item -ItemType Directory -Path $Tree, $Out -Force | Out-Null
        foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services')) { Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $Tree -Recurse -Force }
        $Pwsh = (Get-Process -Id $PID).Path

        $Console = @(& $Pwsh -NoProfile -NonInteractive -File $Harness -Tree $Tree -Out $Out -UseBatchMetrics -CloudName AzureUSGovernment 2>&1 | ForEach-Object { [string]$_ })

        ($Console -join "`n") | Should -Match '-UseBatchMetrics: checking the Microsoft.Insights resource provider on 1 subscription'
        ($Console -join "`n") | Should -Match 'No one can answer a prompt in this session'
        ($Console -join "`n") | Should -Match 'Register-AzResourceProvider -ProviderNamespace Microsoft.Insights'
    }

    It 'keeps a subscription answered no (no console) on the per-resource path, though registered meanwhile' {
        $Harness = Join-Path $PSScriptRoot 'Helpers/InnerRunHarness.ps1'
        $Work = Join-Path $TestDrive 'direct-run'
        $Tree = Join-Path $Work 'tree'
        $Out = Join-Path $Work 'out'
        New-Item -ItemType Directory -Path $Tree, $Out -Force | Out-Null
        foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services')) { Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $Tree -Recurse -Force }
        $Pwsh = (Get-Process -Id $PID).Path

        $Console = @(& $Pwsh -NoProfile -NonInteractive -File $Harness -Tree $Tree -Out $Out -UseBatchMetrics -DebugOutput 2>&1 | ForEach-Object { [string]$_ })
        $Debug = @(Get-ChildItem -LiteralPath $Out -Recurse -Filter 'DebugLog_*.log' | ForEach-Object { Get-Content -LiteralPath $_.FullName })

        ($Console -join "`n") | Should -Match 'No one can answer a prompt in this session'
        @($Debug | Where-Object { $_ -match 'was left without Microsoft.Insights at the start of the run' }).Count | Should -Be 1
        # Without the hand-off the metrics phase would read Registered and ask for a token.
        @($Debug | Where-Object { $_ -match 'could not get a metrics data plane token' }).Count | Should -Be 0
    }
}

Describe 'The switch is -UseBatchMetrics on every script, and -UseMetricsBatch is its alias' {

    BeforeAll {
        $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    }

    It 'declares <Script> with the switch -UseBatchMetrics, the alias -UseMetricsBatch, and no parameter named -UseMetricsBatch' -ForEach @(
        @{ Script = 'Run-AllSubscriptions.ps1' }, @{ Script = 'Run-AllSubscriptions.Stream.ps1' }, @{ Script = 'ResourceInventory.ps1' }, @{ Script = 'Extension/Metrics.ps1' }
    ) {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $Script), [ref]$null, [ref]$null)
        $Names = @($Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $Names | Should -Contain 'UseBatchMetrics'
        $Names | Should -Not -Contain 'UseMetricsBatch'
        $Param = @($Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'UseBatchMetrics' })[0]
        $Param.StaticType | Should -Be ([switch])
        $Aliases = @($Param.Attributes | Where-Object { $_.TypeName.Name -ieq 'Alias' } | ForEach-Object { $_.PositionalArguments | ForEach-Object { $_.Value } })
        $Aliases | Should -Be @('UseMetricsBatch')
    }

    It 'lets PowerShell bind <Script> -UseMetricsBatch to the one switch' -ForEach @(
        @{ Script = 'Run-AllSubscriptions.ps1' }, @{ Script = 'Run-AllSubscriptions.Stream.ps1' }, @{ Script = 'ResourceInventory.ps1' }, @{ Script = 'Extension/Metrics.ps1' }
    ) {
        $Path = Join-Path $script:RepoRoot $Script
        $Parameter = (Get-Command $Path).Parameters['UseBatchMetrics']
        $Parameter.SwitchParameter | Should -BeTrue
        @($Parameter.Aliases) | Should -BeExactly @('UseMetricsBatch')
        # Bound, not only declared: the script's own parameters with a body that tells what was bound, called
        # as the script is called. A parameter that must be given gets a value.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $Stub = [scriptblock]::Create($Ast.ParamBlock.Extent.Text + "`n" + '[pscustomobject]@{ Bound = @($PSBoundParameters.Keys); On = [bool]$UseBatchMetrics }')
        $Needed = @{}
        foreach ($Entry in (Get-Command $Path).Parameters.GetEnumerator()) { if (@($Entry.Value.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0) { $Needed[$Entry.Key] = 'x' } }
        $Typed = & $Stub @Needed -UseMetricsBatch
        @($Typed.Bound | Where-Object { $_ -match 'Batch' }) | Should -BeExactly @('UseBatchMetrics')
        $Typed.On | Should -BeTrue
        $Off = & $Stub @Needed -UseMetricsBatch:$false
        @($Off.Bound | Where-Object { $_ -match 'Batch' }) | Should -BeExactly @('UseBatchMetrics')
        $Off.On | Should -BeFalse
        @((& $Stub @Needed).Bound | Where-Object { $_ -match 'Batch' }).Count | Should -Be 0
    }

    It 'names -UseMetricsBatch only where it is accepted: the four alias attributes and the reader of a run summary' {
        $Own = $script:RepoRoot
        # The product's own files, less the tests. In a git tree they are the files git lists: the files it tracks, and
        # the files it does not track and does not ignore, so a new script is read before it is added. What a run or a
        # tool left in the tree and git ignores (a report folder, a log, a folder of copies of the tool) and git's own
        # files are no part of the product. A listed file that is there and cannot be read fails the test. In a tree
        # with no .git, or one git cannot list, they are the files a walk finds, of any type and in hidden folders too,
        # less git's own folder or file, an output folder a run of the tool left in the tree (InventoryReports and its
        # kin) and the folder Invoke-RdaBeforeAfter.ps1 makes where it is run (rda-before-after-<time>); there a file
        # that cannot be read is passed over. Each failure below says which of the two ways gave the files.
        $Listed = $null
        if ((Test-Path -LiteralPath (Join-Path $Own '.git')) -and $null -ne (Get-Command -Name 'git' -CommandType Application -ErrorAction SilentlyContinue))
        {
            # --cached: the tracked files. --others with --exclude-standard: the files that are not tracked, less the
            # ones the ignore rules name. -z: each name as it is, ended by a NUL (https://git-scm.com/docs/git-ls-files).
            # git's own error text is dropped and its exit code is read: a line it writes as an error must not end the test.
            $Raw = & { $ErrorActionPreference = 'SilentlyContinue'; & git -C $Own ls-files -z --cached --others --exclude-standard 2>$null }
            if ($LASTEXITCODE -eq 0) { $Listed = @((@($Raw) -join "`n") -split "`0" | Where-Object { $_ }) }
        }
        $ByGit = $null -ne $Listed
        $Way = if ($ByGit) { 'the files of this scan are the ones git lists (tracked, or not tracked and not ignored)' } else { 'the files of this scan are the ones a walk of the folder finds (it has no .git that git can list)' }
        $Files = if ($ByGit)
        {
            # Each path once: git lists a file with a merge conflict once for each side. A path that is a folder is no
            # file to read: a tracked link to a folder, or another project's folder inside this one.
            $Once = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            @($Listed | Where-Object { -not $_.StartsWith('Tests/', [System.StringComparison]::Ordinal) -and $Once.Add($_) -and -not (Test-Path -LiteralPath (Join-Path $Own $_) -PathType Container) })
        }
        else
        {
            $Skipped = '^(\.git|InventoryReports.*|rda-before-after-.*)$'
            @(Get-ChildItem -LiteralPath $Own -Force | Where-Object { $_.Name -cnotin 'Tests', '.git' } | ForEach-Object { if ($_.PSIsContainer) { Get-ChildItem -LiteralPath $_.FullName -Recurse -File -Force -ErrorAction SilentlyContinue } else { $_ } } | ForEach-Object { $_.FullName.Substring($Own.Length + 1) -replace '\\', '/' } | Where-Object {
                    $Parts = @($_ -split '/')
                    -not ($Parts.Count -gt 1 -and @($Parts[0..($Parts.Count - 2)] | Where-Object { $_ -cmatch $Skipped }).Count -gt 0)
                })
        }
        $Unread = [System.Collections.Generic.List[string]]::new()
        $Hits = @(foreach ($Rel in $Files)
            {
                $Lines = $null
                try { $Lines = [System.IO.File]::ReadAllLines((Join-Path $Own $Rel)) }
                # A tracked file taken out of the working tree holds nothing to read.
                catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] { continue }
                catch { if ($ByGit) { $Unread.Add($Rel) }; continue }
                foreach ($Line in $Lines) { if ($Line.IndexOf('UseMetricsBatch', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { [pscustomobject]@{ File = $Rel; Text = $Line.Trim() } } }
            })
        $Unread.Count | Should -Be 0 -Because ('git lists a file that cannot be read: ' + ($Unread -join ', '))
        @($Hits.File | Sort-Object -Unique) | Should -Be @(@('Extension/Metrics.ps1', 'Functions/OfflineObfuscation.Functions.ps1', 'ResourceInventory.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Run-AllSubscriptions.ps1') | Sort-Object) -Because $Way
        foreach ($Script in 'Extension/Metrics.ps1', 'ResourceInventory.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Run-AllSubscriptions.ps1')
        {
            @($Hits | Where-Object { $_.File -ceq $Script }).Text | Should -BeExactly @("[Alias('UseMetricsBatch')]") -Because ('{0}; {1}' -f $Script, $Way)
        }
        # In the reader of a run summary -UseMetricsBatch is only ever read, and turned into -UseBatchMetrics: one
        # comment, and four lines that name it only in a compare or a replace that gives -UseBatchMetrics.
        $Reads = @(
            "if (`$PName -ceq 'UseMetricsBatch') { `$PName = 'UseBatchMetrics' }"
            "if (`$_.Groups[1].Value -ceq 'UseMetricsBatch') { 'UseBatchMetrics' }"
            "elseif (`$Line -ceq '  -UseMetricsBatch') { '  -UseBatchMetrics' }"
            "-creplace ' -UseMetricsBatch(?=[ )]|`$)', ' -UseBatchMetrics'"
        )
        $InReader = @($Hits | Where-Object { $_.File -ceq 'Functions/OfflineObfuscation.Functions.ps1' })
        $InReader.Count | Should -Be 5 -Because $Way
        @($InReader | Where-Object { $_.Text -ceq '# A log that names the switch -UseMetricsBatch, its alias, is read as -UseBatchMetrics: it is the same switch.' }).Count | Should -Be 1
        foreach ($Hit in @($InReader | Where-Object { -not $_.Text.StartsWith('#', [System.StringComparison]::Ordinal) }))
        {
            $Rest = $Hit.Text
            foreach ($Read in $Reads) { $Rest = $Rest.Replace($Read, '') }
            $Rest | Should -Not -Match 'UseMetricsBatch' -Because $Hit.Text
        }
    }

    It 'links to the section of -UseBatchMetrics in the README, and no README link misses its heading' {
        $Readme = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md'))
        # The check reads a closed list of heading forms, the ones this README holds, and no other. A heading line
        # starts in the first column with one to six # and a space; lines inside a ``` fence are no headings. Its text
        # is made of letters A to Z in either case, digits, single spaces, the marks ( ) , . & and -, a colon with a
        # space after it, and code spans of letters, digits and hyphens between one backtick each. For such a heading
        # GitHub's rule for the anchor (the "Section links" part of
        # https://docs.github.com/en/get-started/writing-on-github/getting-started-with-writing-and-formatting-on-github/basic-writing-and-formatting-syntax)
        # comes to: the backticks go and the text between them stays, letters become small, each space becomes a
        # hyphen, the other marks go and a hyphen stays; a heading that repeats gets -1, -2. A heading of any other
        # form fails the test by name: the check does not say what GitHub makes of it.
        $ReadForm = '\A(?:[A-Za-z0-9(),.&-]|:(?= )|`[A-Za-z0-9-]+`| (?! ))+\z'
        $AnchorOf = {
            param([string]$Heading)
            ($Heading.ToLowerInvariant() -replace '[^a-z0-9 -]', '') -replace ' ', '-'
        }
        # Each form on the list, in a heading of this README, with its anchor.
        foreach ($Case in @(
                @{ Heading = 'Faster metrics for big tenants (-UseBatchMetrics)'; Anchor = 'faster-metrics-for-big-tenants--usebatchmetrics' }
                @{ Heading = 'When to use `-SkipConsumption`'; Anchor = 'when-to-use--skipconsumption' }
                @{ Heading = 'Choosing where to run for large tenants: Cloud Shell vs local'; Anchor = 'choosing-where-to-run-for-large-tenants-cloud-shell-vs-local' }
                @{ Heading = 'Step 2: Get the Script'; Anchor = 'step-2-get-the-script' }
                @{ Heading = 'Exit Codes (ResourceInventory.ps1, direct run)'; Anchor = 'exit-codes-resourceinventoryps1-direct-run' }
                @{ Heading = 'Privacy & Obfuscation Parameters'; Anchor = 'privacy--obfuscation-parameters' }
            ))
        {
            $Case.Heading | Should -MatchExactly $ReadForm
            (& $AnchorOf $Case.Heading) | Should -BeExactly $Case.Anchor -Because $Case.Heading
        }
        # Forms that are not on the list: none of them is read.
        foreach ($Other in @(
                'A [link](#other-heading) here', 'A link by [reference][ref]', 'An ![image](a.png) here', 'See <https://example.com> first',
                'With <code>tag</code> inside', 'Sizes <10 GB> and up', 'A _short_ note', 'A *short* note', 'About my_func_name', 'The `_internal_` helper',
                'A span `with space` inside', 'Not \_emph\_ here', 'Closed heading ##', "Tabs`there", 'Two  spaces', 'Fish &amp; chips', 'Launch :rocket: now',
                ('The letter ' + [char]0x398), ('A d' + [char]0xE9 + 'j' + [char]0xE0 + ' vu'), 'What''s new', 'Either/or', 'Why?'
            ))
        {
            $Other | Should -Not -MatchExactly $ReadForm
        }
        $Seen = @{}
        $Fence = $false
        $NotRead = [System.Collections.Generic.List[string]]::new()
        $Anchors = @(foreach ($Line in $Readme)
            {
                if ($Line.TrimStart().StartsWith('```', [System.StringComparison]::Ordinal)) { $Fence = -not $Fence; continue }
                # A line that starts with one to six # and white space, or ends there: a heading, or one in another form.
                if ($Fence -or $Line -notmatch '^ {0,3}#{1,6}(?:\s+(.*?))?\s*$') { continue }
                $Heading = [string]$Matches[1]
                if ($Line -cnotmatch '^#{1,6} ' -or $Heading -cnotmatch $ReadForm) { $NotRead.Add($Line.Trim()); continue }
                $Anchor = & $AnchorOf $Heading
                if ($Seen.ContainsKey($Anchor)) { $Seen[$Anchor]++; '{0}-{1}' -f $Anchor, $Seen[$Anchor] } else { $Seen[$Anchor] = 0; $Anchor }
            })
        $NotRead.Count | Should -Be 0 -Because ('this heading holds a form the link check does not read: ' + ($NotRead -join ' | '))
        $Links = @([regex]::Matches(($Readme -join "`n"), '\]\(#([^)\s]+)\)') | ForEach-Object { $_.Groups[1].Value })
        $Links.Count | Should -BeGreaterThan 0
        $Missing = @($Links | Where-Object { $Anchors -cnotcontains $_ } | Sort-Object -Unique)
        $Missing.Count | Should -Be 0 -Because ($Missing -join ', ')
        @($Anchors | Where-Object { $_ -ceq 'faster-metrics-for-big-tenants--usebatchmetrics' }).Count | Should -Be 1
        @($Links | Where-Object { $_ -ceq 'faster-metrics-for-big-tenants--usebatchmetrics' }).Count | Should -Be 2
    }

    It 'runs a direct run started with -UseMetricsBatch as it runs with -UseBatchMetrics' -Skip:$IsWindows {
        $Harness = Join-Path $PSScriptRoot 'Helpers/InnerRunHarness.ps1'
        $Work = Join-Path $TestDrive 'direct-run-alias'
        $Tree = Join-Path $Work 'tree'
        $Out = Join-Path $Work 'out'
        New-Item -ItemType Directory -Path $Tree, $Out -Force | Out-Null
        foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services')) { Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $Tree -Recurse -Force }
        $Pwsh = (Get-Process -Id $PID).Path

        $Console = @(& $Pwsh -NoProfile -NonInteractive -File $Harness -Tree $Tree -Out $Out -UseBatchMetrics -BatchSwitchName UseMetricsBatch -DebugOutput 2>&1 | ForEach-Object { [string]$_ })
        $Debug = @(Get-ChildItem -LiteralPath $Out -Recurse -Filter 'DebugLog_*.log' | ForEach-Object { Get-Content -LiteralPath $_.FullName })

        ($Console -join "`n") | Should -Match '-UseBatchMetrics: checking the Microsoft.Insights resource provider on 1 subscription'
        ($Console -join "`n") | Should -Match 'No one can answer a prompt in this session'
        @($Debug | Where-Object { $_ -match 'was left without Microsoft.Insights at the start of the run' }).Count | Should -Be 1
        @($Debug | Where-Object { $_ -match 'could not get a metrics data plane token' }).Count | Should -Be 0
        ($Console + $Debug) -join "`n" | Should -Not -Match 'UseMetricsBatch'
    }
}

Describe 'Microsoft.Insights is never registered without -UseBatchMetrics and a y' {

    BeforeAll {
        $script:ProductFiles = @(Get-ChildItem -LiteralPath $script:RepoRoot -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -notmatch '[\\/]Tests[\\/]' })
        $script:Calls = foreach ($File in $script:ProductFiles)
        {
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$null, [ref]$null)
            foreach ($Command in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))
            {
                [pscustomobject]@{ File = $File.Name; Name = $Command.GetCommandName(); Ast = $Command }
            }
        }
    }

    It 'registers only through Register-RdaInsightsProvider, called only after the y check in the preflight' {
        @($script:Calls | Where-Object { $_.Name -eq 'Register-AzResourceProvider' }).Count | Should -Be 0
        $Register = @($script:Calls | Where-Object { $_.Name -eq 'Register-RdaInsightsProvider' })
        $Register.Count | Should -Be 1
        $Function = $Register[0].Ast.Parent
        while ($Function -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $Function = $Function.Parent }
        $Function.Name | Should -Be 'Invoke-RdaInsightsProviderPreflight'
        $Body = $Function.Body.Extent.Text
        $Guard = $Body.IndexOf("`$Answer -notmatch '^\s*(y|yes)\s*$'")
        $Guard | Should -BeGreaterOrEqual 0
        $Guard | Should -BeLessThan $Body.IndexOf('Register-RdaInsightsProvider -SubscriptionId')
        # Only the "y" branch fills the list of subscriptions to register.
        $Body | Should -Match 'else\r?\n\s*\{\r?\n\s*\$ToRegister = @\(\$Missing\)\r?\n\s*\}'
        @($script:Calls | Where-Object { $_.Ast.Extent.Text -match '/register\?' }).Count | Should -Be 0
    }

    It 'forwards -UseBatchMetrics and the per-call list to every inner run and to Metrics.ps1' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Stream = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.Stream.ps1') -Raw
        $Inner = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Raw
        $Wrapper | Should -Match ([regex]::Escape("if (`$UseBatchMetrics) { `$InventoryPassthrough['UseBatchMetrics'] = `$true }"))
        $Wrapper | Should -Match ([regex]::Escape("if (`$UseBatchMetrics) { `$WorkerArgs.UseBatchMetrics = `$true }"))
        $Wrapper | Should -Match ([regex]::Escape("`$InventoryPassthrough['MetricsBatchPerCallSubscriptionIds'] = [string[]]`$MetricsBatchPerCallIds"))
        $Wrapper | Should -Match ([regex]::Escape("`$WorkerArgs.MetricsBatchPerCallSubscriptionIds = [string[]]`$MetricsBatchPerCallIds"))
        $Stream | Should -Match ([regex]::Escape("if (`$UseBatchMetrics) { `$InventoryPassthrough['UseBatchMetrics'] = `$true }"))
        $Stream | Should -Match ([regex]::Escape("`$InventoryPassthrough['MetricsBatchPerCallSubscriptionIds'] = [string[]]`$MetricsBatchPerCallSubscriptionIds"))
        $Inner | Should -Match ([regex]::Escape('-UseBatchMetrics:$UseBatchMetrics.IsPresent -MetricsBatchPerCallSubscriptionIds'))
    }

    It 'keeps a direct run''s preflight result where the metrics phase reads it (script scope)' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $Assignments = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $N.Left.VariablePath.UserPath -match 'MetricsBatchPerCallSubscriptionIds$' }, $true))
        $Assignments.Count | Should -Be 1
        # Set inside a function (RunInventorySetup), read in another: only script scope reaches it.
        $Assignments[0].Left.VariablePath.IsScript | Should -BeTrue
    }

    It 'asks only for subscriptions this run collects (not those a resumed run already completed)' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper | Should -Match ([regex]::Escape('$InsightsScope = @($RunSubscriptionIds | Where-Object { -not ($Resume -and $CompletedIds -contains $_) })'))
        $Wrapper | Should -Match ([regex]::Escape('Invoke-RdaInsightsProviderPreflight -SubscriptionIds $InsightsScope'))
    }

    It 'keeps the position of every earlier parameter of the scripts it adds parameters to' {
        if ($null -eq (Get-Command -Name 'git' -CommandType Application -ErrorAction SilentlyContinue)) { Set-ItResult -Skipped -Because 'git is not installed' ; return }
        $Base = 'd90882f5f871b7c8e0c119de5260afa0059d41ba'
        $HasBase = $null -ne (git -C $script:RepoRoot cat-file -t $Base 2>$null)
        if (-not $HasBase) { Set-ItResult -Skipped -Because 'the base commit is not in this clone' ; return }
        foreach ($File in 'ResourceInventory.ps1', 'Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Extension/Metrics.ps1')
        {
            $Positional = {
                param([string]$Text)
                $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
                @($Ast.ParamBlock.Parameters | Where-Object { $_.StaticType -ne [switch] -and $_.StaticType -ne [System.Management.Automation.SwitchParameter] } | ForEach-Object { $_.Name.VariablePath.UserPath })
            }
            $Old = & $Positional ((git -C $script:RepoRoot show ('{0}:{1}' -f $Base, $File)) -join "`n")
            $New = & $Positional (Get-Content -LiteralPath (Join-Path $script:RepoRoot $File) -Raw)
            # A later change moved a parameter on purpose: the stream worker's
            # RunId ("Give each wrapper run an id in its stream summaries") is
            # now second, and is passed by name only. The check is that this
            # change's own parameters shift no other earlier one.
            $MovedOnPurpose = @{ 'Run-AllSubscriptions.Stream.ps1' = @('RunId') }
            if ($MovedOnPurpose.ContainsKey($File))
            {
                $Old = @($Old | Where-Object { $_ -notin $MovedOnPurpose[$File] })
                $New = @($New | Where-Object { $_ -notin $MovedOnPurpose[$File] })
            }
            @($New | Select-Object -First $Old.Count) | Should -Be $Old -Because $File
        }
    }

    It 'runs the preflight only under -UseBatchMetrics' {
        $Preflight = @($script:Calls | Where-Object { $_.Name -eq 'Invoke-RdaInsightsProviderPreflight' })
        @($Preflight | ForEach-Object { $_.File } | Sort-Object) | Should -Be @('ResourceInventory.ps1', 'Run-AllSubscriptions.ps1')
        foreach ($Call in $Preflight)
        {
            $Node = $Call.Ast.Parent
            while ($null -ne $Node -and $Node -isnot [System.Management.Automation.Language.IfStatementAst]) { $Node = $Node.Parent }
            $Node.Clauses[0].Item1.Extent.Text | Should -Match 'UseBatchMetrics'
        }
    }
}

Describe 'The request estimate counts what the metrics step sends' {

    BeforeAll {
        # The rows Resource Graph gives for the estimate's query (Get-RdaMetricsEstimateQuery) over
        # these resources: per subscription, 'count|region|type|owner|master|kind' for each group, with the
        # SKU of a database after it.
        function ConvertTo-EstimateData
        {
            param([object[]]$Resources)
            $Types = @(Get-RdaMetricsResourceTypes)
            $Rows = [ordered]@{}
            foreach ($Resource in $Resources)
            {
                $Type = ([string]$Resource.TYPE).ToLowerInvariant()
                if ($Types -notcontains $Type) { continue }
                $Kind = if ($Type -in 'microsoft.sql/servers/databases', 'microsoft.web/sites') { ([string]$Resource.kind).ToLowerInvariant() } else { '' }
                $Owner = if ($Type -eq 'microsoft.compute/disks' -and -not [string]::IsNullOrEmpty([string]$Resource.ManagedBy)) { '1' } else { '0' }
                $Master = if ($Type -eq 'microsoft.sql/servers/databases' -and [string]$Resource.Name -eq 'master') { '1' } else { '0' }
                $Names = @([string]$Resource.sku.name, [string]$Resource.properties.currentSku.name, [string]$Resource.properties.currentServiceObjectiveName)
                $Sku = if ($Type -eq 'microsoft.sql/servers/databases') { '|{0};{1};{2}' -f ([string]$Resource.sku.tier).ToLowerInvariant(), ([string]$Resource.properties.currentSku.tier).ToLowerInvariant(), $(if (@($Names -like 'HS_*').Count -gt 0) { 'HS_' } else { '' }) } else { '' }
                $SubId = [string]$Resource.subscriptionId
                if (-not $Rows.Contains($SubId)) { $Rows[$SubId] = [ordered]@{} }
                $Key = '{0}|{1}|{2}|{3}|{4}{5}' -f ([string]$Resource.Location).ToLowerInvariant(), $Type, $Owner, $Master, $Kind, $Sku
                $Rows[$SubId][$Key] = 1 + [int]$Rows[$SubId][$Key]
            }
            return @(foreach ($SubId in $Rows.Keys) { [pscustomobject]@{ subscriptionId = $SubId; Rows = @(foreach ($Key in $Rows[$SubId].Keys) { '{0}|{1}' -f $Rows[$SubId][$Key], $Key }) } })
        }
        function Get-EstimateFor
        {
            param([object[]]$Resources)
            $script:EstimateData = @(ConvertTo-EstimateData -Resources $Resources)
            Mock Invoke-AzRestMethod -ParameterFilter { $Method -eq 'POST' -and $Path -like '/providers/Microsoft.ResourceGraph/resources*' } -MockWith { [pscustomobject]@{ StatusCode = 200; Content = (@{ data = $script:EstimateData } | ConvertTo-Json -Depth 6) } }
            return Get-RdaMetricsRequestEstimate -SubscriptionIds $script:SubscriptionId, $script:OtherSubscriptionId -MetricsScript $script:MetricsScript
        }
        # What a run of the metrics step sent: the per-resource requests of its summary line, and with
        # -UseBatchMetrics the getBatch requests of its batch line added to them.
        function Get-SentRequests
        {
            param($Run)
            $Plain = @($Run.DebugLines | ForEach-Object { if ($_ -match 'Azure Monitor requests: (\d+) for \d+ metric definition') { [int]$Matches[1] } })
            $Batch = @($Run.DebugLines | ForEach-Object { if ($_ -match 'Metrics batch \(-UseBatchMetrics\): (\d+) getBatch request') { [int]$Matches[1] } })
            $Plain.Count | Should -Be 1
            return [pscustomobject]@{ PerResource = $Plain[0]; Batch = $(if ($Batch.Count -eq 1) { $Batch[0] } else { 0 }) }
        }
        $Many = { param([int]$Count, [scriptblock]$Make) @(for ($Index = 1; $Index -le $Count; $Index++) { & $Make $Index }) }
        # Subscription A: 54 virtual machines in two regions, 101 disks with an owner and 4 without,
        # 53 databases of three kinds and master, 3 function apps and 2 web apps, and a type with no metrics.
        $script:EstimateA = @(
            (& $Many 52 { param($Index) New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name ('vm-we-{0:D3}' -f $Index) })
            (& $Many 2 { param($Index) New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name ('vm-ne-{0:D3}' -f $Index) -Location 'northeurope' })
            (& $Many 101 { param($Index) New-TestDisk -Name ('disk-{0:D3}' -f $Index) })
            (& $Many 4 { param($Index) New-TestResource -Type 'microsoft.compute/disks' -Provider 'Microsoft.Compute/disks' -Name ('free-disk-{0:D3}' -f $Index) })
            (& $Many 48 { param($Index) New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name ('db-dtu-{0:D3}' -f $Index) -Kind 'v12.0,user' })
            (& $Many 3 { param($Index) New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name ('db-vcore-{0:D3}' -f $Index) -Kind 'v12.0,user,vcore' })
            (& $Many 2 { param($Index) New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name ('db-serverless-{0:D3}' -f $Index) -Kind 'v12.0,user,vcore,serverless' })
            (New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'master' -Kind 'v12.0,system')
            (& $Many 3 { param($Index) New-TestResource -Type 'microsoft.web/sites' -Provider 'Microsoft.Web/sites' -Name ('func-{0:D3}' -f $Index) -Kind 'functionapp,linux' })
            (& $Many 2 { param($Index) New-TestResource -Type 'microsoft.web/sites' -Provider 'Microsoft.Web/sites' -Name ('web-{0:D3}' -f $Index) -Kind 'app,linux' })
            (New-TestResource -Type 'microsoft.storage/storageaccounts' -Provider 'Microsoft.Storage/storageAccounts' -Name 'stor01')
        ) | ForEach-Object { $_ }
        # Subscription B: one or two of each other type, 51 disks, and a registry in the region 'global', which the batch
        # plan keeps one request for each resource.
        $OtherSub = @{ SubscriptionId = $script:OtherSubscriptionId }
        $script:EstimateB = @(
            (& $Many 2 { param($Index) New-TestResource -Type 'microsoft.compute/virtualmachinescalesets' -Provider 'Microsoft.Compute/virtualMachineScaleSets' -Name ('vmss-{0:D3}' -f $Index) @OtherSub })
            (New-TestResource -Type 'microsoft.documentdb/databaseaccounts' -Provider 'Microsoft.DocumentDB/databaseAccounts' -Name 'cosmos-01' @OtherSub)
            (& $Many 2 { param($Index) New-TestResource -Type 'microsoft.dbforpostgresql/flexibleservers' -Provider 'Microsoft.DBforPostgreSQL/flexibleServers' -Name ('pgflex-{0:D3}' -f $Index) @OtherSub })
            (New-TestResource -Type 'microsoft.dbformysql/flexibleservers' -Provider 'Microsoft.DBforMySQL/flexibleServers' -Name 'myflex-01' @OtherSub)
            (New-TestResource -Type 'microsoft.dbformariadb/servers' -Provider 'Microsoft.DBforMariaDB/servers' -Name 'maria-01' @OtherSub)
            (New-TestResource -Type 'microsoft.dbforpostgresql/servers' -Provider 'Microsoft.DBforPostgreSQL/servers' -Name 'pg-01' @OtherSub)
            (New-TestResource -Type 'microsoft.dbformysql/servers' -Provider 'Microsoft.DBforMySQL/servers' -Name 'my-01' @OtherSub)
            (& $Many 51 { param($Index) New-TestDisk -Name ('disk-b-{0:D3}' -f $Index) @OtherSub })
            (New-TestResource -Type 'microsoft.containerregistry/registries' -Provider 'Microsoft.ContainerRegistry/registries' -Name 'acr01' @OtherSub)
            (New-TestResource -Type 'microsoft.containerregistry/registries' -Provider 'Microsoft.ContainerRegistry/registries' -Name 'acrglobal' -Location 'global' @OtherSub)
        ) | ForEach-Object { $_ }
    }

    It 'gives each subscription the requests the per-resource path and the batch path send for the same resources' {
        $Estimate = Get-EstimateFor -Resources (@($script:EstimateA) + @($script:EstimateB))
        $Estimate.Skipped | Should -BeNullOrEmpty
        @($Estimate.Subscriptions).Count | Should -Be 2
        $Cases = @(
            @{ Name = 'a'; SubscriptionId = $script:SubscriptionId; Resources = $script:EstimateA; ByHand = 426; BatchByHand = 19 }
            @{ Name = 'b'; SubscriptionId = $script:OtherSubscriptionId; Resources = $script:EstimateB; ByHand = 73; BatchByHand = 20 }
        )
        foreach ($Case in $Cases)
        {
            $Counted = @($Estimate.Subscriptions | Where-Object { $_.SubscriptionId -eq $Case.SubscriptionId })[0]
            # The per-resource path: every Get-AzMetric call is one request of the summary line.
            $Plain = Invoke-MetricsRun -Resources $Case.Resources -RunName ('estimate-plain-' + $Case.Name)
            $PlainSent = Get-SentRequests -Run $Plain
            $PlainSent.PerResource | Should -Be $Plain.Calls.Count
            $Counted.Requests | Should -Be $PlainSent.PerResource -Because ('subscription ' + $Case.Name)
            # The batch path: the getBatch requests, and the per-resource requests of what it cannot express.
            $Batch = Invoke-MetricsRun -Resources $Case.Resources -RunName ('estimate-batch-' + $Case.Name) -Batch
            $BatchSent = Get-SentRequests -Run $Batch
            $BatchSent.Batch | Should -Be $Batch.Posts.Count
            $BatchSent.PerResource | Should -Be $Batch.Calls.Count
            $Counted.BatchRequests | Should -Be ($BatchSent.Batch + $BatchSent.PerResource) -Because ('subscription ' + $Case.Name)
            # The same numbers, worked out by hand from the type lists (see the comment below).
            $Counted.Requests | Should -Be $Case.ByHand
            $Counted.BatchRequests | Should -Be $Case.BatchByHand
        }
        # By hand, subscription A. Per resource: 54 machines x 2 requests (two aggregations) = 108;
        # 101 disks x 1 = 101; 51 databases x 4 + 2 serverless x 5 = 214; 3 function apps x 1 = 3; 426.
        # In batches of up to 50 that share region, type, metric names, window, grain and aggregation:
        # machines 2 x 2 (52 in one region) + 2 x 1 (2 in the other) = 6; disks 3; databases 9 (the DTU
        # and vCore names differ in two groups: 1 + 1 + 1 + 1; all 53 share two groups: 2 + 2; serverless
        # 1); function apps 1; 19. Subscription B: 4 + 4 + 4 + 2 + 2 + 2 + 2 + 51 + 1 + 1 = 73, and
        # 2 + 4 + 2 + 2 + 2 + 2 + 2 + 2 + 1 + 1 (the registry in 'global', one request of its own) = 20.

        # The lines for these numbers: under the threshold nothing is suggested.
        Get-RdaMetricsEstimateLine -Subscriptions $Estimate.Subscriptions -UseBatchMetrics $false -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 499 Azure Monitor requests in 2 subscriptions (largest: 426).'
        Get-RdaMetricsEstimateLine -Subscriptions $Estimate.Subscriptions -UseBatchMetrics $true -Cloud 'AzureCloud' | Should -BeExactly 'Metrics: about 39 Azure Monitor requests in 2 subscriptions (largest: 20).'
    }

    It 'counts a function app on a Flex Consumption plan as any other: the same per-resource requests, and one batch request fewer where both kinds share a region' {
        $Plan = New-TestResource -Type 'microsoft.web/serverfarms' -Provider 'Microsoft.Web/serverfarms' -Name 'plan-flex'
        $Plan | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]@{ name = 'FC1'; tier = 'FlexConsumption' })
        $Flex = New-TestResource -Type 'microsoft.web/sites' -Provider 'Microsoft.Web/sites' -Name 'func-flex' -Kind 'functionapp,linux'
        $Flex | Add-Member -NotePropertyName properties -NotePropertyValue ([pscustomobject]@{ serverFarmId = $Plan.Id })
        $Other = New-TestResource -Type 'microsoft.web/sites' -Provider 'Microsoft.Web/sites' -Name 'func-plain' -Kind 'functionapp,linux'
        $Other | Add-Member -NotePropertyName properties -NotePropertyValue ([pscustomobject]@{ serverFarmId = $null })
        $Resources = @($Plan, $Flex, $Other)

        $Counted = @((Get-EstimateFor -Resources $Resources).Subscriptions)[0]
        $Plain = Get-SentRequests -Run (Invoke-MetricsRun -Resources $Resources -RunName 'estimate-flex-plain')
        $Batch = Get-SentRequests -Run (Invoke-MetricsRun -Resources $Resources -RunName 'estimate-flex-batch' -Batch)

        $Plain.PerResource | Should -Be 2
        $Counted.Requests | Should -Be 2
        ($Batch.Batch + $Batch.PerResource) | Should -Be 2
        $Counted.BatchRequests | Should -Be 1
    }

    It 'counts a database whose SKU decides what it is asked for as the run does: <Name>' -ForEach @(
        @{ Name = 'Hyperscale by its SKU tier'; Sku = @{ name = 'x'; tier = 'Hyperscale' }; Properties = $null }
        @{ Name = 'Hyperscale by the tier of its current SKU'; Sku = $null; Properties = @{ currentSku = [pscustomobject]@{ tier = 'Hyperscale' } } }
        @{ Name = 'Hyperscale by its SKU name'; Sku = @{ name = 'HS_Gen5' }; Properties = $null }
        @{ Name = 'a data warehouse by its SKU tier'; Sku = @{ name = 'DW100c'; tier = 'DataWarehouse' }; Properties = $null }
    ) {
        # Beside a database of another tier with the same kind, in one region.
        $Db = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-one' -Kind 'v12.0,user,vcore'
        if ($Sku) { $Db | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]$Sku) }
        if ($Properties) { $Db | Add-Member -NotePropertyName properties -NotePropertyValue ([pscustomobject]$Properties) }
        $Plain = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-two' -Kind 'v12.0,user,vcore'
        $Plain | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]@{ name = 'GP_Gen5'; tier = 'GeneralPurpose' })
        $Resources = @($Db, $Plain)

        $Counted = @((Get-EstimateFor -Resources $Resources).Subscriptions)[0]
        $PlainSent = Get-SentRequests -Run (Invoke-MetricsRun -Resources $Resources -RunName ('estimate-sku-plain-' + ($Name -replace '\W', '')))
        $BatchSent = Get-SentRequests -Run (Invoke-MetricsRun -Resources $Resources -RunName ('estimate-sku-batch-' + ($Name -replace '\W', '')) -Batch)
        $Counted.Requests | Should -Be $PlainSent.PerResource
        $Counted.BatchRequests | Should -Be ($BatchSent.Batch + $BatchSent.PerResource)
    }

    It 'counts with the batch size of the batch plan itself' {
        # 51 disks are two batches of the plan (50 and 1); the estimate reads the plan's own size.
        $Disks = @(1..51 | ForEach-Object { New-TestDisk -Name ('disk-size-{0:D3}' -f $_) })
        $Counted = @((Get-EstimateFor -Resources $Disks).Subscriptions)[0]
        $Counted.Requests | Should -Be 51
        $Counted.BatchRequests | Should -Be 2
        $Plan = [System.Management.Automation.Language.Parser]::ParseFile($script:MetricsScript, [ref]$null, [ref]$null).FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'New-MetricBatchPlan' }, $true)[0]
        @($Plan.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'MaxResources' })[0].DefaultValue.Value | Should -Be 50
    }
}
