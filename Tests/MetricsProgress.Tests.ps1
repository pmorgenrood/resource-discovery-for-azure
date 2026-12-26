# A run stopped while it collected the metrics of a subscription, and the run
# that continues it.
#
#   - The run that continues writes the same metric records as a run that was
#     never stopped: none twice, none missing, one time window for all of them.
#   - It asks Azure Monitor only for what the stopped run had not saved.
#   - The time limit of a run (-TimeLimitMinutes) can end a subscription between
#     two batches of its metrics: named under Not Collected, with no failed run
#     counted. Each such run saves a batch at least, so the printed command, run
#     again and again, comes to the end.
#
# Every run is Run-AllSubscriptions.ps1 with the real ResourceInventory.ps1 and
# Extension/Metrics.ps1, as its own pwsh process, against stand-in Azure
# (Helpers/WrapperProcessHarness.ps1). The stand-in Get-AzMetric writes one file
# for each request, and kills its own process at the request a test names, as
# when the machine or the session ends. The inventory root is under the case's
# home, which holds on Linux and macOS only, so these tests skip Windows.
#
# Run with: Invoke-Pester ./Tests/MetricsProgress.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('MetricsProgressTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    $script:SubA = 'aaaaaaaa-0000-4000-8000-000000000001'
    $script:SubB = 'bbbbbbbb-0000-4000-8000-000000000002'

    # The harness's tool, with the real inner script and collectors.
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    $script:ToolRoot = Split-Path $script:Tool.Wrapper -Parent
    # In this copy the time limit counts seconds, so a limit of 1 is over before
    # the first batch of metrics is answered.
    Set-Content -LiteralPath $script:Tool.Wrapper -Value (Get-Content -LiteralPath $script:Tool.Wrapper -Raw).Replace('.AddMinutes($TimeLimitMinutes)', '.AddSeconds($TimeLimitMinutes)') -Encoding utf8 -NoNewline
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Destination $script:ToolRoot -Force
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Services') -Destination $script:ToolRoot -Recurse -Force

    # Stand-in Azure on top of the harness's: the disks of a subscription in
    # Resource Graph, and their metrics.
    $AccountsFile = Join-Path $script:Tool.Modules 'Az.Accounts/99.0.0/Az.Accounts.psm1'
    Add-Content -LiteralPath $AccountsFile -Encoding utf8 -Value @'
$script:HarnessRest = ${function:Invoke-AzRestMethod}
$script:SwitchedTo = $null
function Get-AzContext { [CmdletBinding()] param() $Now = Get-RdaStandInContext; if ($script:SwitchedTo) { $Now.Subscription = [pscustomobject]@{ Id = $script:SwitchedTo } }; $Now }
function Set-AzContext { [CmdletBinding()] param($Subscription, $Tenant, $Context, $Scope) if ($Subscription) { $script:SwitchedTo = [string]$Subscription }; Get-AzContext }
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Payload)
    if ($Method -eq 'POST' -and $Path -like '/providers/Microsoft.ResourceGraph/resources*')
    {
        $Asked = $Payload | ConvertFrom-Json
        $Query = [string]$Asked.query
        if ($Query -notmatch 'ResourceCount = count' -and $Query -notmatch 'make_list')
        {
            $Scenario = Get-RdaStandInScenario
            $IsPull = $Query -match '^resources \| where isnotempty\(id\)' -and $Query -notmatch ' in~ '
            $Rows = @(if ($IsPull) { foreach ($Sub in @($Asked.subscriptions)) { for ($N = 1; $N -le [int]$Scenario.Disks; $N++) {
                            $Name = 'disk-{0:D3}' -f $N
                            @{ id = "/subscriptions/$Sub/resourceGroups/rg-data/providers/Microsoft.Compute/disks/$Name"; name = $Name; type = 'microsoft.compute/disks'; location = 'eastus'; subscriptionId = $Sub; resourceGroup = 'rg-data'
                                managedBy = "/subscriptions/$Sub/resourceGroups/rg-data/providers/Microsoft.Compute/virtualMachines/vm-data"; sku = @{ name = 'Premium_LRS' }; properties = @{ diskSizeGB = 32; diskState = 'Attached'; timeCreated = '2024-03-15T09:41:27Z' } } } } })
            $Body = if ($Query -match 'summarize count\(\)$') { @{ data = @(@{ count_ = $Rows.Count }); count = 1 } } elseif ($Query -match 'summarize') { @{ data = @(); count = 0 } } else { @{ data = $Rows; count = $Rows.Count } }
            return [pscustomobject]@{ StatusCode = 200; Content = (ConvertTo-Json -InputObject $Body -Depth 8 -Compress); Headers = @{} }
        }
    }
    & $script:HarnessRest -Method $Method -Path $Path -Payload $Payload
}
'@
    Set-Content -LiteralPath (Join-Path $script:Tool.Modules 'Az.Monitor/99.0.0/Az.Monitor.psm1') -Encoding utf8 -Value @'
# One file per request: requests run at the same time. The values depend on the
# resource, the metric and the hour only, so two runs get the same ones.
function Get-AzMetric
{
    [CmdletBinding()]
    param([string]$ResourceId, [string[]]$MetricName, [datetime]$StartTime, [datetime]$EndTime, [timespan]$TimeGrain, [string]$AggregationType, $DefaultProfile)
    $Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
    $Calls = Join-Path $env:RDA_STANDIN_HOME 'metric-calls'
    $Number = [System.IO.Directory]::GetFiles($Calls).Count + 1
    if ([int]$Scenario.KillAtRequest -gt 0 -and $Number -ge [int]$Scenario.KillAtRequest) { Stop-Process -Id $PID -Force }
    # What a terminal sends for Ctrl+C; the requests after it wait, as slow ones do.
    if ([int]$Scenario.InterruptAtRequest -gt 0 -and $Number -ge [int]$Scenario.InterruptAtRequest) { & kill -INT $PID; Start-Sleep -Seconds 20 }
    $Row = [ordered]@{ ResourceId = $ResourceId.ToLowerInvariant(); MetricName = @($MetricName); Start = $StartTime.ToUniversalTime().ToString('o'); End = $EndTime.ToUniversalTime().ToString('o') }
    [System.IO.File]::WriteAllText((Join-Path $Calls ([guid]::NewGuid().ToString('N') + '.json')), (ConvertTo-Json -InputObject $Row -Compress))
    foreach ($Name in @($MetricName))
    {
        if (@($Scenario.RefusedDisks) -contains ($ResourceId -split '/')[-1]) { throw "Operation returned an invalid status code 'Forbidden'" }
        $Seed = 0
        foreach ($Char in ($ResourceId.ToLowerInvariant() + $Name).ToCharArray()) { $Seed = ($Seed * 31 + [int]$Char) % 100003 }
        $Data = [System.Collections.Generic.List[object]]::new()
        for ($P = 0; $P -lt 24; $P++) { $V = [double](($Seed + $P * 37) % 1009) / 7; $Data.Add([pscustomobject]@{ TimeStamp = $StartTime.AddHours($P); Average = $V; Minimum = $V; Maximum = $V; Total = $V; Count = [double]$P }) }
        [pscustomobject]@{ Id = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name; Name = [pscustomobject]@{ Value = $Name; LocalizedValue = $Name }; Data = $Data }
    }
}
'@
    Set-Content -LiteralPath (Join-Path $script:Tool.Modules 'Az.Billing/99.0.0/Az.Billing.psm1') -Encoding utf8 -Value @'
function Get-UsageAggregates
{
    [CmdletBinding()] param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, [switch]$ShowDetails, $ContinuationToken)
    if ((Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).KillInUsage) { Stop-Process -Id $PID -Force }
    [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }
}
'@

    # Two more moments to end the process at: with a part written and not yet
    # renamed, and with the report zip written and the state not yet saved.
    if (Test-Path -LiteralPath (Join-Path $script:ToolRoot 'Functions/MetricsProgress.Functions.ps1'))
    {
        Add-Content -LiteralPath (Join-Path $script:ToolRoot 'Functions/MetricsProgress.Functions.ps1') -Encoding utf8 -Value @'
Set-Item -LiteralPath function:Write-RealPart -Value ${function:Write-RdaMetricsProgressFile}
function Write-RdaMetricsProgressFile
{
    param($Progress, [string]$Kind, [int]$Count, [System.Collections.IDictionary]$Data)
    if ($Kind -eq 'part' -and (Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).KillInWrite) { [System.IO.File]::WriteAllText((Join-Path $Progress.SubFolder ('write-{0}.tmp' -f [guid]::NewGuid().ToString('N'))), 'half a part'); Stop-Process -Id $PID -Force }
    if ($Kind -eq 'part' -and (Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).NoRoom) { throw [System.IO.IOException]::new('No space left on device') }
    Write-RealPart @PSBoundParameters
}
'@
    }
    Add-Content -LiteralPath (Join-Path $script:ToolRoot 'Functions/RunAllSubscriptions.Functions.ps1') -Encoding utf8 -Value @'
Set-Item -LiteralPath function:New-RealReportRecord -Value ${function:New-CompletedReportRecord}
function New-CompletedReportRecord
{
    param([string]$InventoryRoot, [string]$Id, [string]$Name, [string]$ZipPath, [bool]$Obfuscated, [bool]$NoMetrics)
    if ((Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).KillAfterZip) { Stop-Process -Id $PID -Force }
    New-RealReportRecord @PSBoundParameters
}
'@

    function script:New-Case
    {
        $script:CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        $script:Root = Join-Path $script:CaseHome 'InventoryReports'
        New-Item -ItemType Directory -Path (Join-Path $script:CaseHome 'metric-calls') -Force | Out-Null
        $script:Scenario = Join-Path $script:CaseHome 'scenario.json'
    }

    # One run: 130 disks, so 520 metric definitions in 130 requests; the metrics
    # step works them off in batches of 63, 63 and 4 requests.
    function script:Invoke-Run
    {
        param([int]$KillAtRequest = 0, [int]$InterruptAtRequest = 0, [switch]$KillInUsage, [switch]$KillInWrite, [switch]$KillAfterZip, [string[]]$RefusedDisks = @(), [string[]]$Arguments = @(), [switch]$Twins, [switch]$NoRoom, [int]$Streams = 1)
        [pscustomobject]@{
            Tenant        = $script:Tenant
            Subscriptions = @(if ($Twins) { [pscustomobject]@{ Id = $script:SubA; Name = 'Twin' }; [pscustomobject]@{ Id = $script:SubB; Name = 'Twin' } } else { [pscustomobject]@{ Id = $script:SubA; Name = 'Sub A' } })
            Disks         = 130
            KillAtRequest = $KillAtRequest
            InterruptAtRequest = $InterruptAtRequest
            KillInUsage   = [bool]$KillInUsage
            KillInWrite   = [bool]$KillInWrite
            KillAfterZip  = [bool]$KillAfterZip
            NoRoom        = [bool]$NoRoom
            RefusedDisks  = $RefusedDisks
            MarketplaceRefusedIds = @()
        } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:Scenario -Encoding utf8
        $Calls = Join-Path $script:CaseHome 'metric-calls'
        Get-ChildItem -LiteralPath $Calls -File | Remove-Item -Force
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $script:CaseHome -Scenario $script:Scenario -Tenant $script:Tenant -Streams $(if ($Twins) { 2 } else { $Streams }) -TimeoutSeconds 240 -ExtraArguments $Arguments -TakesInterrupt:($InterruptAtRequest -gt 0)
        $Run | Add-Member -NotePropertyName Calls -NotePropertyValue @(Get-ChildItem -LiteralPath $Calls -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json })
        # Why a check of this run failed: the end of what it printed.
        $Run | Add-Member -NotePropertyName Tail -NotePropertyValue ((@($Run.Text) | Select-Object -Last 25) -join "`n")
        return $Run
    }

    # A killed run leaves its lock; the next run names the file to remove.
    function script:Remove-DeadLock { Get-ChildItem -LiteralPath $script:Root -File -Force -Filter '.run-lock-*.json' | Remove-Item -Force }

    # The metric records in the newest report zip of the case, or in the one
    # -Before it.
    function script:Get-ReportRecord
    {
        param([int]$Before = 0)
        $Zip = @(Get-ChildItem -LiteralPath $script:Root -Recurse -File -Filter 'ResourcesReport*.zip' | Sort-Object LastWriteTime -Descending)[$Before]
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip.FullName)
        try
        {
            $Lines = foreach ($Entry in @($Archive.Entries | Where-Object { $_.Name -like 'Metrics_*.json' }))
            {
                $Reader = [System.IO.StreamReader]::new($Entry.Open())
                try { $Records = ($Reader.ReadToEnd() | ConvertFrom-Json).Metrics } finally { $Reader.Dispose() }
                foreach ($Record in $Records) { ConvertTo-Json -Compress -Depth 4 -InputObject ([ordered]@{ Id = ([string]$Record.ID).ToLowerInvariant(); Metric = $Record.Metric; Aggregate = $Record.MetricAggregate; Grain = $Record.MetricTimeGrain; Measure = $Record.MetricMeasure; Name = $Record.Name; Percentile = $Record.MetricPercentile; Value = $Record.MetricValue; Count = $Record.MetricCount; Total = $Record.MetricTotalCount; Series = $Record.MetricSeries; Error = $Record.MetricError }) }
            }
        }
        finally { $Archive.Dispose() }
        return @($Lines | Sort-Object)
    }

    function script:Get-KeptFolder { @(Get-ChildItem -LiteralPath $script:Root -Directory -Force -Filter '.metrics-progress-*') }

    if (-not $IsWindows)
    {
        # The run that was never stopped.
        script:New-Case
        $script:Whole = script:Invoke-Run
        $script:WholeRecords = @(if ($script:Whole.ExitCode -eq 0) { script:Get-ReportRecord })
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A run stopped while it collected the metrics of a subscription' -Skip:$IsWindows {
    BeforeEach { script:New-Case }

    It 'the run that is never stopped sends one request for each disk and writes four records for it' {
        $script:Whole.ExitCode | Should -Be 0 -Because $script:Whole.Tail
        $script:Whole.Calls.Count | Should -Be 130
        $script:WholeRecords.Count | Should -Be 520
        @($script:WholeRecords | Select-Object -Unique).Count | Should -Be 520
    }

    It 'killed <When>: the next run writes the same records and asks only for what was not saved' -TestCases @(
        @{ When = 'at the first request, before anything is saved'; Stop = @{ KillAtRequest = 1 }; Saved = 0 },
        @{ When = 'in the second batch, with the first one saved'; Stop = @{ KillAtRequest = 80 }; Saved = 63 },
        @{ When = 'in the last batch, with two saved'; Stop = @{ KillAtRequest = 128 }; Saved = 126 },
        @{ When = 'with a part written and not renamed'; Stop = @{ KillInWrite = $true }; Saved = 0 },
        @{ When = 'after the metrics, while the usage is read'; Stop = @{ KillInUsage = $true }; Saved = 130 },
        @{ When = 'after the report zip, before the state says so'; Stop = @{ KillAfterZip = $true }; Saved = 130 }
    ) {
        param($When, $Stop, $Saved)
        $First = script:Invoke-Run @Stop
        $First.ExitCode | Should -Not -Be 0 -Because ('the run is killed {0}: {1}' -f $When, $First.Tail)
        script:Remove-DeadLock
        $Next = script:Invoke-Run
        $Next.ExitCode | Should -Be 0 -Because $Next.Tail
        $Records = @(script:Get-ReportRecord)
        $Records.Count | Should -Be 520 -Because 'no record is written twice and none is missing'
        ($Records -join "`n") | Should -BeExactly ($script:WholeRecords -join "`n") -Because 'the records are those of a run that was never stopped'
        $Next.Calls.Count | Should -Be (130 - $Saved) -Because 'only what the stopped run had not saved is asked for'
        @(@($First.Calls) + @($Next.Calls) | ForEach-Object { '{0} {1}' -f $_.Start, $_.End } | Select-Object -Unique).Count | Should -Be 1 -Because 'one subscription has one time window'
        script:Get-KeptFolder | Should -BeNullOrEmpty -Because 'a clean end removes what was kept'
        $Line = 'Metrics: {0} of 130 resources were already read by an earlier run{1}. All of them cover ' -f $Saved, $(if ($Saved -lt 130) { '; this run asks Azure for the rest' })
        @($Next.Text | Where-Object { $_.Contains($Line) }).Count | Should -Be 1 -Because $Line
    }

    It 'killed twice: the third run asks only for what neither had saved' {
        $null = script:Invoke-Run -KillAtRequest 80
        script:Remove-DeadLock
        $null = script:Invoke-Run -KillAtRequest 65
        script:Remove-DeadLock
        $Next = script:Invoke-Run
        $Next.ExitCode | Should -Be 0 -Because $Next.Tail
        $Next.Calls.Count | Should -Be 4
        ($(script:Get-ReportRecord) -join "`n") | Should -BeExactly ($script:WholeRecords -join "`n")
    }

    It 'stopped with Ctrl+C: what was answered since the last save is saved too' {
        $Skip = Get-RdaInterruptSkip
        if ($Skip) { Set-ItResult -Skipped -Because $Skip; return }
        $First = script:Invoke-Run -InterruptAtRequest 105
        $First.ExitCode | Should -Not -Be 0 -Because $First.Tail
        script:Remove-DeadLock
        $Next = script:Invoke-Run
        $Next.ExitCode | Should -Be 0 -Because $Next.Tail
        $Next.Calls.Count | Should -BeLessThan 60 -Because 'the last batch had 63 saved, and more than 80 requests were answered'
        ($(script:Get-ReportRecord) -join "`n") | Should -BeExactly ($script:WholeRecords -join "`n")
    }

    It 'started over with -Fresh: everything is asked again, and what the stopped run kept is gone' {
        $null = script:Invoke-Run -KillAtRequest 80
        (script:Get-KeptFolder).Count | Should -Be 1
        script:Remove-DeadLock
        $Next = script:Invoke-Run -Arguments '-Fresh'
        $Next.ExitCode | Should -Be 0 -Because $Next.Tail
        $Next.Calls.Count | Should -Be 130
        script:Get-KeptFolder | Should -BeNullOrEmpty
    }

    It 'masked: the same values under the tokens of the run that wrote them, and the time window is said' {
        $null = script:Invoke-Run -KillAtRequest 80 -Arguments '-Obfuscate'
        script:Remove-DeadLock
        $Next = script:Invoke-Run -Arguments '-Obfuscate'
        $Next.ExitCode | Should -Be 0 -Because $Next.Tail
        $Next.Calls.Count | Should -Be 67
        $Bare = { param($Lines) (@($Lines | ForEach-Object { $R = $_ | ConvertFrom-Json; $R.Id = ''; $R.Name = ''; $R | ConvertTo-Json -Compress -Depth 4 } | Sort-Object) -join "`n") }
        $Records = @(script:Get-ReportRecord)
        (& $Bare $Records) | Should -BeExactly (& $Bare $script:WholeRecords)
        @($Records | ForEach-Object { ($_ | ConvertFrom-Json).Id } | Select-Object -Unique).Count | Should -Be 130
        ($Records -join '') | Should -Not -Match 'disk-\d|rg-data'
        @($Next.Text | Where-Object { $_ -match 'Metrics: 63 of 130 resources were already read by an earlier run' }).Count | Should -Be 1
    }

    It 'with 2 streams and two subscriptions of one name: each goes on with what it had' {
        $First = script:Invoke-Run -Twins -KillAtRequest 200
        $First.ExitCode | Should -Not -Be 0
        # What is left: of a subscription that was not completed, the requests its parts do not name.
        $Left = 0
        foreach ($Sub in @(Get-ChildItem -LiteralPath (script:Get-KeptFolder)[0].FullName -Directory)) { $Left += 130 - (@(Get-ChildItem -LiteralPath $Sub.FullName -Filter 'part-*' | ForEach-Object { [int]($_.Name -split '-')[1] }) | Measure-Object -Sum).Sum }
        script:Remove-DeadLock
        $Next = script:Invoke-Run -Twins
        $Next.ExitCode | Should -Be 0 -Because $Next.Tail
        $Asked = @($Next.Calls | ForEach-Object { ($_.ResourceId -split '/')[2] } | Select-Object -Unique)
        $Next.Calls.Count | Should -Be $Left
        $Left | Should -BeLessOrEqual 134 -Because 'each stream had saved its first batch at least'
        foreach ($Sub in $Asked)
        {
            @(@($First.Calls) + @($Next.Calls) | Where-Object { $_.ResourceId -like "/subscriptions/$Sub/*" } | ForEach-Object { '{0} {1}' -f $_.Start, $_.End } | Select-Object -Unique).Count | Should -Be 1
        }
        # The newest report of each subscription: together every record once.
        $Of = @{}
        foreach ($Before in 0..(@(Get-ChildItem -LiteralPath $script:Root -Recurse -File -Filter 'ResourcesReport*.zip').Count - 1))
        {
            $Records = @(script:Get-ReportRecord -Before $Before)
            $Sub = ((($Records[0] | ConvertFrom-Json).Id) -split '/')[2]
            if (-not $Of.ContainsKey($Sub)) { $Of[$Sub] = $Records }
        }
        $Of.Count | Should -Be 2
        ($Of[$script:SubA] -join "`n") | Should -BeExactly ($script:WholeRecords -join "`n")
        @($Of[$script:SubB] | Select-Object -Unique).Count | Should -Be 520
        script:Get-KeptFolder | Should -BeNullOrEmpty
    }
}

Describe 'A run whose time limit is over while it collects the metrics of a subscription' -Skip:$IsWindows {
    BeforeAll {
        # The arguments of the command the run printed under 'Run this command to go on:'.
        function script:Get-PrintedArgument($Run)
        {
            $At = [array]::IndexOf([string[]]$Run.Text, 'Run this command to go on:')
            if ($At -lt 0) { return }
            @(($Run.Text[$At + 1].Trim() -replace '^\./Run-AllSubscriptions\.ps1 -TenantID \S+ ?', '') -split ' ' | Where-Object { $_ -and $_ -notin '-ParallelStreams', '1', '2' }) + '1'
        }
        function script:Get-RetryEntry
        {
            $File = Get-ChildItem -LiteralPath $script:Root -Force -File -Filter '.resume-state-*.json' | Select-Object -First 1
            if ($null -eq $File) { return }
            (Get-Content -LiteralPath $File.FullName -Raw | ConvertFrom-Json).FailedAttempts | Where-Object { $null -ne $_ }
        }
        $script:LimitText = "Time limit: 1 minute(s) (-TimeLimitMinutes) are over while '{0}' is collected: the metrics read so far are kept, the run that goes on asks for the rest, and no new subscription is started."
        $script:NotCollectedText = 'Not Collected:           {0} ({1}) - the time limit of 1 minute(s) (-TimeLimitMinutes) was over before the run collected them; no failed run is counted for them'
    }
    BeforeEach { script:New-Case }

    It '<Name>: ends after the batch it saved, counts no failed run, and the printed command comes to the end with the records of a run that was never stopped' -TestCases @(
        @{ Name = 'one at a time'; Streams = 1 },
        @{ Name = 'streams asked for, one subscription left'; Streams = 2 }
    ) {
        param($Name, $Streams)
        $One = script:Invoke-Run -Streams $Streams -Arguments '-TimeLimitMinutes', '1'
        $One.ExitCode | Should -Be 2 -Because $One.Tail
        $One.Calls.Count | Should -Be 63 -Because $One.Tail
        @($One.Text | Where-Object { $_ -eq ($script:LimitText -f 'Sub A') }).Count | Should -Be 1 -Because $One.Tail
        $One.Text | Should -Contain ($script:NotCollectedText -f 1, 'Sub A') -Because $One.Tail
        @($One.Text | Where-Object { $_ -match 'ERROR|Subscriptions Failed: +[1-9]|Pending Retries: +[1-9]' }) | Should -BeNullOrEmpty
        script:Get-RetryEntry | Should -BeNullOrEmpty -Because 'nothing went wrong with the subscription'
        @(Get-ChildItem -LiteralPath $script:Root -Recurse -File -Filter '*.zip') | Should -BeNullOrEmpty -Because 'a report with a part of the metrics is not a report'

        $Two = script:Invoke-Run -Streams $Streams -Arguments (script:Get-PrintedArgument $One)
        $Two.ExitCode | Should -Be 2 -Because $Two.Tail
        $Two.Calls.Count | Should -Be 63 -Because $Two.Tail
        $Three = script:Invoke-Run -Streams $Streams -Arguments (script:Get-PrintedArgument $Two)
        $Three.ExitCode | Should -Be 0 -Because $Three.Tail
        $Three.Calls.Count | Should -Be 4 -Because $Three.Tail
        ($(script:Get-ReportRecord) -join "`n") | Should -BeExactly ($script:WholeRecords -join "`n")
        @(@($One.Calls) + @($Two.Calls) + @($Three.Calls) | ForEach-Object { '{0} {1}' -f $_.Start, $_.End } | Select-Object -Unique).Count | Should -Be 1 -Because 'one subscription has one time window'
        script:Get-KeptFolder | Should -BeNullOrEmpty
    }

    It 'masked: the lines name the subscription by its token only, and the printed command comes to the end' {
        $One = script:Invoke-Run -Arguments '-Obfuscate', '-TimeLimitMinutes', '1'
        $One.ExitCode | Should -Be 2 -Because $One.Tail
        $One.Calls.Count | Should -Be 63 -Because $One.Tail
        $Named = @($One.Text | ForEach-Object { if ($_ -match "^Time limit: 1 minute\(s\) \(-TimeLimitMinutes\) are over while '([^']+)' is collected: ") { $Matches[1] } })
        $Named.Count | Should -Be 1 -Because $One.Tail
        $One.Text | Should -Contain ($script:NotCollectedText -f 1, $Named[0]) -Because $One.Tail
        ($One.Text -join "`n") | Should -Not -Match ('Sub A|{0}|{1}' -f $script:SubA, $script:Tenant)
        $Two = script:Invoke-Run -Arguments (script:Get-PrintedArgument $One)
        $Two.ExitCode | Should -Be 2 -Because $Two.Tail
        $Three = script:Invoke-Run -Arguments (script:Get-PrintedArgument $Two)
        $Three.ExitCode | Should -Be 0 -Because $Three.Tail
        $Three.Calls.Count | Should -Be 4 -Because $Three.Tail
        (@($Two.Text) + @($Three.Text) -join "`n") | Should -Not -Match ('Sub A|{0}|{1}' -f $script:SubA, $script:Tenant)
    }

    It 'two streams: each ends after the batch it saved, and the printed command comes to the end' {
        $One = script:Invoke-Run -Twins -Arguments '-TimeLimitMinutes', '1'
        $One.ExitCode | Should -Be 2 -Because $One.Tail
        $One.Calls.Count | Should -Be 126 -Because $One.Tail
        @($One.Text | Where-Object { $_.EndsWith($script:LimitText -f 'Twin') }).Count | Should -Be 2 -Because $One.Tail
        $One.Text | Should -Contain ($script:NotCollectedText -f 2, 'Twin, Twin') -Because $One.Tail
        @($One.Text | Where-Object { $_ -match 'ERROR|Subscriptions Failed: +[1-9]|Pending Retries: +[1-9]' }) | Should -BeNullOrEmpty
        script:Get-RetryEntry | Should -BeNullOrEmpty
        $Two = script:Invoke-Run -Twins -Arguments (script:Get-PrintedArgument $One)
        $Two.ExitCode | Should -Be 2 -Because $Two.Tail
        $Two.Calls.Count | Should -Be 126 -Because $Two.Tail
        $Three = script:Invoke-Run -Twins -Arguments (script:Get-PrintedArgument $Two)
        $Three.ExitCode | Should -Be 0 -Because $Three.Tail
        $Three.Calls.Count | Should -Be 8 -Because $Three.Tail
        script:Get-KeptFolder | Should -BeNullOrEmpty
    }

    It 'a subscription on the retry list keeps the count it had' {
        $null = script:Invoke-Run -KillAtRequest 80
        script:Remove-DeadLock
        [int]@(script:Get-RetryEntry)[0].Attempts | Should -Be 1
        $Next = script:Invoke-Run -Arguments '-TimeLimitMinutes', '1'
        $Next.ExitCode | Should -Be 2 -Because $Next.Tail
        $Next.Calls.Count | Should -Be 63 -Because $Next.Tail
        @(script:Get-RetryEntry).Count | Should -Be 1
        [int]@(script:Get-RetryEntry)[0].Attempts | Should -Be 1 -Because 'the time limit is no failure of the subscription'
        $Last = script:Invoke-Run -Arguments (script:Get-PrintedArgument $Next)
        $Last.ExitCode | Should -Be 0 -Because $Last.Tail
        $Last.Calls.Count | Should -Be 4 -Because $Last.Tail
    }

    It 'a run that cannot save its answers collects the subscription to its end' {
        $Run = script:Invoke-Run -NoRoom -Arguments '-TimeLimitMinutes', '1'
        $Run.ExitCode | Should -Be 0 -Because $Run.Tail
        $Run.Calls.Count | Should -Be 130
        ($(script:Get-ReportRecord) -join "`n") | Should -BeExactly ($script:WholeRecords -join "`n")
    }
}
