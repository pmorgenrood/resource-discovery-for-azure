# Requires -Modules Pester
# =============================================================================
# AbandonedCallsAcrossRuns.Tests.ps1
#
# Azure calls given up while still waiting, across two runs in one PowerShell
# session (Functions/Common.Functions.ps1 and Extension/Metrics.ps1).
#
# WHY THIS TEST EXISTS
# --------------------
# The list of given-up calls is kept per process, and a metrics request given
# up while it still waits keeps its Start-ThreadJob slot (a process-wide
# throttle) until it returns. The failure shape: a later run in the same window
# that finds every slot held, so its metrics phase cannot send a request and
# records each one as a failed Azure Monitor request although Azure was never
# asked, and whose end line counts the earlier run's calls as its own. These
# tests prove that such a metrics phase sends nothing and says why, and that a
# run tells the calls of an earlier run apart from its own.
#
# The seam: a stand-in Az.Monitor module whose Get-AzMetric blocks a thread that
# PowerShell cannot interrupt (as Tests/MetricsStuckRequests.Tests.ps1), run in
# a fresh pwsh process; plain objects with a State for the list counts. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/AbandonedCallsAcrossRuns.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:PwshPath = (Get-Process -Id $PID).Path
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')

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

    $script:Runner = Join-Path $TestDrive 'run-two-phases.ps1'
    Set-Content -LiteralPath $script:Runner -Encoding utf8 -Value @'
param([string]$MetricsScript, [string]$CommonFunctions, [string]$ModuleRoot, [string]$OutDir)
Add-Type -TypeDefinition 'public static class RdaStuckProbe { private static int calls; public static void Enter() { System.Threading.Interlocked.Increment(ref calls); } public static int Calls { get { return System.Threading.Volatile.Read(ref calls); } } }'
$env:PSModulePath = $ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath
. $CommonFunctions
function Get-AzContext { return $null }
$ProgressPreference = 'SilentlyContinue'
$SubscriptionId = 'sub-two-runs'
$Resources = for ($D = 1; $D -le 4; $D++)
{
    [PSCustomObject]@{ TYPE = 'microsoft.compute/disks'; Id = '/subscriptions/{0}/resourceGroups/rg-two/providers/Microsoft.Compute/disks/disk-{1:d2}' -f $SubscriptionId, $D; subscriptionId = $SubscriptionId; ResourceGroup = 'rg-two'; Name = 'disk-{0:d2}' -f $D; Location = 'westeurope'; ManagedBy = ('/subscriptions/{0}/resourceGroups/rg-two/providers/Microsoft.Compute/virtualMachines/vm-owner' -f $SubscriptionId) }
}
$Phases = @()
foreach ($Phase in 1, 2)
{
    # Each phase as a top-level run starts it.
    Reset-RdaNetworkState
    $Global:MetricsFailedSubs = @()
    $Global:DebugLogFile = Join-Path $OutDir ('debug-{0}.log' -f $Phase)
    $CallsBefore = [RdaStuckProbe]::Calls
    $RunError = ''
    try
    {
        $null = & $MetricsScript -Subscriptions @([PSCustomObject]@{ id = $SubscriptionId; Name = 'test-subscription' }) -Resources $Resources -Task 'Processing' -ConcurrencyLimit 2 -MetricsCallTimeoutSeconds 2 -FilePath (Join-Path $OutDir ('Metrics_{0}' -f $Phase)) -Obfuscate $false *>&1
    }
    catch
    {
        $RunError = $_.Exception.Message
    }
    $Phases += [PSCustomObject]@{ Phase = $Phase; Calls = [RdaStuckProbe]::Calls - $CallsBefore; Earlier = (Get-RdaStuckCallCount -Kind ThreadJob -EarlierRuns); Messages = @($Global:MetricsFailedSubs | ForEach-Object { [string]$_.Message }); Error = $RunError }
}
$Phases | ConvertTo-Json -Compress -Depth 4
[Console]::Out.Flush()
[Environment]::Exit(0)
'@
}

Describe 'A metrics phase after an earlier run left every request slot held' {

    It 'sends no request, and marks the subscription incomplete with the reason, not as failed Azure Monitor requests' {
        $OutDir = Join-Path $TestDrive 'two-runs'
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
        $Start = [System.Diagnostics.ProcessStartInfo]::new($script:PwshPath)
        foreach ($Arg in @('-NoProfile', '-NonInteractive', '-File', $script:Runner, '-MetricsScript', (Join-Path $script:RepoRoot 'Extension/Metrics.ps1'), '-CommonFunctions', (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'), '-ModuleRoot', $script:ModuleRoot, '-OutDir', $OutDir)) { $Start.ArgumentList.Add($Arg) }
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        $Child = [System.Diagnostics.Process]::Start($Start)
        $StdOut = $Child.StandardOutput.ReadToEndAsync()
        $null = $Child.StandardError.ReadToEndAsync()
        if (-not $Child.WaitForExit(150000))
        {
            $Child.Kill($true)
            $Child.WaitForExit()
            throw 'The two metrics phases did not end within 150 s.'
        }
        $Json = @($StdOut.GetAwaiter().GetResult() -split "`r?`n" | Where-Object { ([string]$_).Contains('"Phase"', [System.StringComparison]::OrdinalIgnoreCase) }) | Select-Object -Last 1
        if (-not $Json) { throw ('The run printed no result: {0}' -f [string]($StdOut.GetAwaiter().GetResult())) }
        $Phases = @($Json | ConvertFrom-Json)
        $Phases.Count | Should -Be 2
        # The first run took both slots and left both requests stuck.
        $Phases[0].Calls | Should -Be 2
        # The second run sent nothing, said why, and named no failed Azure Monitor request.
        $Phases[1].Error | Should -BeNullOrEmpty
        $Phases[1].Calls | Should -Be 0
        $Phases[1].Earlier | Should -BeGreaterOrEqual 2
        @($Phases[1].Messages).Count | Should -Be 1
        $Phases[1].Messages[0] | Should -MatchExactly 'given up earlier in this PowerShell session are still stuck and hold every request slot'
        $Phases[1].Messages[0] | Should -Not -MatchExactly 'still failed after their retries'
        $Second = Get-Content -LiteralPath (Join-Path $OutDir 'debug-2.log') -Raw
        $Second | Should -Not -Match 'Not sent'
    }
}

Describe 'Get-RdaStuckCallCount -EarlierRuns' {

    It 'counts the calls left before the run started, not the run''s own' {
        Reset-RdaNetworkState
        $Total0 = Get-RdaStuckCallCount -Kind ThreadJob
        (Get-RdaStuckCallCount -Kind ThreadJob -EarlierRuns) | Should -Be $Total0
        $Own = [pscustomobject]@{ State = 'Running' }
        (Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue($Own)
        try
        {
            Get-RdaStuckCallCount -Kind ThreadJob | Should -Be ($Total0 + 1)
            Get-RdaStuckCallCount -Kind ThreadJob -EarlierRuns | Should -Be $Total0
            # The next run sees it as an earlier run's.
            Reset-RdaNetworkState
            Get-RdaStuckCallCount -Kind ThreadJob -EarlierRuns | Should -Be ($Total0 + 1)
        }
        finally
        {
            $Own.State = 'Completed'
        }
    }
}

Describe 'Exit-RdaProcess' {

    It 'names the calls of an earlier run apart from the run''s own when it ends the process' {
        $Script = Join-Path $TestDrive 'exit-count.ps1'
        Set-Content -LiteralPath $Script -Encoding utf8 -Value @'
param([string]$CommonFunctions)
. $CommonFunctions
Reset-RdaNetworkState
(Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue([pscustomobject]@{ State = 'Running' })
Reset-RdaNetworkState
(Get-RdaAbandonedCallQueue -Kind Runspace).Enqueue([pscustomobject]@{ State = 'Running' })
Exit-RdaProcess -Code 4 -OwnsProcess $true
'@
        $Out = @(& $script:PwshPath -NoProfile -NonInteractive -File $Script -CommonFunctions (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1') 2>&1 | ForEach-Object { [string]$_ })
        $LASTEXITCODE | Should -Be 4
        ([string[]]$Out -join "`n") | Should -MatchExactly '2 Azure call\(s\) \(1 of them given up by an earlier run in this PowerShell session\) were given up while still waiting; ending this process directly'
    }
}
