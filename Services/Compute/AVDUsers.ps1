param($Sub, $Resources, $Task, $ResourceIdDictionary)

# Azure Virtual Desktop user counts (section AVDUsers): per host pool, and per session host, how many distinct
# users connected in the consumption window, the most sessions open at one time, and how many connections were
# made. Read from the WVDConnections table of the Log Analytics workspace(s) the host pool's diagnostic settings
# send its Connection logs to. Only counts are written: the query returns no user name, and none is logged.
#
# Rows: one Level 'HostPool' row per host pool (HostId and Hostname empty), then one Level 'SessionHost' row per
# session host that had a session open in the window. MonthlyUsers on the HostPool row is the pool's own distinct
# count, never the sum of its hosts (one user on two hosts is one user).
#
# A host pool whose counts cannot be read (no diagnostic setting sending Connection logs to a workspace, no read
# right on the setting, the workspace or its data, a workspace that is gone, a query error) gets no row and one
# warning line in the run log, with a closed-list reason word; the run goes on. Rights needed: Reader on the host pool, and
# Log Analytics Reader (or Reader) on the workspace.
#
# A call that fails for a passing reason (408, 429, a 5xx answer, a 200 answer that holds an error, as the Logs
# query API marks a partial answer with PartialError, or a call that throws for a failure of the network or a
# timeout) is made again, up to 4 times in all, waiting what Retry-After asks (at most 60 seconds) or 1, 2, then 4
# seconds. No part of a partial answer is used. In a run (Functions/Common.Functions.ps1 loaded) each call has the
# time limit of a Resource Graph page, and a failure of the network waits for Azure and makes the same call again
# without using one of those tries (at most 5 waits for each subscription); once that wait gives up, no further
# call is made. For a Logs query the wait asks the host of the query too, at most one whole wait in a run while
# that host stays silent. A Logs query that fails for the network again right after a wait that ended with the
# call sent again is not waited for again, and uses its tries. That holds for that one query (the
# next Logs query waits again while each of its subscriptions has a wait left), and a query that only ran out of
# its time limit is not read as such a failure.
# A pool still not read after that is named in $CollectorIncomplete, a list ResourceInventory.ps1 gives each
# collector: the run then counts this collector as failed for the subscription and keeps the subscription on the
# retry list, so the next run collects it again. The rows of the pools that were read are written.

if ($Task -eq 'Processing')
{
    $Pools = @($Resources | Where-Object { $_.TYPE -eq 'microsoft.desktopvirtualization/hostpools' })

    if ($Pools.Count -gt 0)
    {
        $VmRows = $Resources | Where-Object { $_.TYPE -eq 'microsoft.compute/virtualmachines' }
        $Hosts = @($Resources | Where-Object { $_.TYPE -eq 'microsoft.desktopvirtualization/hostpools/sessionhosts' })
        $Masked = ($null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0)
        # The sorts below follow the invariant culture ('iv'), so the order is the same under every host culture.
        # In .NET globalization-invariant mode (some slim containers) no culture can be made by name and such a
        # sort throws; there the host's own culture is the invariant one, so the sorts are given no -Culture.
        # https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
        $SortCulture = @{ Culture = 'iv' }
        try { $null = [System.Globalization.CultureInfo]::GetCultureInfo('iv') } catch { $SortCulture = @{} }

        # The run's own consumption window, the one the bill read uses: ResourceInventory.ps1 sets
        # $script:ConsumptionWindow (from -ConsumptionWindowStart/-ConsumptionWindowEnd, or UTC day -31 to day -1)
        # before any collector runs, and this script, run by it, reads it through the caller's scope. Run on its own
        # (no such window), it takes UTC day -31 to day -1 as Get-ConsumptionWindow does, never the host's local date.
        # A run window that holds no day (its start is not before its end) is never swapped for another window: the
        # counts would not be for the run's window, so none are read.
        $RunWindow = Get-Variable -Name 'ConsumptionWindow' -ValueOnly -ErrorAction Ignore
        if ($null -ne $RunWindow -and $RunWindow.Start -is [datetime] -and $RunWindow.End -is [datetime] -and $RunWindow.Start -ge $RunWindow.End)
        {
            if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue)
            {
                $Invariant = [System.Globalization.CultureInfo]::InvariantCulture
                Write-Log -Message ('AVD user counts: the run''s window {0} to {1} holds no day (the end day is not included), so no counts were read and no AVDUsers row is written.' -f $RunWindow.Start.ToString('yyyy-MM-dd', $Invariant), $RunWindow.End.ToString('yyyy-MM-dd', $Invariant)) -Severity 'Warning'
            }
            return
        }
        if ($null -ne $RunWindow -and $RunWindow.Start -is [datetime] -and $RunWindow.End -is [datetime])
        {
            $WindowStart = [datetime]::SpecifyKind($RunWindow.Start, [System.DateTimeKind]::Utc)
            $WindowEnd = [datetime]::SpecifyKind($RunWindow.End, [System.DateTimeKind]::Utc)
        }
        else
        {
            $UtcToday = [datetime]::UtcNow.Date
            $WindowStart = [datetime]::SpecifyKind($UtcToday.AddDays(-31), [System.DateTimeKind]::Utc)
            $WindowEnd = [datetime]::SpecifyKind($UtcToday.AddDays(-1), [System.DateTimeKind]::Utc)
        }
        $WindowStartText = $WindowStart.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        $WindowEndText = $WindowEnd.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        $WindowDays = [int][math]::Round(($WindowEnd - $WindowStart).TotalDays)
        # A session open at the window start connected before it, so the query also reads days before the window
        # start, only to find such sessions (see Step 2): from the window start minus as many days as the pool's
        # workspaces keep logs (the longest of their default retentions; for a workspace that does not say, 730
        # days, the longest an Analytics table keeps logs it can query). A workspace keeps a row for its retention
        # counted back from the day the query runs, not from the window start: this reaches back at least as far as
        # any row that is left, and a row older than that on the run day can be gone (Azure can keep the rows of a
        # 30-day workspace for 31 days, unless the workspace removes them right after 30 days). With 30 days kept
        # and the default window (UTC day -31 to day -1), the workspace can hold no row from before the window start.
        # https://learn.microsoft.com/en-us/azure/azure-monitor/logs/data-retention-configure
        # shortcut: the workspace's default retention only; a WVDConnections table that keeps longer is read only as
        # far back as the default. Upgrade with the retention warning below.
        $MaxRetentionDays = 730

        $Environment = $null
        try { $Environment = (Get-AzContext -ErrorAction Stop).Environment } catch { $Environment = $null }
        $LogsEndpoint = if ($null -ne $Environment -and -not [string]::IsNullOrEmpty([string]$Environment.AzureOperationalInsightsEndpoint)) { ([string]$Environment.AzureOperationalInsightsEndpoint).TrimEnd('/') } else { 'https://api.loganalytics.io/v1' }
        $LogsResource = if ($null -ne $Environment -and -not [string]::IsNullOrEmpty([string]$Environment.AzureOperationalInsightsEndpointResourceId)) { [string]$Environment.AzureOperationalInsightsEndpointResourceId } else { 'https://api.loganalytics.io' }

        # One ARM or Logs call, made again for a passing failure (see the top of this file). Returns Status 'Ok'
        # with the parsed body, or one reason word; Transient is $true when the last try still failed for a
        # passing reason.
        $MaxAttempts = 4
        $MaxRetryAfterSeconds = 60
        # The network waits of the AVD user count calls, counted for each subscription: a direct run of several
        # subscriptions runs this collector once for all of them. A call
        # made for the pools of several subscriptions (one Logs query for the pools that send to the same
        # workspaces) waits only while each of those subscriptions has a wait left, and counts for each of them.
        $AvdUsersNetwork = @{}
        function Get-AvdUsersWaitCount([string[]]$Subscription)
        {
            foreach ($Id in $Subscription)
            {
                $Key = ([string]$Id).ToLowerInvariant()
                if (-not $AvdUsersNetwork.ContainsKey($Key)) { $AvdUsersNetwork[$Key] = @{ NetworkWaits = 0; TimeoutWaits = 0 } }
                $AvdUsersNetwork[$Key]
            }
        }
        function Invoke-AvdUsersCall([hashtable]$Request, [string[]]$Subscription = @(''))
        {
            # The network wait gave up earlier in this run: no call is sent, as for every other call of the run.
            if ((Get-Command -Name 'Test-RdaNetworkDown' -ErrorAction SilentlyContinue) -and (Test-RdaNetworkDown)) { return [pscustomobject]@{ Status = 'QueryFailed'; Body = $null; Transient = $true } }
            # $true while the call being made is the one sent again right after a network wait.
            $JustWaited = $false
            # $true once this call, a Logs query, failed for the network again right after a wait that let it be
            # sent again (see the wait below). It holds for this call only: the next call starts without it.
            $LogsHostUnseen = $false
            for ($Attempt = 1; ; $Attempt++)
            {
                $Word = $null
                $RetryAfter = $null
                try
                {
                    # Debug and verbose off: under -Debug, Az would print the request, which holds ids.
                    # Bounded (Invoke-RdaBoundedCommand, which a run has loaded): a call that does not answer within
                    # the time limit is given up, so a dead connection cannot hang the run; it is a network failure below.
                    $Response = if (Get-Command -Name 'Invoke-RdaBoundedCommand' -ErrorAction SilentlyContinue) { Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters (@{ Debug = $false; Verbose = $false } + $Request) -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph) 5>$null 4>$null }
                    else { Invoke-AzRestMethod @Request -ErrorAction Stop -Debug:$false -Verbose:$false 5>$null 4>$null }
                }
                catch
                {
                    # A failure of the network is read first: a token refresh that the network did not carry
                    # throws an exception whose own text names the sign-in (Azure.Identity wraps the error as
                    # '<credential> authentication failed: ...'; MSAL's timeout keeps the timeout inside it,
                    # https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/Http/HttpManager.cs),
                    # and that is not a missing right.
                    $NetworkFailed = (Get-Command -Name 'Test-RdaNetworkFailure' -ErrorAction SilentlyContinue) -and (Test-RdaNetworkFailure -Exception $_.Exception)
                    # An HTTP status the thrown error carries is read before its text: a token request that the
                    # sign-in service answers with 429 or a 5xx is thrown with that status inside it (MSAL's
                    # MsalServiceException.StatusCode, wrapped by Azure PowerShell in an error whose text names the
                    # credentials), and it may pass as the same answer of the call itself does (below). 401 and 403
                    # stay a refusal.
                    # https://learn.microsoft.com/en-us/entra/msal/dotnet/advanced/exceptions/confidential-client-troubleshoot
                    $ThrownStatus = if (-not $NetworkFailed -and (Get-Command -Name 'Get-ConsumptionErrorStatusCode' -ErrorAction SilentlyContinue)) { Get-ConsumptionErrorStatusCode -Exception $_.Exception } else { $null }
                    $Busy = $null -ne $ThrownStatus -and ($ThrownStatus -eq 408 -or $ThrownStatus -eq 429 -or $ThrownStatus -ge 500)
                    # The wait the sign-in service asks for with such an answer is in the headers of the error
                    # that carries the status (MSAL's MsalServiceException.Headers, the answer's own headers), and
                    # is waited, up to 60 seconds, as the Retry-After of an answer of the call itself is (below).
                    # The sign-in library refuses the same token request by itself until the time asked for is over:
                    # after a longer Retry-After a try made before that is refused again, and a pool whose tries
                    # all end so is not read and is named incomplete.
                    # https://learn.microsoft.com/en-us/dotnet/api/microsoft.identity.client.msalserviceexception.headers
                    # https://learn.microsoft.com/en-us/entra/msal/dotnet/advanced/client-and-server-throttling
                    # https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/OAuth2/Throttling/RetryAfterProvider.cs
                    # https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/OAuth2/Throttling/ThrottleCommon.cs
                    # https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/OAuth2/Throttling/SingletonThrottlingManager.cs
                    if ($Busy -and (Get-Command -Name Get-AzGraphRetryAfterSeconds -ErrorAction SilentlyContinue))
                    {
                        $Depth = 0
                        for ($Ex = $_.Exception; $null -ne $Ex -and $null -eq $RetryAfter -and $Depth -lt 6; $Ex = $Ex.InnerException)
                        {
                            if ($null -ne $Ex.PSObject.Properties['Headers'] -and $null -ne $Ex.Headers) { $RetryAfter = Get-AzGraphRetryAfterSeconds -Headers $Ex.Headers }
                            $Depth++
                        }
                    }
                    # A sign-in or rights failure does not pass, so it is not tried again. Only a failure of the
                    # network or a timeout (the exception or one inside it), or an answer above that may pass, is
                    # tried again; any other exception is not.
                    if (-not $NetworkFailed -and -not $Busy -and [regex]::IsMatch($_.Exception.Message, 'token|AADSTS|login|sign.?in|unauthori[sz]ed|forbidden|credential', 'IgnoreCase, CultureInvariant')) { return [pscustomobject]@{ Status = 'NoAccess'; Body = $null; Transient = $false } }
                    # Any other HTTP error status the thrown error carries (400, 401, 403, 404 and the like) is an
                    # answer that a new try does not change, whatever the type of the error that carries it (an
                    # HttpRequestException can hold one): it gets NoAccess for 401 and 403, WorkspaceNotFound for
                    # 404 and QueryFailed for any other, and is not tried again.
                    if ($null -ne $ThrownStatus -and $ThrownStatus -ge 400 -and -not $Busy)
                    {
                        $Final = switch ($ThrownStatus)
                        {
                            401 { 'NoAccess' }
                            403 { 'NoAccess' }
                            404 { 'WorkspaceNotFound' }
                            default { 'QueryFailed' }
                        }
                        return [pscustomobject]@{ Status = $Final; Body = $null; Transient = $false }
                    }
                    # A network failure (DNS, a dropped connection, no answer within the time limit) waits for Azure
                    # (Wait-RdaNetworkRecovery) and makes the same call again, counting no try, at most 5 waits for
                    # this subscription. A call that only ran out of its time limit waits so once: a slow answer does
                    # not prove the network was down. When the wait gives up it marks the network down: no further
                    # try is made, the pool is not read, and the subscription is collected again.
                    if ($NetworkFailed)
                    {
                        $OwnTimeout = [bool](Get-Command -Name 'Test-RdaBoundedTimeout' -ErrorAction SilentlyContinue) -and (Test-RdaBoundedTimeout -Exception $_.Exception)
                        # A Logs query is the one call sent to a Uri; its wait asks that host too (-HostUri). A
                        # Logs query that fails for the network again right after a wait does not wait for the
                        # network again, and the failure is one of its tries: its host answered the wait's check,
                        # or stayed silent for the whole wait. A query that only ran out of its own time limit is
                        # not read as such a failure.
                        # The next Logs query waits for the network again while each of its subscriptions has a wait left.
                        $LogsQuery = $Request.ContainsKey('Uri')
                        if ($LogsQuery -and $JustWaited -and -not $OwnTimeout -and -not $LogsHostUnseen)
                        {
                            $LogsHostUnseen = $true
                            if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue) { Write-Log -Message '[network] an AVD user count Logs query got no answer again right after the network wait, so this query does not wait for the network again; it uses its retries.' -Severity 'Warning' }
                        }
                        $Counts = @(Get-AvdUsersWaitCount $Subscription)
                        $WaitsUsed = @($Counts | Where-Object { $_.NetworkWaits -ge 5 -or ($OwnTimeout -and $_.TimeoutWaits -ge 1) }).Count -gt 0
                        if (-not $LogsHostUnseen -and -not $WaitsUsed -and (Wait-RdaNetworkRecovery -Activity 'an AVD user count call' -Exception $_.Exception -HostUri $(if ($LogsQuery) { [string]$Request.Uri } else { '' })))
                        {
                            foreach ($Count in $Counts)
                            {
                                $Count.NetworkWaits++
                                if ($OwnTimeout) { $Count.TimeoutWaits++ }
                            }
                            $JustWaited = $true
                            $Attempt--
                            continue
                        }
                        if (Test-RdaNetworkDown) { return [pscustomobject]@{ Status = 'QueryFailed'; Body = $null; Transient = $true } }
                    }
                    # A network failure whose waits are used up is one of the tries, as is the answer above.
                    $Passing = $Busy -or $NetworkFailed
                    for ($Ex = $_.Exception; $null -ne $Ex -and -not $Passing; $Ex = $Ex.InnerException)
                    {
                        $Passing = $Ex -is [System.Net.Http.HttpRequestException] -or $Ex -is [System.TimeoutException] -or $Ex -is [System.OperationCanceledException] -or $Ex -is [System.Net.Sockets.SocketException] -or $Ex -is [System.IO.IOException] -or $Ex -is [System.Net.WebException]
                    }
                    if (-not $Passing) { return [pscustomobject]@{ Status = 'QueryFailed'; Body = $null; Transient = $false } }
                    $Response = $null
                    $Word = if ($Busy -and $ThrownStatus -eq 429) { 'Throttled' } else { 'QueryFailed' }
                }
                $JustWaited = $false
                if ($null -ne $Response)
                {
                    $Code = [int]$Response.StatusCode
                    $Content = [string]$Response.Content
                    if ($Code -ge 200 -and $Code -lt 300)
                    {
                        try { $Body = $Content | ConvertFrom-Json -ErrorAction Stop }
                        catch { return [pscustomobject]@{ Status = 'QueryFailed'; Body = $null; Transient = $false } }
                        # A 200 answer that holds an error is a query that failed after it started (the Logs query
                        # API's PartialError): its tables can be cut short or wrong, so none of it is used, and the
                        # call is made again, as a query that ran out of time or server resources may pass.
                        # https://learn.microsoft.com/en-us/azure/azure-monitor/logs/api/response-format
                        # https://learn.microsoft.com/en-us/kusto/concepts/partial-query-failures
                        # shortcut: every partial answer is asked again, also one cut at a result limit that a new
                        # try cuts again (this query returns a few rows per pool, far under the limits); upgrade
                        # when the error details of a partial answer are shown to name a failure that never passes.
                        if ($Body -isnot [System.Management.Automation.PSCustomObject] -or $null -eq $Body.PSObject.Properties['error'] -or $null -eq $Body.error) { return [pscustomobject]@{ Status = 'Ok'; Body = $Body; Transient = $false } }
                        $Word = 'QueryFailed'
                    }
                    elseif ($Code -eq 408 -or $Code -eq 429 -or $Code -ge 500)
                    {
                        # 408, 429 and 5xx may pass (ARM and the Logs query API answer throttling with 429 and Retry-After).
                        $Word = if ($Code -eq 429) { 'Throttled' } else { 'QueryFailed' }
                        if (Get-Command -Name Get-AzGraphRetryAfterSeconds -ErrorAction SilentlyContinue) { $RetryAfter = Get-AzGraphRetryAfterSeconds -Headers $Response.Headers }
                    }
                    else
                    {
                        $Final = switch ($Code)
                        {
                            401 { 'NoAccess' }
                            403 { 'NoAccess' }
                            404 { 'WorkspaceNotFound' }
                            default { if ($Content -match '(?i)resolve table') { 'NoConnectionTable' } else { 'QueryFailed' } }
                        }
                        return [pscustomobject]@{ Status = $Final; Body = $null; Transient = $false }
                    }
                }
                if ($Attempt -ge $MaxAttempts) { return [pscustomobject]@{ Status = $Word; Body = $null; Transient = $true } }
                $Wait = if ($null -ne $RetryAfter) { [math]::Min([math]::Max([math]::Ceiling([double]$RetryAfter), 1), $MaxRetryAfterSeconds) } else { [math]::Pow(2, $Attempt - 1) }
                Start-Sleep -Seconds $Wait
            }
        }

        # A whole number 0 or more from a query cell (JSON number or numeric text). An empty cell (null) is 0, a
        # count of none. Anything else is $null, which refuses the answer.
        function Get-AvdUsersCount($Value)
        {
            if ($null -eq $Value) { return [long]0 }
            $Parsed = [long]0
            if ([long]::TryParse([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0}', $Value), [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$Parsed)) { return $Parsed }
            return $null
        }

        # The name a log line gives a host pool: its name, or its name token under -Obfuscate.
        function Get-AvdUsersLabel($Pool)
        {
            if ($Masked) { if ($null -ne $Global:ResourceNameDictionary -and $Global:ResourceNameDictionary.ContainsKey($Pool.id)) { return [string]$Global:ResourceNameDictionary[$Pool.id] } else { return 'obfuscated' } }
            return [string]$Pool.NAME
        }

        # The host pools whose counts were not read, each with one reason word (no message text is kept).
        # Kept as (label, reason) pairs, not as a row: they go to the run log only, never to the inventory.
        # $Transient: the pool's last call still failed for a passing reason after its tries (Invoke-AvdUsersCall).
        $Misses = [System.Collections.Generic.List[object]]::new()
        $MissedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $TransientIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $TransientWords = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        function Add-AvdUsersMiss($Pool, [string]$Reason, [bool]$Transient = $false)
        {
            $Misses.Add([System.Tuple]::Create((Get-AvdUsersLabel $Pool), $Reason))
            [void]$MissedIds.Add([string]$Pool.id)
            if ($Transient) { [void]$TransientIds.Add([string]$Pool.id); [void]$TransientWords.Add($Reason) }
        }

        # The host pools whose workspaces keep fewer days of logs than the window goes back: (id, label, days),
        # for the run log only. A workspace can remove rows older than its retention (properties.retentionInDays of
        # the workspace, 30 days unless changed; Azure can keep the rows of a 30-day workspace for 31 days), so the
        # oldest days of the window can be gone and the counts low.
        # shortcut: the workspace's default retention only; a table can keep its own (the Tables API), which is not
        # read. Upgrade when a pool's line is reported for a table that keeps longer.
        $ShortRetention = [System.Collections.Generic.List[object]]::new()
        $WindowAgeDays = ([datetime]::UtcNow - $WindowStart).TotalDays

        # Step 1, per host pool: the workspaces its diagnostic settings send Connection logs to.
        $WorkspaceInfo = @{}
        $WorkspaceTransient = @{}
        $WorkspaceRetention = @{}
        $GroupLookbackDays = @{}
        $Groups = [ordered]@{}
        foreach ($Pool in $Pools)
        {
            # A host pool id goes into the query as a string literal, so it may hold no quote, backslash or line break.
            if (-not [regex]::IsMatch([string]$Pool.id, '^/subscriptions/[0-9a-fA-F-]+/resourcegroups/[^''"\\\r\n/]+/providers/microsoft\.desktopvirtualization/hostpools/[^''"\\\r\n/]+$', 'IgnoreCase, CultureInvariant')) { Add-AvdUsersMiss $Pool 'QueryFailed'; continue }
            $Settings = Invoke-AvdUsersCall -Request @{ Path = ('{0}/providers/microsoft.insights/diagnosticSettings?api-version=2021-05-01-preview' -f $Pool.id); Method = 'GET' } -Subscription ([string]$Pool.subscriptionId)
            if ($Settings.Status -ne 'Ok') { Add-AvdUsersMiss -Pool $Pool -Reason $(if ($Settings.Status -eq 'WorkspaceNotFound') { 'QueryFailed' } else { $Settings.Status }) -Transient $Settings.Transient; continue }

            $WorkspaceIds = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($Setting in @($Settings.Body.value))
            {
                $WsId = [string]$Setting.properties.workspaceId
                if ([string]::IsNullOrEmpty($WsId)) { continue }
                $SendsConnections = @($Setting.properties.logs | Where-Object { $_.enabled -eq $true -and ([string]$_.category -ieq 'Connection' -or [string]$_.categoryGroup -ieq 'allLogs') }).Count -gt 0
                if ($SendsConnections) { [void]$WorkspaceIds.Add($WsId.ToLowerInvariant()) }
            }
            if ($WorkspaceIds.Count -eq 0) { Add-AvdUsersMiss $Pool 'NoDiagnostics'; continue }

            # Each workspace's customer id (the query API's key). Any workspace that cannot be read fails the pool:
            # counts from part of its workspaces would be too low.
            $Customers = [System.Collections.Generic.List[string]]::new()
            $Fail = $null
            foreach ($WsId in $WorkspaceIds)
            {
                if (-not $WorkspaceInfo.ContainsKey($WsId))
                {
                    $Ws = Invoke-AvdUsersCall -Request @{ Path = ('{0}?api-version=2022-10-01' -f $WsId); Method = 'GET' } -Subscription ([string]$Pool.subscriptionId)
                    $Customer = [string]$Ws.Body.properties.customerId
                    $WorkspaceInfo[$WsId] = if ($Ws.Status -ne 'Ok') { $Ws.Status } elseif ($Customer -cnotmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { 'QueryFailed' } else { 'Ok:' + $Customer.ToLowerInvariant() }
                    $WorkspaceTransient[$WsId] = [bool]$Ws.Transient
                    # Days of logs the workspace keeps, when it says (a whole number above 0), else unknown.
                    $Days = if ($Ws.Status -eq 'Ok' -and $null -ne $Ws.Body.properties.retentionInDays) { Get-AvdUsersCount $Ws.Body.properties.retentionInDays } else { $null }
                    $WorkspaceRetention[$WsId] = if ($null -ne $Days -and $Days -gt 0) { $Days } else { $null }
                }
                if ($WorkspaceInfo[$WsId].StartsWith('Ok:', [System.StringComparison]::Ordinal)) { $Customers.Add($WorkspaceInfo[$WsId].Substring(3)) } else { $Fail = $WorkspaceInfo[$WsId]; $FailTransient = $WorkspaceTransient[$WsId]; break }
            }
            if ($null -ne $Fail) { Add-AvdUsersMiss -Pool $Pool -Reason $Fail -Transient $FailTransient; continue }

            # The rows of a pool that sends to several workspaces are in each of them, so the one that keeps them
            # longest counts. Unknown for any workspace: no judgement, no line.
            $Kept = @($WorkspaceIds | ForEach-Object { $WorkspaceRetention[$_] } | Where-Object { $null -ne $_ })
            if ($Kept.Count -eq $WorkspaceIds.Count)
            {
                $KeptDays = ($Kept | Measure-Object -Maximum).Maximum
                if ($KeptDays -lt $WindowAgeDays) { $ShortRetention.Add([System.Tuple]::Create([string]$Pool.id, (Get-AvdUsersLabel $Pool), [long]$KeptDays)) }
            }

            $Key = ($Customers | Sort-Object -Unique @SortCulture) -join ','
            if (-not $Groups.Contains($Key)) { $Groups[$Key] = [System.Collections.Generic.List[object]]::new() }
            $Groups[$Key].Add($Pool)
            # Days before the window start the group's query reads (one set of workspaces, one value).
            $GroupLookbackDays[$Key] = [long](@($WorkspaceIds | ForEach-Object { if ($null -ne $WorkspaceRetention[$_]) { [math]::Min([long]$WorkspaceRetention[$_], $MaxRetentionDays) } else { $MaxRetentionDays } }) | Measure-Object -Maximum).Maximum
        }

        # Step 2, one query per set of workspaces: counts per pool and per session host, by lower-case pool id
        # and session host name. A connection is one CorrelationId, so a pool that sends to two workspaces is not
        # counted twice. Users are counted exactly (one row per pool and user name, then a count of those rows);
        # dcount() is an estimate above about 1000 values and can differ between runs. A user name is compared in
        # lower case, so one user name written in two letter cases counts once. MonthlyUsers and ConnectionCount
        # read only the window's rows (a Connected row in the window). Peak: the most sessions open at one time in
        # the window. A session is open from its Connected row to its Completed row, or to the window end when it has
        # no Completed row before the window end; one that connected before the window start (in the lookback days)
        # and is still open at the window start counts from the window start. A pool or host with a session but no
        # user name still gets its row. Every session kept is open at the window start or starts after it, so
        # before the window start no more are open than at it: setting the start edge to the window start
        # (max_of) keeps every edge in the window and changes no peak, as each pool's (and host's) +1 and -1
        # edges also leave its running count at 0 where the next one starts. A session that ended before the
        # window start is not kept, so it counts toward no peak and gives its host no row.
        $Tmp = [System.Collections.Generic.List[object]]::new()
        foreach ($Key in $Groups.Keys)
        {
            $GroupPools = @($Groups[$Key])
            $Customers = @($Key -split ',')
            $LookbackStartText = $WindowStart.AddDays(-1 * $GroupLookbackDays[$Key]).ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
            $Tables = @(@('WVDConnections') + @($Customers | Select-Object -Skip 1 | ForEach-Object { "workspace('$_').WVDConnections" })) -join ', '
            $PoolList = (@($GroupPools | ForEach-Object { "'" + ([string]$_.id).ToLowerInvariant() + "'" })) -join ', '
            $Query = @"
let WindowStart = datetime($WindowStartText);
let WindowEnd = datetime($WindowEndText);
let LookbackStart = datetime($LookbackStartText);
let Pools = dynamic([$PoolList]);
let All = union $Tables
| where TimeGenerated >= LookbackStart and TimeGenerated < WindowEnd
| extend Pool = tolower(_ResourceId), Host = tolower(SessionHostName)
| where Pool in (Pools);
let Rows = All | where TimeGenerated >= WindowStart;
let Sessions = All
| summarize Start = minif(TimeGenerated, State == 'Connected'), End = maxif(TimeGenerated, State == 'Completed'), Host = take_anyif(Host, isnotempty(Host)) by Pool, CorrelationId
| where isnotnull(Start)
| extend End = iff(isnull(End) or End < Start, WindowEnd, End)
| where Start >= WindowStart or End > WindowStart;
let InWindow = Sessions | where Start >= WindowStart;
let Edges = union (Sessions | project Pool, Host, T = max_of(Start, WindowStart), D = 1), (Sessions | project Pool, Host, T = End, D = -1);
let PoolPeak = Edges | sort by Pool asc, T asc, D asc | extend C = row_cumsum(D, Pool != prev(Pool)) | summarize PeakConcurrentSessions = max(C) by Pool;
let HostPeak = Edges | sort by Pool asc, Host asc, T asc, D asc | extend C = row_cumsum(D, Pool != prev(Pool) or Host != prev(Host)) | summarize PeakConcurrentSessions = max(C) by Pool, Host;
let Connected = Rows | where State == 'Connected' | extend User = tolower(UserName);
let PoolRows = union
    (Connected | where isnotempty(User) | summarize by Pool, User | summarize MonthlyUsers = count() by Pool),
    (InWindow | summarize ConnectionCount = count() by Pool),
    PoolPeak
| summarize MonthlyUsers = sum(MonthlyUsers), PeakConcurrentSessions = sum(PeakConcurrentSessions), ConnectionCount = sum(ConnectionCount) by Pool
| project Level = 'HostPool', Pool, Host = '', MonthlyUsers, PeakConcurrentSessions, ConnectionCount;
let HostRows = union
    (Connected | where isnotempty(User) | summarize by Pool, Host, User | summarize MonthlyUsers = count() by Pool, Host),
    (InWindow | summarize ConnectionCount = count() by Pool, Host),
    HostPeak
| summarize MonthlyUsers = sum(MonthlyUsers), PeakConcurrentSessions = sum(PeakConcurrentSessions), ConnectionCount = sum(ConnectionCount) by Pool, Host
| project Level = 'SessionHost', Pool, Host, MonthlyUsers, PeakConcurrentSessions, ConnectionCount;
union PoolRows, HostRows
"@
            $Payload = @{ query = $Query; timespan = ('{0}/{1}' -f $LookbackStartText, $WindowEndText) } | ConvertTo-Json -Compress
            $Answer = Invoke-AvdUsersCall -Request @{ Uri = ('{0}/workspaces/{1}/query' -f $LogsEndpoint, $Customers[0]); ResourceId = $LogsResource; Method = 'POST'; Payload = $Payload } -Subscription @($GroupPools | ForEach-Object { ([string]$_.subscriptionId).ToLowerInvariant() } | Select-Object -Unique)

            # Only these columns are read, by name; an answer with any other column or a count cell that is neither
            # empty (read as 0, Get-AvdUsersCount) nor a whole number is not used, so nothing but counts can reach
            # the report. A partial answer is never Ok (Invoke-AvdUsersCall).
            $Columns = @('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount')
            $Status = $Answer.Status
            $Parsed = [System.Collections.Generic.List[object]]::new()
            if ($Status -eq 'Ok')
            {
                $Table = @($Answer.Body.tables)[0]
                $Names = @($Table.columns | ForEach-Object { [string]$_.name })
                if ($null -eq $Table -or ($Names -join ',') -cne ($Columns -join ',')) { $Status = 'QueryFailed' }
                else
                {
                    foreach ($Cells in @($Table.rows))
                    {
                        $Cells = @($Cells)
                        $Row = [pscustomobject]@{ Level = [string]$Cells[0]; Pool = [string]$Cells[1]; Host = [string]$Cells[2]; MonthlyUsers = Get-AvdUsersCount $Cells[3]; PeakConcurrentSessions = Get-AvdUsersCount $Cells[4]; ConnectionCount = Get-AvdUsersCount $Cells[5] }
                        if ($Row.Level -notin @('HostPool', 'SessionHost') -or $null -eq $Row.MonthlyUsers -or $null -eq $Row.PeakConcurrentSessions -or $null -eq $Row.ConnectionCount) { $Status = 'QueryFailed'; break }
                        $Parsed.Add($Row)
                    }
                }
            }
            if ($Status -ne 'Ok')
            {
                # Transient only when the call itself still failed for a passing reason; an answer that was
                # read but is not usable is not made again.
                foreach ($Pool in $GroupPools) { Add-AvdUsersMiss -Pool $Pool -Reason $Status -Transient ($Answer.Status -ne 'Ok' -and [bool]$Answer.Transient) }
                continue
            }

            foreach ($Pool in $GroupPools)
            {
                $PoolKey = ([string]$Pool.id).ToLowerInvariant()
                $Sub1 = $Sub | Where-Object { $_.id -eq $Pool.subscriptionId }
                # A pool with no connection in the window is one HostPool row of zeros.
                $PoolRow = @($Parsed | Where-Object { $_.Level -eq 'HostPool' -and $_.Pool -eq $PoolKey }) | Select-Object -First 1
                $Tmp.Add(@{
                        'ID'                     = $Pool.id;
                        'Subscription'           = $Sub1.Name;
                        'ResourceGroup'          = $Pool.RESOURCEGROUP;
                        'Name'                   = $Pool.NAME;
                        'Location'               = $Pool.LOCATION;
                        'HostPoolType'           = $Pool.PROPERTIES.hostPoolType;
                        'Level'                  = 'HostPool';
                        'HostId'                 = $null;
                        'Hostname'               = $null;
                        'WindowStart'            = $WindowStartText;
                        'WindowEnd'              = $WindowEndText;
                        'WindowDays'             = $WindowDays;
                        'WorkspaceCount'         = $Customers.Count;
                        'MonthlyUsers'           = $(if ($PoolRow) { $PoolRow.MonthlyUsers } else { [long]0 });
                        'PeakConcurrentSessions' = $(if ($PoolRow) { $PoolRow.PeakConcurrentSessions } else { [long]0 });
                        'ConnectionCount'        = $(if ($PoolRow) { $PoolRow.ConnectionCount } else { [long]0 });
                    })

                # Session hosts of this pool by their name (the last part of the session host id, a host FQDN).
                $PoolHosts = @{}
                foreach ($h in $Hosts)
                {
                    $Parts = [regex]::Split([string]$h.ID, '/sessionhosts/', 'IgnoreCase, CultureInvariant')
                    if ($Parts.Count -eq 2 -and $Parts[0] -ieq [string]$Pool.id) { $PoolHosts[$Parts[1].ToLowerInvariant()] = $h }
                }

                $HostRows = foreach ($HostRow in @($Parsed | Where-Object { $_.Level -eq 'SessionHost' -and $_.Pool -eq $PoolKey }))
                {
                    # A host is matched by its full name, else by its short name when only one host of the pool has it.
                    $Match = $PoolHosts[$HostRow.Host]
                    if ($null -eq $Match -and -not [string]::IsNullOrEmpty($HostRow.Host))
                    {
                        $Short = ($HostRow.Host -split '\.')[0]
                        $Same = @($PoolHosts.Keys | Where-Object { ($_ -split '\.')[0] -eq $Short })
                        if ($Same.Count -eq 1) { $Match = $PoolHosts[$Same[0]] }
                    }
                    $VmId = if ($null -ne $Match) { [string]$Match.properties.resourceId } else { '' }
                    $Vm = if ([string]::IsNullOrEmpty($VmId)) { $null } else { $VmRows | Where-Object { $_.ID -eq $VmId } | Select-Object -First 1 }

                    # HostId and Hostname as the AVD section writes them: the VM's id and name, or their tokens.
                    # A host no longer in the inventory (deleted in the window) keeps its counts with both empty.
                    $HostIdValue = $null
                    $HostnameValue = $null
                    if ($null -ne $Vm)
                    {
                        if ($Masked)
                        {
                            $HostIdValue = if ($ResourceIdDictionary.ContainsKey($Vm.Id)) { $ResourceIdDictionary[$Vm.Id] } else { 'obfuscated' }
                            $HostnameValue = if ($null -ne $Global:ResourceNameDictionary -and $Global:ResourceNameDictionary.ContainsKey($Vm.Id)) { $Global:ResourceNameDictionary[$Vm.Id] } else { 'obfuscated' }
                        }
                        else
                        {
                            $HostIdValue = $Vm.Id
                            $HostnameValue = $Vm.Name
                        }
                    }

                    $Obj = @{
                        'ID'                     = $Pool.id;
                        'Subscription'           = $Sub1.Name;
                        'ResourceGroup'          = $Pool.RESOURCEGROUP;
                        'Name'                   = $Pool.NAME;
                        'Location'               = $Pool.LOCATION;
                        'HostPoolType'           = $Pool.PROPERTIES.hostPoolType;
                        'Level'                  = 'SessionHost';
                        'HostId'                 = $HostIdValue;
                        'Hostname'               = $HostnameValue;
                        'WindowStart'            = $WindowStartText;
                        'WindowEnd'              = $WindowEndText;
                        'WindowDays'             = $WindowDays;
                        'WorkspaceCount'         = $Customers.Count;
                        'MonthlyUsers'           = $HostRow.MonthlyUsers;
                        'PeakConcurrentSessions' = $HostRow.PeakConcurrentSessions;
                        'ConnectionCount'        = $HostRow.ConnectionCount;
                    }
                    # (sort key, row) pairs: the key orders the rows and is not written.
                    [System.Tuple]::Create($(if ($null -ne $Vm) { [string]$Vm.Id } else { '~' }), $Obj)
                }
                foreach ($Item in @($HostRows | Sort-Object -Property Item1 @SortCulture)) { $Tmp.Add($Item.Item2) }
            }
        }

        if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue)
        {
            foreach ($Short in @($ShortRetention | Where-Object { -not $MissedIds.Contains($_.Item1) }))
            {
                Write-Log -Message ('AVD user counts: host pool {0}: its Log Analytics workspace keeps {1} day(s) of logs by default, and the window starts {2}, so the oldest days can be gone and its counts can be low.' -f $Short.Item2, $Short.Item3, $WindowStartText) -Severity 'Warning'
            }
        }

        if ($Misses.Count -gt 0 -and (Get-Command -Name Write-Log -ErrorAction SilentlyContinue))
        {
            foreach ($Miss in $Misses) { Write-Log -Message ('AVD user counts: host pool {0} not read: {1}.' -f $Miss.Item1, $Miss.Item2) -Severity 'Warning' }
            # The setup advice is for the pools a new try does not read; the ones not read after their retries get
            # the advice on what to run, below.
            $SetupMisses = $MissedIds.Count - $TransientIds.Count
            if ($SetupMisses -gt 0) { Write-Log -Message ("AVD user counts: not read for {0} of {1} host pool(s); those pools have no AVDUsers row. To read them, send the host pool's Connection logs to a Log Analytics workspace (diagnostic settings) and give the signed-in identity Reader on the host pool and Log Analytics Reader on the workspace (see README, Azure Virtual Desktop user counts)." -f $SetupMisses, $Pools.Count) -Severity 'Warning' }
        }

        # Pools not read for a passing reason after their tries: ResourceInventory.ps1 counts this collector as
        # failed for the subscription and keeps it on the retry list ($CollectorIncomplete, its list for this
        # collector). Counts and reason words only, so the line is safe in every log.
        if ($TransientIds.Count -gt 0)
        {
            $IncompleteText = 'AVD user counts: {0} of {1} host pool(s) not read after their retries ({2}).' -f $TransientIds.Count, $Pools.Count, (@($TransientWords) -join ', ')
            $Incomplete = Get-Variable -Name 'CollectorIncomplete' -ValueOnly -ErrorAction Ignore
            if ($Incomplete -is [System.Collections.Generic.List[string]]) { $Incomplete.Add($IncompleteText) }
            if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue)
            {
                # A direct ResourceInventory.ps1 run has only its own
                # command. Run-AllSubscriptions.ps1 keeps the subscription on its retry list and names the way on at
                # its end, and what it names there is not known when this collector ends: the network can stop the
                # run later, another subscription can end past the retry limit, and a stream can fail to save its
                # state. So every such run gets the same advice, one that holds whatever comes after: go on with the
                # run as its end says. Where the end names a run that continues this one, it names it as a re-run of
                # the same command (with -Resume, or with no switch), and at some ends with -ResumeFailedOnly beside
                # it; the line gives the re-run without -Fresh or
                # -ResumeFailedOnly, with -Resume. The line does not give -ResumeFailedOnly: that run retries only the retry list,
                # so it leaves out a subscription that is on no retry list. Where a run that continues this
                # one is not safe, the end names only a new run (-Fresh), and that is the way on. Only a
                # subscription past the retry limit needs the command printed under Retry Limit Reached.
                # A run that stops before its end prints no command. When the network wait gave
                # up, the line says so, as a fact of this moment.
                $Stopped = if ((Get-Command -Name 'Test-RdaNetworkDown' -ErrorAction SilentlyContinue) -and (Test-RdaNetworkDown)) { ' The network wait gave up, so no further call was sent.' } else { '' }
                $Advice = if ([bool](Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { 'run the same ResourceInventory.ps1 command again later' }
                else { 'run what the end of this run names for going on with it: the command printed under Retry Limit Reached when the end lists this subscription there; otherwise the same command without -Fresh or -ResumeFailedOnly, with -Resume, or a new run with -Fresh where the end names only that (a run that stops before its end prints no command, and its next start says what to do)' }
                Write-Log -Message ($IncompleteText + $Stopped + ' Those pools have no AVDUsers row; to read them, ' + $Advice + '.') -Severity 'Warning'
            }
        }

        $Tmp
    }
}
