# Requires -Modules Pester
# =============================================================================
# LoopbackNetworkCut.Tests.ps1
#
# A direct ResourceInventory.ps1 run, in a pwsh process of its own, whose Azure
# requests cross a real TCP link to a stand-in for Azure behind a firewall that
# cuts the link mid-run: it answers, then resets connections, cuts an answer
# off part way, and holds connections open with no answer.
#
# WHY THIS TEST EXISTS
# --------------------
# The other network tests hand the tool exceptions made in the shapes .NET
# builds. These tests let the .NET HTTP client meet a link that fails as a
# firewall or a dropped VPN makes it fail, and read what the whole run does:
#   - a cut that heals within the wait: the run waits (each wait and health
#     check is logged), sends the same request again, writes its report and
#     exits 0;
#   - a cut that does not heal: the wait gives up, the run says it stops
#     safely, asks Azure nothing more, writes no report and exits 1, as
#     docs/network-resilience.md says for a stop during resource discovery.
#
# The seam:
#   - The stand-in for Azure is a TcpListener on 127.0.0.1 (IPAddress.Loopback)
#     at a port the system picks, served by a runspace of this process. It is
#     never bound to another address, so no other machine can reach it; it
#     serves only made-up answers. The host's network is not changed.
#   - The child's profile holds the Az stand-ins (Tests/Helpers/AzPsStandIns.ps1).
#     Each Resource Graph request is a real HTTP request to the stand-in, made
#     by the .NET HTTP client with no proxy and a limit of 4 s, and its failure
#     is thrown as the client throws it; the answer of a request that went
#     through is a made-up page. The health check of the network wait asks the
#     stand-in too: the stand-in context's Resource Manager address is the
#     stand-in's.
#   - The child's Start-Sleep does not sleep, so the wait's schedule (15 s to
#     585 s) runs at once; a connection held open costs the real limit of the
#     request (4 s) or of the health check (15 s).
#   - The .NET HTTP client sends a request with no body (the health check's
#     GET) again on a new connection, up to 3 more times, when its connection
#     ends with no byte of the answer read; a request with a body (the Resource
#     Graph POST) it does not send again (MaxConnectionFailureRetries and
#     _canRetry in the .NET source, https://github.com/dotnet/runtime, files
#     SocketsHttpHandler/ConnectionPool/HttpConnectionPool.cs and
#     SocketsHttpHandler/HttpConnection.cs). So a reset health check can take
#     more than one connection, and the plans give resets only where that
#     does not move the next action to another request.
# No Azure, no sign-in.
#
# Run with:
#   Invoke-Pester ./Tests/LoopbackNetworkCut.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:PwshPath = (Get-Process -Id $PID).Path
    $script:Work = Join-Path $TestDrive 'cut'
    $script:Tree = Join-Path $script:Work 'tree'
    New-Item -ItemType Directory -Path $script:Tree -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
    }
    # One collector that writes one row from the resource it is given (-Service StandInWorking).
    $StandInServices = Join-Path $script:Tree 'Services/StandIn'
    New-Item -ItemType Directory -Path $StandInServices -Force | Out-Null
    @'
param($Sub, $Resources, $Task, $ResourceIdDictionary)
if ($Task -eq 'Processing')
{
    foreach ($1 in $Resources)
    {
        @{ 'ID' = $1.id; 'Subscription' = 'Demo Subscription'; 'ResourceGroup' = $1.resourcegroup; 'Name' = $1.name; 'Location' = $1.location }
    }
}
'@ | Set-Content -LiteralPath (Join-Path $StandInServices 'StandInWorking.ps1') -Encoding utf8

    # The child's own HOME, so its profile holds the stand-ins and nothing else.
    $script:ChildHome = Join-Path $script:Work 'home'
    $ProfileDir = Join-Path $script:ChildHome '.config/powershell'
    New-Item -ItemType Directory -Path $ProfileDir -Force | Out-Null
    $ProfileText = @'
$PSStyle.OutputRendering = 'PlainText'
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$Global:StandInSubs = @([pscustomobject]@{ id = '12345678-1234-1234-1234-123456789012'; name = 'Demo Subscription'; tenantId = 'tenant-demo'; state = 'Enabled' })
# One request to the stand-in for Azure (RDA_TEST_WIRE), as a new connection,
# with no proxy and a limit of 4 s. A failure is thrown as the HTTP client
# throws it.
function global:Invoke-StandInWire
{
    param([string]$Text)
    $Handler = [System.Net.Http.HttpClientHandler]::new()
    $Handler.UseProxy = $false
    $Client = [System.Net.Http.HttpClient]::new($Handler)
    $Client.Timeout = [TimeSpan]::FromSeconds(4)
    try
    {
        $Content = [System.Net.Http.StringContent]::new($Text)
        $Response = $Client.PostAsync(($env:RDA_TEST_WIRE + 'graph'), $Content).GetAwaiter().GetResult()
        $null = $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $Response.Dispose()
    }
    catch
    {
        $Failure = $_.Exception
        if ($Failure -is [System.Management.Automation.MethodInvocationException] -and $null -ne $Failure.InnerException) { $Failure = $Failure.InnerException }
        throw $Failure
    }
    finally
    {
        $Client.Dispose()
    }
}
# Each Resource Graph request crosses the link first; the page is made up here.
function global:Invoke-StandInGraph
{
    $Joined = $args -join ' '
    $global:LASTEXITCODE = 0
    if ($Joined -like 'account show*') { return '{"user":{"name":"tester"},"tenantId":"tenant-demo"}' }
    if ($Joined -like 'account list*') { return (ConvertTo-Json -InputObject @($Global:StandInSubs) -Compress) }
    if ($Joined -like 'graph*')
    {
        Invoke-StandInWire -Text $Joined
        if ($Joined -match 'desktopvirtualizationresources') { return '{"data":[{"count_":0}],"count":1}' }
        if ($Joined -match 'summarize count\(\)') { return '{"data":[{"count_":1}],"count":1}' }
        $Row = @{ id = '/subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/rg-demo/providers/Microsoft.Network/networkSecurityGroups/nsg-demo'; name = 'nsg-demo'; type = 'microsoft.network/networksecuritygroups'; location = 'eastus'; subscriptionId = '12345678-1234-1234-1234-123456789012'; resourceGroup = 'rg-demo'; properties = @{} }
        return (@{ data = @($Row); count = 1 } | ConvertTo-Json -Depth 5 -Compress)
    }
    return $null
}
function global:Start-Sleep { param($Seconds, $Milliseconds) }
function global:Get-AzContext { [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = 'tenant-demo' }; Subscription = [pscustomobject]@{ Id = '12345678-1234-1234-1234-123456789012'; Name = 'Demo Subscription' }; Account = [pscustomobject]@{ Id = 'tester' }; Environment = [pscustomobject]@{ Name = 'AzureCloud'; ResourceManagerUrl = $env:RDA_TEST_WIRE } } }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Get-AzAccessToken { param($ResourceUrl) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri)
    $Target = if ($Path) { $Path } else { $Uri }
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10) } }
    if ($Target -match '/providers/Microsoft\.Commerce/UsageAggregates\?') { return (& $Json @{ value = @() }) }
    if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = '/subscriptions/12345678-1234-1234-1234-123456789012/providers/Microsoft.Authorization/roleDefinitions/reader'; scope = '/subscriptions/12345678-1234-1234-1234-123456789012'; principalId = 'test-oid'; principalType = 'ServicePrincipal' } }) }) }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}
. $env:RDA_AZPS_STANDINS
'@
    Set-Content -LiteralPath (Join-Path $ProfileDir 'Microsoft.PowerShell_profile.ps1') -Value ([string]$ProfileText) -Encoding utf8

    # The stand-in for Azure, run in a runspace of this process. Each connection
    # gets one action: A answers (a Resource Graph request with 200, the health
    # check's GET with Azure Resource Manager's 400 error answer, both with a
    # request id), D resets the connection after reading the request, P sends the
    # head of an answer and part of its body, then closes, S holds the connection
    # open with no answer. Every connection is answered until the Resource Graph
    # request numbered $CutAt; from that one the actions of $Plan are taken in
    # turn. After the last, every connection is answered when $Recover is set, and
    # gets the last action again when it is not. Each connection is written to
    # $LogPath: its number, its peer, its request line and its action.
    $script:WireText = {
        param([System.Net.Sockets.TcpListener]$Listener, [string[]]$Plan, [int]$CutAt, [bool]$Recover, [string]$LogPath, [System.Threading.ManualResetEventSlim]$Stop)
        $Utf8 = [System.Text.UTF8Encoding]::new($false)
        $Held = [System.Collections.Generic.List[object]]::new()
        $Graph = 0
        $State = 'up'
        $Next = 0
        $Count = 0
        while (-not $Stop.IsSet)
        {
            if (-not $Listener.Pending()) { [System.Threading.Thread]::Sleep(10); continue }
            $Client = $Listener.AcceptTcpClient()
            $Count++
            $Stream = $Client.GetStream()
            $Stream.ReadTimeout = 5000
            # The request: its head up to the empty line, then the body its Content-Length gives.
            $Head = [System.Text.StringBuilder]::new()
            $One = [byte[]]::new(1)
            try
            {
                while (-not $Head.ToString().EndsWith("`r`n`r`n"))
                {
                    if ($Stream.Read($One, 0, 1) -le 0) { break }
                    $null = $Head.Append([char]$One[0])
                }
                $Length = if ($Head.ToString() -match '(?im)^Content-Length:\s*(\d+)') { [int]$Matches[1] } else { 0 }
                $Body = [byte[]]::new($Length)
                $Got = 0
                while ($Got -lt $Length)
                {
                    $N = $Stream.Read($Body, $Got, $Length - $Got)
                    if ($N -le 0) { break }
                    $Got += $N
                }
            }
            catch { $null = $_ }
            $Line = ($Head.ToString() -split "`r`n")[0]
            $IsGraph = $Line -like 'POST *'
            if ($State -eq 'up' -and $IsGraph)
            {
                $Graph++
                if ($Graph -eq $CutAt) { $State = 'down' }
            }
            $Action = 'A'
            if ($State -eq 'down')
            {
                if ($Next -lt $Plan.Count) { $Action = $Plan[$Next]; $Next++ }
                elseif ($Recover) { $State = 'back' }
                else { $Action = $Plan[$Plan.Count - 1] }
            }
            Add-Content -LiteralPath $LogPath -Value ('{0} {1} {2} {3}' -f $Count, [string]$Client.Client.RemoteEndPoint, $Line, $Action)
            try
            {
                switch ($Action)
                {
                    'A'
                    {
                        $Status, $Reason, $Text = if ($IsGraph) { 200, 'OK', '{"ok":true}' } else { 400, 'Bad Request', '{"error":{"code":"MissingApiVersionParameter","message":"stand-in"}}' }
                        $Bytes = $Utf8.GetBytes($Text)
                        $Answer = $Utf8.GetBytes(("HTTP/1.1 {0} {1}`r`nContent-Type: application/json`r`nContent-Length: {2}`r`nx-ms-request-id: 00000000-0000-0000-0000-000000000001`r`nConnection: close`r`n`r`n" -f $Status, $Reason, $Bytes.Length))
                        $Stream.Write($Answer, 0, $Answer.Length)
                        $Stream.Write($Bytes, 0, $Bytes.Length)
                        $Stream.Flush()
                        $Client.Close()
                    }
                    'D'
                    {
                        # A linger time of 0 makes the close a reset.
                        $Client.Client.LingerState = [System.Net.Sockets.LingerOption]::new($true, 0)
                        $Client.Close()
                    }
                    'P'
                    {
                        $Part = $Utf8.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nContent-Length: 4096`r`nx-ms-request-id: 00000000-0000-0000-0000-000000000002`r`nConnection: close`r`n`r`n{`"data`":[")
                        $Stream.Write($Part, 0, $Part.Length)
                        $Stream.Flush()
                        $Client.Close()
                    }
                    'S' { $Held.Add($Client) }
                }
            }
            catch { try { $Client.Close() } catch { $null = $_ } }
        }
        foreach ($Kept in $Held) { try { $Kept.Close() } catch { $null = $_ } }
    }

    function script:Start-CutWire
    {
        param([string]$Name, [string[]]$Plan, [int]$CutAt, [bool]$Recover)
        $Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $Listener.Start()
        $Stop = $null
        $Shell = $null
        try
        {
            $Log = Join-Path $script:Work ($Name + '-link.log')
            [System.IO.File]::WriteAllText($Log, '')
            $Stop = [System.Threading.ManualResetEventSlim]::new($false)
            $Shell = [powershell]::Create()
            $null = $Shell.AddScript($script:WireText.ToString()).AddArgument($Listener).AddArgument([string[]]$Plan).AddArgument($CutAt).AddArgument($Recover).AddArgument($Log).AddArgument($Stop)
            $Handle = $Shell.BeginInvoke()
            # What the system lists for this socket (127.0.0.1 at its port), while the stand-in listens.
            $Ss = @(Get-Command -Name 'ss', '/usr/sbin/ss' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)
            $Listed = if ($Ss.Count -gt 0) { @(& $Ss[0].Source -ltn 2>$null | Where-Object { $_ -match ('\s127\.0\.0\.1:{0}\s' -f $Listener.LocalEndpoint.Port) }) } else { $null }
        }
        catch
        {
            # The listener and its runspace are not left open on the test host when the start fails.
            if ($null -ne $Stop) { $Stop.Set() }
            if ($null -ne $Shell) { $Shell.Dispose() }
            $Listener.Stop()
            throw
        }
        [pscustomobject]@{ Listener = $Listener; Port = $Listener.LocalEndpoint.Port; Address = $Listener.LocalEndpoint.Address; Listed = $Listed; Log = $Log; Stop = $Stop; Shell = $Shell; Handle = $Handle }
    }

    function script:Stop-CutWire
    {
        param($Wire)
        $Wire.Stop.Set()
        $null = $Wire.Handle.AsyncWaitHandle.WaitOne(10000)
        $Wire.Listener.Stop()
        $Wire.Shell.Dispose()
    }

    # Starts the real script as the startup script of a child pwsh and waits at most 150 s for it to end.
    function script:Start-CutRun
    {
        param([string]$Name, [int]$Port)
        $Out = Join-Path $script:Work $Name
        New-Item -ItemType Directory -Path $Out -Force | Out-Null
        $Start = [System.Diagnostics.ProcessStartInfo]::new($script:PwshPath)
        # No -NoProfile: the profile is the seam.
        foreach ($Arg in @('-NonInteractive', '-File', (Join-Path $script:Tree 'ResourceInventory.ps1'), '-SubscriptionID', '12345678-1234-1234-1234-123456789012', '-SkipMetrics', '-SkipConsumption', '-OutputDirectory', $Out, '-Service', 'StandInWorking')) { $Start.ArgumentList.Add($Arg) }
        $Start.WorkingDirectory = $script:Tree
        $Start.Environment['HOME'] = $script:ChildHome
        $Start.Environment['XDG_CONFIG_HOME'] = Join-Path $script:ChildHome '.config'
        $Start.Environment['RDA_AZPS_STANDINS'] = Join-Path $script:RepoRoot 'Tests/Helpers/AzPsStandIns.ps1'
        $Start.Environment['RDA_TEST_WIRE'] = ('http://127.0.0.1:{0}/' -f $Port)
        # The health check uses the system's proxy setting: the stand-in's address goes direct.
        foreach ($Key in 'NO_PROXY', 'no_proxy') { $Start.Environment[$Key] = '127.0.0.1,localhost,::1' }
        $Start.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Child = [System.Diagnostics.Process]::Start($Start)
        $StdOut = $Child.StandardOutput.ReadToEndAsync()
        $StdErr = $Child.StandardError.ReadToEndAsync()
        $Ended = $Child.WaitForExit(150000)
        if (-not $Ended)
        {
            $Child.Kill($true)
            $Child.WaitForExit()
        }
        [pscustomobject]@{
            Ended    = $Ended
            ExitCode = $Child.ExitCode
            Seconds  = $Clock.Elapsed.TotalSeconds
            # Colour codes out, so a failure message stays readable text.
            Text     = ($StdOut.GetAwaiter().GetResult() + $StdErr.GetAwaiter().GetResult()) -creplace "\x1b\[[0-9;]*[A-Za-z]", ''
            Zip      = @(Get-ChildItem -LiteralPath $Out -Filter 'ResourcesReport_*.zip' -File -ErrorAction SilentlyContinue)
        }
    }

    # The connections the stand-in saw, one object each.
    function script:Read-CutLog
    {
        param([string]$Path)
        foreach ($Text in @(Get-Content -LiteralPath $Path | Where-Object { $_ }))
        {
            $Parts = $Text -split ' '
            [pscustomobject]@{ Number = [int]$Parts[0]; Peer = $Parts[1]; Method = $Parts[2]; Path = $Parts[3]; Action = $Parts[$Parts.Count - 1] }
        }
    }
}

Describe 'A direct run whose link to Azure is cut, then heals within the network wait' -Skip:$IsWindows {

    BeforeAll {
        # From the second Resource Graph request: an answer cut off; a health check
        # held open (15 s); one answered; the same request again, its connection
        # reset; one health check answered; then every connection is answered.
        $script:WireA = script:Start-CutWire -Name 'heals' -Plan @('P', 'S', 'A', 'D', 'A') -CutAt 2 -Recover $true
        try { $script:RunA = script:Start-CutRun -Name 'out-heals' -Port $script:WireA.Port }
        finally { script:Stop-CutWire -Wire $script:WireA }
        $script:LinkA = @(script:Read-CutLog -Path $script:WireA.Log)
    }

    It 'listens on 127.0.0.1 only' {
        $script:WireA.Address.ToString() | Should -BeExactly '127.0.0.1'
        if ($null -ne $script:WireA.Listed)
        {
            @($script:WireA.Listed) | Should -HaveCount 1
            @($script:WireA.Listed)[0] | Should -Match ('\s127\.0\.0\.1:{0}\s' -f $script:WireA.Port)
        }
        @($script:LinkA | Where-Object { $_.Peer -notlike '127.0.0.1:*' }) | Should -HaveCount 0
    }

    It 'met every action of the plan, in turn, on the link' {
        (@($script:LinkA | Select-Object -ExpandProperty Action) -join '') | Should -Match '^A+PSADAA'
    }

    It 'ends with exit 0 and its report' {
        $script:RunA.Ended | Should -BeTrue
        $script:RunA.ExitCode | Should -Be 0 -Because $script:RunA.Text
        $script:RunA.Zip.Count | Should -Be 1
    }

    It 'waits for the network twice, and says Azure answered again each time' {
        @([regex]::Matches($script:RunA.Text, '\[network\] Azure could not be reached during [^\r\n]*; pausing this run\. No subscription attempt is counted\.')).Count | Should -Be 2 -Because $script:RunA.Text
        @([regex]::Matches($script:RunA.Text, '\[network\] Azure answered again \(HTTP 400\) after \d\d:\d\d; repeating the same call')).Count | Should -Be 2
        $script:RunA.Text | Should -Match '\[network\] health check 1: no answer within 15 s'
        $script:RunA.Text | Should -Not -Match 'stopping safely'
    }

    It 'sends the Resource Graph request the cut ended again, until it is answered' {
        $Graph = @($script:LinkA | Where-Object { $_.Method -eq 'POST' })
        # The request cut off (P), the same request reset (D), then answered (A).
        (@($Graph | Select-Object -ExpandProperty Action) -join '') | Should -Match 'APDA'
    }
}

Describe 'A direct run whose link to Azure is cut and does not heal' -Skip:$IsWindows {

    BeforeAll {
        # From the second Resource Graph request: an answer cut off; a health check
        # held open (15 s); then every connection is reset.
        $script:WireB = script:Start-CutWire -Name 'stays-cut' -Plan @('P', 'S', 'D') -CutAt 2 -Recover $false
        try { $script:RunB = script:Start-CutRun -Name 'out-stays-cut' -Port $script:WireB.Port }
        finally { script:Stop-CutWire -Wire $script:WireB }
        $script:LinkB = @(script:Read-CutLog -Path $script:WireB.Log)
    }

    It 'listens on 127.0.0.1 only' {
        $script:WireB.Address.ToString() | Should -BeExactly '127.0.0.1'
        @($script:LinkB | Where-Object { $_.Peer -notlike '127.0.0.1:*' }) | Should -HaveCount 0
    }

    It 'checks Azure on the whole schedule (7 health checks), then says it stops safely' {
        $script:RunB.Text | Should -Match '\[network\] health check 1: no answer within 15 s'
        $script:RunB.Text | Should -Match '\[network\] health check 7: '
        $script:RunB.Text | Should -Not -Match '\[network\] health check 8'
        $script:RunB.Text | Should -Match '\[network\] Azure could not be reached for \d\d:\d\d; stopping safely\.'
        $script:RunB.Text | Should -Not -Match 'Azure answered again'
    }

    It 'stops during resource discovery with exit 1 and writes no report' {
        $script:RunB.Ended | Should -BeTrue
        $script:RunB.Text | Should -Match 'Resource discovery failed'
        $script:RunB.ExitCode | Should -Be 1 -Because $script:RunB.Text
        $script:RunB.Zip.Count | Should -Be 0
    }

    It 'asks the link nothing more once the wait has given up' {
        # After the first request: the cut request, then only the 7 health checks.
        # Health check 1 is held open, and is not sent again; each of checks 2 to 7
        # is reset, and the HTTP client sends it 1 to 4 times (see the top of this
        # file). No Resource Graph request follows the cut one.
        $After = @($script:LinkB | Where-Object { $_.Number -gt 1 })
        $Posts = @($After | Where-Object { $_.Method -eq 'POST' })
        $Posts | Should -HaveCount 1 -Because $script:RunB.Text
        $Posts[0].Action | Should -BeExactly 'P'
        $Gets = @($After | Where-Object { $_.Method -eq 'GET' })
        @($Gets | Where-Object { $_.Action -eq 'S' }) | Should -HaveCount 1
        $Reset = @($Gets | Where-Object { $_.Action -eq 'D' })
        $Reset.Count | Should -BeGreaterOrEqual 6 -Because $script:RunB.Text
        $Reset.Count | Should -BeLessOrEqual 24 -Because $script:RunB.Text
        $Gets.Count | Should -Be ($Reset.Count + 1)
        $After[-1].Method | Should -BeExactly 'GET'
    }
}
