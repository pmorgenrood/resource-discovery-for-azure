# AVD user counts collector tests
# Runs Services/Compute/AVDUsers.ps1 on fake Resource Graph rows with the diagnostic settings, workspace and
# Log Analytics query calls mocked. No Azure sign-in is needed.
# Run with: Invoke-Pester ./Tests/AVDUsers.Tests.ps1 -Output Detailed
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A Pester mock body does not share this file''s script scope, so the fake API state is global and removed in AfterAll.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-ins for Az and the tool''s Write-Log only need the parameter names the collector passes.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'ConsumptionWindow', Justification = 'The collector reads the run window from its caller''s scope, where ResourceInventory.ps1 sets it.')]
param()

BeforeAll {
    $script:Collector = Join-Path $PSScriptRoot '../Services/Compute/AVDUsers.ps1'
    # The collector sends its calls through the run's time limit and network wait when the run has loaded them
    # (Functions/Common.Functions.ps1). Loaded here, so these tests run the same on their own and after a test
    # file that loaded them; the wait itself is a stand-in (Invoke-TestCollector).
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    # Only the stand-ins this file makes are removed in AfterAll, so a later test file in the same session
    # reads the real command, not an empty stand-in.
    $script:MadeStandIns = [System.Collections.Generic.List[string]]::new()
    # Put back in AfterAll, or taken away again when the session had none: Use-TestRoute sets it for each test.
    $script:DirectRunWasThere = $null -ne (Get-Variable -Name 'RdaDirectRun' -Scope Global -ErrorAction SilentlyContinue)
    $script:DirectRunBefore = Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    # The same for the network stop flag these tests set: put back in AfterAll, or taken away again.
    $script:NetworkDownWasThere = $null -ne (Get-Variable -Name 'RdaNetworkDown' -Scope Global -ErrorAction SilentlyContinue)
    $script:NetworkDownBefore = Get-Variable -Name 'RdaNetworkDown' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if (-not (Get-Command -Name Invoke-AzRestMethod -ErrorAction SilentlyContinue))
    {
        function global:Invoke-AzRestMethod { [CmdletBinding()] param($Uri, $ResourceId, $Path, $Method, $Payload) }
        $script:MadeStandIns.Add('Invoke-AzRestMethod')
    }
    if (-not (Get-Command -Name Get-AzContext -ErrorAction SilentlyContinue))
    {
        function global:Get-AzContext { param() }
        $script:MadeStandIns.Add('Get-AzContext')
    }
    if (-not (Get-Command -Name Write-Log -ErrorAction SilentlyContinue))
    {
        function global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) }
        $script:MadeStandIns.Add('Write-Log')
    }

    $script:SubId = '00000000-1111-2222-3333-444444444444'
    $script:Subs = @([pscustomobject]@{ id = $script:SubId; Name = 'sub-vdi-prod' })
    $script:Rg = "/subscriptions/$script:SubId/resourcegroups/rg-vdi"
    $script:PoolA = "$script:Rg/providers/microsoft.desktopvirtualization/hostpools/pool-a"
    $script:PoolB = "$script:Rg/providers/microsoft.desktopvirtualization/hostpools/pool-b"
    $script:WsOne = "$script:Rg/providers/microsoft.operationalinsights/workspaces/law-one"
    $script:WsTwo = "/subscriptions/99999999-1111-2222-3333-444444444444/resourcegroups/rg-logs/providers/microsoft.operationalinsights/workspaces/law-two"
    $script:CustOne = 'aaaaaaaa-0000-0000-0000-000000000001'
    $script:CustTwo = 'aaaaaaaa-0000-0000-0000-000000000002'
    $script:Vm0 = "$script:Rg/providers/microsoft.compute/virtualmachines/avd-0"
    $script:Vm1 = "$script:Rg/providers/microsoft.compute/virtualmachines/avd-1"
    $script:SecretUser = 'jane.secret@contoso.example'

    function Get-TestResource([string]$PoolType = 'Pooled')
    {
        @(
            [pscustomobject]@{ ID = $script:PoolA; NAME = 'pool-a'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $script:SubId; PROPERTIES = [pscustomobject]@{ hostPoolType = $PoolType } }
            [pscustomobject]@{ ID = "$script:PoolA/sessionhosts/avd-0.corp.example"; TYPE = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; properties = [pscustomobject]@{ resourceId = $script:Vm0 } }
            [pscustomobject]@{ ID = "$script:PoolA/sessionhosts/avd-1.corp.example"; TYPE = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; properties = [pscustomobject]@{ resourceId = $script:Vm1 } }
            [pscustomobject]@{ ID = $script:Vm0; NAME = 'avd-0'; TYPE = 'microsoft.compute/virtualmachines' }
            [pscustomobject]@{ ID = $script:Vm1; NAME = 'avd-1'; TYPE = 'microsoft.compute/virtualmachines' }
        )
    }

    function Get-TestPoolB
    {
        [pscustomobject]@{ ID = $script:PoolB; NAME = 'pool-b'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $script:SubId; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
    }

    function Get-TestResponse([int]$Code, $Body = $null)
    {
        [pscustomobject]@{ StatusCode = $Code; Content = if ($null -eq $Body) { '' } elseif ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress } }
    }

    function Get-TestSetting([string[]]$Workspaces, [string]$Category = 'Connection', [bool]$Enabled = $true)
    {
        Get-TestResponse 200 @{ value = @($Workspaces | ForEach-Object { @{ name = 'to-law'; properties = @{ workspaceId = $_; logs = @(@{ category = $Category; enabled = $Enabled }, @{ category = 'Error'; enabled = $true }) } } }) }
    }

    function Get-TestAnswer([object[]]$Rows, [string[]]$Columns = @('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount'))
    {
        Get-TestResponse 200 @{ tables = @(@{ name = 'PrimaryResult'; columns = @($Columns | ForEach-Object { @{ name = $_; type = 'string' } }); rows = @($Rows) }) }
    }

    # A 200 answer that holds an error: the Logs query API's partial answer (PartialError, its details as the
    # service gives them), here with a table whose rows look whole. None of it may be used.
    # https://learn.microsoft.com/en-us/azure/azure-monitor/logs/api/response-format
    function Get-TestPartialAnswer
    {
        Get-TestResponse 200 @{
            tables = @(@{ name = 'PrimaryResult'; columns = @(@('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount') | ForEach-Object { @{ name = $_; type = 'string' } }); rows = @(, @('HostPool', $script:PoolA, '', 1, 1, 1)) })
            error  = @{ code = 'PartialError'; message = 'There were some errors when processing your query.'; details = @(@{ code = 'EngineError'; message = 'Something went wrong processing your query on the server.'; innererror = @{ code = '-2133196797'; message = 'Query execution has exceeded the allowed limits.'; severity = 2; severityName = 'Error' } }) }
        }
    }

    # Route table: first matching regex wins, on the call's Path or Uri. A route whose value is a queue gives its
    # answers in turn, the last one again for every later call.
    function Use-TestRoute([System.Collections.Specialized.OrderedDictionary]$Routes)
    {
        # NetworkWaits: the network waits the collector asked for; WaitHosts: the address each one was given;
        # NetworkAnswer: what each one answers ($true: Azure
        # answers again; $false: the wait gave up, which marks the network down, as Wait-RdaNetworkRecovery does).
        $global:AvdUsersTest = @{ Routes = $Routes; Calls = [System.Collections.Generic.List[object]]::new(); Sleeps = [System.Collections.Generic.List[double]]::new(); NetworkWaits = [System.Collections.Generic.List[string]]::new(); WaitHosts = [System.Collections.Generic.List[string]]::new(); NetworkAnswer = $true }
        $Global:RdaNetworkDown = $false
        # The collector's log line differs in a direct ResourceInventory.ps1 run; these tests are a wrapper run's
        # collector unless a test says otherwise, whatever an earlier test file left in the session.
        $Global:RdaDirectRun = $false
    }

    function New-TestSequence([object[]]$Answers)
    {
        $Queue = [System.Collections.Queue]::new()
        foreach ($Answer in $Answers) { $Queue.Enqueue($Answer) }
        , $Queue
    }

    function Get-TestDefaultRoute
    {
        $Routes = [ordered]@{}
        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne)
        $Routes['workspaces/law-one\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustOne } }
        $Routes['/v1/workspaces/.+/query$'] = Get-TestAnswer @(
            , @('HostPool', $script:PoolA, '', 7, 4, 52)
            , @('SessionHost', $script:PoolA, 'avd-0.corp.example', 5, 3, 30)
            , @('SessionHost', $script:PoolA, 'avd-1', 4, 2, 20)
            , @('SessionHost', $script:PoolA, 'avd-9.corp.example', 1, 1, 2)
        )
        $Routes
    }

    function Invoke-TestCollector($Resources, $IdDictionary = $null)
    {
        $global:AvdUsersLog = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log { $global:AvdUsersLog.Add([string]$Message) }
        Mock Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ AzureOperationalInsightsEndpoint = 'https://api.loganalytics.io/v1'; AzureOperationalInsightsEndpointResourceId = 'https://api.loganalytics.io' } } }
        Mock Invoke-AzRestMethod {
            $Target = if ($Uri) { [string]$Uri } else { [string]$Path }
            $global:AvdUsersTest.Calls.Add([pscustomobject]@{ Target = $Target; Method = $Method; Payload = $Payload; ResourceId = $ResourceId })
            foreach ($Key in $global:AvdUsersTest.Routes.Keys)
            {
                if ([regex]::IsMatch($Target, $Key, 'IgnoreCase, CultureInvariant'))
                {
                    $Value = $global:AvdUsersTest.Routes[$Key]
                    if ($Value -is [System.Collections.Queue]) { $Value = if ($Value.Count -gt 1) { $Value.Dequeue() } else { $Value.Peek() } }
                    if ($Value -is [scriptblock]) { & $Value }
                    return $Value
                }
            }
            [pscustomobject]@{ StatusCode = 404; Content = '' }
        }
        # The waits between tries, recorded instead of waited.
        Mock Start-Sleep { $global:AvdUsersTest.Sleeps.Add([double]$Seconds) }
        # The network wait, recorded instead of waited.
        Mock Wait-RdaNetworkRecovery {
            $global:AvdUsersTest.NetworkWaits.Add([string]$Activity)
            $global:AvdUsersTest.WaitHosts.Add([string]$HostUri)
            if (-not $global:AvdUsersTest.NetworkAnswer) { $Global:RdaNetworkDown = $true }
            [bool]$global:AvdUsersTest.NetworkAnswer
        }
        @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/AVDUsers.ps1') -Sub $script:Subs -Resources $Resources -Task 'Processing' -ResourceIdDictionary $IdDictionary)
    }
}

AfterAll {
    Remove-Variable -Name AvdUsersTest, AvdUsersLog, AvdUsersLimits -Scope Global -ErrorAction SilentlyContinue
    if ($script:NetworkDownWasThere) { $Global:RdaNetworkDown = $script:NetworkDownBefore } else { Remove-Variable -Name 'RdaNetworkDown' -Scope Global -ErrorAction SilentlyContinue }
    if ($script:DirectRunWasThere) { $Global:RdaDirectRun = $script:DirectRunBefore } else { Remove-Variable -Name 'RdaDirectRun' -Scope Global -ErrorAction SilentlyContinue }
    foreach ($Name in $script:MadeStandIns) { Remove-Item -LiteralPath "Function:\$Name" -ErrorAction SilentlyContinue }
}

Describe 'AVDUsers collector' {
    It 'writes a host pool row and one row per session host, with counts from the query' {
        Use-TestRoute (Get-TestDefaultRoute)
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 4
        $Pool = $Rows[0]
        $Pool.Level | Should -Be 'HostPool'
        $Pool.ID | Should -Be $script:PoolA
        $Pool.Name | Should -Be 'pool-a'
        $Pool.Subscription | Should -Be 'sub-vdi-prod'
        $Pool.ResourceGroup | Should -Be 'rg-vdi'
        $Pool.HostPoolType | Should -Be 'Pooled'
        $Pool.MonthlyUsers | Should -Be 7
        $Pool.PeakConcurrentSessions | Should -Be 4
        $Pool.ConnectionCount | Should -Be 52
        $Pool.WorkspaceCount | Should -Be 1
        $Pool.HostId | Should -BeNullOrEmpty
        $Pool.WindowDays | Should -Be 30
        $Pool.WindowStart | Should -Match '^\d{4}-\d{2}-\d{2}T00:00:00Z$'

        $Hosts = @($Rows | Where-Object { $_.Level -eq 'SessionHost' })
        $Hosts.Count | Should -Be 3
        # Matched by full name, and by short name; the host gone from the inventory keeps its counts, no name.
        $Hosts[0].HostId | Should -Be $script:Vm0
        $Hosts[0].Hostname | Should -Be 'avd-0'
        $Hosts[0].MonthlyUsers | Should -Be 5
        $Hosts[1].HostId | Should -Be $script:Vm1
        $Hosts[1].MonthlyUsers | Should -Be 4
        $Hosts[2].HostId | Should -BeNullOrEmpty
        $Hosts[2].Hostname | Should -BeNullOrEmpty
        $Hosts[2].ConnectionCount | Should -Be 2
        $global:AvdUsersLog.Count | Should -Be 0
    }

    It 'asks for distinct users of Connected rows and returns counts only, no user name' {
        Use-TestRoute (Get-TestDefaultRoute)
        $null = Invoke-TestCollector (Get-TestResource)

        $Query = @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' })
        $Query.Count | Should -Be 1
        $Query[0].Target | Should -BeExactly "https://api.loganalytics.io/v1/workspaces/$($script:CustOne)/query"
        ([string]$Query[0].ResourceId).TrimEnd('/') | Should -Be 'https://api.loganalytics.io'
        $Body = $Query[0].Payload | ConvertFrom-Json
        # Exact distinct users (one row per pool and user, then a count); dcount() is an estimate above about 1000.
        # A user name is compared in lower case, so one user written in two letter cases counts once.
        ([string]$Body.query).Contains("let Connected = Rows | where State == 'Connected' | extend User = tolower(UserName);", [System.StringComparison]::Ordinal) | Should -BeTrue
        ([string]$Body.query).Contains('| where isnotempty(User) | summarize by Pool, User | summarize MonthlyUsers = count() by Pool', [System.StringComparison]::Ordinal) | Should -BeTrue
        ([string]$Body.query).Contains('| where isnotempty(User) | summarize by Pool, Host, User | summarize MonthlyUsers = count() by Pool, Host', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Body.query | Should -Not -Match 'by Pool, (Host, )?UserName'
        $Body.query | Should -Not -Match 'dcount\('
        $Body.query | Should -Match "where State == 'Connected'"
        ([string]$Body.query).Contains("dynamic(['$script:PoolA'])", [System.StringComparison]::Ordinal) | Should -BeTrue
        # The only output columns: the two project lines name no user column.
        @([regex]::Matches($Body.query, '(?m)^\| project Level = .*$') | ForEach-Object { $_.Value }) | ForEach-Object { $_ | Should -Not -Match 'UserName' }
        $Body.query | Should -MatchExactly '(?m)^union PoolRows, HostRows$'
        $Body.timespan | Should -Match '^\d{4}-\d{2}-\d{2}T00:00:00Z/\d{4}-\d{2}-\d{2}T00:00:00Z$'
        # Every call is a read: GET, or the query POST.
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -notin @('GET', 'POST') }).Count | Should -Be 0
    }

    It 'refuses an answer that holds any other column, so a user name cannot reach the report' {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestAnswer -Columns @('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount', 'UserName') -Rows @(, @('HostPool', $script:PoolA, '', 1, 1, 1, $script:SecretUser))
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 0
        ([string[]]@($Rows | ConvertTo-Json -Depth 5) -join '').IndexOf($script:SecretUser, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        ([string[]]$global:AvdUsersLog -join "`n").IndexOf($script:SecretUser, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        ([string[]]$global:AvdUsersLog -join "`n") | Should -MatchExactly 'host pool pool-a not read: QueryFailed'
    }

    It 'refuses a cell that is not a whole number' {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestAnswer @(, @('HostPool', $script:PoolA, '', $script:SecretUser, 1, 1))
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource))
        $Rows.Count | Should -Be 0
        ([string[]]$global:AvdUsersLog -join "`n") | Should -MatchExactly 'QueryFailed'
    }

    It 'reads an empty count cell as 0 and writes the row, as the comments say' {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestAnswer @(, @('HostPool', $script:PoolA, '', $null, 1, $null))
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource) | Where-Object { $_.Level -eq 'HostPool' })
        $Rows.Count | Should -Be 1
        $Rows[0].MonthlyUsers | Should -Be 0
        $Rows[0].PeakConcurrentSessions | Should -Be 1
        $Rows[0].ConnectionCount | Should -Be 0
        ([string[]]$global:AvdUsersLog -join "`n") | Should -Not -Match 'QueryFailed'
        $Source = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/AVDUsers.ps1') -Raw
        $Source | Should -Match ([regex]::Escape('An empty cell (null) is 0, a'))
        $Source | Should -Match ([regex]::Escape('empty (read as 0, Get-AvdUsersCount) nor a whole number is not used'))
        $Source | Should -Not -Match ([regex]::Escape('(JSON number or numeric text), else $null.'))
    }

    It 'uses the run''s consumption window, the one the bill read uses' {
        Use-TestRoute (Get-TestDefaultRoute)
        # ResourceInventory.ps1 sets this before any collector runs (from -ConsumptionWindowStart/-ConsumptionWindowEnd).
        # A window in the past, never the default one of the day the test runs.
        $ConsumptionWindow = [pscustomobject]@{ Start = [datetime]::new(2025, 10, 1); End = [datetime]::new(2025, 10, 31) }
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 4
        @($Rows | ForEach-Object { $_.WindowStart } | Sort-Object -Unique -Culture iv) | Should -Be @('2025-10-01T00:00:00Z')
        @($Rows | ForEach-Object { $_.WindowEnd } | Sort-Object -Unique -Culture iv) | Should -Be @('2025-10-31T00:00:00Z')
        @($Rows | ForEach-Object { $_.WindowDays } | Sort-Object -Unique) | Should -Be @(30)
        $Body = @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' })[0].Payload | ConvertFrom-Json
        ([string]$Body.query).Contains('let WindowStart = datetime(2025-10-01T00:00:00Z);', [System.StringComparison]::Ordinal) | Should -BeTrue
        ([string]$Body.query).Contains('let WindowEnd = datetime(2025-10-31T00:00:00Z);', [System.StringComparison]::Ordinal) | Should -BeTrue
        # The query also reads the days before the window, only to find the sessions open at its start: as far back as
        # the workspace keeps logs, 730 days for this workspace, which does not say.
        ([string]$Body.query).Contains('let LookbackStart = datetime(2023-10-02T00:00:00Z);', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Body.timespan | Should -BeExactly '2023-10-02T00:00:00Z/2025-10-31T00:00:00Z'
    }

    It 'warns once per pool when its workspace keeps fewer days than the window goes back, and writes the same rows' {
        $Routes = Get-TestDefaultRoute
        $Routes['workspaces/law-one\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustOne; retentionInDays = 30 } }
        Use-TestRoute $Routes
        $ConsumptionWindow = [pscustomobject]@{ Start = [datetime]::UtcNow.Date.AddDays(-31); End = [datetime]::UtcNow.Date.AddDays(-1) }
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 4
        $Rows[0].MonthlyUsers | Should -Be 7
        $Lines = @($global:AvdUsersLog | Where-Object { $_.Contains('keeps 30 day(s) of logs by default', [System.StringComparison]::Ordinal) })
        $Lines.Count | Should -Be 1
        $Lines[0] | Should -BeLike 'AVD user counts: host pool pool-a: its Log Analytics workspace keeps 30 day(s) of logs by default, and the window starts *, so the oldest days can be gone and its counts can be low.'
    }

    It 'writes no retention line when <Case>' -ForEach @(
        @{ Case = 'the workspace keeps the whole window'; Body = @{ customerId = 'aaaaaaaa-0000-0000-0000-000000000001'; retentionInDays = 90 } }
        @{ Case = 'the workspace does not say how long it keeps logs'; Body = @{ customerId = 'aaaaaaaa-0000-0000-0000-000000000001' } }
        @{ Case = 'the retention is not a whole number'; Body = @{ customerId = 'aaaaaaaa-0000-0000-0000-000000000001'; retentionInDays = 'thirty' } }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes['workspaces/law-one\?api-version'] = Get-TestResponse 200 @{ properties = $Body }
        Use-TestRoute $Routes
        $ConsumptionWindow = [pscustomobject]@{ Start = [datetime]::UtcNow.Date.AddDays(-31); End = [datetime]::UtcNow.Date.AddDays(-1) }
        $Rows = @(Invoke-TestCollector (Get-TestResource))
        $Rows.Count | Should -Be 4
        @($global:AvdUsersLog | Where-Object { $_.Contains('day(s) of logs', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
    }

    It 'uses the longest retention of a pool''s two workspaces, and says nothing for a pool it could not read' {
        $Routes = Get-TestDefaultRoute
        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne, $script:WsTwo)
        $Routes['workspaces/law-one\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustOne; retentionInDays = 30 } }
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo; retentionInDays = 120 } }
        Use-TestRoute $Routes
        $ConsumptionWindow = [pscustomobject]@{ Start = [datetime]::UtcNow.Date.AddDays(-31); End = [datetime]::UtcNow.Date.AddDays(-1) }
        $Rows = @(Invoke-TestCollector (Get-TestResource))
        $Rows.Count | Should -Be 4
        @($global:AvdUsersLog | Where-Object { $_.Contains('day(s) of logs', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
        # The query reads back 120 days from the window start, the longer of the two.
        $Lookback = $ConsumptionWindow.Start.AddDays(-120).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture) + 'T00:00:00Z'
        $Body = @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' })[0].Payload | ConvertFrom-Json
        ([string]$Body.query).Contains("let LookbackStart = datetime($Lookback);", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Body.timespan | Should -BeLike "$Lookback/*"

        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne)
        $Routes['/v1/workspaces/.+/query$'] = Get-TestResponse 403
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource))
        $Rows.Count | Should -Be 0
        @($global:AvdUsersLog | Where-Object { $_.Contains('day(s) of logs', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
        @($global:AvdUsersLog | Where-Object { $_.Contains('host pool pool-a not read: NoAccess.', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
    }

    It 'reads back from the window start as many days as the pool''s workspace that keeps logs longest (<Case>)' -ForEach @(
        @{ Case = '30 and 120 days'; One = 30; Two = 120; Want = '2025-06-03T00:00:00Z' }
        @{ Case = '120 and 30 days'; One = 120; Two = 30; Want = '2025-06-03T00:00:00Z' }
        @{ Case = '30 days and one that does not say, 730'; One = 30; Two = $null; Want = '2023-10-02T00:00:00Z' }
        @{ Case = '900 and 30 days, at most 730'; One = 900; Two = 30; Want = '2023-10-02T00:00:00Z' }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne, $script:WsTwo)
        $Routes['workspaces/law-one\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustOne; retentionInDays = $One } }
        $TwoProps = @{ customerId = $script:CustTwo }
        if ($null -ne $Two) { $TwoProps.retentionInDays = $Two }
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = $TwoProps }
        Use-TestRoute $Routes
        $ConsumptionWindow = [pscustomobject]@{ Start = [datetime]::new(2025, 10, 1); End = [datetime]::new(2025, 10, 31) }
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 4
        $Rows[0].WorkspaceCount | Should -Be 2
        $Query = @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' })
        $Query.Count | Should -Be 1
        $Body = $Query[0].Payload | ConvertFrom-Json
        ([string]$Body.query).Contains("let LookbackStart = datetime($Want);", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Body.timespan | Should -BeExactly "$Want/2025-10-31T00:00:00Z"
    }

    It 'reads Connection logs sent by the allLogs category group' {
        $Routes = Get-TestDefaultRoute
        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestResponse 200 @{ value = @(@{ name = 'all'; properties = @{ workspaceId = $script:WsOne; logs = @(@{ categoryGroup = 'allLogs'; enabled = $true }) } }) }
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource))
        $Rows.Count | Should -Be 4
        $Rows[0].MonthlyUsers | Should -Be 7
        $global:AvdUsersLog.Count | Should -Be 0
    }

    It 'writes a zero row for a pool with no connection in the window' {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestAnswer @()
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource))
        $Rows.Count | Should -Be 1
        $Rows[0].MonthlyUsers | Should -Be 0
        $Rows[0].PeakConcurrentSessions | Should -Be 0
        $Rows[0].ConnectionCount | Should -Be 0
    }

    It 'keeps the host pool type of a personal pool' {
        Use-TestRoute (Get-TestDefaultRoute)
        $Rows = @(Invoke-TestCollector (Get-TestResource -PoolType 'Personal'))
        @($Rows | ForEach-Object { $_.HostPoolType } | Sort-Object -Unique -Culture iv) | Should -Be @('Personal')
    }

    It 'gives no row and one warning line for <Case>, and the run goes on' -ForEach @(
        @{ Case = 'no diagnostic setting'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { Get-TestResponse 200 @{ value = @() } }; Word = 'NoDiagnostics' }
        @{ Case = 'a setting with Connection logs off'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { Get-TestSetting @($script:WsOne) -Enabled $false }; Word = 'NoDiagnostics' }
        @{ Case = 'a setting that sends only other logs'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { Get-TestSetting @($script:WsOne) -Category 'Checkpoint' }; Word = 'NoDiagnostics' }
        @{ Case = 'a setting that sends only the audit category group'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { Get-TestResponse 200 @{ value = @(@{ name = 'audit'; properties = @{ workspaceId = $script:WsOne; logs = @(@{ categoryGroup = 'audit'; enabled = $true }) } }) } }; Word = 'NoDiagnostics' }
        @{ Case = 'a setting that sends Connection logs only to storage'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { Get-TestResponse 200 @{ value = @(@{ name = 'to-storage'; properties = @{ storageAccountId = "$script:Rg/providers/microsoft.storage/storageaccounts/st1"; logs = @(@{ category = 'Connection'; enabled = $true }) } }) } }; Word = 'NoDiagnostics' }
        @{ Case = 'a query answer with no content (204)'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 204 }; Word = 'QueryFailed' }
        @{ Case = 'a query answer of 200 with an empty body'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 200 }; Word = 'QueryFailed' }
        @{ Case = 'no right on the diagnostic settings'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { Get-TestResponse 403 @{ error = @{ code = 'AuthorizationFailed' } } }; Word = 'NoAccess' }
        @{ Case = 'no right on the workspace'; Route = 'workspaces/law-one\?api-version'; Response = { Get-TestResponse 403 }; Word = 'NoAccess' }
        @{ Case = 'a workspace that is gone'; Route = 'workspaces/law-one\?api-version'; Response = { Get-TestResponse 404 }; Word = 'WorkspaceNotFound' }
        @{ Case = 'a workspace with no customer id'; Route = 'workspaces/law-one\?api-version'; Response = { Get-TestResponse 200 @{ properties = @{} } }; Word = 'QueryFailed' }
        @{ Case = 'no right on the workspace data'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 403 @{ error = @{ code = 'InsufficientAccessError' } } }; Word = 'NoAccess' }
        @{ Case = 'a workspace with no WVDConnections table'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 400 @{ error = @{ code = 'BadArgumentError'; innererror = @{ message = "Failed to resolve table or column expression named 'WVDConnections'" } } } }; Word = 'NoConnectionTable' }
        @{ Case = 'a throttled query'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 429 }; Word = 'Throttled' }
        @{ Case = 'a partial answer'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 200 @{ tables = @(@{ name = 'PrimaryResult'; columns = @(); rows = @() }); error = @{ code = 'PartialError' } } }; Word = 'QueryFailed' }
        @{ Case = 'an answer that is not JSON'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 200 '<html>' }; Word = 'QueryFailed' }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes[$Route] = & $Response
        # A second pool, on its own workspace, is still collected.
        $Second = [ordered]@{}
        $Second['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Second['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Second["/v1/workspaces/$script:CustTwo/query$"] = Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))
        $All = [ordered]@{}
        foreach ($K in $Second.Keys) { $All[$K] = $Second[$K] }
        foreach ($K in $Routes.Keys) { if (-not $All.Contains($K)) { $All[$K] = $Routes[$K] } }
        Use-TestRoute $All

        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @(Get-TestPoolB)))

        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -Be 0
        @($Rows | Where-Object { $_.ID -eq $script:PoolB }).Count | Should -Be 1
        @($Rows | Where-Object { $_.ID -eq $script:PoolB })[0].MonthlyUsers | Should -Be 3
        @($global:AvdUsersLog | Where-Object { $_ -match 'host pool pool-a not read' }).Count | Should -Be 1
        ([string[]]$global:AvdUsersLog -join "`n").Contains("host pool pool-a not read: $Word.", [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'never fails when the Azure call throws' {
        Use-TestRoute ([ordered]@{ 'diagnosticSettings' = { throw 'network down' } })
        { $script:Thrown = @(Invoke-TestCollector (Get-TestResource)) } | Should -Not -Throw
        $script:Thrown.Count | Should -Be 0
        ([string[]]$global:AvdUsersLog -join "`n") | Should -MatchExactly 'host pool pool-a not read: QueryFailed'
    }

    It 'queries a pool that sends to two workspaces once, across both' {
        $Routes = Get-TestDefaultRoute
        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne, $script:WsTwo, $script:WsOne.ToUpperInvariant())
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Query = @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' })
        $Query.Count | Should -Be 1
        $Text = ($Query[0].Payload | ConvertFrom-Json).query
        ([string]$Text).Contains("union WVDConnections, workspace('$script:CustTwo').WVDConnections", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Rows[0].WorkspaceCount | Should -Be 2
    }

    It 'fails the whole pool when one of its two workspaces cannot be read' {
        $Routes = Get-TestDefaultRoute
        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne, $script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 403
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (Get-TestResource))
        $Rows.Count | Should -Be 0
        ([string[]]$global:AvdUsersLog -join "`n") | Should -MatchExactly 'host pool pool-a not read: NoAccess'
    }

    It 'puts two pools on the same workspace in one query' {
        $Routes = Get-TestDefaultRoute
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne)
        $Routes['/v1/workspaces/.+/query$'] = Get-TestAnswer @(@('HostPool', $script:PoolA, '', 7, 4, 52), @('HostPool', $script:PoolB, '', 2, 1, 3))
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @(Get-TestPoolB)))
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 1
        @($global:AvdUsersTest.Calls | Where-Object { [regex]::IsMatch($_.Target, 'law-one\?api-version', 'IgnoreCase, CultureInvariant') }).Count | Should -Be 1
        @($Rows | Where-Object { $_.ID -eq $script:PoolB })[0].MonthlyUsers | Should -Be 2
        @($Rows | Where-Object { $_.ID -eq $script:PoolA -and $_.Level -eq 'HostPool' })[0].MonthlyUsers | Should -Be 7
    }

    It 'writes the session host tokens and names no real pool under -Obfuscate' {
        Use-TestRoute (Get-TestDefaultRoute)
        $IdDict = @{ $script:Vm0 = '/subscriptions/prod_s/resourcegroups/prod_g/providers/microsoft.compute/virtualmachines/prod_vm0'; $script:PoolA = '/subscriptions/prod_s/resourcegroups/prod_g/providers/microsoft.desktopvirtualization/hostpools/prod_pa' }
        $global:ResourceNameDictionary = @{ $script:Vm0 = 'prod_vm0'; $script:PoolA = 'prod_pa' }
        try
        {
            $Rows = @(Invoke-TestCollector (Get-TestResource) $IdDict)
            $Hosts = @($Rows | Where-Object { $_.Level -eq 'SessionHost' })
            $Hosts[0].HostId | Should -Be $IdDict[$script:Vm0]
            $Hosts[0].Hostname | Should -Be 'prod_vm0'
            # A VM the run did not index gets the same fallback the AVD section writes.
            $Hosts[1].HostId | Should -Be 'obfuscated'
            $Hosts[1].Hostname | Should -Be 'obfuscated'

            $Routes = Get-TestDefaultRoute
            $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = Get-TestResponse 403
            Use-TestRoute $Routes
            $null = Invoke-TestCollector (Get-TestResource) $IdDict
            ([string[]]$global:AvdUsersLog -join "`n") | Should -MatchExactly 'host pool prod_pa not read: NoAccess'
            ([string[]]$global:AvdUsersLog -join "`n").IndexOf('pool-a', [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        }
        finally { Remove-Variable -Name ResourceNameDictionary -Scope Global -ErrorAction SilentlyContinue }
    }

    It 'writes every session host row of a large answer (the query API has no pages: one answer, or a PartialError)' {
        $Count = 1200
        $Resources = [System.Collections.Generic.List[object]]::new()
        $Resources.Add(@(Get-TestResource)[0])
        $Answer = [System.Collections.Generic.List[object]]::new()
        $Answer.Add(@('HostPool', $script:PoolA, '', $Count, $Count, $Count))
        for ($i = 0; $i -lt $Count; $i++)
        {
            $Vm = "$script:Rg/providers/microsoft.compute/virtualmachines/vm$i"
            $Resources.Add([pscustomobject]@{ ID = "$script:PoolA/sessionhosts/vm$i.corp.example"; TYPE = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; properties = [pscustomobject]@{ resourceId = $Vm } })
            $Resources.Add([pscustomobject]@{ ID = $Vm; NAME = "vm$i"; TYPE = 'microsoft.compute/virtualmachines' })
            $Answer.Add(@('SessionHost', $script:PoolA, "vm$i.corp.example", 1, 1, 1))
        }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestAnswer $Answer.ToArray()
        Use-TestRoute $Routes
        $Rows = @(Invoke-TestCollector $Resources.ToArray())

        $Hosts = @($Rows | Where-Object { $_.Level -eq 'SessionHost' })
        $Hosts.Count | Should -Be $Count
        @($Hosts | Where-Object { [string]::IsNullOrEmpty([string]$_.HostId) }).Count | Should -Be 0
        @($Hosts | ForEach-Object { $_.HostId } | Sort-Object -Unique -Culture iv).Count | Should -Be $Count
    }

    It 'makes no call when the scope has no host pool' {
        Use-TestRoute (Get-TestDefaultRoute)
        $Rows = @(Invoke-TestCollector @([pscustomobject]@{ ID = $script:Vm0; TYPE = 'microsoft.compute/virtualmachines' }))
        $Rows.Count | Should -Be 0
        $global:AvdUsersTest.Calls.Count | Should -Be 0
    }

    It 'asks again after <Case> on the query, and writes the rows of the answer that follows' -ForEach @(
        @{ Case = 'a throttled answer (429)'; First = { Get-TestResponse 429 } }
        @{ Case = 'a server error (503)'; First = { Get-TestResponse 503 } }
        @{ Case = 'a timeout (408)'; First = { Get-TestResponse 408 } }
        @{ Case = 'a call that fails with an HTTP client error that names no network cause'; First = { { throw [System.Net.Http.HttpRequestException]::new('An error occurred while sending the request.') } } }
        @{ Case = 'a partial answer (200 with PartialError)'; First = { Get-TestPartialAnswer } }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @((& $First), $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
        $Rows.Count | Should -Be 4
        $Rows[0].MonthlyUsers | Should -Be 7
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1)
        $global:AvdUsersLog.Count | Should -Be 0
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'waits for the network after <Case> and asks again without using a try or a retry wait' -ForEach @(
        @{ Case = 'a call that times out'; First = { { throw [System.Threading.Tasks.TaskCanceledException]::new('The request was canceled due to the configured HttpClient.Timeout of 100 seconds elapsing.', [System.TimeoutException]::new('The operation was canceled.')) } } }
        @{ Case = 'a connection reset inside another exception'; First = { { throw [System.Management.Automation.RuntimeException]::new('Invoke-AzRestMethod failed.', [System.Net.Sockets.SocketException]::new(10054)) } } }
        @{ Case = 'a name that does not resolve'; First = { { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) } } }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @((& $First), $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call')
        $global:AvdUsersTest.Sleeps.Count | Should -Be 0 -Because 'the network wait is not one of the tries'
        $Rows.Count | Should -Be 4
        $Rows[0].MonthlyUsers | Should -Be 7
        $global:AvdUsersLog.Count | Should -Be 0
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'reads a token refresh the network did not carry as a network failure, though its text names the sign-in, and asks again' {
        # The shape of a sign-in library error over a lost network: its own text names the credential and the
        # authentication, and the network error is inside it.
        $Refresh = { throw [System.Exception]::new('ClientSecretCredential authentication failed: No such host is known. (login.microsoftonline.com:443)', [System.Net.Http.HttpRequestException]::new('No such host is known. (login.microsoftonline.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))) }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Refresh, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call')
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
        $Rows.Count | Should -Be 4 -Because 'the pool is read once Azure answers, not marked as not readable'
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'reads a token request that got no answer as a network failure, though the sign-in library gives it a status of 0: <Case>' -ForEach @(
        @{ Case = 'Azure answers again, so the call is made again and the pool is read'; Answer = $true }
        @{ Case = 'the wait gives up, so the pool is named in the incomplete list'; Answer = $false }
    ) {
        # The shape the sign-in libraries give a token request that ran out of time: the credential's error, over
        # an error with an int StatusCode of 0 (no HTTP answer set it), over the timeout. A stand-in with that
        # shape; Tests/AVDUsersSignInTimeout.Tests.ps1 builds it from the libraries' own types.
        $NoAnswer = {
            $Inner = [System.Exception]::new('Request to the endpoint timed out.', [System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.'))
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]0) -Force
            throw [System.Exception]::new('AzurePowerShellCredential authentication failed: Request to the endpoint timed out.', $Inner)
        }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($NoAnswer, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $global:AvdUsersTest.NetworkAnswer = $Answer
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call') -Because 'a status of 0 is not an answer of Azure, so the timeout inside the error is read'
        @($global:AvdUsersLog | Where-Object { $_.Contains('NoAccess', [System.StringComparison]::Ordinal) }).Count | Should -Be 0 -Because 'no answer is not a missing right'
        if ($Answer)
        {
            @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
            $Rows.Count | Should -Be 4
            $CollectorIncomplete.Count | Should -Be 0
        }
        else
        {
            @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 1 -Because 'no try follows a wait that gave up'
            $Rows.Count | Should -Be 0
            @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).')
        }
        $Global:RdaNetworkDown = $false
    }

    It 'refuses a sign-in error with an HTTP status of <Status> at once, though a timeout is inside it' -ForEach @(
        @{ Status = 401 }
        @{ Status = 403 }
    ) {
        # The same shape with an answer of Azure in it: the status is above 0, so the error is a refusal, and the
        # timeout inside it is not read.
        $Refused = {
            $Inner = [System.Exception]::new('AADSTS700016: the application was not found in the directory.', [System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.'))
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]$Status) -Force
            throw [System.Exception]::new('AzurePowerShellCredential authentication failed: AADSTS700016: the application was not found in the directory.', $Inner)
        }.GetNewClosure()
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Refused, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 0 -Because 'a refusal is not waited on'
        $global:AvdUsersTest.Sleeps.Count | Should -Be 0 -Because 'a refusal is not tried again'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 1
        $Rows.Count | Should -Be 0
        @($global:AvdUsersLog | Where-Object { $_.Contains('host pool pool-a not read: NoAccess.', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
        $CollectorIncomplete.Count | Should -Be 0 -Because 'a missing right is not a count to collect again'
    }

    It 'refuses the request-loop error of a user sign-in (AADSTS50196, no 429) at once' {
        # The sign-in service ends a request loop of a user sign-in with this error and no 429: an error that asks
        # for a new sign-in, which a new try does not change.
        # https://learn.microsoft.com/en-us/entra/msal/dotnet/advanced/client-and-server-throttling
        $Loop = {
            $Inner = [System.Exception]::new('AADSTS50196: The server terminated an operation because it encountered a loop while processing a request.')
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]400) -Force
            throw [System.Exception]::new('AzurePowerShellCredential authentication failed: AADSTS50196: The server terminated an operation because it encountered a loop while processing a request.', $Inner)
        }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = $Loop
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 1
        $global:AvdUsersTest.Sleeps.Count | Should -Be 0
        $Rows.Count | Should -Be 0
        @($global:AvdUsersLog | Where-Object { $_.Contains('host pool pool-a not read: NoAccess.', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'does not ask again after an error of a network type that carries the HTTP status <Status>: the pool is not read, <Word>' -ForEach @(
        @{ Status = 400; Word = 'QueryFailed' }
        @{ Status = 401; Word = 'NoAccess' }
        @{ Status = 403; Word = 'NoAccess' }
        @{ Status = 404; Word = 'WorkspaceNotFound' }
    ) {
        # An HttpRequestException can carry the HTTP status of an answer. Its type is one the collector takes for a
        # failure that may pass, but this status says a new try cannot help. Its text holds no sign-in word.
        $Refused = {
            $E = [System.Net.Http.HttpRequestException]::new(('Response status code does not indicate success: {0}.' -f $Status))
            $E | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]$Status) -Force
            throw $E
        }.GetNewClosure()
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = $Refused
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 1 -Because 'an answer that a new try does not change is not asked again'
        $global:AvdUsersTest.Sleeps.Count | Should -Be 0
        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 0
        $Rows.Count | Should -Be 0
        @($global:AvdUsersLog | Where-Object { $_.Contains(('host pool pool-a not read: {0}.' -f $Word), [System.StringComparison]::Ordinal) }).Count | Should -Be 1
        $CollectorIncomplete.Count | Should -Be 0 -Because 'the pool is not one a later run reads without a change of setup or rights'
    }

    It 'still asks again after an error of a network type that carries no HTTP status' {
        # The same type with no status: a failure that may pass, and is tried again.
        $Passing = { throw [System.Net.Http.HttpRequestException]::new('The response ended before its end was read.') }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Passing, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'asks again after a token request that the sign-in service answers with <Status> (<Case>), and reads the pool' -ForEach @(
        @{ Status = 503; Case = 'the error text names the credential'; Outer = 'AzurePowerShellCredential authentication failed: Service is unavailable to process the request.' }
        @{ Status = 429; Case = 'the error text names the credential'; Outer = 'AzurePowerShellCredential authentication failed: Your app has been throttled by AAD due to too many requests.' }
        @{ Status = 503; Case = 'no sign-in word in the error text'; Outer = 'Service is unavailable to process the request.' }
    ) {
        # The shape the sign-in libraries throw when the token service answers 429 or a 5xx: an error over an error
        # that carries that HTTP status, with no network failure inside. An answer of the service that may pass.
        $Busy = {
            $Inner = [System.Exception]::new('Service is unavailable to process the request.')
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]$Status) -Force
            throw [System.Exception]::new($Outer, $Inner)
        }.GetNewClosure()
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Busy, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2 -Because 'an answer of the sign-in service that may pass is one of the tries'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1)
        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 0 -Because 'an HTTP answer is not a failure of the network'
        $Rows.Count | Should -Be 4
        @($global:AvdUsersLog | Where-Object { $_.Contains('NoAccess', [System.StringComparison]::Ordinal) }).Count | Should -Be 0 -Because 'a busy sign-in service is not a missing right'
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'asks again after a token request of the diagnostic-settings call answered with 503, and reads the pool' {
        $Busy = {
            $Inner = [System.Exception]::new('Service is unavailable to process the request.')
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]503) -Force
            throw [System.Exception]::new('AzurePowerShellCredential authentication failed: Service is unavailable to process the request.', $Inner)
        }
        $Routes = Get-TestDefaultRoute
        $Settings = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$Settings] = New-TestSequence @($Busy, $Routes[$Settings])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*diagnosticSettings*' }).Count | Should -Be 2
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1)
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'uses a try for a network failure known by its text only once the five network waits are used: <Case>' -ForEach @(
        @{ Case = 'six failures, then the answer: the pool is read'; Failures = 6; Calls = 7; Sleeps = @(1); WantRows = 4; Incomplete = @() }
        @{ Case = 'a failure on every call: the pool is named incomplete'; Failures = 20; Calls = 9; Sleeps = @(1, 2, 4); WantRows = 0; Incomplete = @('AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).') }
    ) {
        # No exception type in the chain says "network": only the text does (Test-RdaNetworkFailure reads it).
        # On a call to Azure Resource Manager, the one host its wait asks.
        $Net = { throw [System.Exception]::new('No such host is known. (management.azure.com:443)') }
        $Routes = Get-TestDefaultRoute
        $Settings = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$Settings] = New-TestSequence @(@(1..$Failures | ForEach-Object { $Net }) + @($Routes[$Settings]))
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 5
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*diagnosticSettings*' }).Count | Should -Be $Calls -Because 'after the five waits a network failure is one of the tries'
        @($global:AvdUsersTest.Sleeps) | Should -Be $Sleeps
        $Rows.Count | Should -Be $WantRows
        $CollectorIncomplete.Count | Should -Be @($Incomplete).Count
        if (@($Incomplete).Count -gt 0) { @($CollectorIncomplete) | Should -Be $Incomplete }
    }

    It 'names the pool in the incomplete list when every try meets a token request answered with <Status>' -ForEach @(
        @{ Status = 503; Word = 'QueryFailed' }
        @{ Status = 429; Word = 'Throttled' }
    ) {
        $Busy = {
            $Inner = [System.Exception]::new('Service is unavailable to process the request.')
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]$Status) -Force
            throw [System.Exception]::new('AzurePowerShellCredential authentication failed: Service is unavailable to process the request.', $Inner)
        }.GetNewClosure()
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = $Busy
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4)
        $Rows.Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @(('AVD user counts: 1 of 1 host pool(s) not read after their retries ({0}).' -f $Word)) -Because 'the subscription is collected again'
        @($global:AvdUsersLog | Where-Object { $_.Contains('NoAccess', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
    }

    It 'takes a token request answered with <Status> for a passing failure: one such answer is asked again, and one on every try names the pool incomplete' -ForEach @(
        @{ Status = 408 }
        @{ Status = 500 }
    ) {
        # The two ends of the statuses that may pass: 408, and 500, the lowest of the 5xx.
        $Busy = {
            $Inner = [System.Exception]::new('The request could not be processed.')
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]$Status) -Force
            throw [System.Exception]::new('AzurePowerShellCredential authentication failed: The request could not be processed.', $Inner)
        }.GetNewClosure()
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Busy, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1)
        $Rows.Count | Should -Be 4
        @($global:AvdUsersLog | Where-Object { $_.Contains('NoAccess', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
        $CollectorIncomplete.Count | Should -Be 0

        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = $Busy
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4)
        $Rows.Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).')
        @($global:AvdUsersLog | Where-Object { $_.Contains('NoAccess', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
    }

    It 'names a thrown 429 Throttled also when an error of a network type with no sign-in word in its text carries it' {
        $Throttled = {
            $E = [System.Net.Http.HttpRequestException]::new('Response status code does not indicate success: 429.')
            $E | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]429) -Force
            throw $E
        }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = $Throttled
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4)
        $Rows.Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).')
    }

    It 'sends every call with Debug and Verbose switched off, so that no request text with ids is printed' {
        # Under -Debug, Az prints the request, which holds subscription and workspace ids.
        Use-TestRoute (Get-TestDefaultRoute)
        $global:AvdUsersLimits = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RdaBoundedCommand {
            $global:AvdUsersLimits.Add([pscustomobject]@{ HasDebug = $Parameters.ContainsKey('Debug'); Debug = $Parameters['Debug']; HasVerbose = $Parameters.ContainsKey('Verbose'); Verbose = $Parameters['Verbose'] })
            $Sent = @{} + $Parameters
            foreach ($Name in 'Debug', 'Verbose') { $Sent.Remove($Name) }
            Invoke-AzRestMethod @Sent
        }
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 4
        $global:AvdUsersLimits.Count | Should -Be 3
        foreach ($Call in $global:AvdUsersLimits)
        {
            $Call.HasDebug | Should -BeTrue
            $Call.Debug | Should -BeExactly $false
            $Call.HasVerbose | Should -BeTrue
            $Call.Verbose | Should -BeExactly $false
        }
    }

    It 'names a pool reached after the network wait gave up in the incomplete list too, and sends no call for it' {
        # Pool A's first call meets the network loss and the wait gives up. Pool B comes after it: no call is sent
        # for it, and it is named with pool A, so the subscription is collected again for both.
        $Routes = [ordered]@{}
        $Routes['hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'] = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))
        Use-TestRoute $Routes
        $global:AvdUsersTest.NetworkAnswer = $false
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @(Get-TestPoolB)))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call')
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*pool-a/providers/microsoft.insights/diagnosticSettings*' }).Count | Should -Be 1
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*pool-b*' -or $_.Target -like '*law-two*' -or $_.Target -like "*$($script:CustTwo)*" }).Count | Should -Be 0 -Because 'no call is sent once the wait gave up'
        $Rows.Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 2 of 2 host pool(s) not read after their retries (QueryFailed).') -Because 'the pool reached after the stop is one to collect again, not one to set up'
        @($global:AvdUsersLog | Where-Object { $_ -like '*diagnostic settings*' -or $_ -like '*Log Analytics Reader*' }) | Should -BeNullOrEmpty
        $Global:RdaNetworkDown = $false
    }

    It 'waits for the network once for the subscription after a call ran out of its own time limit: a second one uses a try' {
        # Two calls that run out of the time limit Invoke-RdaBoundedCommand puts on them, then the answer.
        $OwnTimeout = { $E = [System.TimeoutException]::new('The call did not answer within its time limit.'); $E.Data['RdaBoundedTimeout'] = $true; throw $E }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($OwnTimeout, $OwnTimeout, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call') -Because 'a slow answer does not prove the network was down, so it waits so once'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1) -Because 'the second time limit is one of the tries, with its wait'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 3
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'still has its 4 tries after 5 network waits: five network failures, three throttled answers, then the answer' {
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $Settings = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$Settings] = New-TestSequence @($Net, $Net, $Net, $Net, $Net, (Get-TestResponse 429), (Get-TestResponse 429), (Get-TestResponse 429), $Routes[$Settings])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*diagnosticSettings*' }).Count | Should -Be 9
        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 5
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4)
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'waits for the network at most 5 times for the subscription: a sixth network failure is one of the tries' {
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $Settings = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$Settings] = New-TestSequence @($Net, $Net, $Net, $Net, $Net, $Net, $Routes[$Settings])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 5
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1) -Because 'the sixth failure is retried as a try, with its wait'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*diagnosticSettings*' }).Count | Should -Be 7
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'counts the network waits for the subscription over all its calls: three network failures on the diagnostic settings call and three on the workspace call are five waits and one try' {
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $Settings = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$Settings] = New-TestSequence @($Net, $Net, $Net, $Routes[$Settings])
        $Routes['workspaces/law-one\?api-version'] = New-TestSequence @($Net, $Net, $Net, $Routes['workspaces/law-one\?api-version'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 5 -Because 'the three waits of the first call count for the later call too'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1) -Because 'the sixth failure, on the workspace call, is one of its tries, with its wait'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*diagnosticSettings*' }).Count | Should -Be 4
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*workspaces/law-one?*' }).Count | Should -Be 4
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'waits for the network once for the subscription over all its calls after a call ran out of its own time limit: a second one, on another call, uses a try' {
        $OwnTimeout = { $E = [System.TimeoutException]::new('The call did not answer within its time limit.'); $E.Data['RdaBoundedTimeout'] = $true; throw $E }
        $Routes = Get-TestDefaultRoute
        $Routes['workspaces/law-one\?api-version'] = New-TestSequence @($OwnTimeout, $Routes['workspaces/law-one\?api-version'])
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($OwnTimeout, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call') -Because 'the wait after the workspace call is the one such wait of the subscription'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1) -Because 'the time limit on the Logs query is one of its tries, with its wait'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'counts the network waits for each subscription when one run of the collector reads the pools of two: <Case>' -ForEach @(
        @{ Case = 'the second subscription has its own waits after the first one used its five'; QueryFails = $false; Waits = 6; Sleeps = @(); CFirst = $false }
        @{ Case = 'a query for the pools of both does not wait once one of them has used its five'; QueryFails = $true; Waits = 6; Sleeps = @(1); CFirst = $false }
        @{ Case = 'a query for the pools of both does not wait once the one listed second has used its five'; QueryFails = $true; Waits = 6; Sleeps = @(1); CFirst = $true }
    ) {
        # A direct run of several subscriptions runs the collector once for all of them. Pool A's subscription
        # spends its five waits on its diagnostic settings call; pool C is in another subscription, and its
        # diagnostic settings call fails for the network once. Both pools send to the same workspace, so one
        # Logs query reads both.
        $OtherSub = '55555555-1111-2222-3333-444444444444'
        $PoolC = "/subscriptions/$OtherSub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-c"
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $SettingsA = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$SettingsA] = New-TestSequence @($Net, $Net, $Net, $Net, $Net, $Routes[$SettingsA])
        $Routes['hostpools/pool-c/providers/microsoft.insights/diagnosticSettings'] = New-TestSequence @($Net, (Get-TestSetting @($script:WsOne)))
        if ($QueryFails) { $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Net, $Routes['/v1/workspaces/.+/query$']) }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $PoolCRow = [pscustomobject]@{ ID = $PoolC; NAME = 'pool-c'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $OtherSub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
        # The query is sent for the subscriptions in the order the pools are listed.
        $Resources = if ($CFirst) { @($PoolCRow) + @(Get-TestResource) } else { @(Get-TestResource) + @($PoolCRow) }
        $Rows = @(Invoke-TestCollector $Resources)

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be $Waits -Because 'five waits of the first subscription, and one of the second'
        $global:AvdUsersTest.Sleeps.Count | Should -Be @($Sleeps).Count -Because 'a failure that is waited for uses no try'
        if (@($Sleeps).Count -gt 0) { @($global:AvdUsersTest.Sleeps) | Should -Be $Sleeps }
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*pool-c/providers/microsoft.insights/diagnosticSettings*' }).Count | Should -Be 2
        @($Rows | Where-Object { $_.ID -eq $PoolC }).Count | Should -Be 1
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'does not wait again for a Logs query that fails for the network right after the network wait: <Case>' -ForEach @(
        @{ Case = 'two failures, then the answer: the pool is read'; Failures = 2; Calls = 3; Sleeps = @(1); WantRows = 4; Incomplete = @() }
        @{ Case = 'a failure on every query: the pool is named incomplete'; Failures = 20; Calls = 5; Sleeps = @(1, 2, 4); WantRows = 0; Incomplete = @('AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).') }
    ) {
        # The wait ends with the call to be made again ($true), and only the host of the Logs query cannot be
        # reached. A second wait would end the same way, so the failure is one of the tries.
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @(@(1..$Failures | ForEach-Object { $Net }) + @($Routes['/v1/workspaces/.+/query$']))
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call') -Because 'one wait, and none after it ended with an answer and the query failed again'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be $Calls
        @($global:AvdUsersTest.Sleeps) | Should -Be $Sleeps
        $Rows.Count | Should -Be $WantRows
        $CollectorIncomplete.Count | Should -Be @($Incomplete).Count
        if (@($Incomplete).Count -gt 0) { @($CollectorIncomplete) | Should -Be $Incomplete }
        @($global:AvdUsersLog | Where-Object { $_ -ceq '[network] an AVD user count Logs query got no answer again right after the network wait, so this query does not wait for the network again; it uses its retries.' }).Count | Should -Be 1 -Because 'the run log says once why this query does not wait again'
        $global:AvdUsersLog | Should -Contain '[network] an AVD user count Logs query got no answer again right after the network wait, so this query does not wait for the network again; it uses its retries.'
    }

    It 'gives the network wait the address of a lost Logs query, and none for a call to Azure Resource Manager' {
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known.', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $Settings = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$Settings] = New-TestSequence @($Net, $Routes[$Settings])
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Net, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.WaitHosts) | Should -Be @('', "https://api.loganalytics.io/v1/workspaces/$($script:CustOne)/query")
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'waits for the network again for a Logs query that fails for the network after an answer of a passing kind: a 503 between two losses' {
        # Loss, wait, a 503 (an answer: the call that follows is not the one sent right after the wait), loss again.
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Net, (Get-TestResponse 503), $Net, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 2 -Because 'the second loss is not the one sent right after a wait, so it is waited for'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1) -Because 'the 503 is one of the tries, with its wait'
        $Rows.Count | Should -Be 4
        @($global:AvdUsersLog | Where-Object { $_.Contains('so this query does not wait for the network again', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'counts a network wait of a query shared by two subscriptions for both: <Case>' -ForEach @(
        @{ Case = 'the subscription listed first'; CFirst = $false }
        @{ Case = 'the subscription listed second'; CFirst = $true }
    ) {
        # Pool C (another subscription) and pool A send to law-one: one query for both. It loses its host twice, each
        # time with an answer of 503 in between, so each loss is waited for: two waits, counted for both subscriptions.
        # Pool B (A's subscription, law-two) then has a query of its own. A has 2 waits used, so 3 more are made, and
        # the fourth loss is a try: 5 waits in all, and the query ends with its tries used. The pool would be read on
        # a sixth wait, which only a count that missed one of the two waits of the shared query would make.
        $OtherSub = '55555555-1111-2222-3333-444444444444'
        $PoolC = "/subscriptions/$OtherSub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-c"
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = [ordered]@{}
        $Routes["/v1/workspaces/$($script:CustOne)/query$"] = New-TestSequence @($Net, (Get-TestResponse 503), $Net, (Get-TestAnswer @(, @('HostPool', $script:PoolA, '', 7, 4, 52))))
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = New-TestSequence @($Net, (Get-TestResponse 503), $Net, (Get-TestResponse 503), $Net, (Get-TestResponse 503), $Net, (Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))))
        $Routes['hostpools/pool-c/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne)
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $PoolCRow = [pscustomobject]@{ ID = $PoolC; NAME = 'pool-c'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $OtherSub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
        # The query is sent for the subscriptions in the order the pools are listed.
        $Resources = if ($CFirst) { @($PoolCRow) + @(Get-TestResource) + @(Get-TestPoolB) } else { @(Get-TestResource) + @($PoolCRow) + @(Get-TestPoolB) }
        $Rows = @(Invoke-TestCollector $Resources)

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 5 -Because 'two waits of the shared query, counted for A too, and the 3 that A has left'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 1, 2, 4)
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_.ID -eq $script:PoolB }).Count | Should -Be 0 -Because 'the fourth loss of its query is a try, the tries are used, and the pool is named incomplete'
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 3 host pool(s) not read after their retries (QueryFailed).')
    }

    It 'waits for the network once for each subscription after a call ran out of its own time limit, when one run of the collector reads the pools of two' {
        # A direct run of several subscriptions runs the collector once for all of them. The diagnostic settings
        # call of pool A runs out of its time limit once, and so does the one of pool C, which is in another
        # subscription: each subscription has its own one wait.
        $OtherSub = '55555555-1111-2222-3333-444444444444'
        $PoolC = "/subscriptions/$OtherSub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-c"
        $OwnTimeout = { $E = [System.TimeoutException]::new('The call did not answer within its time limit.'); $E.Data['RdaBoundedTimeout'] = $true; throw $E }
        $Routes = Get-TestDefaultRoute
        $SettingsA = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$SettingsA] = New-TestSequence @($OwnTimeout, $Routes[$SettingsA])
        $Routes['hostpools/pool-c/providers/microsoft.insights/diagnosticSettings'] = New-TestSequence @($OwnTimeout, (Get-TestSetting @($script:WsOne)))
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $PoolCRow = [pscustomobject]@{ ID = $PoolC; NAME = 'pool-c'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $OtherSub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @($PoolCRow)))

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 2 -Because 'the wait of the first subscription leaves the second its own'
        $global:AvdUsersTest.Sleeps.Count | Should -Be 0 -Because 'a time limit that is waited for uses no try'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like '*pool-c/providers/microsoft.insights/diagnosticSettings*' }).Count | Should -Be 2
        @($Rows | Where-Object { $_.ID -eq $PoolC }).Count | Should -Be 1
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'counts the one wait of a query that ran out of its own time limit, shared by two subscriptions, for both: <Case>' -ForEach @(
        @{ Case = 'the subscription listed first'; CFirst = $false }
        @{ Case = 'the subscription listed second'; CFirst = $true }
    ) {
        # Pool C (another subscription) and pool A send to law-one: one query for both. It runs out of its time
        # limit once and is waited for: the one such wait of both subscriptions. Pool B (A's subscription, law-two)
        # then has a query of its own, which runs out of its time limit too. A has no such wait left, so that is a
        # try. A second wait would be made only by a count that missed A in the wait of the shared query.
        $OtherSub = '55555555-1111-2222-3333-444444444444'
        $PoolC = "/subscriptions/$OtherSub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-c"
        $OwnTimeout = { $E = [System.TimeoutException]::new('The call did not answer within its time limit.'); $E.Data['RdaBoundedTimeout'] = $true; throw $E }
        $Routes = [ordered]@{}
        $Routes["/v1/workspaces/$($script:CustOne)/query$"] = New-TestSequence @($OwnTimeout, (Get-TestAnswer @(, @('HostPool', $script:PoolA, '', 7, 4, 52))))
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = New-TestSequence @($OwnTimeout, (Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))))
        $Routes['hostpools/pool-c/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne)
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $PoolCRow = [pscustomobject]@{ ID = $PoolC; NAME = 'pool-c'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $OtherSub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
        # The query is sent for the subscriptions in the order the pools are listed.
        $Resources = if ($CFirst) { @($PoolCRow) + @(Get-TestResource) + @(Get-TestPoolB) } else { @(Get-TestResource) + @($PoolCRow) + @(Get-TestPoolB) }
        $Rows = @(Invoke-TestCollector $Resources)

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call') -Because 'the wait of the shared query is the one such wait of both subscriptions'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1) -Because 'the time limit of the second query is one of its tries, with its wait'
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_.ID -eq $script:PoolB }).Count | Should -BeGreaterThan 0 -Because 'its query answers on the second try'
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'waits for the network for a subscription whose id is written in capitals the same way as in lower case: <Where>' -ForEach @(
        @{ Where = 'its calls and its Logs query share the waits' }
    ) {
        # Five waits on the diagnostic settings call leave none for the query. The query's answer holds a row
        # for this pool, so the row written for it carries that row's counts.
        $UpperSub = 'ABCDEF12-1111-2222-3333-444444444444'
        $LowerSub = $UpperSub.ToLowerInvariant()
        $PoolU = "/subscriptions/$LowerSub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-a"
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $SettingsA = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'
        $Routes[$SettingsA] = New-TestSequence @($Net, $Net, $Net, $Net, $Net, $Routes[$SettingsA])
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Net, (Get-TestAnswer @(, @('HostPool', $PoolU, '', 6, 2, 11))))
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Resources = @([pscustomobject]@{ ID = $PoolU; NAME = 'pool-a'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $UpperSub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } })
        $Rows = @(Invoke-TestCollector $Resources)

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 5 -Because 'the five waits of the settings call are the subscription''s, whichever way its id is written'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1) -Because 'the loss of the query is one of its tries'
        $Own = @($Rows | Where-Object { $_.ID -eq $PoolU })
        $Own.Count | Should -Be 1 -Because 'the pool is read once its query answers'
        $Own[0].MonthlyUsers | Should -Be 6 -Because 'the row carries the counts the answer gives for this pool'
        $Own[0].PeakConcurrentSessions | Should -Be 2
        $Own[0].ConnectionCount | Should -Be 11
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'counts a network wait once for a subscription whose two pools give its id in two letter cases: one Logs query for both pools' {
        # Two pools of one subscription send to law-one, so one Logs query reads both. One pool gives the subscription
        # id in lower case, the other in capitals. The query loses its host four times, with an answer of 503 between
        # them, so each loss is waited for: four waits, each counted once for the one subscription.
        $LowerSub = 'abcdef12-1111-2222-3333-444444444444'
        $PoolL = "/subscriptions/$LowerSub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-a"
        $PoolM = "/subscriptions/$LowerSub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-b"
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = Get-TestDefaultRoute
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsOne)
        $Answer = Get-TestAnswer @(
            , @('HostPool', $PoolL, '', 6, 2, 11)
            , @('HostPool', $PoolM, '', 3, 1, 5)
        )
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Net, (Get-TestResponse 503), $Net, (Get-TestResponse 503), $Net, (Get-TestResponse 503), $Net, $Answer)
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Resources = @(
            [pscustomobject]@{ ID = $PoolL; NAME = 'pool-a'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $LowerSub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
            [pscustomobject]@{ ID = $PoolM; NAME = 'pool-b'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $LowerSub.ToUpperInvariant(); PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
        )
        $Rows = @(Invoke-TestCollector $Resources)

        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 4 -Because 'each of the four losses is waited for, and each wait counts once for the one subscription'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4) -Because 'the three answers of 503 are tries, with their waits'
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 8 -Because 'one query for both pools, sent again after each of its four waits and three answers of 503'
        $Lower = @($Rows | Where-Object { $_.ID -eq $PoolL })
        $Upper = @($Rows | Where-Object { $_.ID -eq $PoolM })
        $Lower.Count | Should -Be 1 -Because 'the pool whose row gives the id in lower case is read'
        $Lower[0].MonthlyUsers | Should -Be 6
        $Upper.Count | Should -Be 1 -Because 'the pool whose row gives the id in capitals is read'
        $Upper[0].MonthlyUsers | Should -Be 3
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'sends a later Logs query of the same step with its own network wait, though an earlier one could not see the host of the Logs query' {
        # Two pools that send to two workspaces: two queries. Each one waits once, and each uses its 4 tries after it.
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = [ordered]@{}
        $Routes['/v1/workspaces/.+/query$'] = $Net
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (@(Get-TestPoolB) + @(Get-TestResource)))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call', 'an AVD user count call')
        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 10 -Because 'each query is sent 5 times (one wait, then its 4 tries)'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4, 1, 2, 4)
        $Rows.Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 2 of 2 host pool(s) not read after their retries (QueryFailed).')
        @($global:AvdUsersLog | Where-Object { $_.Contains('so this query does not wait for the network again', [System.StringComparison]::Ordinal) }).Count | Should -Be 2 -Because 'each query says it for itself'
    }

    It 'reads the pool of a second workspace group after the first group lost its host: the next Logs query waits for the network again' {
        # Group one (pool A, law-one) loses its host on every try of its query. Group two (pool B, law-two) loses
        # it four times, then it answers: its first loss is waited for and the three after it are tries, so its
        # fourth try reads it. With no wait of its own the four losses would be its four tries, and the pool not read.
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = [ordered]@{}
        $Routes["/v1/workspaces/$($script:CustOne)/query$"] = New-TestSequence @($Net, $Net, $Net, $Net, $Net, (Get-TestAnswer @(, @('HostPool', $script:PoolA, '', 7, 4, 52))))
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = New-TestSequence @($Net, $Net, $Net, $Net, (Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))))
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @(Get-TestPoolB)))

        @($Rows | Where-Object { $_.ID -eq $script:PoolB }).Count | Should -Be 1 -Because 'the second group is read on its fourth try, which it has left only with a wait of its own'
        @($Rows | Where-Object { $_.ID -eq $script:PoolB })[0].MonthlyUsers | Should -Be 3
        @($global:AvdUsersTest.NetworkWaits).Count | Should -Be 2 -Because 'each group waits for its first loss'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4, 1, 2, 4)
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 2 host pool(s) not read after their retries (QueryFailed).')
    }

    It 'does not read a Logs query that ran out of its own time limit as a host the wait cannot see: no log line, and the next query waits' {
        # The first Logs query runs out of its time limit twice, then answers. The second query (another workspace)
        # loses its host once, then answers: it is waited for.
        $OwnTimeout = { $E = [System.TimeoutException]::new('The call did not answer within its time limit.'); $E.Data['RdaBoundedTimeout'] = $true; throw $E }
        $Net = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes = [ordered]@{}
        $Routes["/v1/workspaces/$($script:CustOne)/query$"] = New-TestSequence @($OwnTimeout, $OwnTimeout, (Get-TestAnswer @(, @('HostPool', $script:PoolA, '', 7, 4, 52))))
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = New-TestSequence @($Net, (Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))))
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @(Get-TestPoolB)))

        @($global:AvdUsersLog | Where-Object { $_.Contains('so this query does not wait for the network again', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
        @($global:AvdUsersTest.NetworkWaits).Count | Should -Be 2 -Because 'one wait for the time limit of the first query, one for the loss of the second'
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -BeGreaterThan 0
        @($Rows | Where-Object { $_.ID -eq $script:PoolB }).Count | Should -Be 1
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'points to the way on in the log line for the pools not read after their retries: <Case>' -ForEach @(
        @{ Case = 'a run of Run-AllSubscriptions.ps1 is pointed to what that run names at its end for going on with it'; Direct = $false; Want = 'to read them, run what the end of this run names for going on with it: the command printed under Retry Limit Reached when the end lists this subscription there; otherwise the same command without -Fresh or -ResumeFailedOnly, with -Resume, or a new run with -Fresh where the end names only that (a run that stops before its end prints no command, and its next start says what to do).' }
        @{ Case = 'a direct ResourceInventory.ps1 run is told to run its own command again'; Direct = $true; Want = 'to read them, run the same ResourceInventory.ps1 command again later.' }
    ) {
        # Run-AllSubscriptions.ps1 names the way on at its end, and not always the same one: a run that continues
        # this one, a run with -ResumeFailedOnly, or a new run with -Fresh when a run that continues this one is
        # not safe. So the collector's line must not say "the same command again"; it says to go on with the run as
        # its end says.
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestResponse 429
        Use-TestRoute $Routes
        $Before = Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $Global:RdaDirectRun = $Direct
        try
        {
            $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
            $null = @(Invoke-TestCollector (Get-TestResource))
        }
        finally { $Global:RdaDirectRun = $Before }

        # The text recorded as the collector's incomplete reason names no command: the way on is in the log line only.
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).')
        $Line = @($global:AvdUsersLog | Where-Object { $_.StartsWith('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).', [System.StringComparison]::Ordinal) })
        $Line.Count | Should -Be 1
        $Line[0] | Should -BeExactly ('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled). Those pools have no AVDUsers row; ' + $Want)
        $Line[0] | Should -Not -Match 'the same command again' -Because 'the same command is not the way on when a run that continues this one is not safe'
        # What the log line points to, as the wrapper prints it: the heading of Retry Limit Reached, the new run
        # that a run which cannot be continued names, and the way on that continues the run.
        $Wrapper = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper.Contains('Write-Host ("Start a new run to retry them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason))', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Wrapper.Contains('Write-Host "Run the same command again (without -Fresh), or with -Resume, to retry failed and any unprocessed subscriptions', [System.StringComparison]::Ordinal) | Should -BeTrue
        $WrapperFunctions = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1') -Raw
        $WrapperFunctions.Contains('Write-Host ("Retry Limit Reached:     {0} ({1}) - incomplete; a run that continues this one (with or without -Resume) and -ResumeFailedOnly do not collect these without -RetryLimitReached"', [System.StringComparison]::Ordinal) | Should -BeTrue
    }


    It 'gives the same advice whether or not the network wait gave up when the collector ends: <Case>' -ForEach @(
        @{ Case = 'a run of Run-AllSubscriptions.ps1'; Direct = $false; Want = 'to read them, run what the end of this run names for going on with it: the command printed under Retry Limit Reached when the end lists this subscription there; otherwise the same command without -Fresh or -ResumeFailedOnly, with -Resume, or a new run with -Fresh where the end names only that (a run that stops before its end prints no command, and its next start says what to do).' }
        @{ Case = 'a direct ResourceInventory.ps1 run'; Direct = $true; Want = 'to read them, run the same ResourceInventory.ps1 command again later.' }
    ) {
        # What Run-AllSubscriptions.ps1 names at its end is not known when the collector ends: the network can stop
        # the run later, another subscription can end past the retry limit, and a stream can fail to save its
        # state. So the advice is not picked by whether the wait gave up: the line of a run that is not stopped is
        # the line of a run whose wait gave up, but for the sentence that says so.
        $Before = Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        # Not stopped when the collector ends: the Logs query is throttled on every try.
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestResponse 429
        Use-TestRoute $Routes
        $Global:RdaDirectRun = $Direct
        try
        {
            $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
            $null = @(Invoke-TestCollector (Get-TestResource))
        }
        finally { $Global:RdaDirectRun = $Before }
        $NotStopped = @($global:AvdUsersLog | Where-Object { $_.StartsWith('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).', [System.StringComparison]::Ordinal) })

        # The network wait gave up while the collector ran.
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        Use-TestRoute $Routes
        $global:AvdUsersTest.NetworkAnswer = $false
        $Global:RdaDirectRun = $Direct
        try
        {
            $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
            $null = @(Invoke-TestCollector (Get-TestResource))
        }
        finally { $Global:RdaDirectRun = $Before; $Global:RdaNetworkDown = $false }
        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call') -Because 'the one wait gave up'
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).')
        $GaveUp = @($global:AvdUsersLog | Where-Object { $_.StartsWith('AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).', [System.StringComparison]::Ordinal) })

        $NotStopped.Count | Should -Be 1
        $GaveUp.Count | Should -Be 1
        $NotStopped[0] | Should -BeExactly ('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled). Those pools have no AVDUsers row; ' + $Want)
        $GaveUp[0] | Should -BeExactly ('AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed). The network wait gave up, so no further call was sent. Those pools have no AVDUsers row; ' + $Want)
        if (-not $Direct)
        {
            $NotStopped[0].Contains('under Retry Limit Reached', [System.StringComparison]::Ordinal) | Should -BeTrue -Because 'the heading a subscription past the retry limit needs is named whether or not the wait gave up'
        }
    }

    It 'when the network wait gives up, sends no further call, writes the rows it read and names the pools not read in the incomplete list' {
        # Pool B's workspace is read first; then the query of pool A's workspace meets the network loss, and the wait gives up.
        $Routes = [ordered]@{}
        $Routes["/v1/workspaces/$($script:CustOne)/query$"] = { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (api.loganalytics.io:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $global:AvdUsersTest.NetworkAnswer = $false
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (@(Get-TestPoolB) + @(Get-TestResource)))

        @($global:AvdUsersTest.NetworkWaits) | Should -Be @('an AVD user count call')
        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like "*/workspaces/$($script:CustOne)/query" }).Count | Should -Be 1 -Because 'no try follows a wait that gave up'
        $global:AvdUsersTest.Sleeps.Count | Should -Be 0
        @($Rows | Where-Object { $_.ID -eq $script:PoolB })[0].MonthlyUsers | Should -Be 3
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 2 host pool(s) not read after their retries (QueryFailed).')
        # The log line says that the wait gave up: the pools left were not asked for again. Its advice is the one
        # every run of Run-AllSubscriptions.ps1 gets.
        @($global:AvdUsersLog | Where-Object { $_ -ceq 'AVD user counts: 1 of 2 host pool(s) not read after their retries (QueryFailed). The network wait gave up, so no further call was sent. Those pools have no AVDUsers row; to read them, run what the end of this run names for going on with it: the command printed under Retry Limit Reached when the end lists this subscription there; otherwise the same command without -Fresh or -ResumeFailedOnly, with -Resume, or a new run with -Fresh where the end names only that (a run that stops before its end prints no command, and its next start says what to do).' }).Count | Should -Be 1
        # A collector that runs after the wait gave up sends no call at all.
        $Before = $global:AvdUsersTest.Calls.Count
        $global:AvdUsersLog = [System.Collections.Generic.List[string]]::new()
        $Again = @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/AVDUsers.ps1') -Sub $script:Subs -Resources (Get-TestResource) -Task 'Processing' -ResourceIdDictionary $null)
        $Again.Count | Should -Be 0
        $global:AvdUsersTest.Calls.Count | Should -Be $Before
        $Global:RdaNetworkDown = $false
    }

    It 'asks again after a failure that may pass on the <Call> call too' -ForEach @(
        @{ Call = 'diagnostic settings'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings' }
        @{ Call = 'workspace'; Route = 'workspaces/law-one\?api-version' }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes[$Route] = New-TestSequence @((Get-TestResponse 429), (Get-TestResponse 500), $Routes[$Route])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { [regex]::IsMatch($_.Target, $Route, 'IgnoreCase, CultureInvariant') }).Count | Should -Be 3
        $Rows.Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2)
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'stops after 4 tries, keeps the other pool''s rows, and names the pool in the collector''s incomplete list' {
        # Pool A's workspace answers 429 to every query; pool B, on its own workspace, is read. The first route
        # that matches wins, so these come before the default ones.
        $Routes = [ordered]@{}
        $Routes["/v1/workspaces/$($script:CustOne)/query$"] = Get-TestResponse 429
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @(Get-TestPoolB)))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like "*/workspaces/$($script:CustOne)/query" }).Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4)
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -Be 0
        @($Rows | Where-Object { $_.ID -eq $script:PoolB })[0].MonthlyUsers | Should -Be 3
        ([string[]]$global:AvdUsersLog -join "`n") | Should -MatchExactly 'host pool pool-a not read: Throttled\.'
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled).')
        # Throttling spent its retries: the advice is what to run, not to set up diagnostics or rights.
        @($global:AvdUsersLog | Where-Object { $_ -ceq 'AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled). Those pools have no AVDUsers row; to read them, run what the end of this run names for going on with it: the command printed under Retry Limit Reached when the end lists this subscription there; otherwise the same command without -Fresh or -ResumeFailedOnly, with -Resume, or a new run with -Fresh where the end names only that (a run that stops before its end prints no command, and its next start says what to do).' }).Count | Should -Be 1
        @($global:AvdUsersLog | Where-Object { $_ -like '*diagnostic settings*' -or $_ -like '*Log Analytics Reader*' }) | Should -BeNullOrEmpty
        # Counts and reason words only: no pool name in the line that goes to the retry list.
        $CollectorIncomplete[0] | Should -Not -Match 'pool-a'
    }

    It 'uses no part of a partial answer: after 4 of them it keeps the other pool''s rows and names the pool in the collector''s incomplete list' {
        # Pool A's workspace gives a partial answer (200 with PartialError, rows that look whole) to every query;
        # pool B, on its own workspace, is read.
        $Routes = [ordered]@{}
        $Routes["/v1/workspaces/$($script:CustOne)/query$"] = Get-TestPartialAnswer
        $Routes['hostpools/pool-b/providers/microsoft.insights/diagnosticSettings'] = Get-TestSetting @($script:WsTwo)
        $Routes['workspaces/law-two\?api-version'] = Get-TestResponse 200 @{ properties = @{ customerId = $script:CustTwo } }
        $Routes["/v1/workspaces/$($script:CustTwo)/query$"] = Get-TestAnswer @(, @('HostPool', $script:PoolB, '', 3, 2, 9))
        $Default = Get-TestDefaultRoute
        foreach ($K in $Default.Keys) { if (-not $Routes.Contains($K)) { $Routes[$K] = $Default[$K] } }
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (@(Get-TestResource) + @(Get-TestPoolB)))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Target -like "*/workspaces/$($script:CustOne)/query" }).Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4)
        @($Rows | Where-Object { $_.ID -eq $script:PoolA }).Count | Should -Be 0
        @($Rows | Where-Object { $_.ID -eq $script:PoolB }).Count | Should -Be 1
        @($Rows | Where-Object { $_.ID -eq $script:PoolB })[0].MonthlyUsers | Should -Be 3
        ([string[]]$global:AvdUsersLog -join "`n") | Should -MatchExactly 'host pool pool-a not read: QueryFailed\.'
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 2 host pool(s) not read after their retries (QueryFailed).')
        @($global:AvdUsersLog | Where-Object { $_ -ceq 'AVD user counts: 1 of 2 host pool(s) not read after their retries (QueryFailed). Those pools have no AVDUsers row; to read them, run what the end of this run names for going on with it: the command printed under Retry Limit Reached when the end lists this subscription there; otherwise the same command without -Fresh or -ResumeFailedOnly, with -Resume, or a new run with -Fresh where the end names only that (a run that stops before its end prints no command, and its next start says what to do).' }).Count | Should -Be 1
        @($global:AvdUsersLog | Where-Object { $_ -like '*diagnostic settings*' -or $_ -like '*Log Analytics Reader*' }) | Should -BeNullOrEmpty
    }

    It 'does not ask again after <Case>, and leaves the incomplete list empty' -ForEach @(
        @{ Case = 'no right on the workspace data (403)'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 403 }; Word = 'NoAccess' }
        @{ Case = 'a workspace that is gone (404)'; Route = 'workspaces/law-one\?api-version'; Response = { Get-TestResponse 404 }; Word = 'WorkspaceNotFound' }
        @{ Case = 'a bad query (400)'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 400 @{ error = @{ code = 'BadArgumentError' } } }; Word = 'QueryFailed' }
        @{ Case = 'a sign-in failure that throws'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { { throw 'AADSTS70043: The refresh token has expired' } }; Word = 'NoAccess' }
        @{ Case = 'a call that throws for a reason that is not the network or a timeout'; Route = 'hostpools/pool-a/providers/microsoft.insights/diagnosticSettings'; Response = { { throw 'stand-in: the request is not valid' } }; Word = 'QueryFailed' }
        @{ Case = 'an answer that is not JSON'; Route = '/v1/workspaces/.+/query$'; Response = { Get-TestResponse 200 '<html>' }; Word = 'QueryFailed' }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes[$Route] = & $Response
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 0
        @($global:AvdUsersTest.Calls | Where-Object { [regex]::IsMatch($_.Target, $Route, 'IgnoreCase, CultureInvariant') }).Count | Should -Be 1
        $global:AvdUsersTest.Sleeps.Count | Should -Be 0
        ([string[]]$global:AvdUsersLog -join "`n").Contains("host pool pool-a not read: $Word.", [System.StringComparison]::Ordinal) | Should -BeTrue
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'reads no counts and writes one line for a run window that holds no day, never another window' {
        Use-TestRoute (Get-TestDefaultRoute)
        $ConsumptionWindow = [pscustomobject]@{ Start = [datetime]::new(2025, 10, 1); End = [datetime]::new(2025, 10, 1) }
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 0
        $global:AvdUsersTest.Calls.Count | Should -Be 0
        @($global:AvdUsersLog) | Should -Be @('AVD user counts: the run''s window 2025-10-01 to 2025-10-01 holds no day (the end day is not included), so no counts were read and no AVDUsers row is written.')
    }

    It 'has offline mask rules for the session host fields, as the AVD section has' {
        . (Join-Path $PSScriptRoot '../Functions/OfflineObfuscation.Functions.ps1')
        $Rules = @(Get-RdaOfflineFieldRule | Where-Object { $_.Section -eq 'AVDUsers' })
        @($Rules | Where-Object { $_.Field -eq 'HostId' -and $_.Kind -eq 'IdRef' -and $_.Target -eq 'VirtualMachines' }).Count | Should -Be 1
        @($Rules | Where-Object { $_.Field -eq 'Hostname' -and $_.Kind -eq 'NameOfId' -and $_.IdField -eq 'HostId' }).Count | Should -Be 1
    }
}

Describe 'AVDUsers waits what Retry-After asks' {
    BeforeAll {
        # The helper the run loads (Get-AzGraphRetryAfterSeconds reads the header).
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')

        # A token request that the sign-in service answers with 429 (or a 5xx) is thrown, not answered: the error that
        # carries the status also carries the answer's headers (MSAL's MsalServiceException.Headers, an
        # HttpResponseHeaders), under an error whose text names the credential. The sign-in library refuses the same
        # token request by itself until the Retry-After time is over, so a try before that cannot pass.
        # https://learn.microsoft.com/en-us/dotnet/api/microsoft.identity.client.msalserviceexception.headers
        # https://learn.microsoft.com/en-us/entra/msal/dotnet/advanced/client-and-server-throttling
        # https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/OAuth2/Throttling/RetryAfterProvider.cs
        # https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/OAuth2/Throttling/ThrottleCommon.cs
        # https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/OAuth2/Throttling/SingletonThrottlingManager.cs
        function Get-TestThrottledTokenRequest([int]$Status, [double]$RetryAfterSeconds)
        {
            {
                $Answer = [System.Net.Http.HttpResponseMessage]::new()
                $Answer.Headers.RetryAfter = [System.Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds($RetryAfterSeconds))
                $Inner = [System.Exception]::new('Your app has been throttled by AAD due to too many requests.')
                $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]$Status) -Force
                $Inner | Add-Member -NotePropertyName Headers -NotePropertyValue $Answer.Headers -Force
                throw [System.Exception]::new('AzurePowerShellCredential authentication failed: Your app has been throttled by AAD due to too many requests.', $Inner)
            }.GetNewClosure()
        }
    }

    It 'waits <Want> second(s) for a 429 with Retry-After <Header>' -ForEach @(
        @{ Header = '7'; Want = 7 }
        @{ Header = '600'; Want = 60 }
    ) {
        $Routes = Get-TestDefaultRoute
        $Throttled = [pscustomobject]@{ StatusCode = 429; Content = ''; Headers = @{ 'Retry-After' = $Header } }
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @($Throttled, $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        $Rows.Count | Should -Be 4
        @($global:AvdUsersTest.Sleeps) | Should -Be @($Want)
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'waits <Want> second(s) for a token request that the sign-in service answers with <Status> and Retry-After <Header>' -ForEach @(
        @{ Status = 429; Header = 7; Want = 7 }
        @{ Status = 429; Header = 600; Want = 60 }
        @{ Status = 503; Header = 5; Want = 5 }
        @{ Status = 408; Header = 3; Want = 3 }
    ) {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = New-TestSequence @((Get-TestThrottledTokenRequest -Status $Status -RetryAfterSeconds $Header), $Routes['/v1/workspaces/.+/query$'])
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 2
        @($global:AvdUsersTest.Sleeps) | Should -Be @($Want) -Because 'the wait the sign-in service asks for is kept, up to 60 seconds'
        $global:AvdUsersTest.NetworkWaits.Count | Should -Be 0
        $Rows.Count | Should -Be 4
        $CollectorIncomplete.Count | Should -Be 0
    }

    It 'waits the 7 seconds Retry-After asks before each new try of a token request answered with 429, and ends after the fourth try' {
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = Get-TestThrottledTokenRequest -Status 429 -RetryAfterSeconds 7
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $Rows = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 4 -Because 'the tries end after the fourth'
        @($global:AvdUsersTest.Sleeps) | Should -Be @(7, 7, 7)
        $Rows.Count | Should -Be 0
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).')
    }

    It 'waits 1, 2, then 4 seconds for a token request answered with 429 whose error holds no Retry-After' {
        $NoHeader = {
            $Inner = [System.Exception]::new('Your app has been throttled by AAD due to too many requests.')
            $Inner | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([int]429) -Force
            $Inner | Add-Member -NotePropertyName Headers -NotePropertyValue $null -Force
            throw [System.Exception]::new('AzurePowerShellCredential authentication failed: Your app has been throttled by AAD due to too many requests.', $Inner)
        }
        $Routes = Get-TestDefaultRoute
        $Routes['/v1/workspaces/.+/query$'] = $NoHeader
        Use-TestRoute $Routes
        $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
        $null = @(Invoke-TestCollector (Get-TestResource))

        @($global:AvdUsersTest.Sleeps) | Should -Be @(1, 2, 4)
        @($CollectorIncomplete) | Should -Be @('AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).')
    }
}

Describe 'The AVDUsers README text' {
    It 'says MonthlyUsers counts the WindowDays days of the window, 30 by default, not a calendar month' {
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Section = [regex]::Match($Readme, '(?s)#### Azure Virtual Desktop user counts \(optional\)(.*?)\n#{2,4} ').Groups[1].Value
        $Section | Should -Not -BeNullOrEmpty
        $Section | Should -Match '`MonthlyUsers` \(the exact number of distinct user names on `Connected` rows in the window: the window is `WindowDays` days long, 30 by default, so this is not a calendar month\)'
    }

    It 'says the same exit code only for a pool a new try would not read, and where the log line points for one not read after its retries' {
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Section = [regex]::Match($Readme, '(?s)#### Azure Virtual Desktop user counts \(optional\)(.*?)\n#{2,4} ').Groups[1].Value
        $Same = @([regex]::Matches($Section, '[^.]*the same exit code[^.]*\.') | ForEach-Object { $_.Value })
        $Same.Count | Should -Be 1
        $Same[0] | Should -Match 'When a new try would not read it'
        $Same[0] | Should -Not -Match 'Throttled'
        $Section.Contains('A pool still not read after its retries (`Throttled`, or `QueryFailed` for a timeout, a `408` or `5xx` answer, a partial answer, or a failure of the network that is not waited for) changes the exit code', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Section.Contains('The log line for those pools points to what the run names at its end for going on with it: the command printed under `Retry Limit Reached` when the end lists the subscription there; otherwise the same command without `-Fresh` or `-ResumeFailedOnly`, with `-Resume`, or a new run with `-Fresh` where the end names only that (a run that stops before its end prints no command, and its next start says what to do). In a direct `ResourceInventory.ps1` run the log line points to the same command, run again later.', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'says a session open at the window start is found as far back as the workspaces keep logs, not in WindowDays days' {
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Section = [regex]::Match($Readme, '(?s)#### Azure Virtual Desktop user counts \(optional\)(.*?)\n#{2,4} ').Groups[1].Value
        $Section.Contains('The query looks for it as far back before the window start as the pool''s workspaces keep logs (the longest of their default retentions, or 730 days', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Section | Should -Not -Match 'found in the `WindowDays` days before the window start'
        # The retention is counted back from the day of the run, with a worked example: 30 days kept, read on
        # 2025-11-01, can keep no row from before 2025-10-01 (30 days back is 2025-10-02; Azure can keep a row for 31 days).
        $Section.Contains('That retention is counted back from the day of the run, not from the window start, and an older row can be gone: a workspace that keeps 30 days, read on 2025-11-01, can hold no row from before 2025-10-01 (30 days back is 2025-10-02, and Azure can keep the rows of a 30-day workspace for 31 days, unless the workspace removes them right after 30 days), so for the window 2025-10-01 to 2025-10-31 it can show no session that connected before the window start.', [System.StringComparison]::Ordinal) | Should -BeTrue
        # Azure can keep a 30-day workspace's rows for 31 days, so the README makes no absolute claim.
        $Section | Should -Not -Match 'an older row is gone|holds no row from before|it shows no session that connected before'
        $Section | Should -Not -Match 'found as far back before the window start as'
        ([datetime]::new(2025, 11, 1)).AddDays(-30) | Should -Be ([datetime]::new(2025, 10, 2))
    }

    It 'the collector''s comments say a row older than the retention can be gone, not that it is, as the README does' {
        $Tokens = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/AVDUsers.ps1'), [ref]$Tokens, [ref]$null)
        $Said = ((@($Tokens | Where-Object { $_.Kind -eq 'Comment' } | ForEach-Object { $_.Text -replace '^#\s?', '' })) -join ' ') -replace '\s+', ' '
        $Said | Should -Not -Match 'a row older than that on the run day is gone|A workspace deletes rows older than its retention|no row from before the window start is left'
        $Said.Contains('a row older than that on the run day can be gone (Azure can keep the rows of a 30-day workspace for 31 days, unless the workspace removes them right after 30 days)', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Said
        $Said.Contains('A workspace can remove rows older than its retention (properties.retentionInDays of the workspace, 30 days unless changed; Azure can keep the rows of a 30-day workspace for 31 days)', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Said
        # The README line the name says the comments agree with: an older row can be gone, with the same 31-day caveat.
        $Readme = (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw) -replace '\s+', ' '
        $Readme.Contains('an older row can be gone') | Should -BeTrue
        $Readme.Contains('Azure can keep the rows of a 30-day workspace for 31 days, unless the workspace removes them right after 30 days') | Should -BeTrue
        $Readme | Should -Not -Match 'a row older than that on the run day is gone|no row from before the window start is left'
    }

    It 'says a session host has its row when it had a session open in the window, in the README and the collector''s header' {
        # A session that connected before the window start and is still open at it gives its host a row with a peak
        # and no connection in the window, so the row is for a session open in the window, not for a connection.
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Section = [regex]::Match($Readme, '(?s)#### Azure Virtual Desktop user counts \(optional\)(.*?)\n#{2,4} ').Groups[1].Value
        $Section.Contains('one `HostPool` row per host pool and one `SessionHost` row per session host that had a session open in the window.', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Header = (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/AVDUsers.ps1') -Raw) -replace '\r?\n# ', ' '
        $Header.Contains("then one Level 'SessionHost' row per session host that had a session open in the window.", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Section | Should -Not -Match 'session host that had a connection'
        $Header | Should -Not -Match 'session host that had a connection'
    }

    It 'says a partial answer is asked again, and none of it is used' {
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Section = [regex]::Match($Readme, '(?s)#### Azure Virtual Desktop user counts \(optional\)(.*?)\n#{2,4} ').Groups[1].Value
        $Section.Contains('a `200` answer that the Log Analytics query API marks as partial with a `PartialError`, or a call that throws for a failure of the network or a timeout) is made again', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Section.Contains('No part of a partial answer is used: its rows can be cut short or wrong.', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'says a collector named partly collected wrote the rows it read, where the README says a failed collector''s type is missing' {
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Lines = @($Readme -split "`n")
        $Missing = @($Lines | Where-Object { $_ -match 'missing \(not empty\)|\*\*missing because the collector errored\*\*' })
        $Missing.Count | Should -Be 3
        # Each exit code 4 row says it in the same row; the troubleshooting point in the point after it.
        foreach ($Row in @($Missing | Where-Object { $_.StartsWith('| `4` |', [System.StringComparison]::Ordinal) })) { $Row | Should -Match 'partly collected' }
        @($Missing | Where-Object { $_.StartsWith('| `4` |', [System.StringComparison]::Ordinal) }).Count | Should -Be 2
        $At = [array]::IndexOf([string[]]$Lines, @($Missing | Where-Object { $_ -match 'missing because the collector errored' })[0])
        $Lines[$At + 1].StartsWith('- A collector named `(partly collected)` (the AVD user counts, for example) did not throw: it wrote the rows it read,', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Lines[$At + 1]
        # The recovery guide's recipe for a failed collector, and its account of the Diagnostics log, say it too.
        $Docs = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'docs/recovery-and-diagnostics.md') -Raw
        ($Docs -replace '\s+', ' ').Contains('A collector named **partly collected** (for example the AVD user counts, after their retries) did not fail outright: its key holds the rows it read', [System.StringComparison]::Ordinal) | Should -BeTrue
        ($Docs -replace '\s+', ' ').Contains('one-line health entries for collector failures (one that wrote some of its rows is marked `(partly collected)`)', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'says in the README that the rows a partly collected collector read are in the inventory file of the report' {
        $Readme = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'README.md') -Raw
        $Lines = @($Readme -split "`n")
        $Point = @($Lines | Where-Object { $_.StartsWith('- A collector named `(partly collected)`', [System.StringComparison]::Ordinal) })
        $Point.Count | Should -Be 1
        $Point[0].Contains('The rows it read are in the inventory file of the report (`Inventory_*.json`)', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Rows = @($Lines | Where-Object { $_.StartsWith('| `4` |', [System.StringComparison]::Ordinal) })
        $Rows.Count | Should -Be 2
        foreach ($Row in $Rows) { $Row | Should -Match 'partly collected[^|]*inventory file of the report' }
        $Readme | Should -Not -Match 'Its type is in the report|its rows are in the report\.'
    }
}

Describe 'The AVD user counts query test text' {
    # A run of Tests/AVDUsersKql.Tests.ps1 without RDA_KUSTO_URI reads the engine's recorded answers, so the file
    # says so wherever it says what answers the query.
    It 'says the query is answered by a Kusto engine live or from its recording, in its first line and its Describe' {
        $Text = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'AVDUsersKql.Tests.ps1') -Raw
        ($Text -split "`n")[0].TrimEnd() | Should -BeExactly '# The AVD user counts query, answered by a Kusto engine on fixture rows: live, or from the engine''s recorded answer'
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $Names = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Describe' }, $true) | ForEach-Object { $_.CommandElements[1].Value })
        $Names | Should -Be @('The AVD user counts query, answered by a Kusto engine live or from its recording')
        $Text | Should -Not -Match 'run by a Kusto engine'
    }
}

Describe 'AVDUsers window on a host in another time zone' {
    # Run in a new pwsh with TZ set, so the host's local date differs from the UTC date: at any UTC hour one of the two
    # zones (UTC-12 and UTC+14) is on another calendar day. With no run window, the window is the UTC one.
    It 'takes UTC day -31 to day -1 when no run window is set, under TZ <Zone>' -ForEach @(@{ Zone = 'Etc/GMT+12' }, @{ Zone = 'Pacific/Kiritimati' }) {
        $Child = Join-Path $TestDrive ('tz_' + [guid]::NewGuid().ToString('N') + '.ps1')
        Set-Content -LiteralPath $Child -Encoding utf8 -Value @'
param([string]$Collector)
$ErrorActionPreference = 'Stop'
function Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) }
function Get-AzContext { param() $null }
function Invoke-AzRestMethod
{
    param($Uri, $ResourceId, $Path, $Method, $Payload)
    $Target = if ($Uri) { [string]$Uri } else { [string]$Path }
    if ($Target.Contains('/diagnosticSettings', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ StatusCode = 200; Content = '{"value":[{"name":"s","properties":{"workspaceId":"/subscriptions/00000000-1111-2222-3333-444444444444/resourcegroups/rg-vdi/providers/microsoft.operationalinsights/workspaces/law-one","logs":[{"category":"Connection","enabled":true}]}}]}' } }
    if ($Target.Contains('workspaces/law-one?', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ StatusCode = 200; Content = '{"properties":{"customerId":"aaaaaaaa-0000-0000-0000-000000000001"}}' } }
    return [pscustomobject]@{ StatusCode = 200; Content = '{"tables":[{"name":"PrimaryResult","columns":[{"name":"Level"},{"name":"Pool"},{"name":"Host"},{"name":"MonthlyUsers"},{"name":"PeakConcurrentSessions"},{"name":"ConnectionCount"}],"rows":[]}]}' }
}
$Before = [datetime]::UtcNow.Date
$Pool = [pscustomobject]@{ ID = '/subscriptions/00000000-1111-2222-3333-444444444444/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-a'; NAME = 'pool-a'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = '00000000-1111-2222-3333-444444444444'; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
$Rows = @(& $Collector -Sub @([pscustomobject]@{ id = '00000000-1111-2222-3333-444444444444'; Name = 's' }) -Resources @($Pool) -Task 'Processing' -ResourceIdDictionary $null)
$After = [datetime]::UtcNow.Date
$Inv = [System.Globalization.CultureInfo]::InvariantCulture
'LOCALDATE:' + [datetime]::Now.ToString('yyyy-MM-dd', $Inv) + ' UTCDATE:' + $After.ToString('yyyy-MM-dd', $Inv)
'GOT:' + $Rows[0].WindowStart + '/' + $Rows[0].WindowEnd
foreach ($Day in @($Before, $After)) { 'WANT:' + $Day.AddDays(-31).ToString('yyyy-MM-dd', $Inv) + 'T00:00:00Z/' + $Day.AddDays(-1).ToString('yyyy-MM-dd', $Inv) + 'T00:00:00Z' }
'@
        $OldTz = $env:TZ
        try
        {
            $env:TZ = $Zone
            $Out = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Child -Collector (Join-Path $PSScriptRoot '../Services/Compute/AVDUsers.ps1') 2>&1 | ForEach-Object { [string]$_ })
        }
        finally { $env:TZ = $OldTz }
        $LASTEXITCODE | Should -Be 0 -Because ([string[]]$Out -join "`n")
        $Got = @($Out | Where-Object { $_.StartsWith('GOT:', [System.StringComparison]::Ordinal) })[0].Substring(4)
        $Want = [string[]]@($Out | Where-Object { $_.StartsWith('WANT:', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(5) })
        $Want | Should -Contain $Got -Because ([string[]]$Out -join "`n")
    }
}

Describe 'HTML reports leave AVD user counts out of the resource counts' {

    BeforeAll {
        $script:Root = Join-Path $PSScriptRoot '..'
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/AllSubHtmlSummary.Functions.ps1')
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
        $script:Work = Join-Path ([System.IO.Path]::GetTempPath()) ('AVDUsersHtml_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Work -Force | Out-Null
        # A host pool row and a session host row: counts about the pool, not resources of their own.
        $script:Counts = @(
            [ordered]@{ ID = '/subscriptions/00000000-1111-2222-3333-444444444444/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-a'; Subscription = 'Demo Subscription'; ResourceGroup = 'rg-vdi'; Name = 'pool-a'; Location = 'westeurope'; HostPoolType = 'Pooled'; Level = 'HostPool'; HostId = $null; Hostname = $null; MonthlyUsers = 7; PeakConcurrentSessions = 4; ConnectionCount = 52 }
            [ordered]@{ ID = '/subscriptions/00000000-1111-2222-3333-444444444444/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-a'; Subscription = 'Demo Subscription'; ResourceGroup = 'rg-vdi'; Name = 'pool-a'; Location = 'westeurope'; HostPoolType = 'Pooled'; Level = 'SessionHost'; HostId = '/subscriptions/00000000-1111-2222-3333-444444444444/resourcegroups/rg-vdi/providers/microsoft.compute/virtualmachines/avd-0'; Hostname = 'avd-0'; MonthlyUsers = 5; PeakConcurrentSessions = 3; ConnectionCount = 30 }
        )
    }

    AfterAll { if ($script:Work -and (Test-Path -LiteralPath $script:Work)) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue } }

    It 'the subscription report counts the same resources with and without the section' {
        $Vm = [ordered]@{ Name = 'avd-0'; Subscription = 'Demo Subscription'; Location = 'westeurope'; ResourceGroup = 'rg-vdi' }
        $Json = Join-Path $script:Work 'inv.json'
        $Html = Join-Path $script:Work 'rpt.html'
        Set-Content -LiteralPath $Json -Value ([string]([ordered]@{ Version = '3.2.4'; VirtualMachines = @($Vm); AVDUsers = $script:Counts } | ConvertTo-Json -Depth 8)) -Encoding utf8
        & (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Summary.ps1') -JsonFile $Json -HtmlFile $Html 6>&1 | Out-Null
        $Page = Get-Content -LiteralPath $Html -Raw
        $Page | Should -MatchExactly '<b>Total Resources:</b> 1</div>'
        $Page | Should -MatchExactly '<b>Service Types:</b> 1'
        $Page | Should -Not -Match 'AVDUsers'
    }

    It 'the main summary counts a subscription with only AVD user counts as empty' {
        $Run = Join-Path $script:Work ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Dir = Join-Path $Run 'ResourcesReport0123456789ab'
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir 'Inventory_0123456789ab.json') -Value ([string]([ordered]@{ Version = '3.2.4'; AVDUsers = $script:Counts } | ConvertTo-Json -Depth 8)) -Encoding utf8
        '<!DOCTYPE html><html><body>stub</body></html>' | Out-File -FilePath (Join-Path $Dir 'ResourcesReport_0123456789ab.html') -Encoding utf8
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Page = Get-Content -LiteralPath $Out -Raw
        ([regex]::Match($Page, '<div class="n">([0-9,]+)</div><div class="l">Total resources')).Groups[1].Value | Should -Be '0'
        ([regex]::Match($Page, '<div class="n">([0-9,]+)</div><div class="l">Empty')).Groups[1].Value | Should -Be '1'
    }

    It 'labels a report that holds only AVD user counts by their names: obfuscated when masked, identifiable when plain, in the subscription report and the main summary' {
        # A masked -Service AVDUsers run: each row's names are tokens (Get-RdaObfuscationTokenPattern).
        $Token = { 'prod_' + [guid]::NewGuid().ToString() }
        $SubToken = & $Token
        $Masked = @(foreach ($Row in $script:Counts) { $M = [ordered]@{}; foreach ($K in $Row.Keys) { $M[$K] = $Row[$K] }; $M.Name = & $Token; $M.Subscription = $SubToken; $M.ResourceGroup = & $Token; $M })
        foreach ($Case in @(@{ Rows = $Masked; Label = 'obfuscated'; Not = 'identifiable' }, @{ Rows = $script:Counts; Label = 'identifiable'; Not = 'obfuscated' }))
        {
            $Json = Join-Path $script:Work ('inv-' + $Case.Label + '.json')
            $Html = Join-Path $script:Work ('rpt-' + $Case.Label + '.html')
            Set-Content -LiteralPath $Json -Value ([string]([ordered]@{ Version = '3.2.4'; AVDUsers = $Case.Rows } | ConvertTo-Json -Depth 8)) -Encoding utf8
            & (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Summary.ps1') -JsonFile $Json -HtmlFile $Html 6>&1 | Out-Null
            $Page = Get-Content -LiteralPath $Html -Raw
            $Page | Should -Match ('<div class="privacy-banner {0}">' -f $Case.Label)
            $Page | Should -Not -Match ('<div class="privacy-banner {0}">' -f $Case.Not)
            # The subscription is the one the rows name, plain or masked, not a fallback label.
            $ExpectSub = [string]@($Case.Rows)[0].Subscription
            $ExpectSub | Should -Not -BeNullOrEmpty
            $Page | Should -Match ([regex]::Escape($ExpectSub))
            $Page | Should -Not -Match ([regex]::Escape('(unknown)'))

            $Run = Join-Path $script:Work ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            $Dir = Join-Path $Run 'ResourcesReport0123456789ad'
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            Copy-Item -LiteralPath $Json -Destination (Join-Path $Dir 'Inventory_0123456789ad.json')
            '<!DOCTYPE html><html><body>stub</body></html>' | Out-File -FilePath (Join-Path $Dir 'ResourcesReport_0123456789ad.html') -Encoding utf8
            $Out = Join-Path $Run 'main.html'
            New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
            $Main = Get-Content -LiteralPath $Out -Raw
            $Main | Should -Match ('<div class="privacy-banner {0}">' -f $Case.Label)
            $Main | Should -Not -Match ('<div class="privacy-banner {0}">' -f $Case.Not)
            $Main | Should -Match ([regex]::Escape($ExpectSub))
            $Main | Should -Not -Match ([regex]::Escape('(name unavailable - 0 resources)'))
            # The counts are still not resources.
            ([regex]::Match($Main, '<div class="n">([0-9,]+)</div><div class="l">Total resources')).Groups[1].Value | Should -Be '0'
        }
    }

    It 'a report folder with no rows after an AVD-only one does not take that subscription''s name in the main summary' {
        $Run = Join-Path $script:Work ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $First = Join-Path $Run 'ResourcesReport0123456789ad'
        $Second = Join-Path $Run 'ResourcesReport0123456789ae'
        New-Item -ItemType Directory -Path $First, $Second -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $First 'Inventory_0123456789ad.json') -Value ([string]([ordered]@{ Version = '3.2.4'; AVDUsers = $script:Counts } | ConvertTo-Json -Depth 8)) -Encoding utf8
        Set-Content -LiteralPath (Join-Path $Second 'Inventory_0123456789ae.json') -Value '{ "Version": "3.2.4" }' -Encoding utf8
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out 6>&1 | Out-Null
        $Main = Get-Content -LiteralPath $Out -Raw
        $Main | Should -Match ([regex]::Escape([string]$script:Counts[0].Subscription))
        $Main | Should -Match ([regex]::Escape('(name unavailable - 0 resources)')) -Because 'the second folder holds no row that names a subscription'
    }

    It 'the main summary of a -Service AVD run says the counts are of its collectors only, for a subscription with no host pool' {
        # A -Service AVD run of a subscription that holds a VM and no host pool: its report has the two sections,
        # both empty, and no VirtualMachines section, since that collector did not run.
        $Run = Join-Path $script:Work ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Dir = Join-Path $Run 'ResourcesReport0123456789ac'
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir 'Inventory_0123456789ac.json') -Value ([string]([ordered]@{ Version = '3.2.4'; AVD = @(); AVDUsers = @() } | ConvertTo-Json -Depth 8)) -Encoding utf8
        '<!DOCTYPE html><html><body>stub</body></html>' | Out-File -FilePath (Join-Path $Dir 'ResourcesReport_0123456789ac.html') -Encoding utf8
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Service @('AVD', 'AVDUsers') | Out-Null
        $Page = Get-Content -LiteralPath $Out -Raw

        $Page | Should -Match ([regex]::Escape('This run collected only these collectors (-Service): AVD, AVDUsers.'))
        $Page | Should -Match ([regex]::Escape('They hold none of the resource types of the collectors this run collected (AVD, AVDUsers); other resources are not in this run.'))
        $Page | Should -Match ([regex]::Escape('<div class="l">Total resources (AVD, AVDUsers only)</div>'))
        $Page | Should -Not -Match 'or none at all'
        ([regex]::Match($Page, '<div class="n">([0-9,]+)</div><div class="l">Empty')).Groups[1].Value | Should -Be '1'
    }
}
