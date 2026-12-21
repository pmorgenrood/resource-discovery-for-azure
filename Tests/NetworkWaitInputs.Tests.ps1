# Requires -Modules Pester
# =============================================================================
# NetworkWaitInputs.Tests.ps1
#
# The inputs of Test-RdaAzureEndpoint and Wait-RdaNetworkRecovery, which Azure
# Resource Manager answers the check asks, and the mark of a network that is down.
#
# WHY THIS TEST EXISTS
# --------------------
# The failure shape: a check given a limit of 0 throws instead of answering, so
# the wait that calls it fails in the middle of an outage; a wait given a budget of
# 0 marks the network down without a check and says it waited "00:00"; a check that
# asks a cloud other than the signed-in one proves nothing about the run's host; a
# header that Azure sets on its answers is not read. These tests prove that the
# inputs are refused at binding, that the check asks the address of the signed-in
# cloud, that either of the two request-id headers marks Azure's answer, that the
# step named for a refused connection is the one the runtime reports, that the
# mark is a global of the runspace that set it, that the wait reads this tool's own
# time limit from an error record as from the exception, and that the function the
# wait reads its clock through hands back seconds.
#
# The seam: local listeners that answer one request, a stand-in Get-AzContext, and
# a parallel runspace. No Azure, no internet.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkWaitInputs.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    # No test calls the real Start-Sleep: a test that reaches Start-Sleep with no mock of its own fails at once with this
    # error. (Other pauses of this file, as Thread.Sleep and Wait-Job, are real.)
    Mock Start-Sleep { throw [System.InvalidOperationException]::new('stand-in: this test set no mock for Start-Sleep') }
    $script:Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
    . $script:Common

    # A local listener that answers one request with $Status (port 0: the OS picks a free one).
    function Start-RdaTestHttpAnswer
    {
        param([int]$Status, [string]$Headers = '', [string]$Body = '')
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Job = Start-ThreadJob -ArgumentList $Listener, $Status, $Headers, $Body -ScriptBlock {
            param($Listening, $Code, $Extra, $Text)
            $Client = $Listening.AcceptTcpClient()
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

Describe 'Test-RdaAzureEndpoint: inputs' {

    It 'refuses a time limit of <Seconds> s at binding' -ForEach @(@{ Seconds = 0 }, @{ Seconds = -1 }) {
        { Test-RdaAzureEndpoint -Uri 'http://127.0.0.1:9/' -TimeoutSeconds $Seconds -NoProxy } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
    }

    It 'counts the header <Header> alone as the mark of an answer of Azure Resource Manager' -ForEach @(@{ Header = 'x-ms-request-id' }, @{ Header = 'x-ms-routing-request-id' }) {
        $Answer = Start-RdaTestHttpAnswer -Status 400 -Headers ("{0}: 00000000-0000-0000-0000-000000000000`r`n" -f $Header)
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Answer.Uri -TimeoutSeconds 10 -NoProxy
            $Probe.Ok | Should -BeTrue
        }
        finally
        {
            $null = Wait-Job -Job $Answer.Job -Timeout 10
            $Answer.Listener.Stop()
        }
    }

    It 'asks the address of the signed-in cloud when no address is given' {
        $Answer = Start-RdaTestHttpAnswer -Status 401 -Headers "x-ms-request-id: 00000000-0000-0000-0000-000000000000`r`n"
        function global:Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ ResourceManagerUrl = $Answer.Uri } } }
        try
        {
            $Probe = Test-RdaAzureEndpoint -TimeoutSeconds 10 -NoProxy
            $Probe.Ok | Should -BeTrue
            $Probe.Status | Should -Be 401
        }
        finally
        {
            Remove-Item -Path 'Function:\Get-AzContext' -ErrorAction SilentlyContinue
            $null = Wait-Job -Job $Answer.Job -Timeout 10
            $Answer.Listener.Stop()
        }
    }

    It 'names the connection step when nothing listens on the port, as the runtime reports it' {
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Port = $Listener.LocalEndpoint.Port
        $Listener.Stop()
        $Probe = Test-RdaAzureEndpoint -Uri ('http://127.0.0.1:{0}/' -f [string]($Port)) -TimeoutSeconds 10 -NoProxy
        $Probe.Ok | Should -BeFalse
        # .NET 8 and later name the connection error; older runtimes name no code.
        $Expected = if ($null -ne ('System.Net.Http.HttpRequestError' -as [type])) { 'TCP 443 failed' } else { 'HTTPS failed' }
        $Probe.Failure | Should -BeExactly $Expected
    }
}

Describe 'Wait-RdaNetworkRecovery: inputs' {

    It 'refuses a budget of <Seconds> s at binding' -ForEach @(@{ Seconds = 0 }, @{ Seconds = -5 }) {
        { Wait-RdaNetworkRecovery -Activity 'a test call' -BudgetSeconds $Seconds } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
    }
}

Describe 'Wait-RdaNetworkRecovery: the failure that started the wait' {

    It 'reads this tool''s own time limit from an error record, as from the exception: the first line says so' -ForEach @(@{ Given = 'the exception' }, @{ Given = 'an error record' }) {
        Reset-RdaNetworkState
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log { $script:Lines.Add(('{0}: {1}' -f $Severity, $Message)) }
        Mock Start-Sleep { }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        $Limit = [System.TimeoutException]::new('Get-AzSubscription did not answer within 2 s')
        $Limit.Data['RdaBoundedTimeout'] = $true
        $Limit.Data['RdaBoundedTimeoutSeconds'] = 2
        $Failure = if ($Given -eq 'an error record') { [System.Management.Automation.ErrorRecord]::new($Limit, 'id', 'OperationTimeout', $null) } else { $Limit }
        try
        {
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 -Exception $Failure | Should -BeTrue
        }
        finally
        {
            Reset-RdaNetworkState
        }
        $script:Lines[0] | Should -BeExactly 'Warning: [network] a test call did not answer within 2 s (this tool''s time limit for the call); checking whether Azure answers, pausing this run. No subscription attempt is counted.'
    }
}

Describe 'Get-RdaElapsedSeconds' {

    It 'hands back the seconds a stopwatch has run' {
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        [System.Threading.Thread]::Sleep(300)
        $Read = Get-RdaElapsedSeconds -Clock $Clock
        $After = $Clock.Elapsed.TotalSeconds
        $Read | Should -BeGreaterThan 0.25
        $Read | Should -BeLessOrEqual $After
    }
}

Describe 'The mark of a network that is down' {

    It 'is a global of the runspace that set it: a parallel runspace of the same process reads its own' {
        $Global:RdaNetworkDown = $true
        try
        {
            Test-RdaNetworkDown | Should -BeTrue
            $Other = @(1..2 | ForEach-Object -ThrottleLimit 2 -Parallel {
                    . $using:Common
                    Test-RdaNetworkDown
                })
            $Other | Should -Be @($false, $false)
        }
        finally
        {
            Reset-RdaNetworkState
        }
    }
}
