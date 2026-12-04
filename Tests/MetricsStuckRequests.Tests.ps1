# Requires -Modules Pester
# =============================================================================
# MetricsStuckRequests.Tests.ps1
#
# Each Get-AzMetric request in Extension/Metrics.ps1 runs in a Start-ThreadJob
# job with a time limit. A request stuck on a dead connection does not stop when
# it is given up: it keeps its slot in Start-ThreadJob's process-wide throttle
# until it returns. Once stuck requests hold every slot, a new job never starts,
# so every later request would wait out its full time limit and retries, and
# the metrics phase of a large subscription would take hours. The phase
# stops sending requests once that many are stuck, and records them as failed.
#
# The seam: a stand-in Az.Monitor module whose Get-AzMetric blocks a thread that
# PowerShell cannot interrupt, run in a fresh pwsh process (the throttle is
# process-wide), which ends itself with Environment.Exit once it has printed its
# result, as Run-AllSubscriptions.Stream.ps1 does (Exit-RdaProcess).
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/MetricsStuckRequests.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:PwshPath = (Get-Process -Id $PID).Path

    $script:ModuleRoot = Join-Path $TestDrive 'modules'
    $FakeModuleDir = Join-Path $script:ModuleRoot 'Az.Monitor'
    New-Item -ItemType Directory -Path $FakeModuleDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $FakeModuleDir 'Az.Monitor.psm1') -Encoding utf8 -Value @'
function Get-AzMetric
{
    [CmdletBinding()]
    param([string]$ResourceId, [string[]]$MetricName, [datetime]$StartTime, [datetime]$EndTime, [timespan]$TimeGrain, [string]$AggregationType, $DefaultProfile)
    [RdaStuckProbe]::Enter()
    # As a read on a dead connection: a stop request does not end it.
    [System.Threading.Thread]::Sleep(600000)
}
Export-ModuleMember -Function Get-AzMetric
'@

    $script:Runner = Join-Path $TestDrive 'run-metrics.ps1'
    Set-Content -LiteralPath $script:Runner -Encoding utf8 -Value @'
param([string]$MetricsScript, [string]$CommonFunctions, [string]$ModuleRoot, [string]$OutDir, [int]$ConcurrencyLimit, [int]$DiskCount)
Add-Type -TypeDefinition 'public static class RdaStuckProbe { private static int calls; public static void Enter() { System.Threading.Interlocked.Increment(ref calls); } public static int Calls { get { return System.Threading.Volatile.Read(ref calls); } } }'
$env:PSModulePath = $ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath
. $CommonFunctions
function Get-AzContext { return $null }
$Global:DebugLogFile = Join-Path $OutDir 'debug.log'
$ProgressPreference = 'SilentlyContinue'
$SubscriptionId = '12345678-1234-1234-1234-123456789012'
$VmId = '/subscriptions/{0}/resourceGroups/rg-stuck/providers/Microsoft.Compute/virtualMachines/vm-owner' -f $SubscriptionId
$Resources = for ($D = 1; $D -le $DiskCount; $D++)
{
    [PSCustomObject]@{ TYPE = 'microsoft.compute/disks'; Id = '/subscriptions/{0}/resourceGroups/rg-stuck/providers/Microsoft.Compute/disks/disk-{1:d2}' -f $SubscriptionId, $D; subscriptionId = $SubscriptionId; ResourceGroup = 'rg-stuck'; Name = 'disk-{0:d2}' -f $D; Location = 'westeurope'; ManagedBy = $VmId }
}
$Clock = [System.Diagnostics.Stopwatch]::StartNew()
$RunError = ''
try
{
    $null = & $MetricsScript -Subscriptions @([PSCustomObject]@{ id = $SubscriptionId; Name = 'test-subscription' }) -Resources $Resources -Task 'Processing' -ConcurrencyLimit $ConcurrencyLimit -MetricsCallTimeoutSeconds 2 -FilePath (Join-Path $OutDir 'Metrics_test') -Obfuscate $false *>&1
}
catch
{
    $RunError = $_.Exception.Message
}
[PSCustomObject]@{ Calls = [RdaStuckProbe]::Calls; Seconds = [math]::Round($Clock.Elapsed.TotalSeconds, 1); Abandoned = (Get-RdaStuckCallCount -Kind ThreadJob); FailedSubIds = @($Global:MetricsFailedSubs | ForEach-Object { [string]$_.Id }); Error = $RunError } | ConvertTo-Json -Compress
[Console]::Out.Flush()
[Environment]::Exit(0)
'@
}

Describe 'Metrics.ps1 with requests stuck on a dead connection' {

    It 'stops sending once stuck requests hold every slot, instead of waiting out every request' {
        $OutDir = Join-Path $TestDrive 'stuck'
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
        # Run with a deadline of its own: a regression that hangs the phase must fail
        # this test, not hang it (Wait-Process does not work on Linux or macOS).
        $Start = [System.Diagnostics.ProcessStartInfo]::new($script:PwshPath)
        foreach ($Arg in @('-NoProfile', '-NonInteractive', '-File', $script:Runner, '-MetricsScript', (Join-Path $script:RepoRoot 'Extension/Metrics.ps1'), '-CommonFunctions', (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'), '-ModuleRoot', $script:ModuleRoot, '-OutDir', $OutDir, '-ConcurrencyLimit', '2', '-DiskCount', '12')) { $Start.ArgumentList.Add($Arg) }
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        $Child = [System.Diagnostics.Process]::Start($Start)
        $StdOut = $Child.StandardOutput.ReadToEndAsync()
        $null = $Child.StandardError.ReadToEndAsync()
        if (-not $Child.WaitForExit(90000))
        {
            $Child.Kill($true)
            $Child.WaitForExit()
            throw 'The metrics phase did not end within 90 s: requests stuck on a dead connection hold it.'
        }
        $Json = @($StdOut.GetAwaiter().GetResult() -split "`r?`n" | Where-Object { ([string]$_).StartsWith('{', [System.StringComparison]::Ordinal) -and ([string]$_).Contains('"Calls"') }) | Select-Object -Last 1
        if (-not $Json) { throw ('The metrics run printed no result: {0}' -f [string]($StdOut.GetAwaiter().GetResult())) }
        $Result = $Json | ConvertFrom-Json

        # Only the two requests that took the two slots ever ran.
        $Result.Calls | Should -Be 2
        $Result.Abandoned | Should -BeGreaterOrEqual 2
        # Without the stop: 12 disks x 4 attempts x 2 s, plus backoff, about two minutes.
        $Result.Seconds | Should -BeLessThan 45
        $Result.Error | Should -BeNullOrEmpty
        # The requests not sent leave the subscription's metrics marked incomplete.
        @($Result.FailedSubIds) | Should -Contain '12345678-1234-1234-1234-123456789012'
        (Get-Content -LiteralPath (Join-Path $OutDir 'debug.log') -Raw) | Should -MatchExactly 'still stuck and hold every request slot'
    }
}
