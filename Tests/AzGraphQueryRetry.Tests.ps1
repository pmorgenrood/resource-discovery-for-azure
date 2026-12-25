# Requires -Modules Pester
# =============================================================================
# AzGraphQueryRetry.Tests.ps1
#
# Unit tests for the error handling and bounded retry of
# Invoke-AzGraphQuerySafe (Functions/ResourceInventory.Functions.ps1) - the
# single wrapper every resource-discovery Resource Graph query goes through.
#
# WHY THIS TEST EXISTS
# --------------------
# A dropped/changed network mid-run (VPN switch), Resource Graph throttling,
# or a 5xx blip during discovery used to throw on the first failure and fail
# the whole subscription. The wrapper retries TRANSIENT failures (408, 429,
# 5xx, a request that throws) with backoff, honouring Retry-After, but fails
# FAST + LOUD on clearly-permanent ones (400, 401, 403, 404). A response too
# large for one page is asked for again with half the page size, down to one
# row. Invoke-AzRestMethod does not throw on an HTTP error, so the wrapper
# reads the status code itself.
#
# The retry cap must hold under the production $ErrorActionPreference of
# 'SilentlyContinue', which suppresses a bare `throw`: a loop that relied on
# throw to leave would run forever, and a failure that throws only once could
# be swallowed and continue with an empty page. The last Describe runs the
# wrapper in a child pwsh under that preference to prove both.
#
# The seam: Invoke-AzRestMethod is mocked with canned responses, and
# Start-Sleep is mocked so backoff waits are not incurred. Assertions are on
# OBSERVABLE behaviour: how many requests were made, how long it slept, and
# what was thrown.
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/AzGraphQueryRetry.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $FunctionsFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1'
    if (-not (Test-Path $FunctionsFile)) { throw "ResourceInventory.Functions.ps1 not found at $FunctionsFile" }
    . $FunctionsFile

    # Something for Mock to replace, so the suite never loads Az.Accounts.
    function Invoke-AzRestMethod { param($Method, $Path, $Payload, $Uri) }

    $script:Sub = '12345678-1234-1234-1234-123456789012'

    function New-GraphResponse
    {
        param([object[]]$Rows = @(), [string]$SkipToken, [int]$Status = 200, [string]$Content, $Headers = @{})
        if (-not $PSBoundParameters.ContainsKey('Content'))
        {
            $Body = [ordered]@{ totalRecords = $Rows.Count; count = $Rows.Count; data = @($Rows); facets = @(); resultTruncated = 'false' }
            if ($SkipToken) { $Body['$skipToken'] = $SkipToken }
            $Content = $Body | ConvertTo-Json -Depth 10 -Compress
        }
        [pscustomobject]@{ StatusCode = $Status; Content = $Content; Headers = $Headers }
    }

    function New-GraphError
    {
        param([int]$Status, [string]$Code, [string]$Message, [string]$DetailCode, $Headers = @{})
        $Err = [ordered]@{ code = $Code; message = $Message }
        if ($DetailCode) { $Err.details = @(@{ code = $DetailCode; message = ('{0} detail' -f $DetailCode) }) }
        New-GraphResponse -Status $Status -Content (@{ error = $Err } | ConvertTo-Json -Depth 5 -Compress) -Headers $Headers
    }
}

Describe 'Invoke-AzGraphQuerySafe retry behavior' {

    BeforeAll {
        Mock -CommandName Start-Sleep -MockWith { }
    }

    Context 'Success path (HTTP 200, valid JSON)' {

        BeforeAll {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphResponse -Rows @(@{ count_ = 42 }) }
        }

        It 'returns the parsed object' {
            $Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            $Result.data.count_ | Should -Be 42
        }

        It 'sends one POST to the Resource Graph resources endpoint (no retries on success)' {
            Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub | Out-Null
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1 -ParameterFilter { $Method -eq 'POST' -and $Path -eq '/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01' }
        }

        It 'never sleeps on success' {
            Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub | Out-Null
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 0
        }
    }

    Context '-Lowercase lowercases the payload before parsing' {

        BeforeAll {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphResponse -Content '{"totalRecords":1,"count":1,"data":[{"Name":"MyResource"}],"facets":[],"resultTruncated":"false"}' }
        }

        It 'returns lowercased keys and values' {
            $Result = Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub -Lowercase
            $Result.data.name | Should -Be 'myresource'
            $Result.data[0].PSObject.Properties.Name | Should -Be @('name')
        }
    }

    Context 'Transient failure (HTTP 503) retries then fails loud' {

        BeforeAll {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphError -Status 503 -Code 'ServiceUnavailable' -Message 'connection reset (transient)' }
        }

        It 'throws after exhausting retries' {
            { Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub } | Should -Throw
        }

        It 'attempts 4 times total (1 initial + 3 retries)' {
            try { Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub | Out-Null } catch { }
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 4
        }

        It 'sleeps 3 times (once before each retry)' {
            try { Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub | Out-Null } catch { }
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 3
        }

        It 'surfaces the status, the error code and message, and the attempt count in the throw' {
            $Msg = $null
            try { Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub | Out-Null }
            catch { $Msg = $_.Exception.Message }
            $Msg | Should -Match 'after 4 attempt\(s\)'
            $Msg | Should -Match 'HTTP 503'
            $Msg | Should -Match 'ServiceUnavailable'
            $Msg | Should -Match 'connection reset'
            $Msg | Should -Match ([regex]::Escape('Query: resources | summarize count()'))
        }
    }

    Context 'Other transient statuses (500, 502, 504, 408) and a request that throws are retried' {

        BeforeAll {
            # The real helper's marked timeout, made once and shared by the cases below.
            # Wait-Event is a slow cmdlet that honours stop requests; a 5 s wait given
            # 0.3 s is only a way to get the helper's real timeout exception. The compiled
            # cmdlet in NetworkResilience.Tests.ps1 is the test that models a call that
            # ignores a stop request. The wait below lets the given-up call end before any
            # case runs, so it cannot hold a runspace during them.
            $StuckBefore = Get-RdaStuckCallCount -Kind Runspace
            $SavedBoundedCalls = $env:RDA_BOUNDED_CALLS
            $script:OwnTimeout = $null
            try
            {
                # The kill switch would run Wait-Event inline, and it would then not time out.
                $env:RDA_BOUNDED_CALLS = $null
                try
                {
                    Invoke-RdaBoundedCommand -CommandName 'Wait-Event' -Parameters @{ SourceIdentifier = 'rda-test-never-raised'; Timeout = 5 } -TimeoutSeconds 0.3
                }
                catch
                {
                    $script:OwnTimeout = $_.Exception
                }
            }
            finally
            {
                $env:RDA_BOUNDED_CALLS = $SavedBoundedCalls
            }
            # Thread.Sleep, because Start-Sleep may be mocked here.
            $Deadline = [datetime]::UtcNow.AddSeconds(20)
            while ((Get-RdaStuckCallCount -Kind Runspace) -gt $StuckBefore -and [datetime]::UtcNow -lt $Deadline)
            {
                [System.Threading.Thread]::Sleep(100)
            }
            Get-RdaStuckCallCount -Kind Runspace | Should -Be $StuckBefore
        }

        It 'retries HTTP <Status>' -TestCases @(@{ Status = 500 }, @{ Status = 502 }, @{ Status = 504 }, @{ Status = 408 }) {
            param($Status)
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            $script:Answers.Enqueue((New-GraphError -Status $Status -Code 'Transient' -Message 'try again'))
            $script:Answers.Enqueue((New-GraphResponse -Rows @(@{ count_ = 1 })))
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Answers.Dequeue() }

            $Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            $Result.data.count_ | Should -Be 1
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 2
        }

        It 'retries when Invoke-AzRestMethod itself throws (network failure)' {
            # The request is repeated after the network wait, which uses no attempt.
            $Global:RdaNetworkDown = $false
            $script:Calls = 0
            Mock -CommandName Test-RdaAzureEndpoint -MockWith { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
            Mock -CommandName Write-Log -MockWith { }
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Calls++; if ($script:Calls -eq 1) { throw 'No such host is known.' }; New-GraphResponse -Rows @(@{ count_ = 5 }) }

            $Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            $Result.data.count_ | Should -Be 5
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 2
            # The network wait (15 s) instead of a backoff that would use up an attempt.
            Should -Invoke -CommandName Test-RdaAzureEndpoint -Exactly -Times 1
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 1 -ParameterFilter { $Seconds -eq 15 }
        }

        # HttpRequestError and this constructor are .NET 8 (PowerShell 7.4) and later.
        It 'retries a failed proxy tunnel with backoff, without the network wait' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) {
            # A SOCKS handshake that ended early: ProxyTunnelError around a plain
            # IOException. It is not proof the network is down, so the normal
            # transient retry handles it.
            $Global:RdaNetworkDown = $false
            $script:Calls = 0
            Mock -CommandName Test-RdaAzureEndpoint -MockWith { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
            Mock -CommandName Write-Log -MockWith { }
            Mock -CommandName Invoke-AzRestMethod -MockWith {
                $script:Calls++
                if ($script:Calls -eq 1)
                {
                    throw [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'request failed', [System.IO.IOException]::new('handshake ended early'), $null)
                }
                New-GraphResponse -Rows @(@{ count_ = 6 })
            }

            $Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            $Result.data.count_ | Should -Be 6
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 2
            Should -Invoke -CommandName Test-RdaAzureEndpoint -Exactly -Times 0
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 1 -Scope It
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 0 -Scope It -ParameterFilter { $Seconds -eq 15 }
        }

        It 'waits once for a request that ran out of its own time limit, then <Outcome>' -TestCases @(
            @{ Outcome = 'recovers on the next request'; Timeouts = 1; Requests = 2 }
            @{ Outcome = 'gives up after its attempts instead of waiting again'; Timeouts = 99; Requests = 5 }
        ) {
            param($Timeouts, $Requests)
            # A frozen call (no exception, no answer) is what the time limit is for.
            Test-RdaBoundedTimeout -Exception $script:OwnTimeout | Should -BeTrue
            $script:Timeouts = $Timeouts
            $Global:RdaNetworkDown = $false
            $script:Calls = 0
            Mock -CommandName Test-RdaAzureEndpoint -MockWith { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
            Mock -CommandName Write-Log -MockWith { }
            Mock -CommandName Invoke-AzRestMethod -MockWith {
                $script:Calls++
                if ($script:Calls -le $script:Timeouts)
                {
                    throw $script:OwnTimeout
                }
                New-GraphResponse -Rows @(@{ count_ = 5 })
            }

            $Msg = $null
            $Result = $null
            try
            {
                $Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            }
            catch
            {
                $Msg = $_.Exception.Message
            }
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times $Requests
            # One network wait only: a slow answer is not proof the network is down.
            Should -Invoke -CommandName Test-RdaAzureEndpoint -Exactly -Times 1
            if ($Timeouts -eq 1)
            {
                $Result.data.count_ | Should -Be 5
            }
            else
            {
                $Msg | Should -MatchExactly 'did not answer within'
                $Msg | Should -Match 'after 4 attempt\(s\)'
            }
        }

        It 'waits for the network at most 5 times while each wait ends well, then ends on its own attempts (9 requests)' {
            $Global:RdaNetworkDown = $false
            $Global:RdaTestWaits = 0
            Mock -CommandName Start-Sleep -MockWith { }
            Mock -CommandName Write-Log -MockWith { }
            # Each wait ends well (Azure answers its health check) while the page keeps
            # failing for network loss, as when only another host is blocked. Past 20
            # waits the wait gives up, so a page with no cap still ends here.
            Mock -CommandName Wait-RdaNetworkRecovery -MockWith { $Global:RdaTestWaits++; $Global:RdaTestWaits -le 20 }
            Mock -CommandName Invoke-AzRestMethod -MockWith { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }

            $Page = Invoke-AzGraphPage -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            $Page.Ok | Should -BeFalse
            Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
            # 5 sent again after a wait, then the 4 attempts of the page.
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 9
        }

        It 'logs that the call did not answer in time, not that Azure could not be reached' {
            $Global:RdaNetworkDown = $false
            $script:Calls = 0
            $script:Logged = [System.Collections.Generic.List[string]]::new()
            Mock -CommandName Start-Sleep -MockWith { }
            Mock -CommandName Test-RdaAzureEndpoint -MockWith { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
            Mock -CommandName Write-Log -MockWith { $script:Logged.Add([string]$Message) }
            Mock -CommandName Invoke-AzRestMethod -MockWith {
                $script:Calls++
                if ($script:Calls -eq 1) { throw $script:OwnTimeout }
                New-GraphResponse -Rows @(@{ count_ = 7 })
            }

            $Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            $Result.data.count_ | Should -Be 7
            $First = @($script:Logged | Where-Object { ([string]$_).StartsWith('[network]', [System.StringComparison]::OrdinalIgnoreCase) })[0]
            $First | Should -Not -MatchExactly 'could\ not\ be\ reached'
            $First | Should -MatchExactly 'a\ Resource\ Graph\ query\ did\ not\ answer\ within\ 0\.3\ s'
        }
    }

    Context 'Permanent failure (HTTP 403 AuthorizationFailed) fails fast, no retries' {

        BeforeAll {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphError -Status 403 -Code 'AuthorizationFailed' -Message 'The client does not have authorization to perform action' }
        }

        It 'throws' {
            { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub } | Should -Throw
        }

        It 'makes exactly one request (no retries on a permanent error)' {
            try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub | Out-Null } catch { }
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1
        }

        It 'never sleeps (fails before any backoff)' {
            try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub | Out-Null } catch { }
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 0
        }

        It 'reports the status, code and message, and that it failed on the first attempt' {
            $Msg = $null
            try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub | Out-Null } catch { $Msg = $_.Exception.Message }
            $Msg | Should -Match 'after 1 attempt\(s\)'
            $Msg | Should -Match 'HTTP 403'
            $Msg | Should -Match 'AuthorizationFailed'
            $Msg | Should -Match 'does not have authorization'
        }
    }

    Context 'Malformed KQL (HTTP 400 BadRequest) fails fast, no retries' {

        BeforeAll {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphError -Status 400 -Code 'BadRequest' -Message 'Please provide below info when asking for support' -DetailCode 'InvalidQuery' }
        }

        It 'makes exactly one request and names the status and code' {
            $Msg = $null
            try { Invoke-AzGraphQuerySafe -Query 'this ||| is not valid' -SubscriptionId $script:Sub | Out-Null } catch { $Msg = $_.Exception.Message }
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1
            $Msg | Should -Match 'HTTP 400'
            $Msg | Should -Match 'BadRequest'
            $Msg | Should -Match 'InvalidQuery'
        }
    }

    Context 'HTTP 401 and 404 are permanent too' {

        It 'fails HTTP <Status> on the first attempt' -TestCases @(@{ Status = 401 }, @{ Status = 404 }) {
            param($Status)
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphError -Status $Status -Code 'Nope' -Message 'not retried' }
            { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub } | Should -Throw -ExpectedMessage "*HTTP $Status*"
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 0
        }
    }

    Context 'Throttling (HTTP 429) without Retry-After retries with a longer backoff' {

        BeforeAll {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphError -Status 429 -Code 'RateLimiting' -Message 'request rate exceeded' }
        }

        It 'still attempts 4 times' {
            try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub | Out-Null } catch { }
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 4
        }

        It 'every backoff is the doubled (throttled) duration, >= 2s' {
            # Non-throttled backoff would be 1,2,4 (first < 2). Throttled doubles
            # to 2,4,8, so ALL three sleeps must be >= 2s.
            try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub | Out-Null } catch { }
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 3 -ParameterFilter { $Seconds -ge 2 }
        }
    }

    Context 'Throttling (HTTP 429) with Retry-After waits as long as Azure asks, capped' {

        It 'sleeps the Retry-After seconds before the retry' {
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            $script:Answers.Enqueue((New-GraphError -Status 429 -Code 'RateLimiting' -Message 'slow down' -Headers @{ 'Retry-After' = '7' }))
            $script:Answers.Enqueue((New-GraphResponse -Rows @(@{ count_ = 3 })))
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Answers.Dequeue() }

            $Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub
            $Result.data.count_ | Should -Be 3
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 1
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 1 -ParameterFilter { $Seconds -eq 7 }
        }

        It 'reads Retry-After from real HTTP response headers' {
            $Headers = ([System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::TooManyRequests)).Headers
            $Headers.RetryAfter = [System.Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds(9))
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            $script:Answers.Enqueue((New-GraphError -Status 429 -Code 'RateLimiting' -Message 'slow down' -Headers $Headers))
            $script:Answers.Enqueue((New-GraphResponse -Rows @(@{ count_ = 3 })))
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Answers.Dequeue() }

            Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub | Out-Null
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 1 -ParameterFilter { $Seconds -eq 9 }
        }

        It 'caps a very long Retry-After at 60 seconds' {
            # Name kept from the base suite. Azure does not serve a request sent
            # before its Retry-After ends, so an hour is not cut to 60 s: it is
            # longer than the page's whole wait budget, so the page ends at once,
            # with no wait and no early request (Tests/RetryAfterBudget.Tests.ps1
            # covers a Retry-After that fits the budget).
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            $script:Answers.Enqueue((New-GraphError -Status 429 -Code 'RateLimiting' -Message 'slow down' -Headers @{ 'Retry-After' = '3600' }))
            $script:Answers.Enqueue((New-GraphResponse -Rows @(@{ count_ = 3 })))
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Answers.Dequeue() }

            ({ Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId $script:Sub } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'Retry-After'
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 0
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1
        }
    }

    Context 'A response too large for one page (ResponsePayloadTooLarge)' {

        BeforeAll {
            # A stand-in for a table of rows. A page is refused when it asks for
            # more rows than $script:Fits gives for its first row, and an answer
            # is at least $script:PageBytes long. The skip token is the offset
            # of the next row. Every request is kept as offset/rows.
            function Invoke-SizedGraph
            {
                param([int]$Total)
                $script:Asked = [System.Collections.Generic.List[string]]::new()
                $script:Total = $Total
                Mock -CommandName Invoke-AzRestMethod -MockWith {
                    $Options = ($Payload | ConvertFrom-Json).options
                    $Top = [int]$Options.'$top'
                    $At = if ($Options.PSObject.Properties['$skipToken']) { [int]$Options.'$skipToken' } else { 0 }
                    $script:Asked.Add(('{0}/{1}' -f $At, $Top))
                    if ($Top -gt (& $script:Fits $At)) { return (New-GraphError -Status 400 -Code 'BadRequest' -Message 'too big' -DetailCode 'ResponsePayloadTooLarge') }
                    $End = [math]::Min($At + $Top, $script:Total)
                    $Rows = [string]::Join(',', @(for ($i = $At; $i -lt $End; $i++) { '{{"n":{0}}}' -f $i }))
                    $Next = if ($End -lt $script:Total) { ',"$skipToken":"{0}"' -f $End } else { '' }
                    $Text = '{{"data":[{0}],"resultTruncated":"false"{1}}}' -f $Rows, $Next
                    New-GraphResponse -Content $Text.PadRight([math]::Max($Text.Length, $script:PageBytes))
                }
                Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub
            }
        }

        It 'asks again with half the page size and keeps the smaller size while the answers stay large' {
            $script:Fits = { 500 }
            $script:PageBytes = 7MB

            $Result = Invoke-SizedGraph -Total 1500
            @($script:Asked) | Should -Be @('0/1000', '0/500', '500/500', '1000/500')
            @($Result.data.n) | Should -Be @(0..1499)
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 0
        }

        It 'doubles the page size again, up to the first size, once the answers are small' {
            # Only the first 250 rows are large.
            $script:Fits = { param($At) if ($At -lt 250) { 250 } else { 1000 } }
            $script:PageBytes = 0

            $Result = Invoke-SizedGraph -Total 3500
            @($script:Asked) | Should -Be @('0/1000', '0/500', '0/250', '250/500', '750/1000', '1750/1000', '2750/1000')
            @($Result.data.n) | Should -Be @(0..3499) -Because 'every row is read once, in order'
            Should -Invoke -CommandName Start-Sleep -Exactly -Times 0
        }

        It 'does not grow a page past the first size when doubling does not meet it' {
            # Only the first 62 rows are large: 62 doubles to 992, and twice that is more than 1000.
            $script:Fits = { param($At) if ($At -lt 62) { 62 } else { 5000 } }
            $script:PageBytes = 0

            $Result = Invoke-SizedGraph -Total 3500
            @($script:Asked) | Should -Be @('0/1000', '0/500', '0/250', '0/125', '0/62', '62/124', '186/248', '434/496', '930/992', '1922/1000', '2922/1000')
            @($Result.data.n) | Should -Be @(0..3499) -Because 'every row is read once, in order'
        }

        It 'stops asking for more rows after 3 refused larger pages' {
            $script:Fits = { 250 }
            $script:PageBytes = 0

            $Result = Invoke-SizedGraph -Total 2000
            @($script:Asked) | Should -Be @('0/1000', '0/500', '0/250', '250/500', '250/250', '500/500', '500/250', '750/500', '750/250', '1000/250', '1250/250', '1500/250', '1750/250')
            @($Result.data.n) | Should -Be @(0..1999) -Because 'every row is read once, in order'
        }

        It 'counts the length of an answer in bytes, not in characters' {
            # 5 million characters of two bytes each: twice their bytes is over
            # the length up to which a larger page is asked for, twice their
            # characters is not.
            $script:Tops = [System.Collections.Generic.List[int]]::new()
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            $script:Answers.Enqueue((New-GraphError -Status 400 -Code 'BadRequest' -Message 'too big' -DetailCode 'ResponsePayloadTooLarge'))
            $script:Answers.Enqueue((New-GraphResponse -Content ('{"data":[{"id":"a","v":"' + [string]::new([char]0x00E9, 5000000) + '"}],"resultTruncated":"false","$skipToken":"next"}')))
            $script:Answers.Enqueue((New-GraphResponse -Rows @(@{ id = 'b' })))
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Tops.Add([int](($Payload | ConvertFrom-Json).options.'$top')); $script:Answers.Dequeue() }

            $Result = Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub
            @($Result.data.id) | Should -Be @('a', 'b')
            @($script:Tops) | Should -Be @(1000, 500, 500)
        }

        It 'never asks for more rows than the page size the caller gave' {
            $script:Tops = [System.Collections.Generic.List[int]]::new()
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            foreach ($N in 1..3) { $script:Answers.Enqueue((New-GraphResponse -Rows @(@{ n = $N }) -SkipToken ([string]$N))) }
            $script:Answers.Enqueue((New-GraphResponse -Rows @(@{ n = 4 })))
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Tops.Add([int](($Payload | ConvertFrom-Json).options.'$top')); $script:Answers.Dequeue() }

            $Result = Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub -PageSize 200
            @($Result.data.n) | Should -Be @(1, 2, 3, 4)
            @($script:Tops) | Should -Be @(200, 200, 200, 200)
        }

        It 'halves down to one row, then fails loud instead of returning a partial page' {
            $script:Tops = [System.Collections.Generic.List[int]]::new()
            Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Tops.Add([int](($Payload | ConvertFrom-Json).options.'$top')); New-GraphError -Status 400 -Code 'BadRequest' -Message 'too big' -DetailCode 'ResponsePayloadTooLarge' }

            { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub } | Should -Throw -ExpectedMessage '*ResponsePayloadTooLarge*'
            @($script:Tops) | Should -Be @(1000, 500, 250, 125, 62, 31, 15, 7, 3, 1)
        }
    }

    Context 'HTTP 200 but unparseable output throws WITHOUT retrying' {

        BeforeAll {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphResponse -Content 'not json {{{' }
        }

        It 'throws a parse error' {
            { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub } | Should -Throw -ExpectedMessage '*could not be parsed*'
        }

        It 'makes exactly one request (parse failures are not retried)' {
            try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub | Out-Null } catch { }
            Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1
        }
    }

    # The parse error goes to the log. A page holds resource names and ids
    # and can be megabytes long, so the message carries only its start, and
    # none of it with -HideRawOutput (the inventory passes it under -Obfuscate).
    Context 'The parse error does not log the whole page' {

        BeforeAll {
            $script:Marker = 'SECRET-RESOURCE-NAME'
            $script:BigPage = 'not json {{{ ' + $script:Marker + (' x' * 50000)
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphResponse -Content $script:BigPage }
        }

        It 'includes at most the first 500 characters of the raw output' {
            $Message = try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub | Out-Null; '' } catch { $_.Exception.Message }
            $Message | Should -Match 'could not be parsed'
            $Message | Should -Match $script:Marker -Because 'the start of the page helps diagnose the failure'
            $Message.Length | Should -BeLessThan 1500
            $Message | Should -Match ('of {0} characters' -f $script:BigPage.Length)
        }

        It 'includes none of the raw output with -HideRawOutput' {
            $Message = try { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub -HideRawOutput | Out-Null; '' } catch { $_.Exception.Message }
            $Message | Should -Match 'could not be parsed'
            $Message | Should -Not -Match $script:Marker
            $Message | Should -Not -Match 'not json'
        }

        It 'is passed -HideRawOutput under -Obfuscate by every inventory query' {
            $Script = Join-Path (Split-Path $PSScriptRoot -Parent) 'ResourceInventory.ps1'
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$null, [ref]$null)
            # Every discovery query goes through Invoke-DiscoveryGraphQuery (it stops a
            # direct run on a failure), which hands -HideRawOutput on unchanged.
            $Calls = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Invoke-DiscoveryGraphQuery' }, $true))
            $Calls.Count | Should -BeGreaterThan 0
            foreach ($Call in $Calls) { $Call.Extent.Text | Should -Match '-HideRawOutput:\$Obfuscate\.IsPresent' }
            $Direct = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Invoke-AzGraphQuerySafe' }, $true))
            $Direct.Count | Should -Be 1
            $Direct[0].Extent.Text | Should -Match '-HideRawOutput:\$HideRawOutput'
        }
    }

    Context 'A truncated answer with no skip token is a failure, not a partial page' {

        It 'throws' {
            Mock -CommandName Invoke-AzRestMethod -MockWith { New-GraphResponse -Content '{"totalRecords":5000,"count":1,"data":[{"id":"a"}],"facets":[],"resultTruncated":"true"}' }
            { Invoke-AzGraphQuerySafe -Query 'resources' -SubscriptionId $script:Sub } | Should -Throw -ExpectedMessage '*truncated*'
        }
    }
}

# The production preference ($ErrorActionPreference = 'SilentlyContinue', set by
# ResourceInventory.ps1) suppresses a bare `throw`. Run the wrapper in a child
# pwsh under that preference, with no try/catch around the call, against a
# Resource Graph that always answers 503.
Describe 'Invoke-AzGraphQuerySafe retry cap under SilentlyContinue' {

    BeforeAll {
        $script:Harness = Join-Path $TestDrive 'silent-harness.ps1'
        @'
param([string]$Root, [string]$CallLog)
$ErrorActionPreference = 'SilentlyContinue'
. (Join-Path $Root 'Functions/ResourceInventory.Functions.ps1')
function global:Start-Sleep { param($Seconds) }
function global:Invoke-AzRestMethod
{
    param($Method, $Path, $Payload, $Uri)
    Add-Content -Path $CallLog -Value 'call'
    # Stop a runaway loop from hanging the suite.
    if (@(Get-Content -Path $CallLog).Count -gt 50) { Add-Content -Path $CallLog -Value 'runaway'; exit 9 }
    [pscustomobject]@{ StatusCode = 503; Content = '{"error":{"code":"ServiceUnavailable","message":"down"}}'; Headers = @{} }
}
$Result = Invoke-AzGraphQuerySafe -Query 'resources | summarize count()' -SubscriptionId '12345678-1234-1234-1234-123456789012'
Add-Content -Path $CallLog -Value ('continued with {0} row(s)' -f @($Result.data).Count)
exit 0
'@ | Set-Content -Path $script:Harness -Encoding utf8
        $script:CallLog = Join-Path $TestDrive 'silent-calls.log'
        $script:Output = & (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -File $script:Harness -Root (Split-Path $PSScriptRoot -Parent) -CallLog $script:CallLog 2>&1 | Out-String
        $script:ExitCode = $LASTEXITCODE
        $script:Calls = @(Get-Content -Path $script:CallLog -ErrorAction SilentlyContinue)
    }

    It 'never makes more than 4 requests' {
        @($script:Calls | Where-Object { $_ -eq 'call' }).Count | Should -Be 4
        $script:Calls | Should -Not -Contain 'runaway'
    }

    It 'stops the script instead of continuing with an empty result' {
        @($script:Calls | Where-Object { $_ -like 'continued*' }).Count | Should -Be 0 -Because 'a suppressed throw would hand the caller an empty page'
        $script:ExitCode | Should -Not -Be 0
        # The console error view wraps long lines and frames them with '|'.
        $Flat = $script:Output -replace '\e\[[0-9;]*m', '' -replace '\s*\|\s*', ' ' -replace '\s+', ' '
        $Flat | Should -Match 'after 4 attempt\(s\)'
    }
}
