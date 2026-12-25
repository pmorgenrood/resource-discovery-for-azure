# Requires -Modules Pester
# =============================================================================
# MetricsGrouping.Tests.ps1
#
# Tests for how Extension/Metrics.ps1 requests Azure Monitor metrics:
#   - definitions of one resource that share a time window, time grain and
#     aggregation are fetched with one Get-AzMetric call;
#   - the result records are the same as with one call per metric;
#   - a metric requested with the 'Count' aggregation is read from each data
#     point's Count, not from the number of data points;
#   - a group that Azure rejects with BadRequest is not retried and falls back to
#     one call per metric, so only the invalid metric is marked as an error,
#     also when its message holds '429' inside an id;
#   - a group that fails for another reason (throttling, server error) is retried
#     and does not fall back to one call per metric;
#   - a request, grouped or for one metric, that still fails after its retries
#     for a reason other than BadRequest makes its subscription metrics
#     incomplete, and each subscription's entry counts its own failed resources;
#   - one call never asks for more than 20 metric names;
#   - a run with no metric definitions makes no call and writes no file;
#   - the diagnostics summary counts metric definitions, not calls;
#   - each metric's diagnostics time is the time of the request that answered it;
#   - a batch written to Metrics_*.json never splits one call's metrics, and
#     there are no more batches than with one definition at a time.
#
# Get-AzMetric runs inside ForEach-Object -Parallel and Start-ThreadJob
# runspaces, which Pester mocks do not reach. The tests therefore put a stand-in
# Az.Monitor module first on PSModulePath. It records every call as a file and
# returns data points derived from the resource id and metric name, so results
# are deterministic and a metric mapped to the wrong definition is detected.
# A test can instead give the points of a resource and metric; like the real
# cmdlet, it then returns .Data as a typed collection with a Count property of
# its own (the number of points).
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/MetricsGrouping.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:MetricsScript = Join-Path $script:RepoRoot 'Extension/Metrics.ps1'
    if (-not (Test-Path $script:MetricsScript)) { throw "Metrics.ps1 not found at $script:MetricsScript" }
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')

    # Metrics.ps1 reads the current Az context once. Returning none keeps the run
    # offline and independent of any saved login on the machine.
    function Get-AzContext { return $null }

    $script:SubscriptionId = '12345678-1234-1234-1234-123456789012'
    $script:Subscriptions = @([PSCustomObject]@{ id = $script:SubscriptionId; Name = 'test-subscription' })
    $script:DiskMetricNames = @(
        'Composite Disk Read Operations/sec',
        'Composite Disk Write Operations/sec',
        'Composite Disk Read Bytes/sec',
        'Composite Disk Write Bytes/sec'
    )

    $script:ModuleRoot = Join-Path $TestDrive 'modules'
    $FakeModuleDir = Join-Path $script:ModuleRoot 'Az.Monitor'
    New-Item -ItemType Directory -Path $FakeModuleDir -Force | Out-Null
    # The module runs in other runspaces, so it gets its own copy of the helper
    # that keeps a status on PowerShell 7.0 too (Helpers/StatusHttpException.ps1).
    $StatusHelper = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Helpers/StatusHttpException.ps1') -Raw
    Set-Content -LiteralPath (Join-Path $FakeModuleDir 'Az.Monitor.psm1') -Encoding utf8 -Value ($StatusHelper + @'
function Get-AzMetric
{
    [CmdletBinding()]
    param(
        [string]$ResourceId,
        [string[]]$MetricName,
        [datetime]$StartTime,
        [datetime]$EndTime,
        [timespan]$TimeGrain,
        [string]$AggregationType,
        $DefaultProfile,
        [switch]$DetailedOutput
    )

    $Names = @($MetricName)
    $Call = [ordered]@{
        ResourceId      = $ResourceId
        MetricName      = $Names
        StartTime       = $StartTime.ToString('o')
        EndTime         = $EndTime.ToString('o')
        TimeGrain       = $TimeGrain.ToString()
        AggregationType = $AggregationType
    }
    $CallFile = Join-Path $env:RDA_TEST_METRIC_CALL_DIR ([guid]::NewGuid().ToString() + '.json')
    $Call | ConvertTo-Json -Compress | Set-Content -LiteralPath $CallFile -Encoding utf8
    # RDA_TEST_SINGLE_DELAY_MS makes every single-metric request take at least that long.
    if ($Names.Count -eq 1 -and $env:RDA_TEST_SINGLE_DELAY_MS) { Start-Sleep -Milliseconds ([int]$env:RDA_TEST_SINGLE_DELAY_MS) }

    # Azure rejects the whole request when one requested name is not valid for the resource.
    foreach ($Rule in @($env:RDA_TEST_METRIC_INVALID -split ';' | Where-Object { $_ }))
    {
        $Parts = $Rule -split '\|', 2
        if ($ResourceId.EndsWith('/' + $Parts[0]) -and $Names -contains $Parts[1])
        {
            throw "Operation returned an invalid status code 'BadRequest'"
        }
    }
    # RDA_TEST_METRIC_SERVER_ERROR_FOR lists resource names (';') whose every request fails with a server error.
    if (@($env:RDA_TEST_METRIC_SERVER_ERROR_FOR -split ';' | Where-Object { $_ }) -contains ($ResourceId -split '/')[-1]) { throw "Operation returned an invalid status code 'InternalServerError'" }
    # RDA_TEST_METRIC_MULTI_ERROR makes every multi-name request fail in a chosen way.
    switch ($(if ($Names.Count -gt 1) { $env:RDA_TEST_METRIC_MULTI_ERROR } else { '' }))
    {
        'BadRequest' { throw "Operation returned an invalid status code 'BadRequest'" }
        'Status400' { throw (New-TestStatusHttpException -Message 'The request was rejected.' -Status BadRequest) }
        'Status400With429' { throw (New-TestStatusHttpException -Message 'Metric is not supported for resource 7f3a4290-1c2d-4e5f-8a9b-0c1d2e3f4a5b.' -Status BadRequest) }
        'Status500Wrapping400' { throw (New-TestStatusHttpException -Message 'The server failed.' -Status InternalServerError -Inner (New-TestStatusHttpException -Message 'The request was rejected.' -Status BadRequest)) }
        'Status500Wrapping503' { throw (New-TestStatusHttpException -Message 'The server failed.' -Status InternalServerError -Inner (New-TestStatusHttpException -Message 'The service is unavailable.' -Status ServiceUnavailable)) }
        'ServerError' { throw "Operation returned an invalid status code 'InternalServerError'" }
        'Throttled' { throw "Operation returned an invalid status code 'TooManyRequests'" }
        'NotFound' { throw "Operation returned an invalid status code 'NotFound'" }
        # Get-AzMetric's own text around the exception it wraps: that exception's whole text, stack trace included.
        'WrappedWithStackTrace' { throw [System.Management.Automation.PSInvalidOperationException]::new("Exception type: HttpRequestException, Message: System.Net.Http.HttpRequestException: Operation returned an invalid status code 'ServiceUnavailable'`n   at Microsoft.Azure.Management.Monitor.MetricsOperations.ListWithHttpMessagesAsync()`n   at Microsoft.Azure.Commands.Insights.MonitorCmdletBase.ExecuteCmdlet(), Code: Null, Status code:Null, Reason phrase: Null", (New-TestStatusHttpException -Message "Operation returned an invalid status code 'ServiceUnavailable'" -Status ServiceUnavailable)) }
    }
    # RDA_TEST_METRIC_SINGLE_ERROR makes every single-name request fail in a chosen way.
    switch ($(if ($Names.Count -eq 1) { $env:RDA_TEST_METRIC_SINGLE_ERROR } else { '' }))
    {
        'BadRequest' { throw "Operation returned an invalid status code 'BadRequest'" }
        'ServiceUnavailable' { throw "Operation returned an invalid status code 'ServiceUnavailable'" }
        'Throttled' { throw "Operation returned an invalid status code 'TooManyRequests'" }
        # A 404 as Get-AzMetric reports it, with the status phrase only in the message.
        'NotFound' { throw "Operation returned an invalid status code 'NotFound'" }
        # A 404 that carries the status code but names no status in its message.
        'Status404' { throw (New-TestStatusHttpException -Message 'The resource was not found.' -Status NotFound) }
        # A 404 whose message also holds text the loose throttle match would meet ('429').
        'NotFoundWith429Text' { throw "Operation returned an invalid status code 'NotFound' for request 4291" }
        # A 5xx that quotes a 404, and a 5xx that wraps one: the status code decides, so both keep their retries.
        'Status503WithNotFoundText' { throw (New-TestStatusHttpException -Message "upstream: Operation returned an invalid status code 'NotFound'" -Status ServiceUnavailable) }
        'Status500Wrapping404' { throw (New-TestStatusHttpException -Message 'The server failed.' -Status InternalServerError -Inner (New-TestStatusHttpException -Message 'gone' -Status NotFound)) }
    }

    $Omitted = @($env:RDA_TEST_METRIC_OMIT -split ';' | Where-Object { $_ })
    # RDA_TEST_METRIC_POINTS names a JSON file that maps 'resource name|metric name'
    # to the points to return; a field a point does not list is null, and a field
    # named in its 'Omit' is left off the point.
    $GivenPoints = if ($env:RDA_TEST_METRIC_POINTS) { Get-Content -LiteralPath $env:RDA_TEST_METRIC_POINTS -Raw | ConvertFrom-Json -AsHashtable } else { @{} }
    foreach ($Name in $Names)
    {
        # A name listed in RDA_TEST_METRIC_OMIT is left out of multi-name responses only.
        if ($Names.Count -gt 1 -and $Omitted -contains $Name) { continue }

        $GivenKey = ($ResourceId -split '/')[-1] + '|' + $Name
        if ($GivenPoints.ContainsKey($GivenKey))
        {
            $Data = [System.Collections.Generic.List[object]]::new()
            $Minute = 0
            foreach ($Fields in @($GivenPoints[$GivenKey]))
            {
                $Point = [ordered]@{ TimeStamp = $StartTime.AddMinutes($Minute++) }
                foreach ($Field in 'Average', 'Minimum', 'Maximum', 'Total', 'Count')
                {
                    if (@($Fields['Omit']) -notcontains $Field) { $Point[$Field] = $Fields[$Field] }
                }
                $Data.Add([PSCustomObject]$Point)
            }
            [PSCustomObject]@{
                Id   = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name
                Name = [PSCustomObject]@{ Value = $Name; LocalizedValue = $Name }
                Data = $Data
            }
            continue
        }

        $Seed = 0
        foreach ($Char in ($ResourceId + '|' + $Name).ToCharArray()) { $Seed = ($Seed * 31 + [int]$Char) % 100003 }
        $Points = for ($P = 0; $P -lt 30; $P++)
        {
            $Value = if ($P % 7 -eq 3) { $null } else { [double](($Seed + $P * 37) % 1000) / 10 }
            [PSCustomObject]@{
                TimeStamp = $StartTime.AddHours($P)
                Average   = $Value
                Minimum   = if ($null -ne $Value) { $Value - 0.5 } else { $null }
                Maximum   = if ($null -ne $Value) { $Value + 0.5 } else { $null }
                Total     = if ($null -ne $Value) { $Value * 3 } else { $null }
                Count     = if ($null -ne $Value) { [double](($Seed + $P) % 50) } else { $null }
            }
        }
        [PSCustomObject]@{
            Id   = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name
            Name = [PSCustomObject]@{ Value = $Name; LocalizedValue = $Name }
            Data = $Points
        }
    }
}
Export-ModuleMember -Function Get-AzMetric
'@)

    $script:OriginalModulePath = $env:PSModulePath
    $script:OriginalDebugLogFile = $Global:DebugLogFile
    $env:PSModulePath = $script:ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath

    function New-TestResource
    {
        param([string]$Type, [string]$Provider, [string]$Name, [string]$Kind = '', [string]$ManagedBy = '', [string]$SubscriptionId = $script:SubscriptionId)

        return [PSCustomObject]@{
            TYPE           = $Type
            Id             = '/subscriptions/{0}/resourceGroups/rg-metrics-test/providers/{1}/{2}' -f $SubscriptionId, $Provider, $Name
            subscriptionId = $SubscriptionId
            ResourceGroup  = 'rg-metrics-test'
            Name           = $Name
            Location       = 'westeurope'
            kind           = $Kind
            ManagedBy      = $ManagedBy
        }
    }

    function New-TestDisk
    {
        param([string]$Name, [string]$SubscriptionId = $script:SubscriptionId)

        return New-TestResource -Type 'microsoft.compute/disks' -Provider 'Microsoft.Compute/disks' -Name $Name -SubscriptionId $SubscriptionId -ManagedBy ('/subscriptions/{0}/resourceGroups/rg-metrics-test/providers/Microsoft.Compute/virtualMachines/vm-owner' -f $SubscriptionId)
    }

    # Runs Metrics.ps1 against the stand-in module and returns the calls it made,
    # the records it wrote (per Metrics_*.json file and in total) and its
    # diagnostics lines.
    function Invoke-MetricsRun
    {
        param([object[]]$Resources, [string]$RunName, [string]$Invalid = '', [string]$Omit = '', [string]$MultiError = '', [string]$SingleError = '', [int]$SingleDelayMs = 0, [hashtable]$Points = @{}, [object[]]$Subscriptions = $script:Subscriptions, [string]$ServerErrorFor = '', [int]$CallTimeout = 120, [int]$ProgressSeconds = -1)

        $RunDir = Join-Path $TestDrive $RunName
        $CallDir = Join-Path $RunDir 'calls'
        New-Item -ItemType Directory -Path $CallDir -Force | Out-Null
        $PointsFile = ''
        if ($Points.Count -gt 0)
        {
            $PointsFile = Join-Path $RunDir 'points.json'
            $Points | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $PointsFile -Encoding utf8
        }

        $env:RDA_TEST_METRIC_CALL_DIR = $CallDir
        $env:RDA_TEST_METRIC_INVALID = $Invalid
        $env:RDA_TEST_METRIC_OMIT = $Omit
        $env:RDA_TEST_METRIC_MULTI_ERROR = $MultiError
        $env:RDA_TEST_METRIC_SINGLE_ERROR = $SingleError
        $env:RDA_TEST_METRIC_SERVER_ERROR_FOR = $ServerErrorFor
        $env:RDA_TEST_SINGLE_DELAY_MS = $(if ($SingleDelayMs -gt 0) { [string]$SingleDelayMs } else { '' })
        $env:RDA_TEST_METRIC_POINTS = $PointsFile
        $Global:DebugLogFile = Join-Path $RunDir 'debug.log'

        $Output = @()
        try
        {
            # Only when a test asks for it, so the other tests run the same on a script without it.
            $Extra = @{}
            if ($ProgressSeconds -ge 0) { $Extra['MetricsProgressSeconds'] = $ProgressSeconds }
            $Output = @(& $script:MetricsScript -Subscriptions $Subscriptions -Resources $Resources -Task 'Processing' -ConcurrencyLimit 16 -FilePath (Join-Path $RunDir 'Metrics_test') -Obfuscate $false -MetricsCallTimeoutSeconds $CallTimeout @Extra *>&1)
        }
        finally
        {
            $Global:DebugLogFile = $script:OriginalDebugLogFile
        }

        $Files = @(Get-ChildItem -LiteralPath $RunDir -Filter 'Metrics_test_*.json' |
                Sort-Object { [int]($_.BaseName -replace '^.*_', '') } |
                ForEach-Object { [PSCustomObject]@{ Name = $_.Name; Records = @((Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).Metrics) } })

        return [PSCustomObject]@{
            Calls      = @(Get-ChildItem -LiteralPath $CallDir -Filter '*.json' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json })
            Files      = $Files
            Records    = @($Files | ForEach-Object { $_.Records })
            DebugLines = @(if (Test-Path -LiteralPath (Join-Path $RunDir 'debug.log')) { Get-Content -LiteralPath (Join-Path $RunDir 'debug.log') })
            Output     = @($Output | ForEach-Object { [string]$_ })
            # The console lines, without the tag Write-Log puts before a line (the start of the subscription id).
            Console    = @($Output | ForEach-Object { ([string]$_) -replace '^\[[^\]]*\] ', '' })
        }
    }

    # Maps 'ID|Metric' to the record's fields as canonical JSON (sorted names).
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
}

AfterAll {
    $env:PSModulePath = $script:OriginalModulePath
    $Global:DebugLogFile = $script:OriginalDebugLogFile
    Remove-Item -Path 'Env:RDA_TEST_METRIC_CALL_DIR', 'Env:RDA_TEST_METRIC_INVALID', 'Env:RDA_TEST_METRIC_OMIT', 'Env:RDA_TEST_METRIC_MULTI_ERROR', 'Env:RDA_TEST_METRIC_SINGLE_ERROR', 'Env:RDA_TEST_METRIC_SERVER_ERROR_FOR', 'Env:RDA_TEST_SINGLE_DELAY_MS', 'Env:RDA_TEST_METRIC_POINTS' -ErrorAction SilentlyContinue
}

Describe 'Metrics.ps1 Azure Monitor requests per resource' {

    It 'requests the four metrics of one attached disk in a single call' {
        $Run = Invoke-MetricsRun -Resources @(New-TestDisk -Name 'disk-01') -RunName 'disk-single'

        $Run.Calls.Count | Should -Be 1
        @($Run.Calls[0].MetricName | Sort-Object) | Should -Be @($script:DiskMetricNames | Sort-Object)
        $Run.Calls[0].AggregationType | Should -Be 'Maximum'
        $Run.Records.Count | Should -Be 4
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }

    It 'keeps the VM Maximum and Minimum metrics as two calls' {
        $Vm = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-01'
        $Run = Invoke-MetricsRun -Resources @($Vm) -RunName 'vm-single'

        $Run.Calls.Count | Should -Be 2
        $Maximum = @($Run.Calls | Where-Object { $_.AggregationType -eq 'Maximum' })
        $Minimum = @($Run.Calls | Where-Object { $_.AggregationType -eq 'Minimum' })
        $Maximum.Count | Should -Be 1
        $Minimum.Count | Should -Be 1
        @($Maximum[0].MetricName) | Should -Be @('Percentage CPU')
        @($Minimum[0].MetricName) | Should -Be @('Available Memory Bytes')
        $Run.Records.Count | Should -Be 2
    }

    It 'does not retry a one-definition request that Azure rejects with BadRequest' {
        $Vm = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-01'
        $Run = Invoke-MetricsRun -Resources @($Vm) -RunName 'vm-single-badrequest' -Invalid 'vm-01|Percentage CPU'

        # The same name is rejected the same way on every attempt, so it is asked for once.
        @($Run.Calls | Where-Object { @($_.MetricName) -contains 'Percentage CPU' }).Count | Should -Be 1
        @($Run.Calls | Where-Object { @($_.MetricName) -contains 'Available Memory Bytes' }).Count | Should -Be 1
        @($Run.Records | Where-Object { $_.MetricError } | ForEach-Object { $_.Metric }) | Should -Be @('Percentage CPU')
    }

    It 'groups SQL database metrics by time window, time grain and aggregation' {
        $Dtu = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-dtu' -Kind 'v12.0,user'
        $Serverless = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-serverless' -Kind 'v12.0,user,vcore,serverless'
        $Run = Invoke-MetricsRun -Resources @($Dtu, $Serverless) -RunName 'sql'

        # DTU: 8 definitions in 4 calls. vCore serverless: 9 definitions in 5 calls.
        $Run.Records.Count | Should -Be 17
        @($Run.Calls | Where-Object { $_.ResourceId -eq $Dtu.Id }).Count | Should -Be 4
        @($Run.Calls | Where-Object { $_.ResourceId -eq $Serverless.Id }).Count | Should -Be 5

        $DtuDaily = @($Run.Calls | Where-Object { $_.ResourceId -eq $Dtu.Id -and $_.AggregationType -eq 'Maximum' -and $_.TimeGrain -eq '1.00:00:00' })
        $DtuDaily.Count | Should -Be 1
        @($DtuDaily[0].MetricName | Sort-Object) | Should -Be @('dtu_limit', 'storage', 'storage_percent')
    }

    It 'asks a data warehouse (known by <Case>) for its DWU metrics, not for the DTU, storage and log IO ones' -ForEach @(
        @{ Case = 'its kind'; Kind = 'v12.0,user,datawarehouse,gen2'; Tier = '' }
        @{ Case = 'its SKU tier'; Kind = 'v12.0,user'; Tier = 'DataWarehouse' }
    ) {
        $Dw = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-dw' -Kind $Kind
        if ($Tier) { $Dw | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]@{ name = 'DW100c'; tier = $Tier }) }
        $Run = Invoke-MetricsRun -Resources @($Dw) -RunName ('sql-dw-' + ($Case -replace '\W', ''))

        $Asked = @($Run.Calls | ForEach-Object { @($_.MetricName) } | Sort-Object)
        $Asked | Should -Be @('cpu_percent', 'dwu_limit', 'dwu_used', 'physical_data_read_percent')
        @($Run.Records | ForEach-Object { $_.Metric } | Sort-Object) | Should -Be $Asked
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
        # dwu_limit as dtu_limit: the last day, one point a day.
        $Limit = @($Run.Calls | Where-Object { @($_.MetricName) -contains 'dwu_limit' })
        $Limit.Count | Should -Be 1
        $Limit[0].TimeGrain | Should -Be '1.00:00:00'
        $Limit[0].AggregationType | Should -Be 'Maximum'
    }

    It 'keeps the DTU metrics of a database of another tier' {
        $Db = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-standard' -Kind 'v12.0,user'
        $Db | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]@{ name = 'Standard'; tier = 'Standard' })
        $Run = Invoke-MetricsRun -Resources @($Db) -RunName 'sql-standard'

        @($Run.Records | ForEach-Object { $_.Metric } | Sort-Object) | Should -Be @('allocated_data_storage', 'cpu_percent', 'dtu_limit', 'dtu_used', 'log_write_percent', 'physical_data_read_percent', 'storage', 'storage_percent')
    }

    It 'does not ask a Hyperscale database (known by <Case>) for storage_percent' -ForEach @(
        @{ Case = 'its SKU tier'; Sku = @{ tier = 'Hyperscale' }; CurrentSku = $null }
        @{ Case = 'the tier of its current SKU'; Sku = $null; CurrentSku = @{ tier = 'Hyperscale' } }
        @{ Case = 'an SKU name that starts with HS_'; Sku = @{ name = 'HS_Gen5' }; CurrentSku = $null }
        @{ Case = 'the name of its current SKU'; Sku = $null; CurrentSku = @{ name = 'HS_Gen5' } }
        @{ Case = 'its current service objective'; Sku = $null; CurrentSku = $null; Objective = 'HS_Gen5_2' }
    ) {
        $Hs = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-hs' -Kind 'v12.0,user,vcore'
        if ($Sku) { $Hs | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]$Sku) }
        if ($CurrentSku) { $Hs | Add-Member -NotePropertyName properties -NotePropertyValue ([pscustomobject]@{ currentSku = [pscustomobject]$CurrentSku }) }
        if ($Objective) { $Hs | Add-Member -NotePropertyName properties -NotePropertyValue ([pscustomobject]@{ currentServiceObjectiveName = $Objective }) }
        # Azure rejects storage_percent for a Hyperscale database.
        $Run = Invoke-MetricsRun -Resources @($Hs) -RunName ('sql-hs-' + ($Case -replace '\W', '')) -Invalid 'db-hs|storage_percent'

        @($Run.Calls | Where-Object { @($_.MetricName) -contains 'storage_percent' }).Count | Should -Be 0
        $Daily = @($Run.Calls | Where-Object { $_.AggregationType -eq 'Maximum' -and $_.TimeGrain -eq '1.00:00:00' })
        $Daily.Count | Should -Be 1
        @($Daily[0].MetricName | Sort-Object) | Should -Be @('cpu_limit', 'storage')
        @($Run.Records | ForEach-Object { $_.Metric } | Sort-Object) | Should -Be @('allocated_data_storage', 'cpu_limit', 'cpu_percent', 'cpu_used', 'log_write_percent', 'physical_data_read_percent', 'storage')
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }

    It 'still asks a General Purpose vCore database for storage_percent' {
        $Gp = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-gp' -Kind 'v12.0,user,vcore'
        $Gp | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]@{ name = 'GP_Gen5'; tier = 'GeneralPurpose' })
        $Gp | Add-Member -NotePropertyName properties -NotePropertyValue ([pscustomobject]@{ currentSku = [pscustomobject]@{ name = 'GP_Gen5'; tier = 'GeneralPurpose' }; currentServiceObjectiveName = 'GP_Gen5_2'; requestedServiceObjectiveName = 'HS_Gen5_2' })
        $Run = Invoke-MetricsRun -Resources @($Gp) -RunName 'sql-gp'

        $Daily = @($Run.Calls | Where-Object { $_.AggregationType -eq 'Maximum' -and $_.TimeGrain -eq '1.00:00:00' })
        $Daily.Count | Should -Be 1
        @($Daily[0].MetricName | Sort-Object) | Should -Be @('cpu_limit', 'storage', 'storage_percent')
        @($Run.Records | ForEach-Object { $_.Metric } | Sort-Object) | Should -Be @('allocated_data_storage', 'cpu_limit', 'cpu_percent', 'cpu_used', 'log_write_percent', 'physical_data_read_percent', 'storage', 'storage_percent')
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }

    It 'asks a database in an elastic pool whose row has no current SKU for storage_percent, under a caller''s Set-StrictMode' {
        # The row of a database in an elastic pool: an SKU, and properties with no currentSku.
        $Pooled = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-pooled' -Kind 'v12.0,user'
        $Pooled | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]@{ name = 'ElasticPool'; tier = 'Standard' })
        $Pooled | Add-Member -NotePropertyName properties -NotePropertyValue ([pscustomobject]@{ elasticPoolId = '/subscriptions/{0}/resourceGroups/rg-metrics-test/providers/Microsoft.Sql/servers/sql-test/elasticPools/pool-test' -f $script:SubscriptionId })
        $Run = & { Set-StrictMode -Version Latest; Invoke-MetricsRun -Resources @($Pooled) -RunName 'sql-pooled-strict' }

        @($Run.Calls | Where-Object { @($_.MetricName) -contains 'storage_percent' }).Count | Should -Be 1
        @($Run.Records | ForEach-Object { $_.Metric } | Sort-Object) | Should -Be @('allocated_data_storage', 'cpu_percent', 'dtu_limit', 'dtu_used', 'log_write_percent', 'physical_data_read_percent', 'storage', 'storage_percent')
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }

    It 'asks a database whose row has <Case> for storage_percent, under a caller''s Set-StrictMode' -ForEach @(
        @{ Case = 'no SKU and no properties'; Sku = $null }
        @{ Case = 'an SKU with a name and no tier'; Sku = @{ name = 'S0' } }
        @{ Case = 'an SKU with a tier and no name'; Sku = @{ tier = 'Standard' } }
    ) {
        $Db = New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-bare' -Kind 'v12.0,user'
        if ($Sku) { $Db | Add-Member -NotePropertyName sku -NotePropertyValue ([pscustomobject]$Sku) }
        $Run = & { Set-StrictMode -Version Latest; Invoke-MetricsRun -Resources @($Db) -RunName ('sql-bare-strict-' + ($Case -replace '\W', '')) }

        @($Run.Calls | Where-Object { @($_.MetricName) -contains 'storage_percent' }).Count | Should -Be 1
        @($Run.Records | ForEach-Object { $_.Metric } | Sort-Object) | Should -Be @('allocated_data_storage', 'cpu_percent', 'dtu_limit', 'dtu_used', 'log_write_percent', 'physical_data_read_percent', 'storage', 'storage_percent')
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }
}

Describe 'Metrics.ps1 metric grouping key' {

    BeforeAll {
        # With no -Task the script only defines its functions.
        . $script:MetricsScript
        $script:Start = (Get-Date).AddDays(-31)
        $script:End = Get-Date
    }

    It "treats '1:00:00' and '01:00:00' as the same time grain" {
        $Id = '/subscriptions/{0}/resourceGroups/rg-metrics-test/providers/Microsoft.Sql/servers/sql-test/databases/db-01' -f $script:SubscriptionId
        $Defs = @(
            [PSCustomObject]@{ MetricName = 'm1'; Id = $Id; StartTime = $script:Start; EndTime = $script:End; Interval = '1:00:00'; Aggregation = 'Maximum' },
            [PSCustomObject]@{ MetricName = 'm2'; Id = $Id; StartTime = $script:Start; EndTime = $script:End; Interval = '01:00:00'; Aggregation = 'Maximum' },
            [PSCustomObject]@{ MetricName = 'm3'; Id = $Id; StartTime = $script:Start; EndTime = $script:End; Interval = '01:00:00'; Aggregation = 'Average' },
            [PSCustomObject]@{ MetricName = 'm4'; Id = $Id; StartTime = $script:End.AddDays(-1); EndTime = $script:End; Interval = '1:00:00'; Aggregation = 'Maximum' },
            [PSCustomObject]@{ MetricName = 'm5'; Id = $Id; StartTime = $script:Start; EndTime = $script:End; Interval = '1.00:00:00'; Aggregation = 'Maximum' }
        )

        $Groups = Group-MetricDefinition -MetricDefs $Defs

        $Groups.Count | Should -Be 4
        @($Groups[0] | ForEach-Object { $_.MetricName }) | Should -Be @('m1', 'm2')
        @($Groups[1] | ForEach-Object { $_.MetricName }) | Should -Be @('m3')
        @($Groups[2] | ForEach-Object { $_.MetricName }) | Should -Be @('m4')
        @($Groups[3] | ForEach-Object { $_.MetricName }) | Should -Be @('m5')
    }

    It 'puts at most 20 metric names in one group' {
        $Id = '/subscriptions/{0}/resourceGroups/rg-metrics-test/providers/Microsoft.Compute/disks/disk-many' -f $script:SubscriptionId
        $Defs = @(1..45 | ForEach-Object {
                [PSCustomObject]@{ MetricName = ('m{0:d2}' -f $_); Id = $Id; StartTime = $script:Start; EndTime = $script:End; Interval = '1:00:00'; Aggregation = 'Maximum' }
            })

        $Groups = Group-MetricDefinition -MetricDefs $Defs

        $Groups.Count | Should -Be 3
        @($Groups | ForEach-Object { @($_).Count }) | Should -Be @(20, 20, 5)
        @($Groups | ForEach-Object { $_ } | ForEach-Object { $_.MetricName }) | Should -Be @($Defs | ForEach-Object { $_.MetricName })
    }

    It 'keeps definitions that share a metric name in one group when splitting at 20 names' {
        $Id = '/subscriptions/{0}/resourceGroups/rg-metrics-test/providers/Microsoft.Compute/disks/disk-dup' -f $script:SubscriptionId
        # 21 distinct names; 'm01' is defined twice, the second time after the 20th name.
        $Names = @(1..21 | ForEach-Object { 'm{0:d2}' -f $_ }) + @('m01')
        $Defs = @($Names | ForEach-Object {
                [PSCustomObject]@{ MetricName = $_; Id = $Id; StartTime = $script:Start; EndTime = $script:End; Interval = '1:00:00'; Aggregation = 'Maximum' }
            })

        $Groups = Group-MetricDefinition -MetricDefs $Defs

        $Groups.Count | Should -Be 2
        @($Groups[0] | ForEach-Object { $_.MetricName } | Select-Object -Unique).Count | Should -Be 20
        @($Groups[0] | Where-Object { $_.MetricName -eq 'm01' }).Count | Should -Be 2
        @($Groups[1] | ForEach-Object { $_.MetricName }) | Should -Be @('m21')
    }

    It 'never groups definitions of different resources' {
        $Defs = @('disk-a', 'disk-b') | ForEach-Object {
            [PSCustomObject]@{ MetricName = 'm1'; Id = ('/subscriptions/{0}/resourceGroups/rg-metrics-test/providers/Microsoft.Compute/disks/{1}' -f $script:SubscriptionId, $_); StartTime = $script:Start; EndTime = $script:End; Interval = '1:00:00'; Aggregation = 'Maximum' }
        }

        $Groups = Group-MetricDefinition -MetricDefs $Defs

        $Groups.Count | Should -Be 2
    }
}

Describe 'Metrics.ps1 result records' {

    It 'writes the same records as one call per metric for a mixed fixture' {
        $Resources = @(
            (New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-01'),
            (New-TestDisk -Name 'disk-01'),
            (New-TestDisk -Name 'disk-02'),
            (New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-dtu' -Kind 'v12.0,user'),
            (New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name 'db-vcore' -Kind 'v12.0,user,vcore'),
            (New-TestResource -Type 'microsoft.web/sites' -Provider 'Microsoft.Web/sites' -Name 'func-01' -Kind 'functionapp,linux'),
            (New-TestResource -Type 'microsoft.dbforpostgresql/servers' -Provider 'Microsoft.DBforPostgreSQL/servers' -Name 'pg-01'),
            (New-TestResource -Type 'microsoft.compute/virtualmachinescalesets' -Provider 'Microsoft.Compute/virtualMachineScaleSets' -Name 'vmss-01'),
            (New-TestResource -Type 'microsoft.documentdb/databaseaccounts' -Provider 'Microsoft.DocumentDB/databaseAccounts' -Name 'cosmos-01'),
            (New-TestResource -Type 'microsoft.containerregistry/registries' -Provider 'Microsoft.ContainerRegistry/registries' -Name 'acr01')
        )

        $Grouped = Invoke-MetricsRun -Resources $Resources -RunName 'mixed-grouped'
        # Rejecting every multi-name request makes each metric come from a call of its own.
        $Single = Invoke-MetricsRun -Resources $Resources -RunName 'mixed-single' -MultiError 'BadRequest'

        # 2 VM + 8 disk + 8 DTU + 8 vCore + 2 function + 3 PostgreSQL + 2 scale set + 4 Cosmos DB + 1 registry
        $Grouped.Records.Count | Should -Be 38
        $Single.Records.Count | Should -Be 38
        @($Grouped.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
        @($Single.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
        @($Single.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 38
        # The stand-in returns 30 points per metric, so every record carries data.
        @($Grouped.Records | Where-Object { $_.MetricTotalCount -ne 30 }).Count | Should -Be 0

        $GroupedMap = ConvertTo-RecordMap -Records $Grouped.Records
        $SingleMap = ConvertTo-RecordMap -Records $Single.Records
        @($GroupedMap.Keys | Sort-Object) | Should -Be @($SingleMap.Keys | Sort-Object)
        foreach ($Key in $SingleMap.Keys)
        {
            $GroupedMap[$Key] | Should -Be $SingleMap[$Key] -Because "record $Key must not depend on how it was requested"
        }
    }

    It 'reads each data point''s Count for a Count-aggregated metric, not the number of data points' {
        # Cosmos DB 'TotalRequests' is the only 'Count' definition, so its group holds
        # it alone. Measure 'Largest' over the per-point counts 3, null, 7, 0 and a
        # point without a Count property, which reads as no value rather than as 1.
        $Cosmos = New-TestResource -Type 'microsoft.documentdb/databaseaccounts' -Provider 'Microsoft.DocumentDB/databaseAccounts' -Name 'cosmos-count' -Kind 'GlobalDocumentDB'
        $Points = @{ 'cosmos-count|TotalRequests' = @(@{ Count = 3 }, @{ Count = $null }, @{ Omit = 'Count' }, @{ Count = 7 }, @{ Count = 0 }) }
        $Run = Invoke-MetricsRun -Resources @($Cosmos) -RunName 'cosmos-count' -Points $Points

        $CountCalls = @($Run.Calls | Where-Object { $_.AggregationType -eq 'Count' })
        $CountCalls.Count | Should -Be 1
        @($CountCalls[0].MetricName) | Should -Be @('TotalRequests')
        $Run.Records.Count | Should -Be 4
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0

        $Record = @($Run.Records | Where-Object { $_.Metric -eq 'TotalRequests' })
        $Record.Count | Should -Be 1
        $Record[0].MetricValue | Should -Be 7
        $Record[0].MetricCount | Should -Be 3
        $Record[0].MetricTotalCount | Should -Be 5
        $Record[0].MetricPercentile | Should -Be 7
    }
}

Describe 'Metrics.ps1 fallback when Azure rejects a grouped request' {

    BeforeAll {
        $script:Disk = New-TestDisk -Name 'disk-bad'
        $script:Clean = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-clean'
        $script:Rejected = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-rejected' -Invalid 'disk-bad|Composite Disk Write Bytes/sec'
    }

    It 'marks only the invalid metric as an error and keeps the other records unchanged' {
        $script:Rejected.Records.Count | Should -Be 4
        $Errors = @($script:Rejected.Records | Where-Object { $_.MetricError })
        $Errors.Count | Should -Be 1
        $Errors[0].Metric | Should -Be 'Composite Disk Write Bytes/sec'
        $Errors[0].MetricValue | Should -Be 0
        $Errors[0].MetricTotalCount | Should -Be 0

        $CleanMap = ConvertTo-RecordMap -Records $script:Clean.Records
        $RejectedMap = ConvertTo-RecordMap -Records $script:Rejected.Records
        foreach ($Name in ($script:DiskMetricNames | Where-Object { $_ -ne 'Composite Disk Write Bytes/sec' }))
        {
            $Key = '{0}|{1}' -f $script:Disk.Id, $Name
            $RejectedMap[$Key] | Should -Be $CleanMap[$Key]
        }

        @($script:Rejected.DebugLines | Where-Object { $_ -match 'Composite Disk Write Bytes/sec' -and $_ -match 'BadRequest' }).Count | Should -BeGreaterThan 0
    }

    It 'does not retry a grouped request rejected with BadRequest and requests each metric on its own' {
        $Single = @($script:Rejected.Calls | Where-Object { @($_.MetricName).Count -eq 1 })
        $Grouped = @($script:Rejected.Calls | Where-Object { @($_.MetricName).Count -eq 4 })
        $Grouped.Count | Should -Be 1
        # A single-metric request that Azure rejects with BadRequest is not retried either:
        # the same name is rejected the same way on every attempt.
        @($Single | Where-Object { $_.MetricName -eq 'Composite Disk Write Bytes/sec' }).Count | Should -Be 1
        @($Single | Where-Object { $_.MetricName -ne 'Composite Disk Write Bytes/sec' }).Count | Should -Be 3
    }

    It 'recognises BadRequest from the status code when the message does not name it' {
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-status400' -MultiError 'Status400'

        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 1
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 4
        $CleanMap = ConvertTo-RecordMap -Records $script:Clean.Records
        $RunMap = ConvertTo-RecordMap -Records $Run.Records
        @($RunMap.Keys | Sort-Object) | Should -Be @($CleanMap.Keys | Sort-Object)
        foreach ($Key in $CleanMap.Keys)
        {
            $RunMap[$Key] | Should -Be $CleanMap[$Key]
        }
    }

    It 'falls back per metric when a grouped BadRequest message holds 429 inside an id' {
        # The 400 names no throttling; '429' is only part of a GUID in its message.
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-status400-429' -MultiError 'Status400With429'

        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 1
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 4
        $CleanMap = ConvertTo-RecordMap -Records $script:Clean.Records
        $RunMap = ConvertTo-RecordMap -Records $Run.Records
        @($RunMap.Keys | Sort-Object) | Should -Be @($CleanMap.Keys | Sort-Object)
        foreach ($Key in $CleanMap.Keys)
        {
            $RunMap[$Key] | Should -Be $CleanMap[$Key]
        }
    }

    It 'recognises a BadRequest wrapped in an exception that reports another status' {
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-wrapped400' -MultiError 'Status500Wrapping400'

        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 1
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 4
        $CleanMap = ConvertTo-RecordMap -Records $script:Clean.Records
        $RunMap = ConvertTo-RecordMap -Records $Run.Records
        @($RunMap.Keys | Sort-Object) | Should -Be @($CleanMap.Keys | Sort-Object)
        foreach ($Key in $CleanMap.Keys)
        {
            $RunMap[$Key] | Should -Be $CleanMap[$Key]
        }
    }

    It 'retries a grouped request when no wrapped exception reports BadRequest' {
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-wrapped503' -MultiError 'Status500Wrapping503'

        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 4
        # Not a BadRequest, so the group's metrics are not requested again one by one.
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 0
        $Run.Records.Count | Should -Be 4
        @($Run.Records | Where-Object { -not $_.MetricError }).Count | Should -Be 0
    }

    It 'retries a grouped request that fails for another reason and does not fall back to one request per metric' {
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-server-error' -MultiError 'ServerError'

        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 4
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 0
        $Run.Records.Count | Should -Be 4
        @($Run.Records | Where-Object { $_.MetricError -and $_.MetricValue -eq 0 -and $_.MetricTotalCount -eq 0 }).Count | Should -Be 4
        @(($script:DiskMetricNames | Sort-Object)) | Should -Be @($Run.Records | ForEach-Object { $_.Metric } | Sort-Object)
        # Each metric carries the group request's outcome and attempts.
        foreach ($Name in $script:DiskMetricNames)
        {
            @($Run.DebugLines | Where-Object { $_ -match ('  Error idx=[0-9]+ .*/{0} interval=.* attempts=4 .*InternalServerError' -f [regex]::Escape($Name)) }).Count | Should -Be 1
        }
        @($Run.DebugLines | Where-Object { $_ -match 'Azure Monitor requests: 1 for 4 metric definition\(s\), of which 0 single-metric fallback request\(s\)' }).Count | Should -Be 1
    }

    It 'writes the reason of a request that kept failing on one debug-log line, without the stack trace Get-AzMetric puts in its message' {
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'failure-text-one-line' -MultiError 'WrappedWithStackTrace'

        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 4
        foreach ($Name in $script:DiskMetricNames)
        {
            @($Run.DebugLines | Where-Object { $_ -match ("  Error idx=[0-9]+ .*/{0} interval=.* attempts=4 [0-9.,]+s Get-AzMetric failed after 4 attempt\(s\): Operation returned an invalid status code 'ServiceUnavailable'$" -f [regex]::Escape($Name)) }).Count | Should -Be 1 -Because ($Run.DebugLines -join "`n")
        }
        @($Run.DebugLines | Where-Object { $_ -match '^\s+at ' -or $_.Contains('Status code:Null') }).Count | Should -Be 0 -Because ($Run.DebugLines -join "`n")
    }

    It 'retries a throttled grouped request and does not fall back to one request per metric' {
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-throttled' -MultiError 'Throttled'

        # Throttled attempts have their own budget: 1 + 6 retries.
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 7
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 0
        $Run.Records.Count | Should -Be 4
        @($Run.Records | Where-Object { -not $_.MetricError }).Count | Should -Be 0
        foreach ($Name in $script:DiskMetricNames)
        {
            @($Run.DebugLines | Where-Object { $_ -match ('  Throttled idx=[0-9]+ .*/{0} interval=.* attempts=7 ' -f [regex]::Escape($Name)) }).Count | Should -Be 1
        }
    }

    It 'counts metric definitions, not calls, in the diagnostics summary outcome line' {
        # One grouped request answered all four definitions.
        @($script:Clean.DebugLines | Where-Object { $_ -match '\[Metrics\] Metric definitions: 4 \| Success: 4 \| Timeout: 0 \| Throttled: 0 \| Error: 0 \| Elapsed: ' }).Count | Should -Be 1
        @($script:Rejected.DebugLines | Where-Object { $_ -match '\[Metrics\] Metric definitions: 4 \| Success: 3 \| Timeout: 0 \| Throttled: 0 \| Error: 1 \| Elapsed: ' }).Count | Should -Be 1
        @($script:Clean.DebugLines + $script:Rejected.DebugLines | Where-Object { $_ -match 'Total calls:' }).Count | Should -Be 0
        # The lists under the outcome line are per metric definition too.
        @($script:Rejected.DebugLines | Where-Object { $_ -match '\[Metrics\] Non-success metric definitions \(where it got stuck\):$' }).Count | Should -Be 1
        @($script:Clean.DebugLines | Where-Object { $_ -match '\[Metrics\] Slowest 5 metric definitions:$' }).Count | Should -Be 1
        @($script:Clean.DebugLines + $script:Rejected.DebugLines | Where-Object { $_ -match 'Non-success calls|Slowest 5 calls' }).Count | Should -Be 0
    }

    It 'reports the number of Azure Monitor requests in the diagnostics summary' {
        @($script:Rejected.DebugLines | Where-Object { $_ -match 'Azure Monitor requests: 5 for 4 metric definition\(s\), of which 4 single-metric fallback request\(s\)' }).Count | Should -Be 1
        @($script:Clean.DebugLines | Where-Object { $_ -match 'Azure Monitor requests: 1 for 4 metric definition\(s\), of which 0 single-metric fallback request\(s\)' }).Count | Should -Be 1
    }

    It 'requests a metric on its own when a successful grouped response leaves it out' {
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'fallback-omitted' -Omit 'Composite Disk Read Bytes/sec'

        $Run.Calls.Count | Should -Be 2
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 })[0].MetricName | Should -Be 'Composite Disk Read Bytes/sec'
        $CleanMap = ConvertTo-RecordMap -Records $script:Clean.Records
        $RunMap = ConvertTo-RecordMap -Records $Run.Records
        @($RunMap.Keys | Sort-Object) | Should -Be @($CleanMap.Keys | Sort-Object)
        foreach ($Key in $CleanMap.Keys)
        {
            $RunMap[$Key] | Should -Be $CleanMap[$Key]
        }
    }

    It 'reports the grouped request time for each metric it answered, also after a fallback request of the group' {
        # The second of the four disk metrics is left out of the grouped answer and its
        # own request takes at least 1.5 s; the third and fourth are recorded after it.
        $Omitted = 'Composite Disk Write Operations/sec'
        $Run = Invoke-MetricsRun -Resources @($script:Disk) -RunName 'elapsed-omitted' -Omit $Omitted -SingleDelayMs 1500

        # 'Slowest 5 metric definitions' lists every record of this four-metric run with its time.
        $Elapsed = @{}
        foreach ($Name in $script:DiskMetricNames)
        {
            $Pattern = '\] +(?<Seconds>[0-9]+(\.[0-9]+)?)s idx=[0-9]+ .*/{0} interval=' -f [regex]::Escape($Name)
            foreach ($Line in $Run.DebugLines)
            {
                if ($Line -match $Pattern) { $Elapsed[$Name] = [double]::Parse($Matches['Seconds'], [cultureinfo]::InvariantCulture) }
            }
        }
        $Elapsed.Count | Should -Be 4

        $Answered = @($script:DiskMetricNames | Where-Object { $_ -ne $Omitted } | ForEach-Object { $Elapsed[$_] })
        @($Answered | Select-Object -Unique).Count | Should -Be 1 -Because 'metrics answered by one request report that request''s time'
        $Elapsed[$Omitted] | Should -BeGreaterOrEqual ($Answered[0] + 1.49) -Because 'a fallback metric reports the group request plus its own request'
    }
}

Describe 'Metrics.ps1 with no metric definitions' {

    It 'makes no Get-AzMetric call and writes no Metrics file when no resource has metrics' {
        # A storage account has no metric definitions in Metrics.ps1.
        $Storage = New-TestResource -Type 'microsoft.storage/storageaccounts' -Provider 'Microsoft.Storage/storageAccounts' -Name 'st01'
        $Run = Invoke-MetricsRun -Resources @($Storage) -RunName 'no-definitions'

        $Run.Calls.Count | Should -Be 0
        $Run.Files.Count | Should -Be 0
        @($Run.DebugLines | Where-Object { $_ -match 'Starting metrics collection: 0 metric definition\(s\)' }).Count | Should -Be 1
        @($Run.DebugLines | Where-Object { $_ -match 'Azure Monitor requests: 0 for 0 metric definition\(s\), of which 0 single-metric fallback request\(s\)' }).Count | Should -Be 1
    }
}

Describe 'Metrics.ps1 batches' {

    It "never splits one call's metrics across Metrics_*.json files and writes no more files than before" {
        # 125 disks x 4 metrics = 500 definitions: two 250-definition batches when
        # definitions are batched one at a time, which splits disk 63 across them.
        $Disks = @(1..125 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'batches'

        $Run.Records.Count | Should -Be 500
        $Run.Files.Count | Should -Be 2
        # Every batch but the last holds at least 250 definitions and less than one group more.
        for ($F = 0; $F -lt $Run.Files.Count - 1; $F++)
        {
            $Run.Files[$F].Records.Count | Should -BeGreaterOrEqual 250
            $Run.Files[$F].Records.Count | Should -BeLessThan 254
        }

        $FilesPerResource = @{}
        foreach ($File in $Run.Files)
        {
            foreach ($Record in $File.Records)
            {
                if (-not $FilesPerResource.ContainsKey($Record.ID)) { $FilesPerResource[$Record.ID] = [System.Collections.Generic.HashSet[string]]::new() }
                [void]$FilesPerResource[$Record.ID].Add($File.Name)
            }
        }
        $FilesPerResource.Count | Should -Be 125
        @($FilesPerResource.Keys | Where-Object { $FilesPerResource[$_].Count -ne 1 }) | Should -BeNullOrEmpty
        $Run.Calls.Count | Should -Be 125
        @($Run.DebugLines | Where-Object { $_ -match 'Metrics: \d+ of \d+ metric definition' }).Count | Should -Be 0 -Because 'the phase ended before 300 s had passed'
    }

    It 'says how far the phase is at the end of each batch but the last, on the console and in the debug log' {
        # 130 disks x 4 metrics = 520 definitions: batches of 252, 252 and 16.
        $Disks = @(1..130 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'progress-lines' -ProgressSeconds 0

        $Lines = @($Run.DebugLines | Where-Object { $_ -match 'Metrics: \d+ of \d+ metric definition' })
        $Lines.Count | Should -Be 2 -Because ($Run.DebugLines -join "`n")
        $Lines[0] | Should -Match 'Metrics: 252 of 520 metric definition\(s\) done \(48%\), 0 failed so far; \d+:\d\d:\d\d elapsed\.$'
        $Lines[1] | Should -Match 'Metrics: 504 of 520 metric definition\(s\) done \(96%\), 0 failed so far; \d+:\d\d:\d\d elapsed\.$'
        @($Run.Output | Where-Object { $_ -match 'Metrics: (252|504) of 520 metric definition\(s\) done' }).Count | Should -Be 2 -Because ($Run.Output -join "`n")
    }

    It 'counts the definitions that failed so far in the progress line' {
        # 64 disks: a batch of 252 definitions, then one of 4. Every grouped request is
        # rejected and so is every request for one metric, so all 252 failed.
        $Disks = @(1..64 | ForEach-Object { New-TestDisk -Name ('disk-{0:d3}' -f $_) })
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'progress-failed' -MultiError 'BadRequest' -SingleError 'BadRequest' -ProgressSeconds 0

        $Lines = @($Run.DebugLines | Where-Object { $_ -match 'Metrics: \d+ of \d+ metric definition' })
        $Lines.Count | Should -Be 1 -Because ($Run.DebugLines -join "`n")
        $Lines[0] | Should -Match 'Metrics: 252 of 256 metric definition\(s\) done \(98%\), 252 failed so far; '
    }
}

Describe 'Metrics.ps1 subscriptions whose grouped request still fails after its retries' {
    BeforeAll {
        $script:IncompleteDisk = New-TestDisk -Name 'disk-incomplete'
        $script:OriginalDefaultPath = $Global:DefaultPath
    }
    BeforeEach {
        $Global:MetricsFailedSubs = @()
        $Global:DefaultPath = (Join-Path $TestDrive 'ResourcesReport_incomplete') + '/'
    }
    AfterAll {
        $Global:DefaultPath = $script:OriginalDefaultPath
        Remove-Variable -Name MetricsFailedSubs -Scope Global -ErrorAction SilentlyContinue
    }

    It 'records the subscription as metrics incomplete when the grouped request fails with <MultiError> on every attempt' -ForEach @(@{ MultiError = 'Throttled'; Reason = 'throttling' }, @{ MultiError = 'ServerError'; Reason = 'server error' }) {
        $Run = Invoke-MetricsRun -Resources @($script:IncompleteDisk) -RunName ('incomplete-' + $MultiError) -MultiError $MultiError

        $Entries = @($Global:MetricsFailedSubs)
        $Entries.Count | Should -Be 1
        $Entries[0].Name | Should -Be 'test-subscription'
        $Entries[0].Id | Should -Be $script:SubscriptionId
        $Entries[0].Complete | Should -BeOfType [bool]
        $Entries[0].Complete | Should -BeFalse
        $Entries[0].ReportFolder | Should -Be 'ResourcesReport_incomplete'
        $Entries[0].Message | Should -Be ('Azure Monitor requests for 1 resource(s) still failed after their retries ({0}); their metrics are recorded as errors.' -f $Reason)
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1

        # The grouped request is kept: no request for one metric is made.
        @($Run.Calls | Where-Object { @($_.MetricName).Count -ne 4 }).Count | Should -Be 0
        $Run.Records.Count | Should -Be 4
        foreach ($Record in $Run.Records)
        {
            $Record.MetricError | Should -BeTrue
            $Record.MetricValue | Should -Be 0
            $Record.MetricPercentile | Should -Be 0
            $Record.MetricCount | Should -Be 0
            $Record.MetricTotalCount | Should -Be 0
        }
        @($Run.DebugLines | Where-Object { $_ -like '*Metrics incomplete for 1 subscription(s): Azure Monitor requests for 1 resource(s) still failed after their retries*' }).Count | Should -Be 1
    }

    It 'does not record it when Azure rejects the grouped request with BadRequest and each metric succeeds on its own' {
        $Run = Invoke-MetricsRun -Resources @($script:IncompleteDisk) -RunName 'incomplete-badrequest' -MultiError 'BadRequest'

        @($Global:MetricsFailedSubs).Count | Should -Be 0
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }

    It 'does not record a subscription whose requests succeed' {
        $null = Invoke-MetricsRun -Resources @($script:IncompleteDisk) -RunName 'incomplete-clean'

        @($Global:MetricsFailedSubs).Count | Should -Be 0
    }

    It 'counts in each subscription''s entry only the failed resources of that subscription' {
        $Subs = @($script:Subscriptions) + @([PSCustomObject]@{ id = 'sub-b'; Name = 'second-subscription' })
        $Disks = @(
            New-TestDisk -Name 'disk-a1'
            New-TestDisk -Name 'disk-a2'
            New-TestDisk -Name 'disk-b1' -SubscriptionId 'sub-b'
        )
        $Run = Invoke-MetricsRun -Resources $Disks -RunName 'incomplete-two-subs' -MultiError 'ServerError' -Subscriptions $Subs

        $Entries = @($Global:MetricsFailedSubs)
        $Entries.Count | Should -Be 2
        $First = @($Entries | Where-Object { $_.Id -eq $script:SubscriptionId })
        $Second = @($Entries | Where-Object { $_.Id -eq 'sub-b' })
        $First.Count | Should -Be 1
        $Second.Count | Should -Be 1
        $First[0].Name | Should -Be 'test-subscription'
        $Second[0].Name | Should -Be 'second-subscription'
        $First[0].Message | Should -Be 'Azure Monitor requests for 2 resource(s) still failed after their retries (server error); their metrics are recorded as errors.'
        $Second[0].Message | Should -Be 'Azure Monitor requests for 1 resource(s) still failed after their retries (server error); their metrics are recorded as errors.'
        # The phase line covers the whole run.
        @($Run.DebugLines | Where-Object { $_ -like '*Metrics incomplete for 2 subscription(s): Azure Monitor requests for 3 resource(s) still failed after their retries*' }).Count | Should -Be 1
    }
}

Describe 'Metrics.ps1 subscriptions whose single-metric request still fails after its retries' {
    BeforeAll {
        $script:IncompleteVm = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-incomplete'
        $script:IncompleteDisk = New-TestDisk -Name 'disk-incomplete'
        $script:OriginalDefaultPath = $Global:DefaultPath
    }
    BeforeEach {
        $Global:MetricsFailedSubs = @()
        $Global:DefaultPath = (Join-Path $TestDrive 'ResourcesReport_single') + '/'
    }
    AfterAll {
        $Global:DefaultPath = $script:OriginalDefaultPath
        Remove-Variable -Name MetricsFailedSubs -Scope Global -ErrorAction SilentlyContinue
    }

    It 'records the subscription as metrics incomplete when a single-metric request fails with <SingleError> on every attempt' -ForEach @(@{ SingleError = 'Throttled'; Reason = 'throttling' }, @{ SingleError = 'ServiceUnavailable'; Reason = 'server error' }) {
        # The VM's two metrics are requested one at a time, each with its own request.
        $Run = Invoke-MetricsRun -Resources @($script:IncompleteVm) -RunName ('single-' + $SingleError) -SingleError $SingleError

        $Entries = @($Global:MetricsFailedSubs)
        $Entries.Count | Should -Be 1
        $Entries[0].Name | Should -Be 'test-subscription'
        $Entries[0].Id | Should -Be $script:SubscriptionId
        $Entries[0].Complete | Should -BeOfType [bool]
        $Entries[0].Complete | Should -BeFalse
        $Entries[0].ReportFolder | Should -Be 'ResourcesReport_single'
        $Entries[0].Message | Should -Be ('Azure Monitor requests for 1 resource(s) still failed after their retries ({0}); their metrics are recorded as errors.' -f $Reason)
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1

        # Each request keeps its retries: 4 attempts for each of the 2 metrics, or 7
        # when throttled (its own budget).
        $Run.Calls.Count | Should -Be $(if ($SingleError -eq 'Throttled') { 14 } else { 8 })
        $Run.Records.Count | Should -Be 2
        @($Run.Records | Where-Object { -not $_.MetricError }).Count | Should -Be 0
    }

    It 'records it when a request for one metric, after Azure rejected the grouped request, fails with ServiceUnavailable on every attempt' {
        # The four requests of the group run one after another, each with its retries.
        $Run = Invoke-MetricsRun -Resources @($script:IncompleteDisk) -RunName 'fallback-single-unavailable' -MultiError 'BadRequest' -SingleError 'ServiceUnavailable'

        $Entries = @($Global:MetricsFailedSubs)
        $Entries.Count | Should -Be 1
        $Entries[0].Id | Should -Be $script:SubscriptionId
        $Entries[0].Complete | Should -BeFalse
        $Entries[0].Message | Should -Be 'Azure Monitor requests for 1 resource(s) still failed after their retries (server error); their metrics are recorded as errors.'

        # One rejected grouped request, then 4 attempts for each of the 4 metrics.
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 4 }).Count | Should -Be 1
        @($Run.Calls | Where-Object { @($_.MetricName).Count -eq 1 }).Count | Should -Be 16
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 4
    }

    It 'does not record it when a single-metric request fails with BadRequest on every attempt' {
        $Run = Invoke-MetricsRun -Resources @($script:IncompleteVm) -RunName 'single-badrequest' -SingleError 'BadRequest'

        @($Global:MetricsFailedSubs).Count | Should -Be 0
        # A BadRequest is not retried: 1 attempt for each of the 2 metrics.
        $Run.Calls.Count | Should -Be 2
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 2
    }

    It 'does not record it when the request for a metric Azure rejects fails with BadRequest' {
        $Run = Invoke-MetricsRun -Resources @($script:IncompleteDisk) -RunName 'fallback-single-badrequest' -Invalid 'disk-incomplete|Composite Disk Write Bytes/sec'

        @($Global:MetricsFailedSubs).Count | Should -Be 0
        $Errors = @($Run.Records | Where-Object { $_.MetricError })
        $Errors.Count | Should -Be 1
        $Errors[0].Metric | Should -Be 'Composite Disk Write Bytes/sec'
    }
}

Describe 'Metrics.ps1 requests Azure Monitor answers with NotFound (404)' {
    # A 404 cannot turn into data on a retry: the resource is gone (or being deleted) or is not
    # in this subscription. It ends after 1 attempt, not 4 with their backoff (~100 s per
    # request on a live run). Its records are errors, as for any failed request; the resource
    # is gone, not failed, so it does not make the subscription metrics incomplete. A
    # subscription of which two or more resources were asked for and none was found is.
    BeforeAll {
        $script:NotFoundVm = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-notfound'
        $script:NotFoundDisk = New-TestDisk -Name 'disk-notfound'
        $script:OriginalDefaultPath = $Global:DefaultPath
    }
    BeforeEach {
        $Global:MetricsFailedSubs = @()
        $Global:DefaultPath = (Join-Path $TestDrive 'ResourcesReport_notfound') + '/'
    }
    AfterAll {
        $Global:DefaultPath = $script:OriginalDefaultPath
        Remove-Variable -Name MetricsFailedSubs -Scope Global -ErrorAction SilentlyContinue
    }

    It 'makes 1 attempt, not 4, for a single-metric request that fails with <SingleError>' -ForEach @(@{ SingleError = 'NotFound' }, @{ SingleError = 'Status404' }, @{ SingleError = 'NotFoundWith429Text' }) {
        # The VM's two metrics are requested one at a time.
        $Run = Invoke-MetricsRun -Resources @($script:NotFoundVm) -RunName ('notfound-single-' + $SingleError) -SingleError $SingleError

        $Run.Calls.Count | Should -Be 2 -Because 'one attempt for each of the 2 metrics'
        foreach ($Name in 'Percentage CPU', 'Available Memory Bytes')
        {
            @($Run.DebugLines | Where-Object { $_ -match ('  Error idx=[0-9]+ .*/{0} interval=.* attempts=1 .*Get-AzMetric failed after 1 attempt\(s\)' -f [regex]::Escape($Name)) }).Count | Should -Be 1
        }
        @($Run.DebugLines | Where-Object { $_ -match '  Throttled idx=' }).Count | Should -Be 0
    }

    It 'makes 1 attempt for a grouped request that fails with NotFound, with no request per metric' {
        $Run = Invoke-MetricsRun -Resources @($script:NotFoundDisk) -RunName 'notfound-grouped' -MultiError 'NotFound'

        $Run.Calls.Count | Should -Be 1
        @($Run.Calls[0].MetricName).Count | Should -Be 4
        foreach ($Name in $script:DiskMetricNames)
        {
            @($Run.DebugLines | Where-Object { $_ -match ('  Error idx=[0-9]+ .*/{0} interval=.* attempts=1 ' -f [regex]::Escape($Name)) }).Count | Should -Be 1
        }
    }

    It 'does not record the subscription as metrics incomplete for a resource gone since discovery (<Shape>), as it does for a server error' -ForEach @(
        @{ Shape = 'grouped'; Multi = 'NotFound'; Single = '' }
        @{ Shape = 'single'; Multi = ''; Single = 'NotFound' }
        @{ Shape = 'single, HTTP 404'; Multi = ''; Single = 'Status404' }
        # The grouped request is rejected, and each of its metrics, asked for on its own, is not found.
        @{ Shape = 'a metric of a rejected group'; Multi = 'BadRequest'; Single = 'NotFound' }
    ) {
        $Resource = if ($Shape -in 'grouped', 'a metric of a rejected group') { $script:NotFoundDisk } else { $script:NotFoundVm }
        $Run = Invoke-MetricsRun -Resources @($Resource) -RunName ('notfound-gone-' + ($Shape -replace '\W', '')) -MultiError $Multi -SingleError $Single
        @($Global:MetricsFailedSubs).Count | Should -Be 0
        @($Run.DebugLines | Where-Object { $_ -match 'Not found by Azure Monitor \(HTTP 404, not retried\): 1 resource\(s\), most likely deleted or moved after discovery\.' }).Count | Should -Be 1
        @($Run.DebugLines | Where-Object { $_ -match 'Metrics incomplete' }).Count | Should -Be 0 -Because ($Run.DebugLines -join "`n")

        $Global:MetricsFailedSubs = @()
        $null = Invoke-MetricsRun -Resources @($script:NotFoundDisk) -RunName ('notfound-gone-5xx-' + ($Shape -replace '\W', '')) -MultiError 'ServerError'
        @($Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs[0].Complete | Should -BeFalse
    }

    It 'still records the subscription as metrics incomplete when another resource of it failed after its retries' {
        # The gone disk's 404 and another disk's server errors: the entry counts the failed one only.
        $Other = New-TestDisk -Name 'disk-5xx'
        $null = Invoke-MetricsRun -Resources @($script:NotFoundDisk, $Other) -RunName 'notfound-and-5xx' -MultiError 'NotFound' -ServerErrorFor 'disk-5xx'
        @($Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs[0].Message | Should -Match '^Azure Monitor requests for 1 resource\(s\) still failed after their retries '
    }

    # Resources are counted, not requests or metrics: each disk has 4 metrics (in one request,
    # or in 5 requests after a rejected group), each VM 2 metrics in 2 requests.
    It 'records the subscription as metrics incomplete when none of the 2 resources asked for is found (<Shape>)' -ForEach @(
        @{ Shape = 'grouped'; Multi = 'NotFound'; Single = '' }
        @{ Shape = 'single'; Multi = ''; Single = 'NotFound' }
        @{ Shape = 'single, HTTP 404'; Multi = ''; Single = 'Status404' }
        @{ Shape = 'metrics of rejected groups'; Multi = 'BadRequest'; Single = 'NotFound' }
    ) {
        $Resources = if ($Shape -in 'grouped', 'metrics of rejected groups') { @($script:NotFoundDisk, (New-TestDisk -Name 'disk-notfound-2')) }
        else { @($script:NotFoundVm, (New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-notfound-2')) }
        $Run = Invoke-MetricsRun -Resources $Resources -RunName ('notfound-all-' + ($Shape -replace '\W', '')) -MultiError $Multi -SingleError $Single

        $Entries = @($Global:MetricsFailedSubs)
        $Entries.Count | Should -Be 1
        $Entries[0].Id | Should -Be $script:SubscriptionId
        $Entries[0].Name | Should -Be 'test-subscription'
        $Entries[0].Complete | Should -BeFalse
        $Entries[0].ReportFolder | Should -Be 'ResourcesReport_notfound'
        $Entries[0].Message | Should -Be 'Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.'
        @($Run.DebugLines | Where-Object { $_ -like '*Metrics incomplete for 1 subscription(s): Azure Monitor found none of the 2 resources*' }).Count | Should -Be 1
        @($Run.Records | Where-Object { -not $_.MetricError }).Count | Should -Be 0
    }

    It 'does not record it when 1 of the 2 resources asked for is found' {
        # The disk's grouped request is not found; the VM's single-metric requests are answered.
        $Run = Invoke-MetricsRun -Resources @($script:NotFoundDisk, $script:NotFoundVm) -RunName 'notfound-one-of-two' -MultiError 'NotFound'
        @($Global:MetricsFailedSubs).Count | Should -Be 0
        @($Run.Records | Where-Object { $_.MetricError }).Count | Should -Be 4
        @($Run.Records | Where-Object { -not $_.MetricError }).Count | Should -Be 2
    }

    # One line on the console, with the number of resources and no name.
    It 'says once on the console how many resources were not found (<Count>)' -ForEach @(
        @{ Count = 1; Line = '1 resource not found by Azure Monitor (HTTP 404), most likely deleted or moved after discovery; its metrics are recorded as errors.' }
        @{ Count = 2; Line = '2 resources not found by Azure Monitor (HTTP 404), most likely deleted or moved after discovery; their metrics are recorded as errors.' }
    ) {
        # The VM is found, so the disks not found do not make the subscription incomplete.
        $Resources = @($script:NotFoundVm) + @(1..$Count | ForEach-Object { New-TestDisk -Name ('disk-notfound-{0}' -f $_) })
        $Run = Invoke-MetricsRun -Resources $Resources -RunName ('notfound-console-{0}' -f $Count) -MultiError 'NotFound'
        @($Run.Console | Where-Object { $_ -like '*HTTP 404*' }) | Should -Be @($Line)
        @($Global:MetricsFailedSubs).Count | Should -Be 0
    }

    It 'says only that none was found when none of the 2 resources asked for is found' {
        $Run = Invoke-MetricsRun -Resources @($script:NotFoundDisk, (New-TestDisk -Name 'disk-notfound-2')) -RunName 'notfound-console-none' -MultiError 'NotFound'
        @($Run.Console | Where-Object { $_ -like '*HTTP 404*' }) | Should -Be @('Metrics incomplete: Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.')
    }

    It 'does not record it when each resource has a metric that was answered' {
        # A SQL database's metrics take grouped and single-metric requests: only the grouped ones are not found.
        $Dbs = @('db-1', 'db-2' | ForEach-Object { New-TestResource -Type 'microsoft.sql/servers/databases' -Provider 'Microsoft.Sql/servers/sql-test/databases' -Name $_ -Kind 'v12.0,user' })
        $Run = Invoke-MetricsRun -Resources $Dbs -RunName 'notfound-part' -MultiError 'NotFound'
        foreach ($Db in $Dbs)
        {
            @($Run.Records | Where-Object { $_.ID -eq $Db.Id -and $_.MetricError }).Count | Should -BeGreaterThan 0
            @($Run.Records | Where-Object { $_.ID -eq $Db.Id -and -not $_.MetricError }).Count | Should -BeGreaterThan 0
        }
        @($Global:MetricsFailedSubs).Count | Should -Be 0
    }

    It 'records only the subscription none of whose resources is found' {
        # Second subscription: 1 resource asked for. Third: 1 not found, 1 found.
        $Subs = @($script:Subscriptions) + @([PSCustomObject]@{ id = 'sub-b'; Name = 'second-subscription' }, [PSCustomObject]@{ id = 'sub-c'; Name = 'third-subscription' })
        $Resources = @(
            $script:NotFoundDisk
            New-TestDisk -Name 'disk-notfound-2'
            New-TestDisk -Name 'disk-b1' -SubscriptionId 'sub-b'
            New-TestDisk -Name 'disk-c1' -SubscriptionId 'sub-c'
            New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-c1' -SubscriptionId 'sub-c'
        )
        $Run = Invoke-MetricsRun -Resources $Resources -RunName 'notfound-three-subs' -MultiError 'NotFound' -Subscriptions $Subs
        @($Global:MetricsFailedSubs | ForEach-Object { $_.Id }) | Should -Be @($script:SubscriptionId)
        # Its 2 resources have their own line; the other line counts those of the other two.
        @($Run.Console | Where-Object { $_ -like '*HTTP 404*' }) | Should -Be @(
            'Metrics incomplete: Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.'
            '2 resources not found by Azure Monitor (HTTP 404), most likely deleted or moved after discovery; their metrics are recorded as errors.')
    }

    It 'writes the same error records as a request that failed after all its retries (<Shape>)' -ForEach @(
        @{ Shape = 'grouped'; Multi = 'NotFound'; Single = ''; Compare = 'ServerError'; CompareSingle = '' }
        @{ Shape = 'single'; Multi = ''; Single = 'NotFound'; Compare = ''; CompareSingle = 'ServiceUnavailable' }
    ) {
        $Resource = if ($Shape -eq 'grouped') { $script:NotFoundDisk } else { $script:NotFoundVm }
        $NotFound = Invoke-MetricsRun -Resources @($Resource) -RunName ('notfound-records-' + $Shape) -MultiError $Multi -SingleError $Single
        $Retried = Invoke-MetricsRun -Resources @($Resource) -RunName ('notfound-records-retried-' + $Shape) -MultiError $Compare -SingleError $CompareSingle

        $NotFound.Records.Count | Should -BeGreaterThan 0
        foreach ($Record in $NotFound.Records)
        {
            $Record.MetricError | Should -BeTrue
            $Record.MetricValue | Should -Be 0
            $Record.MetricPercentile | Should -Be 0
            $Record.MetricCount | Should -Be 0
            $Record.MetricTotalCount | Should -Be 0
        }
        $Want = ConvertTo-RecordMap -Records $Retried.Records
        $Got = ConvertTo-RecordMap -Records $NotFound.Records
        @($Got.Keys | Sort-Object) | Should -Be @($Want.Keys | Sort-Object)
        foreach ($Key in $Want.Keys) { $Got[$Key] | Should -Be $Want[$Key] -Because $Key }
    }

    It 'says in the log that a 404 resource is being deleted when Resource Graph lists it as <State>' -ForEach @(@{ State = 'Dropping'; Field = 'state' }, @{ State = 'Deleting'; Field = 'provisioningState' }, @{ State = 'Dropping'; Field = 'status' }) {
        $Vm = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-dropping'
        $Vm | Add-Member -NotePropertyName properties -NotePropertyValue ([PSCustomObject]@{ $Field = $State })
        $Run = Invoke-MetricsRun -Resources @($Vm) -RunName ('notfound-deleting-' + $State + '-' + $Field) -SingleError 'NotFound'

        @($Run.DebugLines | Where-Object { $_ -match ("  Error idx=.*vm-dropping/.* attempts=1 .* - not found because the resource is being deleted \(its state is '{0}'\); not retried$" -f $State) }).Count | Should -Be 2
        $Run.Records.Count | Should -Be 2
        @($Run.Records | Where-Object { -not $_.MetricError }).Count | Should -Be 0
        @($Global:MetricsFailedSubs).Count | Should -Be 0 -Because 'a resource not found at metrics time is gone, not failed'
    }

    It 'adds no deleting note for a 404 on a resource that is not being deleted, nor for a 5xx on a deleting one' {
        $Ready = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-ready'
        $Ready | Add-Member -NotePropertyName properties -NotePropertyValue ([PSCustomObject]@{ state = 'Ready' })
        $Run = Invoke-MetricsRun -Resources @($Ready) -RunName 'notfound-ready' -SingleError 'NotFound'
        @($Run.DebugLines | Where-Object { $_ -match 'being deleted' }).Count | Should -Be 0

        $Dropping = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-dropping-5xx'
        $Dropping | Add-Member -NotePropertyName properties -NotePropertyValue ([PSCustomObject]@{ state = 'Dropping' })
        $Run = Invoke-MetricsRun -Resources @($Dropping) -RunName 'notfound-dropping-5xx' -SingleError 'ServiceUnavailable'
        @($Run.DebugLines | Where-Object { $_ -match 'being deleted' }).Count | Should -Be 0
    }

    It 'keeps the retries of a <SingleError> single-metric request' -ForEach @(@{ SingleError = 'Throttled'; Calls = 14 }, @{ SingleError = 'ServiceUnavailable'; Calls = 8 }, @{ SingleError = 'Status503WithNotFoundText'; Calls = 8 }, @{ SingleError = 'Status500Wrapping404'; Calls = 8 }) {
        $Run = Invoke-MetricsRun -Resources @($script:NotFoundVm) -RunName ('notfound-kept-' + $SingleError) -SingleError $SingleError

        $Run.Calls.Count | Should -Be $Calls
    }
}

Describe 'Metrics.ps1 requests that get no answer within their time limit' {
    BeforeAll {
        $script:SlowVm = New-TestResource -Type 'microsoft.compute/virtualmachines' -Provider 'Microsoft.Compute/virtualMachines' -Name 'vm-slow'
    }
    BeforeEach {
        $Global:MetricsFailedSubs = @()
    }
    AfterAll {
        Remove-Variable -Name MetricsFailedSubs -Scope Global -ErrorAction SilentlyContinue
    }

    It 'sends a request that timed out once more, not 3 more times' {
        # The VM's two metrics are requested one at a time; each takes 4 s, past the 2 s limit.
        $Run = Invoke-MetricsRun -Resources @($script:SlowVm) -RunName 'timeout-twice' -SingleDelayMs 4000 -CallTimeout 2

        $Run.Calls.Count | Should -Be 4 -Because 'two attempts for each of the 2 metrics'
        foreach ($Name in 'Percentage CPU', 'Available Memory Bytes')
        {
            @($Run.DebugLines | Where-Object { $_ -match ('  Timeout idx=[0-9]+ .*/{0} interval=.* attempts=2 .*Timed out after 2s' -f [regex]::Escape($Name)) }).Count | Should -Be 1 -Because ($Run.DebugLines -join "`n")
        }
        # Still a failure after its retries: the subscription is metrics incomplete,
        # and its entry says why.
        @($Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs[0].Message | Should -BeExactly 'Azure Monitor requests for 1 resource(s) still failed after their retries (timeout); their metrics are recorded as errors.'
    }
}
