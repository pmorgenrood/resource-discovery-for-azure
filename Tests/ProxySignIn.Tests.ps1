# Requires -Modules Pester
# =============================================================================
# ProxySignIn.Tests.ps1
#
# A proxy between the machine and Azure that asks for a sign-in: it answers the
# request for a tunnel with HTTP 407, and no request reaches Azure.
#
# WHY THIS TEST EXISTS
# --------------------
# Such a proxy refuses every call of every subscription. Read as an answer of
# Azure, each subscription fails on its own and counts a failed run, and after a
# few runs the tool leaves those subscriptions out. Read as a lost network, the
# run waits for a proxy that renews its sign-in, and else stops with its state
# kept. The address of a proxy can hold a user and a password, and .NET writes
# the address into its error text, so no line of the wait may repeat that text.
#
# The proxy is a TcpListener on 127.0.0.1 at a port the system picks: no other
# machine can reach it. No Azure, no sign-in. Run with:
#   Invoke-Pester ./Tests/ProxySignIn.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')

    # The error of the .NET HTTP client for a tunnel that the proxy refuses. The code
    # is .NET 8 and later (PowerShell 7.4), the status .NET 9 and later.
    function New-TunnelRefusal([int]$Status, [switch]$WithCode, [switch]$WithStatus, [string]$Text)
    {
        if ([string]::IsNullOrEmpty($Text)) { $Text = "The proxy tunnel request to proxy 'http://made-user:made-pass@proxy.example.test:8080/' failed with status code '{0}'.`"" -f $Status }
        if (-not $WithCode) { return [System.Net.Http.HttpRequestException]::new($Text) }
        $Code = if ($WithStatus) { [System.Net.HttpStatusCode]$Status } else { $null }
        [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, $Text, $null, $Code)
    }
}

Describe 'A warning that repeats the refusal of the proxy' {

    It 'reads as a network failure for 407, and not for 403' {
        $Text = "Unable to acquire token for tenant 'domain.example.test' with error 'The proxy tunnel request to proxy 'http://proxy.example.test:8080/' failed with status code '{0}'.'"
        Test-RdaNetworkWarningText -Text $Text.Replace('{0}', '407') | Should -BeTrue
        Test-RdaNetworkWarningText -Text $Text.Replace('{0}', '403') | Should -BeFalse
    }
}

Describe 'A proxy that refuses the tunnel to Azure, as Test-RdaNetworkFailure reads it' {

    It 'is a lost network when the proxy asks for a sign-in, from the text alone' {
        Test-RdaNetworkFailure -Exception (New-TunnelRefusal -Status 407) | Should -BeTrue
        Test-RdaNetworkFailure -Exception ([System.Exception]::new('outer', (New-TunnelRefusal -Status 407))) | Should -BeTrue
    }

    It 'is a lost network when the proxy asks for a sign-in, with the code of .NET 8' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) {
        Test-RdaNetworkFailure -Exception (New-TunnelRefusal -Status 407 -WithCode) | Should -BeTrue
    }

    It 'is a lost network when the proxy asks for a sign-in, with the status of .NET 9 and another text' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) {
        Test-RdaNetworkFailure -Exception (New-TunnelRefusal -Status 407 -WithCode -WithStatus -Text 'other text') | Should -BeTrue
    }

    It 'is not a lost network for HTTP <Status>' -ForEach @(@{ Status = 403 }, @{ Status = 502 }) {
        Test-RdaNetworkFailure -Exception (New-TunnelRefusal -Status $Status) | Should -BeFalse
    }

    It 'is not a lost network when the text stands in an error of another kind' {
        Test-RdaNetworkFailure -Exception ([System.Exception]::new((New-TunnelRefusal -Status 407).Message)) | Should -BeFalse
    }

    It 'is not a lost network when Azure answers with the status' {
        $Ex = [System.Net.Http.HttpRequestException]::new('request failed', $null, [System.Net.HttpStatusCode]::ProxyAuthenticationRequired)
        Test-RdaNetworkFailure -Exception $Ex | Should -BeFalse
    }
}

Describe 'A health check through a proxy that asks for a sign-in' {

    BeforeAll {
        $script:Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $script:Listener.Start()
        $script:Proxy = Start-ThreadJob -ArgumentList $script:Listener -ScriptBlock {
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
        $script:ProxyBefore = [System.Net.Http.HttpClient]::DefaultProxy
        [System.Net.Http.HttpClient]::DefaultProxy = [System.Net.WebProxy]::new(('http://made-user:made-pass@127.0.0.1:{0}' -f $script:Listener.LocalEndpoint.Port))
    }

    AfterAll {
        [System.Net.Http.HttpClient]::DefaultProxy = $script:ProxyBefore
        $script:Listener.Stop()
        $script:Proxy | Wait-Job -Timeout 5 | Out-Null
        $script:Proxy | Remove-Job -Force
    }

    It 'says that the proxy asks for a sign-in, without its address (<Name>)' -ForEach @(
        @{ Name = 'Azure Resource Manager'; Other = $false }
        @{ Name = 'another host'; Other = $true }
    ) {
        $Answer = Test-RdaAzureEndpoint -Uri 'https://azure.example.test/' -TimeoutSeconds 10 -AnyAnswer:$Other
        $Answer.Ok | Should -BeFalse
        $Answer.ProxySignIn | Should -BeTrue
        $Answer.Failure | Should -BeExactly 'the proxy asks for a sign-in (HTTP 407)'
    }

    It 'gives an error that the run waits for' {
        $Client = [System.Net.Http.HttpClient]::new()
        try
        {
            $Failure = $null
            try { $null = $Client.GetAsync('https://azure.example.test/').GetAwaiter().GetResult() } catch { $Failure = $_ }
            $Failure | Should -Not -BeNullOrEmpty
            Test-RdaNetworkFailure -Exception $Failure | Should -BeTrue
        }
        finally { $Client.Dispose() }
    }
}

Describe 'The wait for a proxy that asks for a sign-in, on a clock the test sets' {

    BeforeEach {
        Reset-RdaNetworkState
        $script:DirectBefore = Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $Global:RdaDirectRun = $false
        $script:Fake = 0.0
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        $script:Checks = [System.Collections.Generic.List[double]]::new()
        # What the checks of each host find, in order; the last one stays.
        $script:Arm = @('407')
        $script:Host2 = @('ok')
        $script:HostChecks = 0
        Mock Write-Log { $script:Lines.Add(('{0}: {1}' -f $Severity, $Message)) }
        Mock Get-RdaElapsedSeconds { $script:Fake }
        Mock Start-Sleep { $script:Fake += [double]$Seconds }
        Mock Test-RdaAzureEndpoint {
            if ($script:Checks.Count -ge 30) { throw 'the wait did not end: 30 checks were made' }
            if ($AnyAnswer) { $Found = $script:Host2[[math]::Min($script:HostChecks, $script:Host2.Count - 1)]; $script:HostChecks++ }
            else { $Found = $script:Arm[[math]::Min($script:Checks.Count, $script:Arm.Count - 1)]; $script:Checks.Add($script:Fake) }
            switch ($Found)
            {
                'ok' { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
                '407' { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'the proxy asks for a sign-in (HTTP 407)'; NameNotFound = $false; ProxySignIn = $true } }
                default { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed'; NameNotFound = $false } }
            }
        }
        $script:Why = New-TunnelRefusal -Status 407
    }

    AfterEach {
        Reset-RdaNetworkState
        $Global:RdaDirectRun = $script:DirectBefore
    }

    It 'gives up after three checks in a row that get 407, and names the proxy and the part of the README' {
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -BeFalse
        @($script:Checks) | Should -Be @(15, 45, 105)
        Test-RdaNetworkDown | Should -BeTrue
        $script:Lines[-1] | Should -BeExactly 'Error: [network] Azure could not be reached for 01:45; stopping safely. Once Azure can be reached, run the command this run prints at its end to go on. The proxy between this machine and Azure asks for a sign-in (HTTP 407): see "Behind a proxy" in the README.'
        ($script:Lines -join "`n") | Should -Not -Match 'made-user|made-pass|proxy\.example'
    }

    It 'goes on when the proxy lets the third check through' {
        $script:Arm = @('407', '407', 'ok')
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -BeTrue
        Test-RdaNetworkDown | Should -BeFalse
    }

    It 'does not count two checks and one more after another failure as three in a row' {
        $script:Arm = @('407', '407', 'dns', '407', '407', 'ok')
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -BeTrue
        $script:Checks.Count | Should -Be 6
        Test-RdaNetworkDown | Should -BeFalse
    }

    It 'does not name the proxy when the last checks failed in another way' {
        $script:Arm = @('407', '407', 'dns')
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -BeFalse
        $script:Checks.Count | Should -Be 7
        $script:Lines[-1] | Should -Not -Match 'proxy'
    }

    It 'goes on without the other host when only that host gets 407' {
        $script:Arm = @('ok')
        $script:Host2 = @('407')
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why -HostUri 'https://logs.example.test/x' | Should -BeTrue
        $script:Checks.Count | Should -Be 7
        Test-RdaNetworkDown | Should -BeFalse
        @($script:Lines | Where-Object { $_ -like 'Error:*' }) | Should -HaveCount 0
    }

    It 'marks that a proxy ended the wait, and the start of a run clears the mark' {
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -BeFalse
        $Global:RdaNetworkProxySignIn | Should -BeExactly $true
        Reset-RdaNetworkState
        $Global:RdaNetworkProxySignIn | Should -BeExactly $false
    }

    It 'leaves the mark off when <Name>' -ForEach @(
        @{ Name = 'the network comes back'; Found = @('407', '407', 'ok'); Back = $true }
        @{ Name = 'the last checks failed in another way'; Found = @('407', '407', 'dns'); Back = $false }
    ) {
        $script:Arm = $Found
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -Be $Back
        $Global:RdaNetworkProxySignIn | Should -BeExactly $false
    }

    It 'starts from zero in the next run' {
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -BeFalse
        Reset-RdaNetworkState
        $script:Fake = 0.0; $script:Checks.Clear(); $script:Arm = @('407', '407', 'ok')
        Wait-RdaNetworkRecovery -Activity 'a test call' -Exception $script:Why | Should -BeTrue
        $script:Checks.Count | Should -Be 3
    }
}

Describe 'The README part that the line names' {
    It 'is there' {
        Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw | Should -Match '\*\*Behind a proxy\.\*\*'
    }
}
