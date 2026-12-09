# The AVD user counts query, answered by a Kusto engine on fixture rows: live, or from the engine's recorded answer
# to the exact query text.
# Run with: Invoke-Pester ./Tests/AVDUsersKql.Tests.ps1 -Output Detailed
#
# Services/Compute/AVDUsers.ps1 counts users, connections and the most sessions open at one time in its Log
# Analytics query, so the counts are only as right as the query. Here the collector runs as in AVDUsers.Tests.ps1,
# with the Azure calls mocked; its query answer is the one a Kusto engine gives for the exact query text it sent,
# on the fixture's WVDConnections rows. With RDA_KUSTO_URI set the engine answers live; without it the answer is
# the one the engine gave when it was recorded, found by the SHA-256 of that exact text, so a run without the
# engine proves the query text is the one recorded, and a changed text finds no recording and fails
# (Tests/Helpers/AVDUsersKql.ps1 says how, and how to record the answers again). The collector then writes its
# rows from that answer, and the tests check every count.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A Pester mock body does not share this file''s script scope, so the fixture state is global and removed in AfterAll.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-ins for Az and the tool''s Write-Log only need the parameter names the collector passes.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'ConsumptionWindow', Justification = 'The collector reads the run window from its caller''s scope, where ResourceInventory.ps1 sets it.')]
param()

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers/AVDUsersKql.ps1')
    # Only the stand-ins this file makes are removed in AfterAll, so a later test file in the same session
    # reads the real command, not an empty stand-in.
    $script:MadeStandIns = [System.Collections.Generic.List[string]]::new()
    if (-not (Get-Command -Name Invoke-AzRestMethod -ErrorAction SilentlyContinue)) { function global:Invoke-AzRestMethod { param($Uri, $ResourceId, $Path, $Method, $Payload) }; $script:MadeStandIns.Add('Invoke-AzRestMethod') }
    if (-not (Get-Command -Name Get-AzContext -ErrorAction SilentlyContinue)) { function global:Get-AzContext { param() }; $script:MadeStandIns.Add('Get-AzContext') }
    if (-not (Get-Command -Name Write-Log -ErrorAction SilentlyContinue)) { function global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) }; $script:MadeStandIns.Add('Write-Log') }

    $script:Recorded = Join-Path $PSScriptRoot 'Fixtures/AVDUsersKql.Recorded.json'
    $script:SubId = '00000000-1111-2222-3333-444444444444'
    $script:Subs = @([pscustomobject]@{ id = $script:SubId; Name = 'sub-vdi-prod' })
    $script:Rg = "/subscriptions/$script:SubId/resourcegroups/rg-vdi"
    $script:CustOne = 'aaaaaaaa-0000-0000-0000-000000000001'
    $script:CustTwo = 'aaaaaaaa-0000-0000-0000-000000000002'
    # The ids as Azure writes them in _ResourceId (any letter case); the query compares them in lower case.
    function script:Get-PoolId([string]$Name) { "$script:Rg/providers/microsoft.desktopvirtualization/hostpools/$Name" }
    function script:Get-LogPoolId([string]$Name) { "$script:Rg/providers/Microsoft.DesktopVirtualization/hostpools/$Name" }
    # One WVDConnections row from its cells: time, pool, session host, correlation id, state, user name.
    function script:New-LogRow([string[]]$Cells)
    {
        [pscustomobject]@{ TimeGenerated = $Cells[0]; _ResourceId = (script:Get-LogPoolId $Cells[1]); SessionHostName = $Cells[2]; CorrelationId = $Cells[3]; State = $Cells[4]; UserName = $Cells[5] }
    }

    # Host pools, their session hosts and the VMs behind them, as Resource Graph lists them.
    function script:Get-FixtureResource([string[]]$Pools, [hashtable]$HostsByPool)
    {
        foreach ($Pool in $Pools)
        {
            [pscustomobject]@{ ID = (script:Get-PoolId $Pool); NAME = $Pool; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $script:SubId; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } }
            foreach ($HostName in @($HostsByPool[$Pool]))
            {
                $Vm = "$script:Rg/providers/microsoft.compute/virtualmachines/" + $HostName.Split('.')[0]
                [pscustomobject]@{ ID = ((script:Get-PoolId $Pool) + '/sessionhosts/' + $HostName); TYPE = 'microsoft.desktopvirtualization/hostpools/sessionhosts'; properties = [pscustomobject]@{ resourceId = $Vm } }
                [pscustomobject]@{ ID = $Vm; NAME = $HostName.Split('.')[0]; TYPE = 'microsoft.compute/virtualmachines' }
            }
        }
    }

    # The answer to the query text the collector sent: the Kusto engine's at RDA_KUSTO_URI (recorded too with
    # RDA_KUSTO_RECORD=1), else the recorded one for exactly this text. Run by the mock below, which does not
    # share this file's script scope, so it reads only globals.
    $script:AnswerQuery = {
        param($Fixture, [string]$Query)
        $Text = New-AvdKqlRunText -Query $Query -Workspaces $Fixture.Workspaces
        if ($env:RDA_KUSTO_URI)
        {
            $Answer = Invoke-AvdKqlEngine -Uri $env:RDA_KUSTO_URI -Text $Text
            if ($env:RDA_KUSTO_RECORD -eq '1') { Save-AvdKqlRecordedAnswer -Path $global:AvdKqlTest.Recorded -Name $Fixture.Name -Text $Text -Answer $Answer }
            return $Answer
        }
        $Answer = Get-AvdKqlRecordedAnswer -Path $global:AvdKqlTest.Recorded -Name $Fixture.Name -Text $Text
        if ($null -eq $Answer)
        {
            # Kept, so the test fails with this line first: the collector reads a throw here as a failed query.
            $global:AvdKqlTest.Problem = 'No answer of a Kusto engine is recorded for the query text of fixture {0} (SHA-256 {1}): the query or the fixture changed. Run it on a Kusto engine and record it again (Tests/Helpers/AVDUsersKql.ps1).' -f $Fixture.Name, (Get-AvdKqlTextHash -Text $Text)
            throw $global:AvdKqlTest.Problem
        }
        return $Answer
    }

    # Runs the collector for $Fixture: every pool sends its Connection logs to every workspace of the fixture,
    # and the query answer is the Kusto engine's (or the recorded one) for the exact text the collector sent.
    function script:Invoke-FixtureCollector($Fixture)
    {
        $global:AvdKqlTest = @{ Fixture = $Fixture; Rg = $script:Rg; Recorded = $script:Recorded; Answer = $script:AnswerQuery; Queries = [System.Collections.Generic.List[string]]::new(); Problem = $null }
        $global:AvdKqlLog = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log { $global:AvdKqlLog.Add([string]$Message) }
        Mock Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ AzureOperationalInsightsEndpoint = 'https://api.loganalytics.io/v1'; AzureOperationalInsightsEndpointResourceId = 'https://api.loganalytics.io' } } }
        Mock Invoke-AzRestMethod {
            $Target = if ($Uri) { [string]$Uri } else { [string]$Path }
            $Test = $global:AvdKqlTest
            $Json = { param($Body) [pscustomobject]@{ StatusCode = 200; Content = ($Body | ConvertTo-Json -Depth 10 -Compress) } }
            if ($Target -match '/providers/microsoft\.insights/diagnosticSettings')
            {
                return (& $Json @{ value = @(@($Test.Fixture.Workspaces.Keys) | ForEach-Object { @{ name = "to-$_"; properties = @{ workspaceId = ('{0}/providers/microsoft.operationalinsights/workspaces/law-{1}' -f $Test.Rg, $_); logs = @(@{ category = 'Connection'; enabled = $true }) } } }) })
            }
            if ($Target -match '/workspaces/law-([0-9a-f-]+)\?api-version') { return (& $Json @{ properties = @{ customerId = $Matches[1]; retentionInDays = $(if ($Test.Fixture.Retention) { $Test.Fixture.Retention } else { 730 }) } }) }
            if ($Method -eq 'POST' -and $Target -match '/v1/workspaces/[0-9a-f-]+/query$')
            {
                $Query = [string]($Payload | ConvertFrom-Json).query
                $Test.Queries.Add($Query)
                $Answer = & $Test.Answer $Test.Fixture $Query
                return (& $Json @{ tables = @(@{ name = 'PrimaryResult'; columns = @($Answer.Columns | ForEach-Object { @{ name = $_; type = 'string' } }); rows = @($Answer.Rows) }) })
            }
            throw ('no stand-in for {0} {1}' -f $Method, $Target)
        }
        Mock Start-Sleep { }
        # The run window the collector reads from its caller's scope, as ResourceInventory.ps1 sets it.
        $ConsumptionWindow = [pscustomobject]@{ Start = [datetime]::new(2025, 10, 1); End = [datetime]::new(2025, 10, 31) }
        @(& (Join-Path (Split-Path $PSScriptRoot -Parent) 'Services/Compute/AVDUsers.ps1') -Sub $script:Subs -Resources @(script:Get-FixtureResource $Fixture.Pools $Fixture.Hosts) -Task 'Processing' -ResourceIdDictionary $null)
    }

    # The written counts as 'Level|pool|host|MonthlyUsers|PeakConcurrentSessions|ConnectionCount', sorted.
    function script:Get-CountLine($Rows)
    {
        @($Rows | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}' -f $_.Level, $_.Name, $(if ($_.Hostname) { $_.Hostname } else { '' }), $_.MonthlyUsers, $_.PeakConcurrentSessions, $_.ConnectionCount } | Sort-Object -Culture ([System.Globalization.CultureInfo]::InvariantCulture))
    }

    # The worked fixture, window 2025-10-01 to 2025-10-31 (end day not included), two workspaces.
    #   pool-a, host h1: c1 (Alice, 2 Oct 09:00-12:00, also in the second workspace), c3 (bob, 10:30, no Completed row:
    #     open to the window end), c5 (alice again, 5 Oct 08:00-09:00), c7 (frank, 20 Sep, closed before the window).
    #   pool-a, host h2: c2 (ALICE, 2 Oct 10:00-11:00), c4 (carol, 30 Sep 23:50 to 1 Oct 01:00: open at the window
    #     start), c6 (dan, a connection that never connected: Started and Completed only).
    #   pool-b, host hb1: d1 (dave, 3 Oct 09:00-10:00) and d2 (erin, 09:30-10:30), in the second workspace only.
    #   pool-c, host hc1: e1 (a Connected row with no user name, 4 Oct 09:00-10:00).
    #   pool-z: a pool the run does not hold.
    # Worked by hand: pool-a has 2 users (alice in two letter cases, bob; carol connected before the window), 4
    # connections (c1, c2, c3, c5), and 3 sessions open at once (2 Oct 10:30-11:00: c1, c2, c3); h1 2 users, 2 at
    # once (c1 and c3), 3 connections; h2 1 user, 1 at once, 1 connection. pool-b 2 users, 2 at once (09:30-10:00), 2
    # connections. pool-c 0 users, 1 at once, 1 connection.
    $script:Worked = @{
        Name       = 'worked'
        Pools      = @('pool-a', 'pool-b', 'pool-c')
        Hosts      = @{ 'pool-a' = @('h1.corp.example', 'h2.corp.example'); 'pool-b' = @('hb1.corp.example'); 'pool-c' = @('hc1.corp.example') }
        Workspaces = [ordered]@{
            $script:CustOne = @(
                script:New-LogRow @('2025-10-02T08:59:00Z', 'pool-a', '', 'c1', 'Started', 'Alice@contoso.example')
                script:New-LogRow @('2025-10-02T09:00:00Z', 'pool-a', 'H1.corp.example', 'c1', 'Connected', 'Alice@contoso.example')
                script:New-LogRow @('2025-10-02T12:00:00Z', 'pool-a', 'H1.corp.example', 'c1', 'Completed', 'Alice@contoso.example')
                script:New-LogRow @('2025-10-02T10:00:00Z', 'pool-a', 'h2.corp.example', 'c2', 'Connected', 'ALICE@contoso.example')
                script:New-LogRow @('2025-10-02T11:00:00Z', 'pool-a', 'h2.corp.example', 'c2', 'Completed', 'ALICE@contoso.example')
                script:New-LogRow @('2025-10-02T10:30:00Z', 'pool-a', 'h1.corp.example', 'c3', 'Connected', 'bob@contoso.example')
                script:New-LogRow @('2025-09-30T23:50:00Z', 'pool-a', 'h2.corp.example', 'c4', 'Connected', 'carol@contoso.example')
                script:New-LogRow @('2025-10-01T01:00:00Z', 'pool-a', 'h2.corp.example', 'c4', 'Completed', 'carol@contoso.example')
                script:New-LogRow @('2025-10-05T08:00:00Z', 'pool-a', 'h1.corp.example', 'c5', 'Connected', 'alice@contoso.example')
                script:New-LogRow @('2025-10-05T09:00:00Z', 'pool-a', 'h1.corp.example', 'c5', 'Completed', 'alice@contoso.example')
                script:New-LogRow @('2025-10-06T10:00:00Z', 'pool-a', '', 'c6', 'Started', 'dan@contoso.example')
                script:New-LogRow @('2025-10-06T10:01:00Z', 'pool-a', '', 'c6', 'Completed', 'dan@contoso.example')
                script:New-LogRow @('2025-09-20T10:00:00Z', 'pool-a', 'h1.corp.example', 'c7', 'Connected', 'frank@contoso.example')
                script:New-LogRow @('2025-09-20T11:00:00Z', 'pool-a', 'h1.corp.example', 'c7', 'Completed', 'frank@contoso.example')
                script:New-LogRow @('2025-10-04T09:00:00Z', 'pool-c', 'hc1.corp.example', 'e1', 'Connected', '')
                script:New-LogRow @('2025-10-04T10:00:00Z', 'pool-c', 'hc1.corp.example', 'e1', 'Completed', '')
                script:New-LogRow @('2025-10-03T09:00:00Z', 'pool-z', 'hz.corp.example', 'z1', 'Connected', 'zed@contoso.example')
            )
            $script:CustTwo = @(
                script:New-LogRow @('2025-10-02T09:00:00Z', 'pool-a', 'H1.corp.example', 'c1', 'Connected', 'Alice@contoso.example')
                script:New-LogRow @('2025-10-02T12:00:00Z', 'pool-a', 'H1.corp.example', 'c1', 'Completed', 'Alice@contoso.example')
                script:New-LogRow @('2025-10-03T09:00:00Z', 'pool-b', 'hb1.corp.example', 'd1', 'Connected', 'dave@contoso.example')
                script:New-LogRow @('2025-10-03T10:00:00Z', 'pool-b', 'hb1.corp.example', 'd1', 'Completed', 'dave@contoso.example')
                script:New-LogRow @('2025-10-03T09:30:00Z', 'pool-b', 'hb1.corp.example', 'd2', 'Connected', 'erin@contoso.example')
                script:New-LogRow @('2025-10-03T10:30:00Z', 'pool-b', 'hb1.corp.example', 'd2', 'Completed', 'erin@contoso.example')
            )
        }
    }

    # One session that connected 31 days before the window start (more than the window's own 30 days) and ended
    # in the window: open at the window start. The query reads back as far as the workspace keeps logs.
    $script:LongOpen = @{
        Name       = 'open-at-window-start-from-31-days-before'
        Pools      = @('pool-a')
        Hosts      = @{ 'pool-a' = @('h2.corp.example') }
        Retention  = 730
        Workspaces = [ordered]@{
            $script:CustOne = @(
                script:New-LogRow @('2025-08-31T10:00:00Z', 'pool-a', 'h2.corp.example', 'c9', 'Connected', 'carol@contoso.example')
                script:New-LogRow @('2025-10-01T01:00:00Z', 'pool-a', 'h2.corp.example', 'c9', 'Completed', 'carol@contoso.example')
            )
        }
    }
    # The same rows in a workspace that keeps 30 days of logs: the Connected row is older than the query reads
    # (it would be gone), so the session is not seen, and the run log says the counts can be low.
    $script:LongOpenShortRetention = @{
        Name       = 'open-at-window-start-past-the-retention'
        Pools      = $script:LongOpen.Pools
        Hosts      = $script:LongOpen.Hosts
        Retention  = 30
        Workspaces = $script:LongOpen.Workspaces
    }

    # Two sessions carried into the window (open at its start) and two that ended before it, on another host: before
    # the window start 3 are open at once (25 Sep 11:00-12:00: c10, c11, c12), in it only the 2 carried ones (c10 and
    # c13, from the window start to 1 Oct 01:00). Worked by hand: pool-a 2 at once, h2 2 at once, and h3 no row (its
    # sessions are not open in the window); no user and no connection of the window.
    $script:Carried = @{
        Name       = 'carried-and-ended-before-the-window'
        Pools      = @('pool-a')
        Hosts      = @{ 'pool-a' = @('h2.corp.example', 'h3.corp.example') }
        Workspaces = [ordered]@{
            $script:CustOne = @(
                script:New-LogRow @('2025-09-25T09:00:00Z', 'pool-a', 'h2.corp.example', 'c10', 'Connected', 'carol@contoso.example')
                script:New-LogRow @('2025-10-01T01:00:00Z', 'pool-a', 'h2.corp.example', 'c10', 'Completed', 'carol@contoso.example')
                script:New-LogRow @('2025-09-25T10:00:00Z', 'pool-a', 'h3.corp.example', 'c11', 'Connected', 'dave@contoso.example')
                script:New-LogRow @('2025-09-25T12:00:00Z', 'pool-a', 'h3.corp.example', 'c11', 'Completed', 'dave@contoso.example')
                script:New-LogRow @('2025-09-25T11:00:00Z', 'pool-a', 'h3.corp.example', 'c12', 'Connected', 'erin@contoso.example')
                script:New-LogRow @('2025-09-25T13:00:00Z', 'pool-a', 'h3.corp.example', 'c12', 'Completed', 'erin@contoso.example')
                script:New-LogRow @('2025-09-28T08:00:00Z', 'pool-a', 'h2.corp.example', 'c13', 'Connected', 'frank@contoso.example')
                script:New-LogRow @('2025-10-02T00:00:00Z', 'pool-a', 'h2.corp.example', 'c13', 'Completed', 'frank@contoso.example')
            )
        }
    }

    # One session that connected before the window start and ended in the window: open at the window start.
    $script:Boundary = @{
        Name       = 'open-at-window-start'
        Pools      = @('pool-a')
        Hosts      = @{ 'pool-a' = @('h2.corp.example') }
        Workspaces = [ordered]@{
            $script:CustOne = @(
                script:New-LogRow @('2025-09-30T23:50:00Z', 'pool-a', 'h2.corp.example', 'c4', 'Connected', 'carol@contoso.example')
                script:New-LogRow @('2025-10-01T01:00:00Z', 'pool-a', 'h2.corp.example', 'c4', 'Completed', 'carol@contoso.example')
            )
        }
    }
}

AfterAll {
    Remove-Variable -Name AvdKqlTest, AvdKqlLog -Scope Global -ErrorAction SilentlyContinue
    foreach ($Name in $script:MadeStandIns) { Remove-Item -LiteralPath "Function:\$Name" -ErrorAction SilentlyContinue }
    foreach ($Name in 'ConvertTo-AvdKqlDatatable', 'New-AvdKqlRunText', 'Get-AvdKqlTextHash', 'Invoke-AvdKqlEngine', 'Get-AvdKqlRecordedAnswer', 'Save-AvdKqlRecordedAnswer') { Remove-Item -LiteralPath ('Function:\' + $Name) -ErrorAction SilentlyContinue }
}

Describe 'The AVD user counts query, answered by a Kusto engine live or from its recording' {

    It 'counts every pool and session host of the worked fixture as worked by hand' {
        $Rows = @(script:Invoke-FixtureCollector $script:Worked)
        $global:AvdKqlTest.Problem | Should -BeNullOrEmpty

        $global:AvdKqlTest.Queries.Count | Should -Be 1 -Because 'the three pools send to the same two workspaces'
        # The fixture workspaces keep 730 days, so from 2027-10-01 on the run also says the oldest days of this
        # 2025 window can be gone; that line depends on the day the test runs, so it is left out here.
        @($global:AvdKqlLog | Where-Object { $_ -notlike '*day(s) of logs by default, and the window starts*' }) | Should -BeNullOrEmpty
        script:Get-CountLine $Rows | Should -Be @(
            'HostPool|pool-a||2|3|4'
            'HostPool|pool-b||2|2|2'
            'HostPool|pool-c||0|1|1'
            'SessionHost|pool-a|h1|2|2|3'
            'SessionHost|pool-a|h2|1|1|1'
            'SessionHost|pool-b|hb1|2|2|2'
            'SessionHost|pool-c|hc1|0|1|1'
        )
    }

    It 'counts a session that is open at the window start, from the window start' {
        $Rows = @(script:Invoke-FixtureCollector $script:Boundary)
        $global:AvdKqlTest.Problem | Should -BeNullOrEmpty

        # Connected 30 Sep 23:50, before the window; Completed 1 Oct 01:00, in it. Carol connected before the
        # window, so she is no user and no connection of it, but her session is open in it.
        script:Get-CountLine $Rows | Should -Be @(
            'HostPool|pool-a||0|1|0'
            'SessionHost|pool-a|h2|0|1|0'
        )
    }

    It 'counts only the sessions open in the window toward the peak, not more that were open at once before it' {
        $Rows = @(script:Invoke-FixtureCollector $script:Carried)
        $global:AvdKqlTest.Problem | Should -BeNullOrEmpty

        script:Get-CountLine $Rows | Should -Be @(
            'HostPool|pool-a||0|2|0'
            'SessionHost|pool-a|h2|0|2|0'
        )
    }

    It 'counts a session open at the window start that connected 31 days before it, as far back as the workspace keeps logs' {
        $Rows = @(script:Invoke-FixtureCollector $script:LongOpen)
        $global:AvdKqlTest.Problem | Should -BeNullOrEmpty
        ([string]$global:AvdKqlTest.Queries[0]).Contains('let LookbackStart = datetime(2023-10-02T00:00:00Z);', [System.StringComparison]::Ordinal) | Should -BeTrue
        script:Get-CountLine $Rows | Should -Be @(
            'HostPool|pool-a||0|1|0'
            'SessionHost|pool-a|h2|0|1|0'
        )
    }

    It 'reads no further back than a 30-day workspace keeps logs, and says the counts can be low' {
        $Rows = @(script:Invoke-FixtureCollector $script:LongOpenShortRetention)
        $global:AvdKqlTest.Problem | Should -BeNullOrEmpty
        ([string]$global:AvdKqlTest.Queries[0]).Contains('let LookbackStart = datetime(2025-09-01T00:00:00Z);', [System.StringComparison]::Ordinal) | Should -BeTrue
        script:Get-CountLine $Rows | Should -Be @('HostPool|pool-a||0|0|0')
        @($global:AvdKqlLog | Where-Object { $_ -like 'AVD user counts: host pool pool-a: its Log Analytics workspace keeps 30 day(s) of logs by default, and the window starts 2025-10-01T00:00:00Z, so the oldest days can be gone and its counts can be low.' }).Count | Should -Be 1
    }
}
