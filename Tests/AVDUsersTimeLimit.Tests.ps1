# The time limit of the AVD user count calls
# Run with: Invoke-Pester ./Tests/AVDUsersTimeLimit.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Services/Compute/AVDUsers.ps1 reads a host pool's diagnostic settings, its workspaces and the Logs query through
# Invoke-AzRestMethod. A call on a dead connection may never return and never throw. Sent as it is, it would hang
# the collector, and with it the run. In a run the collector sends each call through Invoke-RdaBoundedCommand, so a
# call that does not answer within the time limit is given up: the network wait is asked, and when it gives up
# the pool is named as not read and the subscription is collected again.
#
# The seam: the real collector in a fresh session, with a compiled Invoke-AzRestMethod cmdlet that never answers
# (a function would run inline, without a limit), a time limit of 2 seconds and a network wait that gives up at
# once. The session is started by process handle with a deadline, so a collector that hangs fails the test and
# does not hold the run. No Azure call.

Describe 'An AVD user count call that never answers' {
    It 'is given up at the time limit: the collector ends, sends no further call and names the pool as not read' {
        $Root = Split-Path $PSScriptRoot -Parent
        $Child = @'
param([string]$Root, [string]$Work)
$ErrorActionPreference = 'Stop'
$Source = @"
using System.Management.Automation;
using System.Threading;
namespace RdaTestAvdStuck
{
    public static class Gate { public static int Entered; }
    [Cmdlet(VerbsLifecycle.Invoke, "AzRestMethod")]
    public class InvokeAzRestMethodCommand : PSCmdlet
    {
        [Parameter] public string Method { get; set; }
        [Parameter] public string Path { get; set; }
        [Parameter] public string Payload { get; set; }
        [Parameter] public string Uri { get; set; }
        [Parameter] public string ResourceId { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { Interlocked.Increment(ref Gate.Entered); Thread.Sleep(600000); }
    }
}
"@
$Dll = Join-Path $Work 'RdaTestAvdStuck.dll'
Add-Type -TypeDefinition $Source -OutputAssembly $Dll -OutputType Library
$Module = Import-Module -Name $Dll -PassThru -Force
. (Join-Path $Root 'Functions/Common.Functions.ps1')
$env:RDA_BOUNDED_CALLS = $null
# A time limit of 2 seconds, a network wait that gives up at once (it marks the network down, as the real one
# does), no log file, and a made-up context for the call.
function Global:Get-RdaCallTimeoutSeconds { param($Kind) 2 }
$Global:AvdTimeLimitWaits = [System.Collections.Generic.List[string]]::new()
function Global:Wait-RdaNetworkRecovery { param($Activity, $ScheduleSeconds, $BudgetSeconds, $Exception) $Global:AvdTimeLimitWaits.Add([string]$Activity); $Global:RdaNetworkDown = $true; $false }
$Global:AvdTimeLimitLog = [System.Collections.Generic.List[string]]::new()
function Global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) $Global:AvdTimeLimitLog.Add($Message) }
function Global:Get-AzContext { [pscustomobject]@{ Name = 'made-up context'; Environment = $null; Account = $null } }
$Sub = '00000000-1111-2222-3333-444444444444'
$Pool = "/subscriptions/$Sub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-a"
$Resources = @([pscustomobject]@{ ID = $Pool; NAME = 'pool-a'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $Sub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } })
$CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
$Clock = [System.Diagnostics.Stopwatch]::StartNew()
$Rows = @(& (Join-Path $Root 'Services/Compute/AVDUsers.ps1') -Sub @([pscustomobject]@{ id = $Sub; Name = 'sub-vdi' }) -Resources $Resources -Task 'Processing' -ResourceIdDictionary $null)
'ROWS {0}' -f $Rows.Count
'SECONDS {0}' -f [int]$Clock.Elapsed.TotalSeconds
'CALLS {0}' -f ($Module.ImplementingAssembly.GetType('RdaTestAvdStuck.Gate').GetField('Entered').GetValue($null))
'WAITS {0}' -f ($Global:AvdTimeLimitWaits -join ',')
'INCOMPLETE {0}' -f ($CollectorIncomplete -join ' / ')
'DOWN {0}' -f [bool]$Global:RdaNetworkDown
# The call given up is still open in this process (it never answers), so the session is ended here, as a run
# ends its own process after a call it gave up.
[Console]::Out.Flush()
[Environment]::Exit(0)
'@
        $Work = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('AvdTimeLimit-{0}' -f [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Work -Force | Out-Null
        try
        {
            $File = Join-Path $Work 'child.ps1'
            Set-Content -LiteralPath $File -Value $Child -Encoding utf8
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $File, '-Root', $Root, '-Work', $Work)) { $Info.ArgumentList.Add([string]$Arg) }
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $Proc.StandardInput.Close()
            $StdOut = $Proc.StandardOutput.ReadToEndAsync()
            $StdErr = $Proc.StandardError.ReadToEndAsync()
            # The collector has 60 seconds; with the time limit it ends in a few.
            $Ended = $Proc.WaitForExit(60000)
            if (-not $Ended) { $Proc.Kill($true) }
            $Proc.WaitForExit()
            $Out = @(([string]$StdOut.Result) -split "`r?`n")
            $Why = ($Out -join "`n") + "`n" + [string]$StdErr.Result
        }
        finally { Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue }
        $Ended | Should -BeTrue -Because ('the collector must end when a call never answers; it was stopped after 60 seconds. ' + $Why)
        $Out | Should -Contain 'ROWS 0' -Because $Why
        $Out | Should -Contain 'CALLS 1' -Because ('one call is sent, given up at the time limit, and none follows a network wait that gave up. ' + $Why)
        $Out | Should -Contain 'WAITS an AVD user count call' -Because $Why
        $Out | Should -Contain 'INCOMPLETE AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).' -Because $Why
        $Out | Should -Contain 'DOWN True' -Because $Why
    }

    It 'the network guide and the README name these calls among the calls with a time limit and a network wait' {
        $Root = Split-Path $PSScriptRoot -Parent
        $Guide = Get-Content -LiteralPath (Join-Path $Root 'docs/network-resilience.md') -Raw
        $Guide.Contains("| AVD user count calls (diagnostic settings, workspaces, Logs query) | 120 s | up to 5 for the subscription's AVD user count step |", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Readme = (Get-Content -LiteralPath (Join-Path $Root 'README.md') -Raw) -replace '\s+', ' '
        $Readme.Contains('Each call has a time limit of 120 seconds, and a call the network did not carry (or that ran out of that time limit) waits for Azure to answer and is then made again without using one of those tries', [System.StringComparison]::Ordinal) | Should -BeTrue
        # The limit the collector asks for is the one the guide gives.
        . (Join-Path $Root 'Functions/Common.Functions.ps1')
        Get-RdaCallTimeoutSeconds -Kind Graph | Should -Be 120
        (Get-Content -LiteralPath (Join-Path $Root 'Services/Compute/AVDUsers.ps1') -Raw).Contains("-TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph)", [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'the README and the guide give the scope of the waits and what a wait that gives up leads to' {
        $Root = Split-Path $PSScriptRoot -Parent
        $Readme = (Get-Content -LiteralPath (Join-Path $Root 'README.md') -Raw) -replace '\s+', ' '
        $Readme.Contains('The AVD user counts of one subscription wait so at most 5 times, and a call that only ran out of its time limit waits so once for that subscription; after that it uses one of the tries.', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Readme.Contains('When a wait gives up (Azure did not answer for 10 minutes), no further call is sent and the run stops as after any other network stop: the subscription''s report is kept but incomplete (`Stopped By Network`), and the subscriptions it did not reach yet are named under `Not Collected`, with exit code `2`. When no subscription is left that the run did not reach (the last or only one; with parallel streams, the last of its stream''s share), none is left to name, and the exit code is `5`: a report stopped by the network (`3`) and `AVDUsers` as a failed collector (`4`).', [System.StringComparison]::Ordinal) | Should -BeTrue
        # The two codes, from the function that gives the wrapper its exit code: a subscription left under Not
        # Collected is a missing report (2, which wins); with none left, a report stopped by the network and a
        # failed collector give 5.
        . (Join-Path $Root 'Functions/RunAllSubscriptions.Functions.ps1')
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $true -NetworkStopped $true -ReportsMissing $true | Should -Be 2
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $true -NetworkStopped $true | Should -Be 5
        Get-WrapperExitCode -AuthSkipped $false -CollectorsFailed $false -NetworkStopped $true | Should -Be 3
        $Guide = (Get-Content -LiteralPath (Join-Path $Root 'docs/network-resilience.md') -Raw) -replace '\s+', ' '
        # The bullet on the tool's own time limit ends with the cap of the step. The rule of a shared Logs query
        # holds for every network wait, so it stands with the caps of the table of time limits.
        $Guide.Contains('For the AVD user count calls that once is for the whole AVD user count step of the subscription, which waits for the network at most 5 times in all. These failures do **not** start the network wait.', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Guide.Contains('When the cap in the table is reached, the next network failure of that call uses the call''s own retries. A Logs query of the AVD user counts shared by the pools of several subscriptions (a direct run) waits only while each of those subscriptions has a wait left, and each wait counts for each of them.', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Readme.Contains('A Logs query shared by the pools of several subscriptions (a direct run) waits only while each of those subscriptions has a wait left.', [System.StringComparison]::Ordinal) | Should -BeTrue
        # For a Logs query the wait asks its host too. A query that fails again right after a wait that let it be sent
        # again does not wait again; what a run of the collector does is in Tests/AVDUsers.Tests.ps1, and what the
        # wait does is in Tests/NetworkWaitOtherHost.Tests.ps1.
        $Readme.Contains('The wait asks Azure Resource Manager whether Azure answers, and for a Logs query the host of that query too: a host that stays silent for a whole wait while Azure Resource Manager answers does not stop the run and is not waited for again. A Logs query that fails for the network again right after a wait that let it be sent again is not waited for again and uses its tries.', [System.StringComparison]::Ordinal) | Should -BeTrue
        # That holds for the one query: the next Logs query waits again while each of its subscriptions has a wait left, and
        # a time limit alone is no such failure.
        $Readme.Contains('That holds for that one query: the next Logs query waits again while each of its subscriptions has a wait left, and a query that only ran out of its time limit is not read as such a failure.', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Guide.Contains('When a Logs query of the AVD user counts fails for the network again right after a wait that let it be sent again, that query does not wait again: it uses its own retries, and the run log says so. The next Logs query waits again while each of its subscriptions has a wait left, and a query that only ran out of its time limit is not read as such a failure.', [System.StringComparison]::Ordinal) | Should -BeTrue
        # What the collector counts for each subscription, and the caps, is run in Tests/AVDUsers.Tests.ps1.
    }
}
