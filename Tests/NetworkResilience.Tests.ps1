# Requires -Modules Pester
# =============================================================================
# NetworkResilience.Tests.ps1
#
# Unit tests for the network helpers in Functions/Common.Functions.ps1:
# Invoke-RdaBoundedCommand (a time limit on one cmdlet call),
# Test-RdaNetworkFailure (a network failure told from an Azure answer) and
# Wait-RdaNetworkRecovery (one bounded wait for Azure to answer again).
#
# WHY THIS TEST EXISTS
# --------------------
# The failure shapes: a stream that waits for hours on a call that never
# returns and never throws after its connection died; and a DNS outage of about
# a minute that fails every subscription a stream reaches in it, because each
# retry budget is spent in about 10 s. These tests prove that a stuck call is
# given up within its limit without blocking its caller, that DNS, connection
# and timeout failures are told apart from Azure's own answers (401, 403, 429,
# 5xx) by exception type and code on every OS, that the health check counts only
# Azure Resource Manager's own answer, and that the wait for Azure ends when
# Azure answers or after its 10-minute budget. A sequential run that loses the
# network must end (a given-up call keeps a plain `exit` waiting for good) and
# must not start, or count a failed run of, the subscriptions after it.
#
# The seam: real cmdlets for the time limit (a request to a local socket that
# never answers), made-up exceptions for the classifier, and mocks of
# Start-Sleep and Test-RdaAzureEndpoint for the wait. The sequential run is
# Run-AllSubscriptions.ps1 as its own pwsh process against stand-in Azure and a
# stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1), with
# a compiled cmdlet that never returns. No Azure, no internet.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkResilience.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')

    function New-SocketFailure
    {
        param([System.Net.Sockets.SocketError]$Code, [string]$Message = 'request failed')
        [System.Net.Http.HttpRequestException]::new($Message, [System.Net.Sockets.SocketException]::new([int]$Code))
    }

    # An Azure answer with an HTTP status, built the same way on every .NET the tool
    # runs on (the HttpRequestException constructor that takes a status is .NET 5+).
    function New-StatusFailure
    {
        param([int]$Status, [string]$Message = 'request failed', [System.Exception]$Inner)
        $Ex = [System.Net.Http.HttpRequestException]::new($Message, $Inner)
        $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue $Status -Force
        $Ex
    }

    # A local server that answers one request with $Status (port 0: the OS picks a free one).
    function Start-RdaTestHttpAnswer
    {
        param([int]$Status, [string]$Headers = '', [string]$Body = '')
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Job = Start-ThreadJob -ArgumentList $Listener, $Status, $Headers, $Body -ScriptBlock {
            param($Server, $Code, $Extra, $Text)
            $Client = $Server.AcceptTcpClient()
            $Stream = $Client.GetStream()
            $Buffer = [byte[]]::new(4096)
            $null = $Stream.Read($Buffer, 0, $Buffer.Length)
            $Bytes = [System.Text.Encoding]::ASCII.GetBytes(('HTTP/1.1 {0} Test{1}{2}Content-Length: {3}{1}Connection: close{1}{1}{4}' -f [string]($Code), [string]("`r`n"), [string]($Extra), [string]([System.Text.Encoding]::ASCII.GetByteCount([string]$Text)), [string]($Text)))
            foreach ($Byte in $Bytes) { $Stream.WriteByte($Byte) }
            $Client.Close()
        }
        [pscustomobject]@{ Listener = $Listener; Job = $Job; Uri = ('http://127.0.0.1:{0}/' -f [string]($Listener.LocalEndpoint.Port)) }
    }
}

Describe 'Invoke-RdaBoundedCommand' {

    It 'uses one pool for the whole process, from every ForEach-Object -Parallel runspace' {
        $Common = Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'
        $Before = @(Get-Runspace).Count
        # Four runspaces, one call each, a little apart, so one pool serves them all
        # with one runspace; a pool per parallel runspace would leave four open.
        $Answers = @(1..4 | ForEach-Object -ThrottleLimit 4 -Parallel {
                . $using:Common
                [System.Threading.Thread]::Sleep(400 * $_)
                Invoke-RdaBoundedCommand -CommandName 'Get-Random' -Parameters @{ Minimum = 5; Maximum = 6 } -TimeoutSeconds 30
            })
        $Answers | Should -Be @(5, 5, 5, 5)
        (@(Get-Runspace).Count - $Before) | Should -BeLessOrEqual 2
        (Get-RdaBoundedCallState).Pools.ContainsKey('Microsoft.PowerShell.Utility') | Should -BeTrue
    }

    It 'returns what the cmdlet returns' {
        Invoke-RdaBoundedCommand -CommandName 'Get-Random' -Parameters @{ Minimum = 5; Maximum = 6 } -TimeoutSeconds 30 | Should -Be 5
    }

    It 'throws the cmdlet''s own error, not a wrapper' {
        $Missing = Join-Path $TestDrive 'not-there.txt'
        { Invoke-RdaBoundedCommand -CommandName 'Get-Item' -Parameters @{ LiteralPath = $Missing } -TimeoutSeconds 30 } |
            Should -Throw -ExceptionType ([System.Management.Automation.ItemNotFoundException])
    }

    It 'gives up a call stuck on a connection that never answers, within its limit, without blocking the caller' {
        # A local socket that accepts the connection and never sends a byte: the
        # request waits on a read that never returns, as on a dead connection.
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        try
        {
            $Uri = 'http://127.0.0.1:{0}/' -f [string]($Listener.LocalEndpoint.Port)
            $Before = (Get-RdaAbandonedCallQueue -Kind Runspace).Count
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            { Invoke-RdaBoundedCommand -CommandName 'Invoke-WebRequest' -Parameters @{ Uri = $Uri } -TimeoutSeconds 2 } |
                Should -Throw -ExceptionType ([System.TimeoutException])
            $Clock.Elapsed.TotalSeconds | Should -BeLessThan 10
            (Get-RdaAbandonedCallQueue -Kind Runspace).Count | Should -Be ($Before + 1)
        }
        finally
        {
            $Listener.Stop()
        }
    }

    It 'stops counting a given-up call as stuck once it ends, so it no longer holds a slot' {
        # A call that ignores a stop request (as an Az cmdlet blocked on a dead socket
        # does) until the test releases it.
        $Release = [System.Threading.ManualResetEventSlim]::new($false)
        $Shell = [powershell]::Create().AddScript({ param($Gate) $Gate.Wait() }).AddArgument($Release)
        $null = $Shell.BeginInvoke()
        # Stopped before it starts, it would end at once: wait until it runs (then it stays 'Stopping').
        $Deadline = [datetime]::UtcNow.AddSeconds(10)
        while ([string]$Shell.InvocationStateInfo.State -ne 'Running' -and [datetime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 50 }
        Start-Sleep -Milliseconds 200
        $null = $Shell.BeginStop($null, $null)
        $Before = Get-RdaStuckCallCount -Kind Runspace
        (Get-RdaAbandonedCallQueue -Kind Runspace).Enqueue($Shell)
        Get-RdaStuckCallCount -Kind Runspace | Should -Be ($Before + 1)
        $Release.Set()
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        while ((Get-RdaStuckCallCount -Kind Runspace) -gt $Before -and [datetime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 100 }
        Get-RdaStuckCallCount -Kind Runspace | Should -Be $Before
    }

    It 'runs a function (a test stand-in or mock) in this runspace' {
        function Get-RdaTestStandIn { param($Value) "seen $Value" }
        Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestStandIn' -Parameters @{ Value = 7 } -TimeoutSeconds 1 | Should -Be 'seen 7'
    }

    It 'does not run a cmdlet that takes -DefaultProfile when no Azure context can be read' {
        # Get-Command answers for a cmdlet with -DefaultProfile; a stand-in Get-AzContext returns none.
        function Get-AzContext { $null }
        Mock Get-Command -ParameterFilter { $Name -eq 'Get-RdaTestAzCmdlet' } -MockWith {
            [pscustomobject]@{ Name = 'Get-RdaTestAzCmdlet'; CommandType = 'Cmdlet'; ModuleName = 'Az.Test'; Module = $null; Parameters = @{ DefaultProfile = $true; ErrorAction = $true } }
        }
        { Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestAzCmdlet' -TimeoutSeconds 5 } | Should -Throw -ExceptionType ([System.InvalidOperationException])
    }

    Context 'a compiled cmdlet with -DefaultProfile (the bounded compiled-cmdlet path)' {

        BeforeAll {
            # Functions and Pester mocks run inline, so only a real binary cmdlet in a
            # module with a path goes through the runspace pool, the module import and
            # the context handover. This one is built here and needs no Az module: it
            # returns the context it received and the runspace it ran in, writes an
            # error, or blocks until the test opens its gate, which models a cmdlet
            # that does not cooperate with a stop request. The wait also expires
            # after 60 seconds, so a broken timeout fails the test instead of
            # hanging the run.
            # The kill switch would send the cmdlet inline; these tests need the pool.
            $script:SavedBoundedCalls = $env:RDA_BOUNDED_CALLS
            $env:RDA_BOUNDED_CALLS = $null
            # A loaded assembly stays loaded for the life of the process, and
            # Remove-Module does not unload it. Add-Type cannot build the same type
            # name twice, so each run gets a new namespace. The DLL lives in its own
            # temp folder, not in TestDrive, because Windows cannot delete a loaded
            # DLL and Pester's TestDrive teardown would then fail.
            $Namespace = 'RdaTestBounded{0}' -f [string]([guid]::NewGuid().ToString('N'))
            $Source = @'
using System.Management.Automation;
using System.Threading;
namespace RDA_NAMESPACE
{
    [Cmdlet(VerbsCommon.Get, "RdaTestBoundedCall")]
    public class GetRdaTestBoundedCallCommand : PSCmdlet
    {
        public static readonly ManualResetEventSlim Gate = new ManualResetEventSlim(false);
        public static readonly ManualResetEventSlim Entered = new ManualResetEventSlim(false);
        [Parameter] public object DefaultProfile { get; set; }
        [Parameter] public string Mode { get; set; }
        protected override void ProcessRecord()
        {
            if (Mode == "Fail")
            {
                WriteError(new ErrorRecord(new System.IO.InvalidDataException("made-up failure"), "RdaTestFailure", ErrorCategory.InvalidData, null));
                return;
            }
            if (Mode == "Warn")
            {
                WriteWarning("made-up warning");
            }
            if (Mode == "Block")
            {
                Entered.Set();
                Gate.Wait(60000);
            }
            var Result = new PSObject();
            Result.Properties.Add(new PSNoteProperty("Context", DefaultProfile));
            Result.Properties.Add(new PSNoteProperty("RunspaceId", System.Management.Automation.Runspaces.Runspace.DefaultRunspace.InstanceId));
            WriteObject(Result);
        }
    }
}
'@
            $script:BinaryModuleDirectory = Join-Path ([IO.Path]::GetTempPath()) ('rda-bounded-{0}' -f [string]([guid]::NewGuid().ToString('N')))
            $null = New-Item -Path $script:BinaryModuleDirectory -ItemType Directory
            $DllPath = Join-Path $script:BinaryModuleDirectory ('{0}.dll' -f [string]($Namespace))
            Add-Type -TypeDefinition $Source.Replace('RDA_NAMESPACE', $Namespace) -OutputAssembly $DllPath -OutputType Library
            $script:TestModule = Import-Module -Name $DllPath -PassThru -Force
            $Type = (Get-Command -Name 'Get-RdaTestBoundedCall').ImplementingType
            $script:Gate = $Type::Gate
            $script:Entered = $Type::Entered
        }

        AfterAll {
            try
            {
                if ($null -ne $script:Gate)
                {
                    $script:Gate.Set()
                }
                if ($null -ne $script:TestModule)
                {
                    Remove-Module -ModuleInfo $script:TestModule -Force -ErrorAction SilentlyContinue
                }
                # Windows keeps this directory because the loaded DLL cannot be deleted
                # until the PowerShell process exits.
                if (-not $IsWindows -and $null -ne $script:BinaryModuleDirectory)
                {
                    Remove-Item -LiteralPath $script:BinaryModuleDirectory -Recurse -Force -ErrorAction SilentlyContinue
                }
            }
            finally
            {
                $env:RDA_BOUNDED_CALLS = $script:SavedBoundedCalls
            }
        }

        It 'runs the bounded cmdlet path with its context and timeout' {
            # A made-up context: the helper reads it from Get-AzContext, as in a run.
            $MadeUpContext = @{ Name = 'made-up context' }
            function Get-AzContext
            {
                $MadeUpContext
            }
            $Answer = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestBoundedCall' -TimeoutSeconds 30
            (Get-Command -Name 'Get-RdaTestBoundedCall').CommandType | Should -Be 'Cmdlet'
            @($Answer).Count | Should -Be 1
            $Answer.RunspaceId | Should -Not -Be ([runspace]::DefaultRunspace.InstanceId)
            [object]::ReferenceEquals($Answer.Context, $MadeUpContext) | Should -BeTrue

            $script:Gate.Reset()
            $script:Entered.Reset()
            $StuckBefore = Get-RdaStuckCallCount -Kind Runspace
            try
            {
                $Clock = [System.Diagnostics.Stopwatch]::StartNew()
                $Thrown = $null
                try
                {
                    Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestBoundedCall' -Parameters @{ Mode = 'Block' } -TimeoutSeconds 2
                }
                catch
                {
                    $Thrown = $_.Exception
                }
                $Elapsed = $Clock.Elapsed.TotalSeconds
                $Elapsed | Should -BeGreaterThan 1
                $Elapsed | Should -BeLessThan 30
                $Thrown | Should -BeOfType ([System.TimeoutException])
                Test-RdaBoundedTimeout -Exception $Thrown | Should -BeTrue
                # Proves the time limit hit the cmdlet while it ran, not a slow start.
                $script:Entered.IsSet | Should -BeTrue
                # The given-up call must be tracked while it still holds a runspace;
                # otherwise the wait below would pass without proving anything.
                Get-RdaStuckCallCount -Kind Runspace | Should -Be ($StuckBefore + 1)
            }
            finally
            {
                # Lets the given-up call end and waits until it holds no runspace,
                # so later tests start with a free pool.
                $script:Gate.Set()
                $Deadline = [datetime]::UtcNow.AddSeconds(20)
                while ((Get-RdaStuckCallCount -Kind Runspace) -gt $StuckBefore -and [datetime]::UtcNow -lt $Deadline)
                {
                    Start-Sleep -Milliseconds 100
                }
            }
            Get-RdaStuckCallCount -Kind Runspace | Should -Be $StuckBefore
        }

        It 'throws the compiled cmdlet''s own error from the other runspace' {
            function Get-AzContext
            {
                @{ Name = 'made-up context' }
            }
            $Thrown = { Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestBoundedCall' -Parameters @{ Mode = 'Fail' } -TimeoutSeconds 30 } |
                Should -Throw -ExceptionType ([System.IO.InvalidDataException]) -PassThru
            $Thrown.Exception.Message | Should -BeExactly 'made-up failure'
        }

        It 'hands back the warnings of the cmdlet, and its non-terminating errors without throwing, when asked for them' {
            function Get-AzContext
            {
                @{ Name = 'made-up context' }
            }
            $Warnings = [System.Collections.Generic.List[object]]::new()
            $Errors = [System.Collections.Generic.List[object]]::new()
            $Answer = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestBoundedCall' -Parameters @{ Mode = 'Warn' } -TimeoutSeconds 30 -Warnings $Warnings
            @($Answer).Count | Should -Be 1
            @($Warnings | ForEach-Object { [string]$_ }) | Should -Be @('made-up warning')
            { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestBoundedCall' -Parameters @{ Mode = 'Fail' } -TimeoutSeconds 30 -Errors $Errors } | Should -Not -Throw
            @($Errors).Count | Should -Be 1
            [string]$Errors[0].Exception.Message | Should -BeExactly 'made-up failure'
        }

        It 'does not hand the Azure context to a cmdlet that changes it (-ChangesProcessContext)' {
            function Get-AzContext
            {
                @{ Name = 'made-up context' }
            }
            $Answer = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestBoundedCall' -TimeoutSeconds 30 -ChangesProcessContext
            $Answer.Context | Should -BeNullOrEmpty
        }
    }

    It 'writes its time limit with a dot, whatever the culture of the caller' {
        $Saved = [cultureinfo]::CurrentCulture
        try
        {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('de-DE')
            (0.5).ToString() | Should -Be '0,5' -Because 'this test needs a culture that writes a comma'
            $Thrown = try { Invoke-RdaBoundedCommand -CommandName 'Wait-Event' -Parameters @{ SourceIdentifier = 'rda-culture-never-raised'; Timeout = 3 } -TimeoutSeconds 0.5 } catch { $_.Exception }
        }
        finally
        {
            [cultureinfo]::CurrentCulture = $Saved
        }
        $Thrown | Should -BeOfType ([System.TimeoutException])
        $Thrown.Message | Should -BeExactly 'Wait-Event did not answer within 0.5 s'
    }

    It 'collects the warnings of a function run here, when asked for them' {
        function Get-RdaTestWarns { [CmdletBinding()] [OutputType([string])] param() Write-Warning 'made-up warning'; 'answer' }
        $Warnings = [System.Collections.Generic.List[object]]::new()
        Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestWarns' -TimeoutSeconds 1 -Warnings $Warnings | Should -Be 'answer'
        @($Warnings | ForEach-Object { [string]$_ }) | Should -Be @('made-up warning')
    }

    It 'replaces the pools once 8 given-up calls are counted, and counts from 0 again' {
        $null = Invoke-RdaBoundedCommand -CommandName 'Get-Random' -Parameters @{ Minimum = 1; Maximum = 2 } -TimeoutSeconds 30
        $State = Get-RdaBoundedCallState
        $Old = $State.Pools['Microsoft.PowerShell.Utility']
        $Old | Should -Not -BeNullOrEmpty
        $State.Abandoned = 8
        $null = Invoke-RdaBoundedCommand -CommandName 'Get-Random' -Parameters @{ Minimum = 1; Maximum = 2 } -TimeoutSeconds 30
        (Get-RdaBoundedCallState).Abandoned | Should -Be 0
        [object]::ReferenceEquals((Get-RdaBoundedCallState).Pools['Microsoft.PowerShell.Utility'], $Old) | Should -BeFalse
    }

    It 'refuses a time limit that is not a positive number of seconds' -ForEach @(@{ Seconds = 0 }, @{ Seconds = -5 }) {
        { Invoke-RdaBoundedCommand -CommandName 'Get-Random' -TimeoutSeconds $Seconds } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
    }

    It 'runs the cmdlet here, without a limit, when RDA_BOUNDED_CALLS is 0' {
        $Saved = $env:RDA_BOUNDED_CALLS
        try
        {
            $env:RDA_BOUNDED_CALLS = '0'
            $Before = (Get-RdaAbandonedCallQueue -Kind Runspace).Count
            # Get-Variable finds the caller's $Saved only when the call runs in this runspace.
            (Invoke-RdaBoundedCommand -CommandName 'Get-Variable' -Parameters @{ Name = 'Saved'; ValueOnly = $true } -TimeoutSeconds 1) | Should -Be $Saved
            (Get-RdaAbandonedCallQueue -Kind Runspace).Count | Should -Be $Before
        }
        finally
        {
            $env:RDA_BOUNDED_CALLS = $Saved
        }
    }

    It 'warns once a run that the time limits are off, and never when they are on' {
        $Saved = $env:RDA_BOUNDED_CALLS
        Mock Write-Log { }
        $IsLine = { $Severity -eq 'Warning' -and ([string]$Message).StartsWith('The environment variable RDA_BOUNDED_CALLS is 0, so the Azure calls have no time limit', [System.StringComparison]::Ordinal) }
        try
        {
            $env:RDA_BOUNDED_CALLS = $null
            Reset-RdaNetworkState
            $null = Invoke-RdaBoundedCommand -CommandName 'Get-Random' -TimeoutSeconds 60
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter $IsLine
            $env:RDA_BOUNDED_CALLS = '0'
            foreach ($I in 1..3) { $null = Invoke-RdaBoundedCommand -CommandName 'Get-Random' -TimeoutSeconds 60 }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter $IsLine
            # The next run in the same session says it again.
            Reset-RdaNetworkState
            foreach ($I in 1..3) { $null = Invoke-RdaBoundedCommand -CommandName 'Get-Random' -TimeoutSeconds 60 }
            Should -Invoke Write-Log -Times 2 -Exactly -ParameterFilter $IsLine
        }
        finally
        {
            $env:RDA_BOUNDED_CALLS = $Saved
            Reset-RdaNetworkState
        }
    }
}

Describe 'Get-RdaCallTimeoutSeconds' {

    It 'names <Seconds> s for a call of kind <Kind>' -ForEach @(
        @{ Kind = 'Graph'; Seconds = 120 }
        @{ Kind = 'Consumption'; Seconds = 180 }
        @{ Kind = 'Collector'; Seconds = 300 }
        @{ Kind = 'Probe'; Seconds = 15 }
    ) {
        Get-RdaCallTimeoutSeconds -Kind $Kind | Should -Be $Seconds
    }

    It 'refuses a kind it does not know' {
        { Get-RdaCallTimeoutSeconds -Kind 'Other' } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
    }
}

Describe 'Metrics.ps1 when RDA_BOUNDED_CALLS is 0' {

    It 'does not abandon a metric because of time when bounded calls are off' {
        # RDA_BOUNDED_CALLS=0 is the promised way back to running without time limits,
        # so it must cover the metric requests too, not only Invoke-RdaBoundedCommand.
        # The stand-in Get-AzMetric holds each call past the 1 s metric limit, then answers.
        $ModuleDir = Join-Path $TestDrive 'killswitch-modules/Az.Monitor'
        New-Item -ItemType Directory -Path $ModuleDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $ModuleDir 'Az.Monitor.psm1') -Encoding utf8 -Value @'
function Get-AzMetric
{
    [CmdletBinding()]
    param([string]$ResourceId, [string[]]$MetricName, [datetime]$StartTime, [datetime]$EndTime, [timespan]$TimeGrain, [string]$AggregationType, $DefaultProfile)
    Start-Sleep -Seconds 3
    foreach ($Name in @($MetricName))
    {
        [PSCustomObject]@{ Id = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name; Name = [PSCustomObject]@{ Value = $Name; LocalizedValue = $Name }; Data = @([PSCustomObject]@{ TimeStamp = $StartTime; Average = 1.0; Maximum = 1.0; Minimum = 1.0; Total = 1.0; Count = 1.0 }) }
    }
}
Export-ModuleMember -Function Get-AzMetric
'@
        $OutDir = Join-Path $TestDrive 'killswitch'
        New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
        $Runner = Join-Path $TestDrive 'run-metrics-killswitch.ps1'
        Set-Content -LiteralPath $Runner -Encoding utf8 -Value @'
param([string]$MetricsScript, [string]$CommonFunctions, [string]$ModuleRoot, [string]$OutDir)
$env:PSModulePath = $ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath
. $CommonFunctions
function Get-AzContext
{
    return $null
}
$ErrorActionPreference = 'Stop'
$Global:DebugLogFile = Join-Path $OutDir 'debug.log'
$ProgressPreference = 'SilentlyContinue'
$SubscriptionId = '12345678-1234-1234-1234-123456789012'
$Disk = [PSCustomObject]@{ TYPE = 'microsoft.compute/disks'; Id = '/subscriptions/{0}/resourceGroups/rg-test/providers/Microsoft.Compute/disks/disk-01' -f $SubscriptionId; subscriptionId = $SubscriptionId; ResourceGroup = 'rg-test'; Name = 'disk-01'; Location = 'westeurope'; ManagedBy = '/subscriptions/{0}/resourceGroups/rg-test/providers/Microsoft.Compute/virtualMachines/vm-owner' -f $SubscriptionId }
try
{
    $null = & $MetricsScript -Subscriptions @([PSCustomObject]@{ id = $SubscriptionId; Name = 'test-subscription' }) -Resources @($Disk) -Task 'Processing' -ConcurrencyLimit 2 -MetricsCallTimeoutSeconds 1 -FilePath (Join-Path $OutDir 'Metrics_test') -Obfuscate $false *>&1
}
catch
{
    [Console]::Error.WriteLine($_.Exception.Message)
    [Environment]::Exit(1)
}
[Environment]::Exit(0)
'@
        # A fresh pwsh with the switch set, and a deadline of its own so a hang fails the test.
        $Start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($Arg in @('-NoProfile', '-NonInteractive', '-File', $Runner, '-MetricsScript', (Join-Path $script:RepoRoot 'Extension/Metrics.ps1'), '-CommonFunctions', (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'), '-ModuleRoot', (Split-Path $ModuleDir -Parent), '-OutDir', $OutDir))
        {
            $Start.ArgumentList.Add($Arg)
        }
        $Start.Environment['RDA_BOUNDED_CALLS'] = '0'
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        $Child = [System.Diagnostics.Process]::Start($Start)
        $StdOutTask = $Child.StandardOutput.ReadToEndAsync()
        $StdErrTask = $Child.StandardError.ReadToEndAsync()
        if (-not $Child.WaitForExit(120000))
        {
            $Child.Kill($true)
            $Child.WaitForExit()
            throw 'The metrics phase did not end within 120 s.'
        }
        $StdOut = $StdOutTask.GetAwaiter().GetResult()
        $StdErr = $StdErrTask.GetAwaiter().GetResult()
        $Child.ExitCode | Should -Be 0 -Because "the metrics child must end cleanly.`nstdout:`n$StdOut`nstderr:`n$StdErr"
        $Lines = @(Get-Content -LiteralPath (Join-Path $OutDir 'debug.log'))
        @($Lines -cmatch 'Timed out after') | Should -HaveCount 0
        @($Lines -cmatch 'Success: [1-9]\d* \| Timeout: 0 \|') | Should -HaveCount 1
    }
}

Describe 'Test-RdaNetworkFailure' {

    It 'is true for <Case>' -ForEach @(
        @{ Case = 'a DNS failure on macOS'; Make = { (New-SocketFailure -Code HostNotFound -Message 'nodename nor servname provided, or not known (management.azure.com:443)') } }
        @{ Case = 'a DNS failure on Linux'; Make = { (New-SocketFailure -Code HostNotFound -Message 'Name or service not known (management.azure.com:443)') } }
        @{ Case = 'a DNS server that is not answering'; Make = { (New-SocketFailure -Code TryAgain) } }
        @{ Case = 'a refused connection'; Make = { (New-SocketFailure -Code ConnectionRefused) } }
        @{ Case = 'a reset connection'; Make = { (New-SocketFailure -Code ConnectionReset) } }
        @{ Case = 'an unreachable network'; Make = { (New-SocketFailure -Code NetworkUnreachable) } }
        @{ Case = 'a call given up on its time limit'; Make = { [System.TimeoutException]::new('Get-UsageAggregates did not answer within 180 s') } }
        @{ Case = 'an HTTP client timeout'; Make = { [System.Threading.Tasks.TaskCanceledException]::new('The request was canceled due to the configured HttpClient.Timeout') } }
        @{ Case = 'a DNS failure inside an AggregateException'; Make = { [System.AggregateException]::new((New-SocketFailure -Code HostNotFound)) } }
        @{ Case = 'a DNS message with no code (Windows wording)'; Make = { [System.Exception]::new('No such host is known.') } }
        @{ Case = 'a DNS message with no code (macOS wording)'; Make = { [System.Exception]::new('request failed: nodename nor servname provided, or not known') } }
        # Read without regard to case and without the culture: under tr-TR a case-blind match that uses the culture reads I and i apart.
        @{ Case = 'a DNS message with no code, in capitals'; Make = { [System.Exception]::new('NO SUCH HOST IS KNOWN.') } }
        # A status of 0 is not an answer of Azure: a sign-in library error has it when its token request got no answer.
        @{ Case = 'a timeout inside an error with a status of 0'; Make = { New-StatusFailure -Status 0 -Message 'Request to the endpoint timed out.' -Inner ([System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.')) } }
        @{ Case = 'a DNS failure inside an error whose response has a status of 0'; Make = { $Ex = [System.Exception]::new('request failed', (New-SocketFailure -Code HostNotFound)); $Ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 0 }) -Force; $Ex } }
        # Nor is a status below 0.
        @{ Case = 'a timeout inside an error with a status below 0'; Make = { New-StatusFailure -Status -1 -Message 'Request to the endpoint timed out.' -Inner ([System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.')) } }
    ) {
        Test-RdaNetworkFailure -Exception (& $Make) | Should -BeTrue
    }

    # A VPN reconnect cuts an answer short (ResponseEnded), and a proxy tunnel whose
    # link was reset carries the SocketException inside. Neither is an answer from Azure.
    # HttpRequestError and these constructors are .NET 8 (PowerShell 7.4) and later.
    It 'waits after <Case>' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) -ForEach @(
        @{ Case = 'a response that ended early'; Make = { [System.Net.Http.HttpIOException]::new([System.Net.Http.HttpRequestError]::ResponseEnded, 'request failed', $null) } }
        @{ Case = 'a proxy tunnel whose link was reset'; Make = { [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'request failed', (New-SocketFailure -Code ConnectionReset), $null) } }
    ) {
        Test-RdaNetworkFailure -Exception (& $Make) | Should -BeTrue
    }

    # PowerShell 7.4 (.NET 8) reports an HTTP proxy refusing CONNECT as a bare
    # ProxyTunnelError and 7.5 (.NET 9) adds the status; a SOCKS handshake that ended
    # early wraps a plain IOException. None proves the network is down (a proxy that asks
    # for a sign-in, HTTP 407, is the exception: ProxySignIn.Tests.ps1), so each call's
    # own short retries handle them instead of the ~10-minute network wait.
    It 'leaves a proxy tunnel failure to the caller''s retries: <Case>' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) -ForEach @(
        @{ Case = 'bare ProxyTunnelError (.NET 8)'; Make = { [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'request failed', $null, $null) } }
        @{ Case = 'ProxyTunnelError with status 403 (.NET 9)'; Make = { [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'request failed', $null, [System.Net.HttpStatusCode]::Forbidden) } }
        @{ Case = 'SOCKS handshake that ended early'; Make = { [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'request failed', [System.IO.IOException]::new('handshake ended early'), $null) } }
    ) {
        Test-RdaNetworkFailure -Exception (& $Make) | Should -BeFalse
    }

    It 'is false for <Case>' -ForEach @(
        @{ Case = 'HTTP 403 (access)'; Make = { New-StatusFailure -Status 403 -Message 'Forbidden' } }
        @{ Case = 'HTTP 401 (sign-in)'; Make = { New-StatusFailure -Status 401 -Message 'Unauthorized' } }
        @{ Case = 'HTTP 429 (throttled)'; Make = { New-StatusFailure -Status 429 -Message 'Too many requests' } }
        @{ Case = 'HTTP 503 (Azure failed)'; Make = { New-StatusFailure -Status 503 -Message 'Service unavailable' } }
        @{ Case = 'a timeout text inside an HTTP 504 answer'; Make = { New-StatusFailure -Status 504 -Message 'The operation has timed out' -Inner ([System.TimeoutException]::new('x')) } }
        @{ Case = 'a status of 0 with no network failure inside'; Make = { New-StatusFailure -Status 0 -Message 'AADSTS50076: You must use multi-factor authentication.' } }
        # A status above 0 is an answer of Azure, whatever is inside the error. Each of these holds a timeout, which
        # with no status (or a status of 0) is a failure of the network.
        @{ Case = 'a status under 400 (302) over a timeout'; Make = { New-StatusFailure -Status 302 -Message 'Found' -Inner ([System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.')) } }
        @{ Case = 'a status that is no number over a timeout'; Make = { $Ex = [System.Exception]::new('request failed', [System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.')); $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue 'not a number' -Force; $Ex } }
        @{ Case = 'a response with status 403 over a timeout'; Make = { $Ex = [System.Exception]::new('request failed', [System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.')); $Ex | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 403 }) -Force; $Ex } }
        @{ Case = 'a named status (HttpStatusCode Forbidden) over a timeout'; Make = { $Ex = [System.Exception]::new('request failed', [System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.')); $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([System.Net.HttpStatusCode]::Forbidden) -Force; $Ex } }
        @{ Case = 'a status given as its name (the text Forbidden) over a timeout'; Make = { $Ex = [System.Exception]::new('request failed', [System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.')); $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue 'Forbidden' -Force; $Ex } }
        @{ Case = 'a socket code that is not a network loss'; Make = { (New-SocketFailure -Code AccessDenied -Message 'no such host is known') } }
        @{ Case = 'an error that names no network failure'; Make = { [System.Exception]::new('The usage service returned an error for this page') } }
        @{ Case = 'no exception'; Make = { $null } }
    ) {
        Test-RdaNetworkFailure -Exception (& $Make) | Should -BeFalse
    }
}

Describe 'Wait-RdaNetworkRecovery' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        $script:Waits = [System.Collections.Generic.List[int]]::new()
        Mock Write-Log { }
        Mock Start-Sleep { $script:Waits.Add([int]$Seconds) }
    }

    AfterAll {
        $Global:RdaNetworkDown = $false
    }

    It 'returns true when Azure answers again, after the 15 s and 30 s waits' {
        $script:Checks = 0
        Mock Test-RdaAzureEndpoint {
            $script:Checks++
            if ($script:Checks -lt 2) { return [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
            [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null }
        }
        Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeTrue
        @($script:Waits) | Should -Be @(15, 30)
        $Global:RdaNetworkDown | Should -BeFalse
    }

    It 'returns false after the 10-minute budget and marks the network down' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
        @($script:Waits) | Should -Be @(15, 30, 60, 120, 120, 120, 120)
        ($script:Waits | Measure-Object -Sum).Sum | Should -BeLessOrEqual 600
        Should -Invoke Test-RdaAzureEndpoint -Times 7 -Exactly
        $Global:RdaNetworkDown | Should -BeTrue
    }

    It 'ignores a schedule with no usable wait instead of looping without end' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(0) -BudgetSeconds 60 | Should -BeFalse
        @($script:Waits) | Should -Be @(15, 30)
    }

    It 'returns false at once, without waiting, once the network is marked down' {
        $Global:RdaNetworkDown = $true
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
        $script:Waits.Count | Should -Be 0
        Should -Invoke Test-RdaAzureEndpoint -Times 0 -Exactly
    }

    It 'says it pauses this stream in a stream process, and this run otherwise' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        try
        {
            $Global:RdaStreamProcess = $true
            $null = Wait-RdaNetworkRecovery -Activity 'a test call'
            Reset-RdaNetworkState
            $null = Wait-RdaNetworkRecovery -Activity 'a test call'
        }
        finally
        {
            Reset-RdaNetworkState
        }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).EndsWith('; pausing this stream. No subscription attempt is counted.', [System.StringComparison]::OrdinalIgnoreCase) }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).EndsWith('; pausing this run. No subscription attempt is counted.', [System.StringComparison]::OrdinalIgnoreCase) }
    }

    It 'says in its first line that the call ran out of this tool''s own time limit, when that started the wait' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        $Limit = [System.TimeoutException]::new('Get-AzSubscription did not answer within 2 s')
        $Limit.Data['RdaBoundedTimeout'] = $true
        $Limit.Data['RdaBoundedTimeoutSeconds'] = 2
        $null = Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(30) -BudgetSeconds 60 -Exception $Limit
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).Contains('did not answer within 2 s (this tool''s time limit for the call)', [System.StringComparison]::Ordinal) }
    }

    It 'names the time it waited, as minutes and seconds, when it gives up' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
        Reset-RdaNetworkState
        Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(30) -BudgetSeconds 60 | Should -BeFalse
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Error' -and ([string]$Message) -cmatch '^\[network\] Azure could not be reached for \d\d:\d\d; stopping safely\. Once Azure can be reached, run the command this run prints at its end to go on\.$' }
    }

    # A caller (or its profile) may run under strict mode, where reading an
    # undefined variable throws. A fresh top-level run must still reach the
    # network wait, or the current subscription is counted as failed.
    It 'does not fail under strict mode in a fresh top-level run' {
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        Remove-Variable -Name RdaStreamProcess -Scope Global -ErrorAction SilentlyContinue
        Reset-RdaNetworkState
        try
        {
            Set-StrictMode -Version Latest
            { $null = Wait-RdaNetworkRecovery -Activity 'a test call' } | Should -Not -Throw
        }
        finally
        {
            Set-StrictMode -Off
        }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).EndsWith('; pausing this run. No subscription attempt is counted.', [System.StringComparison]::OrdinalIgnoreCase) }
    }
}

Describe 'Test-RdaAzureEndpoint' {

    It 'counts an Azure answer (HTTP <Status> with an ARM request id) as the network working' -ForEach @(@{ Status = 400 }, @{ Status = 401 }, @{ Status = 200 }) {
        $Server = Start-RdaTestHttpAnswer -Status $Status -Headers "x-ms-request-id: 00000000-0000-0000-0000-000000000000`r`n"
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Server.Uri -TimeoutSeconds 10 -NoProxy
            $Probe.Ok | Should -BeTrue
            $Probe.Status | Should -Be $Status
        }
        finally
        {
            $null = Wait-Job -Job $Server.Job -Timeout 10
            $Server.Listener.Stop()
        }
    }

    It 'rejects an answer excluded by the endpoint rule (<Case>)' -ForEach @(
        @{ Case = 'HTTP 407'; Status = 407; Headers = '' }
        @{ Case = 'HTTP 407 with an ARM request id'; Status = 407; Headers = "x-ms-request-id: 1`r`n" }
        @{ Case = 'HTTP 408 with an ARM request id'; Status = 408; Headers = "x-ms-request-id: 1`r`n" }
        @{ Case = 'HTTP 502 without an ARM request id'; Status = 502; Headers = '' }
        @{ Case = 'a redirect with an ARM request id'; Status = 302; Headers = "x-ms-request-id: 1`r`nLocation: http://portal.example/`r`n" }
        @{ Case = 'HTTP 504'; Status = 504; Headers = '' }
        @{ Case = 'a redirect to a portal'; Status = 302; Headers = "Location: http://portal.example/`r`n" }
        @{ Case = 'HTTP 200 without an ARM request id'; Status = 200; Headers = '' }
        @{ Case = 'HTTP 400 without an ARM request id'; Status = 400; Headers = '' }
        @{ Case = 'HTTP 401 without an ARM request id'; Status = 401; Headers = '' }
        @{ Case = 'HTTP 403 without an ARM request id'; Status = 403; Headers = '' }
        @{ Case = 'HTTP 429 without an ARM request id'; Status = 429; Headers = '' }
    ) {
        $Server = Start-RdaTestHttpAnswer -Status $Status -Headers $Headers
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Server.Uri -TimeoutSeconds 10 -NoProxy
            $Probe.Ok | Should -BeFalse
            $Probe.Status | Should -Be $Status
            # The reason must say whether Azure answered, so an operator is not sent to
            # check a proxy when Azure itself sent the redirect, 407 or 408.
            if ($Headers -cmatch 'x-ms-request-id')
            {
                $Probe.Failure | Should -Match 'Azure answered'
            }
            else
            {
                $Probe.Failure | Should -MatchExactly 'no ARM request id or error response, so this response does not prove Azure answered'
            }
        }
        finally
        {
            $null = Wait-Job -Job $Server.Job -Timeout 10
            $Server.Listener.Stop()
        }
    }

    # Azure Resource Manager answers a failed request with its error response, a JSON
    # object whose "error" holds a "code" string; a cloud or proxy may send it without
    # the request id headers.
    It 'counts an ARM error response without request id headers as the network working (HTTP <Status>)' -ForEach @(@{ Status = 400 }, @{ Status = 401 }, @{ Status = 404 }) {
        $Server = Start-RdaTestHttpAnswer -Status $Status -Headers "Content-Type: application/json; charset=utf-8`r`n" -Body '{"error":{"code":"MissingApiVersionParameter","message":"The api-version query parameter (?api-version=) is required for all requests."}}'
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Server.Uri -TimeoutSeconds 10 -NoProxy
            $Probe.Ok | Should -BeTrue
            $Probe.Status | Should -Be $Status
        }
        finally
        {
            $null = Wait-Job -Job $Server.Job -Timeout 10
            $Server.Listener.Stop()
        }
    }

    It 'rejects an answer without request id headers whose body is not an ARM error response (<Case>)' -ForEach @(
        @{ Case = 'a portal page'; Status = 200; Body = '<html><body>Sign in to the network</body></html>' }
        @{ Case = 'JSON with no error object'; Status = 400; Body = '{"message":"blocked by policy"}' }
        @{ Case = 'an error object with no code'; Status = 403; Body = '{"error":{"message":"blocked"}}' }
        @{ Case = 'an error code that is not text'; Status = 400; Body = '{"error":{"code":7}}' }
        @{ Case = 'a redirect with an ARM error response'; Status = 302; Body = '{"error":{"code":"Moved"}}' }
        @{ Case = 'HTTP 407 with an ARM error response'; Status = 407; Body = '{"error":{"code":"ProxyAuth"}}' }
        @{ Case = 'HTTP 408 with an ARM error response'; Status = 408; Body = '{"error":{"code":"Timeout"}}' }
    ) {
        $Server = Start-RdaTestHttpAnswer -Status $Status -Body $Body
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Server.Uri -TimeoutSeconds 10 -NoProxy
            $Probe.Ok | Should -BeFalse
            $Probe.Status | Should -Be $Status
        }
        finally
        {
            $null = Wait-Job -Job $Server.Job -Timeout 10
            $Server.Listener.Stop()
        }
    }

    It 'accepts an ARM 503 as transport recovery' {
        # Azure answered, so the network is back; the API retry code handles the 503.
        $Server = Start-RdaTestHttpAnswer -Status 503 -Headers "x-ms-request-id: 00000000-0000-0000-0000-000000000000`r`n"
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Server.Uri -TimeoutSeconds 10 -NoProxy
            $Probe.Ok | Should -BeTrue
            $Probe.Status | Should -Be 503
        }
        finally
        {
            $null = Wait-Job -Job $Server.Job -Timeout 10
            $Server.Listener.Stop()
        }
    }

    It 'keeps the endpoint rule text aligned with accepted statuses' {
        # The rule comments must not say that most HTTP answers prove Azure is
        # reachable: the code needs ARM's own answer (its request id or error response).
        $Text = Get-Content -Raw -LiteralPath (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        $Source = (Get-Command -Name 'Test-RdaAzureEndpoint').Definition
        $Source | Should -Not -MatchExactly 'Any other status is Azure Resource Manager answering'
        $Text | Should -Not -Match 'An HTTP answer other than 407, 408 or 5xx'
    }

    It 'names the TCP step when nothing listens on the port' {
        # A port the OS just handed out and that was closed again: the connection is refused locally.
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Port = $Listener.LocalEndpoint.Port
        $Listener.Stop()
        $Probe = Test-RdaAzureEndpoint -Uri ('http://127.0.0.1:{0}/' -f [string]($Port)) -TimeoutSeconds 10 -NoProxy
        $Probe.Ok | Should -BeFalse
        $Probe.Failure | Should -MatchExactly 'TCP 443 failed|HTTPS failed'
    }

    It 'writes its time limit with a dot, whatever the culture of the caller' {
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Saved = [cultureinfo]::CurrentCulture
        try
        {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('de-DE')
            $Probe = Test-RdaAzureEndpoint -Uri ('http://127.0.0.1:{0}/' -f [string]($Listener.LocalEndpoint.Port)) -TimeoutSeconds 0.5 -NoProxy
        }
        finally
        {
            [cultureinfo]::CurrentCulture = $Saved
            $Listener.Stop()
        }
        $Probe.Ok | Should -BeFalse
        $Probe.Failure | Should -BeExactly 'no answer within 0.5 s'
    }
}

Describe 'Reset-RdaNetworkState and Test-RdaNetworkDown' {

    AfterEach {
        Reset-RdaNetworkState
    }

    It 'clears the network mark and the stream marker' {
        $Global:RdaNetworkDown = $true
        $Global:RdaStreamProcess = $true
        Test-RdaNetworkDown | Should -BeTrue
        Reset-RdaNetworkState
        Test-RdaNetworkDown | Should -BeFalse
        $Global:RdaStreamProcess | Should -BeFalse
    }

    It 'reads as not down when nothing has set the mark, under strict mode' {
        Remove-Variable -Name RdaNetworkDown -Scope Global -ErrorAction SilentlyContinue
        try
        {
            Set-StrictMode -Version Latest
            Test-RdaNetworkDown | Should -BeFalse
        }
        finally
        {
            Set-StrictMode -Off
        }
    }
}

Describe 'Test-RdaBoundedTimeout' {

    It 'is true only for the time limit of Invoke-RdaBoundedCommand' {
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        try
        {
            $Own = try { Invoke-RdaBoundedCommand -CommandName 'Invoke-WebRequest' -Parameters @{ Uri = ('http://127.0.0.1:{0}/' -f [string]($Listener.LocalEndpoint.Port)) } -TimeoutSeconds 1 } catch { $_.Exception }
        }
        finally
        {
            $Listener.Stop()
        }
        Test-RdaBoundedTimeout -Exception $Own | Should -BeTrue
        Test-RdaBoundedTimeout -Exception ([System.TimeoutException]::new('a timeout from elsewhere')) | Should -BeFalse
    }
}

Describe 'Get-RdaVmSizeSkus' {

    BeforeAll {
        # Stand-ins for Mock to replace, so the suite needs no Az module.
        function Get-AzComputeResourceSku { param($Location, $DefaultProfile) }
        function Get-AzContext { param() }
        # Get-IncompleteDataReason: how the wrappers decide a subscription stays on the retry list.
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
    }

    BeforeEach {
        $Global:RdaVmSizeSkuCache = @{}
        $Global:RdaNetworkDown = $false
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-a' } } }
    }

    AfterAll {
        $Global:RdaVmSizeSkuCache = $null
        $Global:RdaNetworkDown = $false
    }

    It 'returns every SKU as its own item, so a collector reads each size' {
        Mock Get-AzComputeResourceSku { @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' }, [pscustomobject]@{ Name = 'Standard_D4'; ResourceType = 'virtualMachines' }, [pscustomobject]@{ Name = 'disk'; ResourceType = 'disks' }) }
        $Skus = @(Get-RdaVmSizeSkus -Location 'westeurope')
        $Skus.Count | Should -Be 2
        $Skus[0].Name | Should -Be 'Standard_D2'
        $Skus[1].Name | Should -Be 'Standard_D4'
    }

    It 'asks once per subscription and region, for both collectors' {
        Mock Get-AzComputeResourceSku { @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' }) }
        $null = Get-RdaVmSizeSkus -Location 'westeurope'
        $null = Get-RdaVmSizeSkus -Location 'WestEurope'
        Should -Invoke Get-AzComputeResourceSku -Times 1 -Exactly
    }

    It 'holds the other regions for a while after the network failed twice, then asks them again' {
        # A lost network is temporary: the other regions are held for a few minutes,
        # not marked unavailable for the run, and asked again once the hold ends.
        $Global:MetricsFailedSubs = @()
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        Mock Get-AzComputeResourceSku {
            if ($Location -eq 'westeurope') { throw [System.TimeoutException]::new('no answer') }
            @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' })
        }
        Get-RdaVmSizeSkus -Location 'westeurope' | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'westeurope' } -Times 2 -Exactly
        Should -Invoke Test-RdaAzureEndpoint -Times 1 -Exactly
        # While the hold is fresh, the next region is not asked.
        Get-RdaVmSizeSkus -Location 'northeurope' | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'northeurope' } -Times 0 -Exactly
        $Global:RdaVmSizeSkuCache.ContainsKey('sub-a|unavailable') | Should -BeFalse
        # The region that set the hold is not cached as failed, so it is asked again too.
        $Global:RdaVmSizeSkuCache.ContainsKey('sub-a|westeurope') | Should -BeFalse
        # Once it has expired, that region is asked and returns its sizes.
        $Global:RdaVmSizeSkuCache['sub-a|retry-not-before'] = [datetime]::UtcNow.AddSeconds(-1)
        @(Get-RdaVmSizeSkus -Location 'northeurope')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'northeurope' } -Times 1 -Exactly
        # The region that failed keeps the subscription on the retry list.
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs = $null
    }

    It 'does not cache a temporary SKU failure across regions' {
        # A 503 is temporary: it is retried with backoff, and when it still fails only
        # that region is blank. The subscription is marked incomplete, the way metrics
        # gaps are, so -Resume collects it again.
        $Global:MetricsFailedSubs = @()
        Mock Get-AzComputeResourceSku {
            if ($Location -eq 'westeurope') { $Ex = [System.Exception]::new('Service unavailable'); $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue 503 -Force; throw $Ex }
            @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' })
        }
        Get-RdaVmSizeSkus -Location 'westeurope' | Should -BeNullOrEmpty
        $Skus = @(Get-RdaVmSizeSkus -Location 'northeurope')
        $Skus.Count | Should -Be 1
        $Skus[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'westeurope' } -Times 4 -Exactly
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'northeurope' } -Times 1 -Exactly
        $Marks = @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs)
        $Marks.Count | Should -Be 1
        $Marks[0].Id | Should -Be 'sub-a'
        Get-IncompleteDataReason -MetricsEntries $Global:MetricsFailedSubs | Should -Not -BeNullOrEmpty
        $Global:MetricsFailedSubs = $null
    }

    It 'asks no further region after Azure refused the list (HTTP 403), and marks the subscription incomplete once' {
        $Global:MetricsFailedSubs = @()
        Mock Get-AzComputeResourceSku { $Ex = [System.Exception]::new('Forbidden'); $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue 403 -Force; throw $Ex }
        Get-RdaVmSizeSkus -Location 'westeurope' | Should -BeNullOrEmpty
        Get-RdaVmSizeSkus -Location 'northeurope' | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -Times 1 -Exactly
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs = $null
    }

    It 'keeps a <Name> failure to its own region and marks the subscription incomplete' -ForEach @(
        # A failure with no status gets the short retries first (4 calls); a 400 does not.
        @{ Name = 'statusless'; Status = $null; Calls = 4 }
        @{ Name = 'HTTP 400'; Status = 400; Calls = 1 }
    ) {
        # Only 401, 403 and 404 are of the whole SKU list. Location is a server-side
        # filter, so any other failure may belong to that region alone.
        $Global:MetricsFailedSubs = @()
        $script:SkuStatus = $Status
        Mock Get-ConsumptionErrorStatusCode { $script:SkuStatus }
        Mock Get-AzComputeResourceSku {
            if ($Location -eq 'westeurope') { throw [System.InvalidOperationException]::new('bad answer') }
            @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' })
        }
        Get-RdaVmSizeSkus -Location 'westeurope' | Should -BeNullOrEmpty
        @(Get-RdaVmSizeSkus -Location 'northeurope')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'westeurope' } -Times $Calls -Exactly
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs = $null
    }

    It 'waits a Retry-After above two minutes in full and asks the same region again' {
        # Azure does not process a request sent before Retry-After ends, so the full
        # wait is taken; giving up would send the whole subscription back to -Resume.
        $Global:MetricsFailedSubs = @()
        Mock Get-ConsumptionErrorStatusCode { 429 }
        Mock Get-RdaRetryAfterSeconds { 300 }
        Mock Get-Random { 500 }
        $script:SkuCalls = 0
        Mock Get-AzComputeResourceSku {
            $script:SkuCalls++
            if ($script:SkuCalls -eq 1) { throw [System.Exception]::new('Too many requests') }
            @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' })
        }
        @(Get-RdaVmSizeSkus -Location 'westeurope')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Get-AzComputeResourceSku -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 300.5 }
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 0
        $Global:MetricsFailedSubs = $null
    }

    It 'stops waiting once the subscription''s wait budget is used across its regions, skips the rest and marks it incomplete once' {
        # One budget of about 10 minutes for all VM size lookups of a subscription:
        # westeurope uses 300 s, northeurope 300 s more; its next wait would pass the
        # budget, so it and eastus are given up. A budget per region would ask
        # northeurope a third time.
        $Global:MetricsFailedSubs = @()
        Mock Get-ConsumptionErrorStatusCode { 429 }
        Mock Get-RdaRetryAfterSeconds { 300 }
        $script:WestCalls = 0
        Mock Get-AzComputeResourceSku {
            if ($Location -eq 'westeurope') { $script:WestCalls++ }
            if ($Location -eq 'northeurope' -or ($Location -eq 'westeurope' -and $script:WestCalls -eq 1)) { throw [System.Exception]::new('Too many requests') }
            @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' })
        }
        @(Get-RdaVmSizeSkus -Location 'westeurope')[0].Name | Should -Be 'Standard_D2'
        Get-RdaVmSizeSkus -Location 'northeurope' | Should -BeNullOrEmpty
        Get-RdaVmSizeSkus -Location 'eastus' | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'westeurope' } -Times 2 -Exactly
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'northeurope' } -Times 2 -Exactly
        Should -Invoke Get-AzComputeResourceSku -ParameterFilter { $Location -eq 'eastus' } -Times 0 -Exactly
        Should -Invoke Start-Sleep -Times 2 -Exactly
        $Global:RdaVmSizeSkuCache.ContainsKey('sub-a|unavailable') | Should -BeFalse
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1
        Get-IncompleteDataReason -MetricsEntries $Global:MetricsFailedSubs | Should -Not -BeNullOrEmpty
        $Global:MetricsFailedSubs = $null
    }

    It 'still returns a region read before Azure refused the list' {
        $Global:MetricsFailedSubs = @()
        Mock Get-AzComputeResourceSku {
            if ($Location -eq 'northeurope') { $Ex = [System.Exception]::new('Forbidden'); $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue 403 -Force; throw $Ex }
            @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' })
        }
        $null = Get-RdaVmSizeSkus -Location 'westeurope'
        Get-RdaVmSizeSkus -Location 'northeurope' | Should -BeNullOrEmpty
        @(Get-RdaVmSizeSkus -Location 'westeurope')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Get-AzComputeResourceSku -Times 2 -Exactly
        $Global:MetricsFailedSubs = $null
    }

    It 'marks the subscription incomplete when Azure lists no virtual machine size for a region' {
        $Global:MetricsFailedSubs = @()
        Mock Get-AzComputeResourceSku { @([pscustomobject]@{ Name = 'disk'; ResourceType = 'disks' }) }
        Get-RdaVmSizeSkus -Location 'westeurope' | Should -BeNullOrEmpty
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs = $null
    }

    It 'fails the collector when no subscription context can be read, so the collector failure marks the run' {
        # Under the production preference and with no handler around the call, as a
        # collector runs it: SilentlyContinue can swallow a throw, and the statement
        # after the call (the sentinel) would then run.
        $Common = Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'
        $Ps = [PowerShell]::Create()
        try
        {
            $null = $Ps.AddScript({
                    param($Common)
                    . $Common
                    function Get-AzContext { $null }
                    function Get-AzComputeResourceSku { 'asked' }
                    $ErrorActionPreference = 'SilentlyContinue'
                    $null = Get-RdaVmSizeSkus -Location 'westeurope'
                    'sentinel'
                }).AddArgument($Common)
            $Output = $null
            $Failure = $null
            try { $Output = @($Ps.Invoke()) } catch { $Failure = $_ }
            $Output | Should -Not -Contain 'sentinel'
            $Output | Should -Not -Contain 'asked'
            $Message = if ($null -ne $Failure) { [string]$Failure.Exception.Message } else { [string[]](@($Ps.Streams.Error) | ForEach-Object { [string]$_ }) -join ' ' }
            $Message | Should -MatchExactly 'subscription\ context'
        }
        finally
        {
            $Ps.Dispose()
        }
    }
}

Describe 'Status and Retry-After read from an Az.Compute error' {

    It 'reads both through Response and the inner layer the bounded call leaves' {
        # Az.Compute throws ErrorResponseException with the HTTP answer under .Response;
        # a call that ran in another runspace can arrive wrapped one level deeper.
        $AzError = [System.Exception]::new('Too many requests')
        $AzError | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = [System.Net.HttpStatusCode]::TooManyRequests; Headers = @{ 'Retry-After' = @('300') } }) -Force
        $Wrapped = [System.Management.Automation.MethodInvocationException]::new('Exception calling "EndInvoke"', $AzError)
        $Record = [System.Management.Automation.ErrorRecord]::new($Wrapped, 'SkuFailed', 'NotSpecified', $null)
        Get-ConsumptionErrorStatusCode -Exception $Wrapped | Should -Be 429
        Get-RdaRetryAfterSeconds -ErrorRecord $Record | Should -Be 300
        Test-RdaNetworkFailure -Exception $Wrapped | Should -BeFalse
    }
}

# On Windows only with RDA_TEST_WINDOWS_WRAPPER=1 (Get-RdaWrapperProcessSkip).
Describe 'A sequential run after network loss' {

    BeforeAll {
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
        $script:SeqBase = Join-Path $TmpBase ('NetworkResilience_' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:SeqBase -Force | Out-Null
        $script:SeqTool = New-RdaWrapperProcessTool -TestBase $script:SeqBase
    }

    AfterAll {
        if ($script:SeqBase -and (Test-Path -LiteralPath $script:SeqBase)) { Remove-Item -LiteralPath $script:SeqBase -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'ends a sequential run and leaves later subscriptions untouched after network loss' {
        $Skip = Get-RdaWrapperProcessSkip
        if ($Skip) { Set-ItResult -Skipped -Because $Skip; return }
        $Tenant = '12345678-1234-1234-1234-123456789012'
        $CaseHome = Join-Path $script:SeqBase 'case'
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $Root = Get-RdaWrapperInventoryRoot -CaseHome $CaseHome
        $Marker = New-RdaWrapperInventoryRoot -Root $Root
        try
        {
            $Scenario = Join-Path $CaseHome 'scenario.json'
            # sub-a's bounded call never returns, then the network wait gives up.
            $ScenarioJson = [pscustomobject]@{
                Tenant        = $Tenant
                Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' })
                NetDownIds    = @('sub-a')
                StuckCall     = $true
            } | ConvertTo-Json -Depth 4
            Set-Content -LiteralPath $Scenario -Value ([string]$ScenarioJson) -Encoding utf8
            # Each sub has failed once before.
            $State = Get-ResumeStatePath -InventoryRoot $Root -Tenant $Tenant
            $Earlier = @('sub-a', 'sub-b' | ForEach-Object { [pscustomobject]@{ Id = $_; Name = $_; LastFailedAt = (Get-Date).ToString('o'); Reason = 'an earlier failure'; Attempts = 1 } })
            Save-CompletedSubscriptionIds -Path $State -Tenant $Tenant -Ids @() -FailedAttempts $Earlier

            $Run = Invoke-RdaWrapperProcess -Tool $script:SeqTool -CaseHome $CaseHome -Scenario $Scenario -Tenant $Tenant -Streams 1 -TimeoutSeconds 150
            $Run.Ended | Should -BeTrue -Because 'a given-up call must not keep the run open'
            @(Get-Content -LiteralPath (Join-Path $CaseHome 'called.txt')) | Should -Be @('sub-a')
            $Entries = @(Get-FailedAttempts -Path $State -Tenant $Tenant | Where-Object { $null -ne $_ })
            [int](@($Entries | Where-Object { $_.Id -eq 'sub-b' })[0].Attempts) | Should -Be 1
            # The run the network stopped is not counted either.
            [int](@($Entries | Where-Object { $_.Id -eq 'sub-a' })[0].Attempts) | Should -Be 1
            # Both are named as not collected, neither as failed, and the run says
            # it is not complete.
            @($Run.Text | Where-Object { ([string]$_).StartsWith('Subscriptions Failed:', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -BeNullOrEmpty
            $NotCollected = @($Run.Text | Where-Object { ([string]$_).StartsWith('Not Collected:', [System.StringComparison]::OrdinalIgnoreCase) })
            $NotCollected.Count | Should -Be 1
            $NotCollected[0] | Should -Match 'Sub A'
            $NotCollected[0] | Should -Match 'Sub B'
            $Run.ExitCode | Should -Be 2
        }
        finally
        {
            $null = Remove-RdaWrapperInventoryRoot -Root $Root -Marker $Marker
        }
    }
}

Describe 'A direct run decides whether it owns its pwsh process' {

    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }
        $script:DirectBase = Join-Path $TmpBase ('NetworkResilienceDirect_' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:DirectBase -Force | Out-Null
        # Only for its compiled cmdlet that never returns (Rda.StuckStandIn).
        $script:DirectTool = New-RdaWrapperProcessTool -TestBase $script:DirectBase
        # ResourceInventory.ps1's own ownership line, run in a small probe script
        # (a full direct run needs Azure): it prints the answer, optionally gives
        # up one call that never returns, then ends as a direct run ends.
        $Source = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1')
        $OwnsLine = @($Source | Where-Object { $_ -cmatch '^\$DirectRunOwnsProcess\s*=' })
        $OwnsLine.Count | Should -Be 1
        $Probe = @(
            'param([switch]$Stuck, [string]$OutputDirectory)'
            ('. ''{0}''' -f [string]((Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')))
            $OwnsLine[0]
            '[Console]::Out.WriteLine(''owns: '' + $DirectRunOwnsProcess)'
            'if ($Stuck) { Import-Module Rda.StuckStandIn; try { Invoke-RdaBoundedCommand -CommandName ''Get-RdaStuckAnswer'' -TimeoutSeconds 2 } catch { $null = $_ } }'
            'Exit-RdaProcess -Code 3 -OwnsProcess $DirectRunOwnsProcess'
        )
        # A file name that starts with 'noe', given as a relative path, must still
        # be read as the script, not as -NoExit.
        foreach ($Name in @('probe.ps1', 'noexit-probe.ps1')) { Set-Content -LiteralPath (Join-Path $script:DirectBase $Name) -Value ([string[]]$Probe) -Encoding utf8 }

        function script:Invoke-DirectProbe
        {
            param([string[]]$Arguments, [int]$TimeoutSeconds)
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
            foreach ($Arg in @(@('-NoLogo', '-NoProfile') + $Arguments)) { $Info.ArgumentList.Add($Arg) }
            $Info.WorkingDirectory = $script:DirectBase
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            $Info.Environment['PSModulePath'] = $script:DirectTool.Modules
            $Info.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
            $Info.Environment['NO_COLOR'] = '1'
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $Proc.StandardInput.Close()
            $Out = $Proc.StandardOutput.ReadToEndAsync()
            $null = $Proc.StandardError.ReadToEndAsync()
            $Ended = $Proc.WaitForExit($TimeoutSeconds * 1000)
            if (-not $Ended) { $Proc.Kill($true) }
            $Proc.WaitForExit()
            [pscustomobject]@{ Ended = $Ended; ExitCode = $Proc.ExitCode; Text = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n") }
        }
    }

    AfterAll {
        if ($script:DirectBase -and (Test-Path -LiteralPath $script:DirectBase)) { Remove-Item -LiteralPath $script:DirectBase -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'ends a standalone run after a given-up call (<Case>)' -ForEach @(
        @{ Case = 'a script value that starts with noe'; Arguments = @('-NonInteractive', '-File', 'probe.ps1', '-Stuck', '-OutputDirectory', 'noexport') },
        @{ Case = 'a relative script path that starts with noe'; Arguments = @('-NonInteractive', '-File', './noexit-probe.ps1', '-Stuck') },
        # pwsh takes '\' as a path separator on Linux and macOS too.
        @{ Case = "a relative script path written with '\'"; Arguments = @('-NonInteractive', '-File', '.\probe.ps1', '-Stuck') }
    ) {
        $Run = script:Invoke-DirectProbe -Arguments $Arguments -TimeoutSeconds 60
        $Run.Text | Should -Contain 'owns: True'
        $Run.Ended | Should -BeTrue -Because 'a given-up call must not keep a standalone run open'
        $Run.ExitCode | Should -Be 3
    }

    It 'leaves the process to the operator (<Case>)' -ForEach @(
        @{ Case = 'ASCII -NoExit'; Arguments = @('-NoExit', '-File', 'probe.ps1') },
        @{ Case = 'en dash -NoExit'; Arguments = @(([string][char]0x2013 + 'NoExit'), '-File', 'probe.ps1') }
    ) {
        $Run = script:Invoke-DirectProbe -Arguments $Arguments -TimeoutSeconds 30
        $Run.Text | Should -Contain 'owns: False'
    }

    It 'goes back to the calling session after a given-up call' {
        $Command = '& ''{0}'' -Stuck; [Console]::Out.WriteLine(''marker: back in the session'')' -f [string]((Join-Path $script:DirectBase 'probe.ps1'))
        $Run = script:Invoke-DirectProbe -Arguments @('-NonInteractive', '-Command', $Command) -TimeoutSeconds 20
        $Run.Text | Should -Contain 'owns: False'
        $Run.Text | Should -Contain 'marker: back in the session'
    }
}
