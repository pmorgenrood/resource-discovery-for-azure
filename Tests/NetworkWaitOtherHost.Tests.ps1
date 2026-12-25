# Requires -Modules Pester
# =============================================================================
# NetworkWaitOtherHost.Tests.ps1
#
# The network wait (Wait-RdaNetworkRecovery in Functions/Common.Functions.ps1)
# for a call that goes to another host than Azure Resource Manager: -HostUri.
#
# WHY THIS TEST EXISTS
# --------------------
# Some calls go to other hosts: a Logs query, a Microsoft Fabric call, a batch
# metric request, a token check, the tenant lookup, a sign-in, a switch of the
# Azure context. The failure shape: only that host cannot be
# reached, the wait asks Azure Resource Manager alone, sees an answer at its first
# check and ends; the call is made again into the same outage and its data is
# reported as not collected, though the host came back a minute later. The
# opposite shape: a host that stays away for good marks the whole network as
# down and stops a run that has other work, or costs that run ten minutes for
# each call. These tests prove that the wait goes on until both hosts answer,
# that a host that stays silent for a whole wait never marks the network as down
# when Azure Resource Manager answered any check of that wait,
# that such a host is waited for once in a process, that all such hosts together
# are waited for 20 minutes at most, that a name with no address is given up
# early, that an outage of Azure
# Resource Manager ends as it does for any call, that an answer of any HTTP
# status means the host was reached, and that no token is sent to it.
#
# The seam: Pester mocks of the endpoint check, of Write-Log, of Start-Sleep and
# of Get-RdaElapsedSeconds, so the clock is a number the test moves. The checks of
# Test-RdaAzureEndpoint itself use a local listener that answers one request. No
# Azure, no internet.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkWaitOtherHost.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $script:HadContext = $null -ne (Get-Command -Name 'Get-AzContext' -CommandType Function -ErrorAction SilentlyContinue)
    if (-not $script:HadContext) { function global:Get-AzContext { } }
    $script:LogsUri = 'https://logs.example.test/v1/workspaces/w/query?timespan=P1D'
    $script:FabricUri = 'https://fabric.example.test/v1/capacities'
    $script:SilentLine = 'Warning: [network] logs.example.test did not answer for {0}, while Azure Resource Manager did; repeating the same call once more and going on. This run does not wait for logs.example.test again.'
    $script:HostCheckLine = 'Warning: [network] health check {0}: Azure Resource Manager answered (HTTP 400), but logs.example.test did not: DNS failed'
}

AfterAll {
    if (-not $script:HadContext) { Remove-Item -Path 'Function:\Get-AzContext' -ErrorAction SilentlyContinue }
}

Describe 'Wait-RdaNetworkRecovery -HostUri, on a clock the test sets' {

    BeforeEach {
        Reset-RdaNetworkState
        $script:StreamBefore = Get-Variable -Name 'RdaStreamProcess' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $Global:RdaStreamProcess = $false
        $script:Fake = 0.0
        # Every check in order: Who (Arm or Host), Uri, At, Limit.
        $script:Asks = [System.Collections.Generic.List[object]]::new()
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        # The seconds one check of each takes, and whether it finds its host at that time.
        $script:ArmTakes = 0
        $script:HostTakes = 0
        $script:ArmUp = { $true }
        $script:HostUp = { $false }
        # Whether the name lookup says the host has no address, at a time.
        $script:NoAddress = { $false }
        # The seconds the clock jumps during a pause, by the number of the pause: the machine slept.
        $script:Jumps = @{}
        $script:Pauses = 0
        Mock Write-Log { $script:Lines.Add(('{0}: {1}' -f $Severity, $Message)) }
        Mock Get-RdaElapsedSeconds { $script:Fake }
        Mock Start-Sleep {
            $script:Pauses++
            $script:Fake += [double]$Seconds
            if ($script:Jumps.ContainsKey($script:Pauses)) { $script:Fake += [double]$script:Jumps[$script:Pauses] }
        }
        Mock Test-RdaAzureEndpoint {
            # A wait that does not end would make checks without end: the test stops it.
            if ($script:Asks.Count -ge 60) { throw 'the wait did not end: 60 checks were made' }
            $Who = if ($AnyAnswer) { 'Host' } else { 'Arm' }
            $At = [math]::Round($script:Fake, 4)
            $script:Asks.Add([pscustomobject]@{ Who = $Who; Uri = [string]$Uri; At = $At; Limit = [math]::Round($TimeoutSeconds, 4) })
            $Up = if ($AnyAnswer) { $script:Fake += [double]$script:HostTakes; & $script:HostUp $At } else { $script:Fake += [double]$script:ArmTakes; & $script:ArmUp $At }
            if ($Up) { return [pscustomobject]@{ Ok = $true; Status = $(if ($AnyAnswer) { 404 } else { 400 }); Failure = $null } }
            [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed'; NameNotFound = [bool](& $script:NoAddress $At) }
        }
        # One wait for the host of $Address, on a clock of its own; gives back its result and its seconds.
        function Invoke-TestHostWait([string]$Address)
        {
            $script:Asks.Clear(); $script:Fake = 0.0
            $Back = Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $Address
            [pscustomobject]@{ Back = $Back; Seconds = $script:Fake; HostChecks = @($script:Asks | Where-Object { $_.Who -eq 'Host' }).Count }
        }
    }

    AfterEach {
        Reset-RdaNetworkState
        $Global:RdaStreamProcess = $script:StreamBefore
    }

    It 'goes on until the host of the failed call answers too, though Azure Resource Manager answers the first check' {
        $script:HostUp = { param($At) $At -ge 100 }
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        @($script:Asks.Who) | Should -Be @('Arm', 'Host', 'Arm', 'Host', 'Arm', 'Host')
        @($script:Asks.At) | Should -Be @(15, 15, 45, 45, 105, 105)
        # The root page of that host only: no path and no query of the call.
        @($script:Asks | Where-Object { $_.Who -eq 'Host' } | ForEach-Object { $_.Uri } | Sort-Object -Unique) | Should -Be @('https://logs.example.test/')
        $script:Lines | Should -Contain ($script:HostCheckLine -f 1)
        $script:Lines | Should -Contain ($script:HostCheckLine -f 2)
        $script:Lines[-1] | Should -BeExactly 'Info: [network] Azure answered again (HTTP 400) after 01:45; repeating the same call'
        Test-RdaNetworkDown | Should -BeFalse
    }

    It 'ends at the first check when both hosts answer it' {
        $script:HostUp = { $true }
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        $script:Asks.Count | Should -Be 2
        $script:Lines[-1] | Should -BeExactly 'Info: [network] Azure answered again (HTTP 400) after 00:15; repeating the same call'
    }

    It 'lets the call be made again, and does not mark the network as down, when the host stays silent for the whole wait' {
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        @($script:Asks | Where-Object { $_.Who -eq 'Host' } | ForEach-Object { $_.At }) | Should -Be @(15, 45, 105, 225, 345, 465, 585)
        Test-RdaNetworkDown | Should -BeFalse
        $script:Lines[-1] | Should -BeExactly ($script:SilentLine -f '09:45')
        @($script:Lines | Where-Object { $_ -like 'Error:*' }) | Should -HaveCount 0
    }

    It 'names the stream in the line of a stream process' {
        $Global:RdaStreamProcess = $true
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        $script:Lines[-1] | Should -BeExactly (($script:SilentLine -f '09:45').Replace('This run', 'This stream'))
    }

    It 'waits for a silent host once in a process: the next wait asks Azure Resource Manager only, and another host is still asked' {
        $null = Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri
        $script:Asks.Clear(); $script:Fake = 0.0
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri 'https://logs.example.test/v1/another/path' | Should -BeTrue
        @($script:Asks.Who) | Should -Be @('Arm')
        $script:Fake | Should -Be 15
        $script:Asks.Clear(); $script:Fake = 0.0
        $script:HostUp = { param($At) $At -ge 40 }
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:FabricUri | Should -BeTrue
        @($script:Asks.Who) | Should -Be @('Arm', 'Host', 'Arm', 'Host')
        $script:Asks[1].Uri | Should -BeExactly 'https://fabric.example.test/'
    }

    It 'waits 20 minutes at most for hosts that never come back, all together, then asks Azure Resource Manager only: each check takes <Takes> s' -ForEach @(
        @{ Takes = 0; Want = @(585, 585, 15); HostChecks = @(7, 7, 1) }
        @{ Takes = 15; Want = @(600, 600, 15); HostChecks = @(7, 7, 0) }
    ) {
        $script:HostTakes = $Takes
        $Waits = @('https://one.example.test/', 'https://two.example.test/', 'https://three.example.test/' | ForEach-Object { Invoke-TestHostWait $_ })
        @($Waits.Seconds) | Should -Be $Want
        @($Waits.HostChecks) | Should -Be $HostChecks
        # The last wait of 15 s is the one a call to Azure Resource Manager has too.
        ($Waits.Seconds | Measure-Object -Sum).Sum | Should -BeLessOrEqual (1200 + 15)
        @($Waits.Back) | Should -Be @($true, $true, $true)
        Test-RdaNetworkDown | Should -BeFalse
        # Seven more hosts add no check of their own once the time is used.
        $More = @(4..10 | ForEach-Object { Invoke-TestHostWait ('https://host-{0}.example.test/' -f $_) })
        ($More.HostChecks | Measure-Object -Sum).Sum | Should -BeLessOrEqual 1
        @($More.Seconds | Sort-Object -Unique) | Should -Be @(15)
    }

    It 'counts the waits that ended with the host back toward the 20 minutes, and not a wait in which it answered at once' {
        $script:HostUp = { $true }
        $null = Invoke-TestHostWait 'https://one.example.test/'
        $Global:RdaOtherHostWaitSeconds | Should -Be 0
        $script:HostUp = { param($At) $At -ge 580 }
        $Waits = @(1..3 | ForEach-Object { Invoke-TestHostWait 'https://one.example.test/' })
        @($Waits.Seconds) | Should -Be @(585, 585, 15)
        $Global:RdaOtherHostWaitSeconds | Should -Be 1185
    }

    It 'does not count the time a machine slept: the next host still gets a wait' {
        $script:Jumps = @{ 2 = 4000 }
        $null = Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri
        $Global:RdaOtherHostWaitSeconds | Should -Be 615
        (Invoke-TestHostWait $script:FabricUri).HostChecks | Should -BeGreaterThan 1
    }

    It 'gives up a name that has no address after three checks in a row, at 105 s, and makes the call again' {
        $script:NoAddress = { $true }
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        @($script:Asks | Where-Object { $_.Who -eq 'Host' } | ForEach-Object { $_.At }) | Should -Be @(15, 45, 105)
        $script:Lines[-1] | Should -BeExactly ($script:SilentLine -f '01:45')
        Test-RdaNetworkDown | Should -BeFalse
        # Later waits for it ask Azure Resource Manager only.
        (Invoke-TestHostWait $script:LogsUri).HostChecks | Should -Be 0
    }

    It 'goes on when the name has an address again, or when the lookup gets no answer' {
        # No address at 15 and 45 s, no answer at 105 s, then no address at 225 and 345 s, and the host is back at 465 s.
        $script:NoAddress = { param($At) $At -ne 105 }
        $script:HostUp = { param($At) $At -ge 400 }
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        $script:Lines[-1] | Should -BeExactly 'Info: [network] Azure answered again (HTTP 400) after 07:45; repeating the same call'
    }

    It 'asks the host again after the state of the run is reset' {
        $null = Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri
        Reset-RdaNetworkState
        $script:Asks.Clear(); $script:Fake = 0.0
        $script:HostUp = { $true }
        $null = Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri
        @($script:Asks.Who) | Should -Be @('Arm', 'Host')
    }

    It 'gives up as for any call when Azure Resource Manager does not answer: the host is not asked, and the network is down' {
        $script:ArmUp = { $false }
        $script:HostUp = { $true }
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeFalse
        @($script:Asks | Where-Object { $_.Who -eq 'Host' }) | Should -HaveCount 0
        $script:Asks.Count | Should -Be 7
        Test-RdaNetworkDown | Should -BeTrue
        $script:Lines[-1] | Should -BeLike 'Error: `[network`] Azure could not be reached for 09:45; stopping safely.*'
    }

    It 'goes on, and does not mark the network as down, when Azure Resource Manager answered <Case>' -ForEach @(
        @{ Case = 'earlier checks and not the last one'; From = 0; To = 500 }
        @{ Case = 'the first check only'; From = 0; To = 20 }
        @{ Case = 'one check in the middle only'; From = 200; To = 300 }
    ) {
        $script:ArmUp = [scriptblock]::Create(('param($At) $At -ge {0} -and $At -lt {1}' -f [string]$From, [string]$To))
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        Test-RdaNetworkDown | Should -BeFalse
        $script:Lines[-1] | Should -BeExactly 'Warning: [network] logs.example.test did not answer for 09:45. Azure Resource Manager answered during this wait, but not its last check; repeating the same call once more and going on. This run does not wait for logs.example.test again.'
        @($script:Lines | Where-Object { $_ -like 'Error:*' }) | Should -HaveCount 0
        # When Azure is lost too, the next call to it waits, and that wait marks the network as down.
        $script:ArmUp = { $false }
        $script:Fake = 0.0
        Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
        Test-RdaNetworkDown | Should -BeTrue
    }

    It 'goes on when Azure Resource Manager answered one try of the last check and not the next' {
        # The machine sleeps through the wait; the tries of the last check are at 4,000 s and more.
        $script:Jumps = @{ 1 = 4000 }
        $script:ArmUp = { param($At) $At -lt 4017 }
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeTrue
        Test-RdaNetworkDown | Should -BeFalse
        $script:Lines[-1] | Should -BeLike 'Warning: `[network`] logs.example.test did not answer for *. Azure Resource Manager answered during this wait, but not its last check; *'
    }

    It 'asks Azure Resource Manager only when it is given no address of a host: <Case>' -ForEach @(
        @{ Case = 'nothing given'; Given = @{} }
        @{ Case = 'an empty text'; Given = @{ HostUri = '' } }
        @{ Case = 'a path'; Given = @{ HostUri = '/subscriptions/x' } }
        @{ Case = 'a sentence'; Given = @{ HostUri = 'login.example.test in the public cloud' } }
    ) {
        Wait-RdaNetworkRecovery -Activity 'a test call' @Given | Should -BeTrue
        @($script:Asks.Who) | Should -Be @('Arm')
    }

    It 'gives the host what the first answer left of the check''s 15 s, and at least 1 s: an answer after <ArmTakes> s leaves <Left> s' -ForEach @(
        @{ ArmTakes = 0; Left = 15 }
        @{ ArmTakes = 10; Left = 5 }
        @{ ArmTakes = 14.5; Left = 1 }
    ) {
        $script:ArmTakes = $ArmTakes
        $script:HostUp = { $true }
        $null = Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri
        $script:Asks[0].Limit | Should -Be 15
        $script:Asks[1].Limit | Should -Be $Left
    }

    It 'asks both hosts in the one last check after the machine slept through the wait: <Case>' -ForEach @(
        @{ Case = 'the host answers the third try'; HostUpAt = 4007; Want = 'Info: [network] Azure answered again (HTTP 400) after 66:48; repeating the same call' }
        @{ Case = 'the host stays silent'; HostUpAt = [double]::MaxValue; Want = 'silent' }
    ) {
        # Check 1 at 1 s; the pause before check 2 ends at 4002 s, past the 5 s of the wait.
        $script:Jumps = @{ 2 = 4000 }
        $script:HostUp = [scriptblock]::Create(('param($At) $At -ge {0}' -f ([double]$HostUpAt).ToString('R', [cultureinfo]::InvariantCulture)))
        Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 -HostUri $script:LogsUri | Should -BeTrue
        Test-RdaNetworkDown | Should -BeFalse
        if ($Want -eq 'silent') { $script:Lines[-1] | Should -BeExactly ($script:SilentLine -f '66:54') }
        else { $script:Lines[-1] | Should -BeExactly $Want }
    }

    It 'returns false at once, with no check, once the network is marked as down' {
        $Global:RdaNetworkDown = $true
        Wait-RdaNetworkRecovery -Activity 'a test call' -HostUri $script:LogsUri | Should -BeFalse
        $script:Asks.Count | Should -Be 0
    }
}

Describe 'Test-RdaAzureEndpoint -AnyAnswer' {

    BeforeAll {
        # A local listener that answers one request with $Status; its job gives back the request's text.
        function Start-RdaTestHostAnswer
        {
            param([int]$Status, [string]$Headers = '')
            $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $Listener.Start()
            $Job = Start-ThreadJob -ArgumentList $Listener, $Status, $Headers -ScriptBlock {
                param($Listening, $Code, $Extra)
                $Client = $Listening.AcceptTcpClient()
                $Stream = $Client.GetStream()
                $Buffer = [byte[]]::new(4096)
                $Count = $Stream.Read($Buffer, 0, $Buffer.Length)
                $Bytes = [System.Text.Encoding]::ASCII.GetBytes(('HTTP/1.1 {0} Test{1}{2}Content-Length: 0{1}Connection: close{1}{1}' -f [string]($Code), [string]("`r`n"), [string]($Extra)))
                $Stream.Write($Bytes, 0, $Bytes.Length)
                $Client.Close()
                [System.Text.Encoding]::ASCII.GetString($Buffer, 0, $Count)
            }
            [pscustomobject]@{ Listener = $Listener; Job = $Job; Uri = ('http://127.0.0.1:{0}/' -f [string]($Listener.LocalEndpoint.Port)) }
        }
    }

    It 'reads an answer of HTTP <Status> as reached: <Ok>' -ForEach @(
        @{ Status = 200; Headers = ''; Ok = $true }
        @{ Status = 302; Headers = "Location: http://127.0.0.1:9/`r`n"; Ok = $true }
        @{ Status = 401; Headers = ''; Ok = $true }
        @{ Status = 404; Headers = ''; Ok = $true }
        @{ Status = 500; Headers = ''; Ok = $true }
        @{ Status = 407; Headers = ''; Ok = $false }
    ) {
        $Answer = Start-RdaTestHostAnswer -Status $Status -Headers $Headers
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Answer.Uri -AnyAnswer -TimeoutSeconds 10 -NoProxy
            $Request = [string](Receive-Job -Job (Wait-Job -Job $Answer.Job -Timeout 10))
        }
        finally { $Answer.Listener.Stop() }
        $Probe.Ok | Should -Be $Ok
        $Probe.Status | Should -Be $Status
        if (-not $Ok) { $Probe.Failure | Should -BeExactly 'HTTP 407 (from a proxy, not from the host)' }
        $Request | Should -BeLike 'GET / HTTP/1.1*'
        $Request | Should -Not -Match 'Authorization'
    }

    It 'goes through the proxy that the calls of this process use' {
        $Answer = Start-RdaTestHostAnswer -Status 404
        $ProxyBefore = [System.Net.Http.HttpClient]::DefaultProxy
        try
        {
            [System.Net.Http.HttpClient]::DefaultProxy = [System.Net.WebProxy]::new($Answer.Uri)
            $Probe = Test-RdaAzureEndpoint -Uri 'http://logs.example.test/' -AnyAnswer -TimeoutSeconds 10
            $Request = [string](Receive-Job -Job (Wait-Job -Job $Answer.Job -Timeout 10))
        }
        finally
        {
            [System.Net.Http.HttpClient]::DefaultProxy = $ProxyBefore
            $Answer.Listener.Stop()
        }
        $Probe.Ok | Should -BeTrue
        $Request | Should -BeLike 'GET http://logs.example.test/ HTTP/1.1*'
    }

    It 'tells a name with no address (<Code>: <Want>) from a lookup that got no answer' -ForEach @(
        @{ Code = 'HostNotFound'; Want = $true; Step = 'DNS failed' }
        @{ Code = 'NoData'; Want = $true; Step = 'DNS failed' }
        @{ Code = 'TryAgain'; Want = $false; Step = 'DNS failed' }
        @{ Code = 'ConnectionRefused'; Want = $false; Step = 'HTTPS failed' }
    ) {
        # The chain as the function hands it back: one list, the lookup error inside another error.
        $script:Lookup = [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]$Code)
        Mock Get-RdaExceptionChain {
            $List = [System.Collections.Generic.List[object]]::new()
            $List.Add([System.InvalidOperationException]::new('outer', $script:Lookup))
            $List.Add($script:Lookup)
            return , $List
        }
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Port = $Listener.LocalEndpoint.Port
        $Listener.Stop()
        $Probe = Test-RdaAzureEndpoint -Uri ('http://127.0.0.1:{0}/' -f [string]($Port)) -AnyAnswer -TimeoutSeconds 10 -NoProxy
        $Probe.Ok | Should -BeFalse
        $Probe.NameNotFound | Should -Be $Want
        $Probe.Failure | Should -BeExactly $Step
    }

    It 'does not read an answer without the marks of Azure Resource Manager as Azure when -AnyAnswer is not given' {
        $Answer = Start-RdaTestHostAnswer -Status 404
        try
        {
            $Probe = Test-RdaAzureEndpoint -Uri $Answer.Uri -TimeoutSeconds 10 -NoProxy
            $null = Wait-Job -Job $Answer.Job -Timeout 10
        }
        finally { $Answer.Listener.Stop() }
        $Probe.Ok | Should -BeFalse
    }
}

Describe 'The calls that hand their host to the wait' {

    BeforeAll {
        # Resolve-TenantId, the tenant lookup of Run-AllSubscriptions.ps1.
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
        # Two functions inside ResourceInventory.ps1 ask for a token themselves.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        foreach ($Name in 'Test-DataPlaneAuthReady', 'Get-AzPsTenantId')
        {
            $Found = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq $Name }, $true))
            if ($Found.Count -ne 1) { throw ('{0} was found {1} times in ResourceInventory.ps1. Has it been renamed or removed?' -f $Name, $Found.Count) }
            . ([scriptblock]::Create($Found[0].Extent.Text))
        }
        # The loop that switches the context to a subscription before its usage is read,
        # as text: from its counters to its end.
        $Loops = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.ForStatementAst] -and $Node.Extent.Text.Contains("-CommandName 'Set-AzContext'") -and $Node.Extent.Text.StartsWith('for ($SwitchWaits = 0;', [System.StringComparison]::Ordinal) }, $true))
        if ($Loops.Count -ne 1) { throw ('The switch loop of the usage phase was found {0} times in ResourceInventory.ps1. Has it been changed?' -f $Loops.Count) }
        $script:SwitchLoop = [scriptblock]::Create('$SwitchTimeoutWaits = 0; $sub = [pscustomobject]@{ id = ''subscription-of-the-test'' }' + "`n" + $Loops[0].Extent.Text)
    }

    BeforeEach {
        Reset-RdaNetworkState
        Mock Write-Log { }
        Mock Invoke-RdaBoundedCommand { throw [System.Net.Http.HttpRequestException]::new('stand-in', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        Mock Wait-RdaNetworkRecovery { $false }
    }

    AfterEach {
        Reset-RdaNetworkState
    }

    It 'a bounded call hands on the address it is given' {
        { Invoke-RdaBoundedAzCall -CommandName 'Get-AzTenant' -HostUri 'https://host.example.test/a' } | Should -Throw
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $HostUri -ceq 'https://host.example.test/a' }
    }

    It 'a token check hands on the sign-in address of the context''s cloud: <Authority>' -ForEach @(
        @{ Authority = 'https://login.microsoftonline.com/'; Want = 'https://login.microsoftonline.com/' }
        @{ Authority = 'https://login.microsoftonline.us/'; Want = 'https://login.microsoftonline.us/' }
        @{ Authority = 'no context'; Want = '' }
    ) {
        $script:AuthorityNow = $Authority
        Mock Get-AzContext { if ($script:AuthorityNow -ne 'no context') { [pscustomobject]@{ Environment = [pscustomobject]@{ ActiveDirectoryAuthority = $script:AuthorityNow } } } }
        (Get-AzPsTokenProbe -Tenant 'tenant-of-the-test').Kind | Should -Be 'Unanswered'
        $script:Want = $Want
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('HostUri') -and $HostUri -ceq $script:Want }
    }

    Context 'the token checks inside ResourceInventory.ps1, with the sign-in address <Authority>' -ForEach @(
        @{ Authority = 'https://login.microsoftonline.com/'; Want = 'https://login.microsoftonline.com/' }
        @{ Authority = 'https://login.microsoftonline.us/'; Want = 'https://login.microsoftonline.us/' }
        @{ Authority = ''; Want = '' }
    ) {
        BeforeEach {
            $script:AuthorityNow = $Authority
            $script:Want = $Want
            $RunAllSubs = [switch]$false
            $null = $RunAllSubs
            Mock Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'account-of-the-test' }; Environment = [pscustomobject]@{ ActiveDirectoryAuthority = $script:AuthorityNow } } }
        }

        It 'the check before metrics and consumption hands it on' {
            Test-DataPlaneAuthReady -Phase 'Metrics' | Should -BeTrue
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('HostUri') -and $HostUri -ceq $script:Want }
        }

        It 'the token that names the tenant of a domain hands it on' {
            Get-AzPsTenantId -Tenant 'domain.example.test' | Should -BeNullOrEmpty
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('HostUri') -and $HostUri -ceq $script:Want }
        }

        It 'the switch back to the tenant of the run hands it on' {
            # No usable token for the context, one for the run's tenant.
            $TenantID = 'tenant-of-the-test'
            $script:RdaReconnectTried = $false
            $UseManagedIdentity = [switch]$false
            $null = $TenantID, $UseManagedIdentity
            Mock Invoke-RdaBoundedCommand { throw [System.InvalidOperationException]::new('stand-in: refused') } -ParameterFilter { $CommandName -eq 'Get-AzAccessToken' }
            Mock Get-AzPsTokenProbe { [pscustomobject]@{ Kind = 'Ok'; Text = ''; Failure = $null; ExpiresOn = $null } }
            $null = Test-DataPlaneAuthReady -Phase 'Metrics'
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $Activity -ceq 'a switch to the tenant' -and $HostUri -ceq $script:Want }
        }

        It 'the switch to a subscription before its usage is read hands it on' {
            . $script:SwitchLoop
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $Activity -ceq 'a switch to the subscription' -and $PesterBoundParameters.ContainsKey('HostUri') -and $HostUri -ceq $script:Want }
        }

        It 'the switch to a tenant at the sign-in hands it on' {
            Switch-RdaProcessTenant -Tenant 'tenant-of-the-test' -SettleSeconds 0
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
            Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $Activity -ceq 'a switch to the tenant' -and $HostUri -ceq $script:Want }
        }
    }

    It 'the lookup of a tenant by its domain hands on the address it asks' {
        Mock Write-Host { }
        { Resolve-TenantId -Value 'domain.example.test' } | Should -Throw -ExpectedMessage 'Could not resolve tenant*'
        Should -Invoke Invoke-RdaBoundedCommand -Times 1 -Exactly -ParameterFilter { ([string]$Parameters['Uri']).StartsWith('https://login.microsoftonline.com/', [System.StringComparison]::Ordinal) }
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $Activity -ceq 'the tenant lookup' -and $HostUri -ceq 'https://login.microsoftonline.com/' }
    }

    It 'a sign-in that needs no person, <Kind>, hands on <Want>' -ForEach @(
        @{ Kind = 'a service principal'; Parameters = @{ ServicePrincipal = $true; Tenant = 'tenant-of-the-test' }; Want = 'https://login.microsoftonline.com/' }
        @{ Kind = 'a managed identity'; Parameters = @{ Identity = $true }; Want = '' }
    ) {
        # The context of an earlier sign-in, in another cloud, does not count: the sign-in names no cloud.
        Mock Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ ActiveDirectoryAuthority = 'https://login.microsoftonline.us/' } } }
        $script:Want = $Want
        { Invoke-RdaUnattendedSignIn -Parameters $Parameters } | Should -Throw
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('HostUri') -and $HostUri -ceq $script:Want }
    }

    It 'a token of a context signed in as <Type> hands on <Want>' -ForEach @(
        @{ Type = 'ManagedService'; Want = '' }
        @{ Type = 'ServicePrincipal'; Want = 'https://login.microsoftonline.com/' }
        @{ Type = 'User'; Want = 'https://login.microsoftonline.com/' }
    ) {
        $script:TypeNow = $Type
        $script:Want = $Want
        Mock Get-AzContext { [pscustomobject]@{ Account = [pscustomobject]@{ Id = 'account-of-the-test'; Type = $script:TypeNow }; Environment = [pscustomobject]@{ ActiveDirectoryAuthority = 'https://login.microsoftonline.com/' } } }
        (Get-AzPsTokenProbe -Tenant 'tenant-of-the-test').Kind | Should -Be 'Unanswered'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('HostUri') -and $HostUri -ceq $script:Want }
    }
}
