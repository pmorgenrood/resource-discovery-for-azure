# Requires -Modules Pester
# =============================================================================
# MetricsNetworkRecovery.Tests.ps1
#
# How Extension/Metrics.ps1 treats a metric request the network did not carry
# (DNS, a refused or reset connection, an answer cut off), on the per-resource
# path (Get-AzMetric) and on the batch path (-UseBatchMetrics, metrics:getBatch).
#
# WHY THIS TEST EXISTS
# --------------------
# Graph pages and usage pages wait for the network (Wait-RdaNetworkRecovery)
# and send the same call again without counting an attempt. The failure shape:
# a metric request reached during a DNS or VPN drop of a minute that fails on
# its short retry plan, so the subscription has to be collected again. These
# tests prove:
#   - a request that fails that way ends at once, without using its retries;
#   - one wait for the network runs on the main thread, and the same request
#     is sent again and answered, so every record is complete;
#   - when the wait gives up, no further request is sent, the metrics are
#     recorded as failed and the subscription is marked incomplete;
#   - the wait for lost batch requests is given the batch endpoint of a region
#     that answered earlier in the run, and none for a region that never did or
#     once a batch endpoint stayed silent for a whole wait;
#   - a proxy that asks for a sign-in (HTTP 407) is waited for on both paths, as
#     no answer of Azure, whatever its address holds: a user, a host or a port
#     with 429 or a word of throttling in it.
#
# The requests run inside ForEach-Object -Parallel and Start-ThreadJob
# runspaces, which Pester mocks do not reach: Get-AzMetric is a stand-in module
# first on PSModulePath, and the batch endpoint is a local HttpListener, as in
# Tests/MetricsGrouping.Tests.ps1 and Tests/MetricsBatch.Tests.ps1. While the
# file named by RDA_TEST_NET_DOWN exists, the stand-in throws a DNS failure, and
# the batch endpoint is not running, so its port refuses the connection. With
# RDA_TEST_NET_TEXT set, the stand-in throws that text as the HTTP client's error,
# and only once with RDA_TEST_NET_ONCE set, so a wrong retry ends soon. With
# RDA_TEST_NET_THROTTLE set, it throws a 429 of Azure with that Retry-After.
# The proxy of the batch path is a listener on 127.0.0.1 that answers 407. The
# wait runs on the main thread, so it is a Pester mock: "Azure answers again"
# removes the file and starts the endpoint.
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/MetricsNetworkRecovery.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:MetricsScript = Join-Path $script:RepoRoot 'Extension/Metrics.ps1'
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')

    $script:SubscriptionId = '12345678-1234-1234-1234-123456789012'
    $script:Subscriptions = @([PSCustomObject]@{ id = $script:SubscriptionId; Name = 'test-subscription'; tenantId = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee' })

    $script:ModuleRoot = Join-Path $TestDrive 'modules'
    $FakeModuleDir = Join-Path $script:ModuleRoot 'Az.Monitor'
    New-Item -ItemType Directory -Path $FakeModuleDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $FakeModuleDir 'Az.Monitor.psm1') -Encoding utf8 -Value @'
function Get-AzMetric
{
    [CmdletBinding()]
    param([string]$ResourceId, [string[]]$MetricName, [datetime]$StartTime, [datetime]$EndTime, [timespan]$TimeGrain, [string]$AggregationType, $DefaultProfile)
    $Down = Test-Path -LiteralPath $env:RDA_TEST_NET_DOWN
    [ordered]@{ ResourceId = $ResourceId; MetricName = @($MetricName); Down = $Down } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $env:RDA_TEST_METRIC_CALL_DIR ([guid]::NewGuid().ToString() + '.json')) -Encoding utf8
    if ($Down -and $env:RDA_TEST_NET_ONCE) { Remove-Item -LiteralPath $env:RDA_TEST_NET_DOWN }
    if ($Down -and $env:RDA_TEST_NET_THROTTLE)
    {
        $Busy = [System.Exception]::new("Operation returned an invalid status code 'TooManyRequests'")
        $Busy | Add-Member -NotePropertyName Response -NotePropertyValue ([PSCustomObject]@{ StatusCode = [System.Net.HttpStatusCode]::TooManyRequests; Headers = @{ 'Retry-After' = $env:RDA_TEST_NET_THROTTLE } })
        throw $Busy
    }
    if ($Down -and $env:RDA_TEST_NET_TEXT) { throw [System.Net.Http.HttpRequestException]::new($env:RDA_TEST_NET_TEXT) }
    if ($Down) { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
    foreach ($Name in @($MetricName))
    {
        $Data = [System.Collections.Generic.List[object]]::new()
        for ($P = 0; $P -lt 5; $P++) { $Data.Add([PSCustomObject]@{ TimeStamp = $StartTime.AddHours($P); Average = [double]($P + 1); Minimum = [double]$P; Maximum = [double]($P + 2); Total = [double]($P * 3); Count = [double]$P }) }
        [PSCustomObject]@{ Id = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name; Name = [PSCustomObject]@{ Value = $Name; LocalizedValue = $Name }; Data = $Data }
    }
}
Export-ModuleMember -Function Get-AzMetric
'@
    $script:OriginalModulePath = $env:PSModulePath
    $script:OriginalDebugLogFile = $Global:DebugLogFile
    $env:PSModulePath = $script:ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath

    # The batch endpoint: a local HttpListener in a thread job, which writes every
    # request it answers to a file. While the network is down it is not running,
    # so a request to its port is refused, as on a lost connection; "Azure answers
    # again" starts it (Start-RdaTestListener).
    $script:ListenerDir = Join-Path $TestDrive 'listener'
    New-Item -ItemType Directory -Path (Join-Path $script:ListenerDir 'calls') -Force | Out-Null
    $Probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $Probe.Start(); $Global:RdaTestListenerPort = $Probe.LocalEndpoint.Port; $Probe.Stop()
    $Global:RdaTestListenerDir = $script:ListenerDir
    $script:Endpoint = 'http://127.0.0.1:{0}/{{0}}' -f [string]($Global:RdaTestListenerPort)
    $script:DownFile = Join-Path $TestDrive 'network-down'
    $env:RDA_TEST_NET_DOWN = $script:DownFile
    function global:Start-RdaTestListener
    {
        $Global:RdaTestListener = Start-ThreadJob -ArgumentList $Global:RdaTestListenerPort, $Global:RdaTestListenerDir -ScriptBlock {
            param($Port, $ListenerDir)
            $Http = [System.Net.HttpListener]::new()
            $Http.Prefixes.Add(('http://127.0.0.1:{0}/' -f [string]($Port)))
            $Http.Start()
            while ($Http.IsListening)
            {
                $Context = $Http.GetContext()
                $Request = $Context.Request
                if ($Request.Url.AbsolutePath -eq '/stop') { $Context.Response.Close(); $Http.Stop(); break }
                if ($Request.Url.AbsolutePath -eq '/ping') { $Context.Response.Close(); continue }
                $BodyText = [System.IO.StreamReader]::new($Request.InputStream).ReadToEnd()
                Set-Content -LiteralPath (Join-Path $ListenerDir ('calls/{0}.json' -f [string]([guid]::NewGuid()))) -Value ([string]([ordered]@{ Path = $Request.Url.AbsolutePath } | ConvertTo-Json -Compress)) -Encoding utf8
                # HTTP 407 while the file "refuse" is there, as a proxy on the way answers.
                if (Test-Path -LiteralPath (Join-Path $ListenerDir 'refuse')) { $Context.Response.StatusCode = 407; $Context.Response.Close(); continue }
                $Query = [System.Web.HttpUtility]::ParseQueryString($Request.Url.Query)
                $Asked = ([string]$Query['aggregation']).ToLowerInvariant()
                $Names = @(([string]$Query['metricnames']) -split ',' | ForEach-Object { [uri]::UnescapeDataString($_) })
                $Values = foreach ($Id in @(($BodyText | ConvertFrom-Json).resourceids))
                {
                    $Metrics = foreach ($Name in $Names)
                    {
                        $Points = for ($P = 0; $P -lt 5; $P++) { [ordered]@{ timeStamp = '2026-01-01T00:00:00Z'; $Asked = [double]($P + 1) } }
                        @{ name = @{ value = $Name; localizedValue = $Name }; unit = 'Count'; timeseries = @(@{ metadatavalues = @(); data = @($Points) }) }
                    }
                    @{ resourceid = $Id; resourceregion = 'westeurope'; namespace = [string]$Query['metricnamespace']; value = @($Metrics) }
                }
                $Bytes = [System.Text.Encoding]::UTF8.GetBytes((@{ values = @($Values) } | ConvertTo-Json -Depth 12 -Compress))
                $Context.Response.StatusCode = 200
                $Context.Response.ContentType = 'application/json'
                foreach ($Byte in $Bytes) { $Context.Response.OutputStream.WriteByte($Byte) }
                try { $Context.Response.Close() } catch { }
            }
        }
        $Ready = $false
        for ($Try = 0; $Try -lt 50 -and -not $Ready; $Try++)
        {
            try { $null = Invoke-WebRequest -Uri ('http://127.0.0.1:{0}/ping' -f [string]($Global:RdaTestListenerPort)) -TimeoutSec 2; $Ready = $true } catch { Start-Sleep -Milliseconds 100 }
        }
        if (-not $Ready) { throw 'the test listener did not start' }
    }
    function global:Stop-RdaTestListener
    {
        if ($null -eq $Global:RdaTestListener) { return }
        try { $null = Invoke-WebRequest -Uri ('http://127.0.0.1:{0}/stop' -f [string]($Global:RdaTestListenerPort)) -TimeoutSec 5 } catch { $null = $_ }
        $Global:RdaTestListener | Stop-Job -ErrorAction SilentlyContinue
        $Global:RdaTestListener | Remove-Job -Force -ErrorAction SilentlyContinue
        $Global:RdaTestListener = $null
    }

    # Main-thread stand-ins: the Az context, the data plane token and the provider state.
    function Get-AzContext { return [PSCustomObject]@{ Environment = [PSCustomObject]@{ Name = 'AzureCloud' } } }
    function Get-AzAccessToken { param([string]$ResourceUrl, [string]$TenantId) [PSCustomObject]@{ Token = 'test-token'; ExpiresOn = [DateTimeOffset]::UtcNow.AddHours(1) } }
    function Invoke-AzRestMethod { param([string]$Method, [string]$Path, [string]$Payload) [PSCustomObject]@{ StatusCode = 200; Content = '{"namespace":"Microsoft.Insights","registrationState":"Registered"}' } }

    # One disk: its four metrics share one request.
    $script:Disk = [PSCustomObject]@{
        TYPE           = 'microsoft.compute/disks'
        Id             = '/subscriptions/' + $script:SubscriptionId + '/resourceGroups/rg-net/providers/Microsoft.Compute/disks/disk-net'
        subscriptionId = $script:SubscriptionId
        ResourceGroup  = 'rg-net'
        Name           = 'disk-net'
        Location       = 'westeurope'
        kind           = ''
        ManagedBy      = '/subscriptions/x/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm-owner'
    }

    function script:Invoke-MetricsRun
    {
        param([string]$RunName, [switch]$Batch, [switch]$NetworkDownBefore, [string]$Endpoint = $script:Endpoint)
        $RunDir = Join-Path $TestDrive $RunName
        $CallDir = Join-Path $RunDir 'calls'
        New-Item -ItemType Directory -Path $CallDir -Force | Out-Null
        Get-ChildItem -LiteralPath (Join-Path $script:ListenerDir 'calls') -File | Remove-Item -Force
        $env:RDA_TEST_METRIC_CALL_DIR = $CallDir
        $Global:DebugLogFile = Join-Path $RunDir 'debug.log'
        $Global:MetricsFailedSubs = @()
        # -NetworkDownBefore: a wait earlier in the run (another phase) gave up.
        $Global:RdaNetworkDown = [bool]$NetworkDownBefore
        $Arguments = @{
            Subscriptions              = $script:Subscriptions
            Resources                  = @($script:Disk)
            Task                       = 'Processing'
            ConcurrencyLimit           = 4
            FilePath                   = (Join-Path $RunDir 'Metrics_test')
            Obfuscate                  = $false
            UseBatchMetrics            = [bool]$Batch
            MetricsBatchEndpointFormat = $Endpoint
        }
        try { $null = & (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Metrics.ps1') @Arguments *>&1 }
        finally { $Global:DebugLogFile = $script:OriginalDebugLogFile }
        $DebugFile = Join-Path $RunDir 'debug.log'
        [PSCustomObject]@{
            DebugText  = $(if (Test-Path -LiteralPath $DebugFile) { Get-Content -LiteralPath $DebugFile -Raw } else { '(no debug log)' })
            Calls      = @(Get-ChildItem -LiteralPath $CallDir -Filter '*.json' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json })
            Posts      = @(Get-ChildItem -LiteralPath (Join-Path $script:ListenerDir 'calls') -Filter '*.json' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json })
            Records    = @(Get-ChildItem -LiteralPath $RunDir -Filter 'Metrics_test_*.json' | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).Metrics })
            FailedSubs = @($Global:MetricsFailedSubs | Where-Object { $null -ne $_ })
        }
    }
}

AfterAll {
    Stop-RdaTestListener
    Remove-Item -Path 'Function:Start-RdaTestListener', 'Function:Stop-RdaTestListener' -ErrorAction SilentlyContinue
    Remove-Variable -Name RdaTestListener, RdaTestListenerPort, RdaTestListenerDir -Scope Global -ErrorAction SilentlyContinue
    $env:PSModulePath = $script:OriginalModulePath
    $Global:DebugLogFile = $script:OriginalDebugLogFile
    Remove-Item -Path 'Env:RDA_TEST_METRIC_CALL_DIR', 'Env:RDA_TEST_NET_DOWN', 'Env:RDA_TEST_NET_TEXT', 'Env:RDA_TEST_NET_ONCE', 'Env:RDA_TEST_NET_THROTTLE' -ErrorAction SilentlyContinue
    $Global:RdaNetworkDown = $false
}

Describe 'A metric request the network did not carry' {

    BeforeEach {
        Set-Content -LiteralPath $script:DownFile -Value 'down'
    }

    AfterEach {
        Remove-Item -LiteralPath $script:DownFile, (Join-Path $script:ListenerDir 'refuse') -ErrorAction SilentlyContinue
        $env:RDA_TEST_NET_TEXT = $null
        $env:RDA_TEST_NET_ONCE = $null
        $env:RDA_TEST_NET_THROTTLE = $null
        Stop-RdaTestListener
    }

    It 'waits for the network once and sends the same Get-AzMetric request again, with every record complete' {
        Mock Wait-RdaNetworkRecovery { Remove-Item -LiteralPath $env:RDA_TEST_NET_DOWN -ErrorAction SilentlyContinue; $true }
        $Run = Invoke-MetricsRun -RunName 'per-resource-recovers'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        # The wait is handed the failure, so its first line names what failed.
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $null -ne $Exception }
        # One request while the network was down (no retry used), one after it came back.
        @($Run.Calls | Where-Object { $_.Down }) | Should -HaveCount 1
        @($Run.Calls | Where-Object { -not $_.Down }) | Should -HaveCount 1
        $Run.Records | Should -HaveCount 4
        @($Run.Records | Where-Object { $_.MetricError }) | Should -HaveCount 0
        $Run.FailedSubs | Should -HaveCount 0
    }

    It 'waits so for a proxy that asks for a sign-in, whatever its address holds: <Name>' -ForEach @(
        @{ Name = 'a user with 429 in it'; Address = 'http://svc429:made-pass@proxy.example.test:8080/' }
        @{ Name = 'a port with 429 in it'; Address = 'http://proxy.example.test:4290/' }
        @{ Name = 'a host named for throttling'; Address = 'http://throttle.example.test:8080/' }
        @{ Name = 'a user named as the error of a bad request'; Address = 'http://badrequest:made-pass@proxy.example.test:8080/' }
    ) {
        $env:RDA_TEST_NET_TEXT = "The proxy tunnel request to proxy '{0}' failed with status code '407'." -f $Address
        $env:RDA_TEST_NET_ONCE = '1'
        Mock Wait-RdaNetworkRecovery { $true }
        $Run = Invoke-MetricsRun -RunName ('per-resource-proxy-' + [guid]::NewGuid().ToString('N'))
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -Because $Run.DebugText
        @($Run.Calls | Where-Object { $_.Down }) | Should -HaveCount 1
        @($Run.Calls | Where-Object { -not $_.Down }) | Should -HaveCount 1
        @($Run.Records | Where-Object { -not $_.MetricError }) | Should -HaveCount 4
        $Run.FailedSubs | Should -HaveCount 0
    }

    It 'retries a 429 of Azure after its Retry-After, with no wait for the network' {
        $env:RDA_TEST_NET_ONCE = '1'
        # Longer than the backoff of a first retry with no Retry-After (at most 3 s).
        $env:RDA_TEST_NET_THROTTLE = '7'
        Mock Wait-RdaNetworkRecovery { $true }
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Run = Invoke-MetricsRun -RunName 'per-resource-throttled'
        $Clock.Elapsed.TotalSeconds | Should -BeGreaterOrEqual 7
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly -Because $Run.DebugText
        $Run.Calls | Should -HaveCount 2
        @($Run.Records | Where-Object { -not $_.MetricError }) | Should -HaveCount 4
        $Run.FailedSubs | Should -HaveCount 0
    }

    It 'waits for the network once and sends the same getBatch request again, with every record complete' {
        # Azure answers again: the endpoint comes up.
        Mock Wait-RdaNetworkRecovery { Remove-Item -LiteralPath $env:RDA_TEST_NET_DOWN -ErrorAction SilentlyContinue; Start-RdaTestListener; $true }
        $Run = Invoke-MetricsRun -RunName 'batch-recovers' -Batch
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        # The wait is handed the failure, so its first line names what failed.
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $null -ne $Exception }
        # The first request was refused (no answer to record) and used no retry; the
        # same request, sent once after the wait, was answered.
        $Run.DebugText | Should -Match 'getBatch request\(s\) \(2 attempt\(s\)\)'
        $Run.Posts | Should -HaveCount 1 -Because $Run.DebugText
        # The batch answered it: no per-resource request.
        $Run.Calls | Should -HaveCount 0 -Because $Run.DebugText
        $Run.Records | Should -HaveCount 4
        @($Run.Records | Where-Object { $_.MetricError }) | Should -HaveCount 0
        $Run.FailedSubs | Should -HaveCount 0
    }

    It 'reads the status 407 on a getBatch request as no answer of Azure: it waits, sends the same request again, and the region has not answered' {
        Remove-Variable -Name RdaMetricsBatchOffRegions -Scope Global -ErrorAction SilentlyContinue
        $env:RDA_TEST_NET_REFUSE = Join-Path $script:ListenerDir 'refuse'
        Set-Content -LiteralPath $env:RDA_TEST_NET_REFUSE -Value 'refuse'
        Start-RdaTestListener
        Mock Wait-RdaNetworkRecovery { Remove-Item -LiteralPath $env:RDA_TEST_NET_REFUSE; $true }
        try { $Run = Invoke-MetricsRun -RunName 'batch-status-proxy' -Batch }
        finally
        {
            $env:RDA_TEST_NET_REFUSE = $null
            Remove-Variable -Name RdaMetricsBatchOffRegions -Scope Global -ErrorAction SilentlyContinue
        }
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -Because $Run.DebugText
        # The wait gets the batch endpoint only of a region that has answered.
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $null -ne $Exception -and [string]$HostUri -ceq '' }
        # No retry was used: one request refused, one answered.
        $Run.Posts | Should -HaveCount 2 -Because $Run.DebugText
        $Run.Calls | Should -HaveCount 0 -Because $Run.DebugText
        @($Run.Records | Where-Object { -not $_.MetricError }) | Should -HaveCount 4
        $Run.FailedSubs | Should -HaveCount 0
    }

    It 'waits once when a proxy refuses the tunnel to the batch endpoint, and uses the per-resource path when it refuses again (<Name>)' -ForEach @(
        @{ Name = 'an address alone'; Format = 'http://127.0.0.1:{0}' }
        @{ Name = 'a user named for throttling'; Format = 'http://throttle-svc:made-pass@127.0.0.1:{0}' }
    ) {
        # The proxy refuses the tunnel, so the name of the batch endpoint is never looked up.
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Proxy = Start-ThreadJob -ArgumentList $Listener -ScriptBlock {
            param($Listener)
            $Answer = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 407 Proxy Authentication Required`r`nProxy-Authenticate: Basic realm=`"p`"`r`nContent-Length: 0`r`n`r`n")
            $Buffer = [byte[]]::new(8192)
            while ($true)
            {
                try { $Peer = $Listener.AcceptTcpClient() } catch { return }
                try
                {
                    $Stream = $Peer.GetStream()
                    while ($Stream.Read($Buffer, 0, $Buffer.Length) -gt 0) { $Stream.Write($Answer, 0, $Answer.Length) }
                }
                catch { $null = $_ }
                finally { $Peer.Dispose() }
            }
        }
        $ProxyBefore = [System.Net.Http.HttpClient]::DefaultProxy
        Remove-Variable -Name RdaMetricsBatchOffRegions -Scope Global -ErrorAction SilentlyContinue
        Mock Wait-RdaNetworkRecovery { Remove-Item -LiteralPath $env:RDA_TEST_NET_DOWN -ErrorAction SilentlyContinue; $true }
        try
        {
            [System.Net.Http.HttpClient]::DefaultProxy = [System.Net.WebProxy]::new(($Format -f $Listener.LocalEndpoint.Port))
            $Run = Invoke-MetricsRun -RunName ('batch-tunnel-' + [guid]::NewGuid().ToString('N')) -Batch -Endpoint 'https://{0}.metrics.monitor.azure.com'
            $Answered = $Global:RdaMetricsBatchOffRegions.Answered.ContainsKey('westeurope')
        }
        finally
        {
            [System.Net.Http.HttpClient]::DefaultProxy = $ProxyBefore
            $Listener.Stop()
            $Proxy | Wait-Job -Timeout 5 | Out-Null
            $Proxy | Remove-Job -Force
            Remove-Variable -Name RdaMetricsBatchOffRegions -Scope Global -ErrorAction SilentlyContinue
        }
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -Because $Run.DebugText
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { Test-RdaProxySignIn -Exception $Exception }
        # One request on each side of the wait, and none after the second refusal.
        $Run.DebugText | Should -Match 'getBatch request\(s\) \(2 attempt\(s\)\)'
        $Answered | Should -BeFalse
        $Run.Calls | Should -HaveCount 1 -Because $Run.DebugText
        @($Run.Records | Where-Object { -not $_.MetricError }) | Should -HaveCount 4
        $Run.FailedSubs | Should -HaveCount 0
    }

    It 'gives the wait the batch endpoint of a region that answered earlier in the run, and no other: <Case>' -ForEach @(
        @{ Case = 'the region answered earlier'; Answered = 'westeurope'; Silent = $false; Given = $true }
        @{ Case = 'the region never answered'; Answered = ''; Silent = $false; Given = $false }
        @{ Case = 'another region answered earlier'; Answered = 'eastus'; Silent = $false; Given = $false }
        @{ Case = 'the region answered earlier, and its endpoint then stayed silent for a whole wait'; Answered = 'westeurope'; Silent = $true; Given = $false }
    ) {
        $Global:RdaMetricsBatchOffRegions = [pscustomobject]@{
            Run      = (Get-Variable -Name 'RdaAbandonedBaseline' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
            Regions  = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            Answered = [System.Collections.Concurrent.ConcurrentDictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
        }
        if ($Answered) { $null = $Global:RdaMetricsBatchOffRegions.Answered.TryAdd($Answered, 1) }
        $Global:RdaSilentHosts = @{}
        if ($Silent) { $Global:RdaSilentHosts[('127.0.0.1:{0}' -f [string]($Global:RdaTestListenerPort))] = $true }
        Mock Wait-RdaNetworkRecovery { Remove-Item -LiteralPath $env:RDA_TEST_NET_DOWN -ErrorAction SilentlyContinue; Start-RdaTestListener; $true }
        try
        {
            $Run = Invoke-MetricsRun -RunName ('batch-host-' + [guid]::NewGuid().ToString('N')) -Batch
        }
        finally
        {
            Remove-Variable -Name RdaMetricsBatchOffRegions, RdaSilentHosts -Scope Global -ErrorAction SilentlyContinue
        }
        $Want = if ($Given) { $script:Endpoint -f 'westeurope' } else { '' }
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { [string]$HostUri -ceq $Want }
        @($Run.Records | Where-Object { $_.MetricError }) | Should -HaveCount 0
    }

    It 'sends nothing more once the wait gives up, and marks the metrics incomplete (<Path>)' -ForEach @(
        @{ Path = 'per-resource'; Batch = $false }
        @{ Path = 'batch'; Batch = $true }
    ) {
        Mock Wait-RdaNetworkRecovery { $Global:RdaNetworkDown = $true; $false }
        $Run = Invoke-MetricsRun -RunName ('gives-up-' + $Path) -Batch:$Batch
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        # The first request only (a batch one is refused, so its endpoint records
        # none): no request after the wait gave up, on either path.
        if ($Batch)
        {
            $Run.DebugText | Should -Match 'getBatch request\(s\) \(1 attempt\(s\)\)'
            (@($Run.Calls) + @($Run.Posts)) | Should -HaveCount 0 -Because $Run.DebugText
        }
        else
        {
            $Run.Calls | Should -HaveCount 1 -Because $Run.DebugText
        }
        $Run.Records | Should -HaveCount 4
        @($Run.Records | Where-Object { -not $_.MetricError }) | Should -HaveCount 0
        @($Run.FailedSubs | Where-Object { $_.Complete -eq $false -and $_.Id -eq $script:SubscriptionId }) | Should -HaveCount 1
    }

    It 'waits at most 3 times (4 passes) while each wait ends well and the request keeps failing for network loss, and marks the metrics incomplete for the network (<Case>)' -ForEach @(
        @{ Case = 'a name that is not found'; Text = '' }
        @{ Case = 'a proxy with 429 in its address that asks for a sign-in'; Text = "The proxy tunnel request to proxy 'http://svc429:made-pass@proxy.example.test:8080/' failed with status code '407'." }
    ) {
        $env:RDA_TEST_NET_TEXT = $Text
        # The network stays down and each wait ends well; past 20 waits the wait
        # gives up, so a phase with no cap still ends here.
        $Global:RdaTestWaits = 0
        Mock Wait-RdaNetworkRecovery { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
        $Run = Invoke-MetricsRun -RunName ('per-resource-cap-' + [guid]::NewGuid().ToString('N'))
        Should -Invoke Wait-RdaNetworkRecovery -Times 3 -Exactly -Because $Run.DebugText
        @($Run.Calls | Where-Object { -not $_.Down }) | Should -HaveCount 0
        $Run.Records | Should -HaveCount 4
        @($Run.Records | Where-Object { -not $_.MetricError }) | Should -HaveCount 0
        $Entries = @($Run.FailedSubs | Where-Object { $_.Complete -eq $false -and $_.Id -eq $script:SubscriptionId })
        $Entries | Should -HaveCount 1
        # The last pass has the wait off, so the request uses its own retries; its
        # failure is still read as a network failure.
        $Entries[0].Message | Should -Match 'still failed after their retries \(network\);' -Because $Run.DebugText
    }

    It 'sends nothing when an earlier phase''s wait already gave up, and marks the metrics incomplete (<Path>)' -ForEach @(
        @{ Path = 'per-resource'; Batch = $false }
        @{ Path = 'batch'; Batch = $true }
    ) {
        Mock Wait-RdaNetworkRecovery { $false }
        $Run = Invoke-MetricsRun -RunName ('down-before-' + $Path) -Batch:$Batch -NetworkDownBefore
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        (@($Run.Calls) + @($Run.Posts)) | Should -HaveCount 0 -Because $Run.DebugText
        $Run.Records | Should -HaveCount 4
        @($Run.Records | Where-Object { -not $_.MetricError }) | Should -HaveCount 0
        @($Run.FailedSubs | Where-Object { $_.Complete -eq $false -and $_.Id -eq $script:SubscriptionId }) | Should -HaveCount 1
    }
}
