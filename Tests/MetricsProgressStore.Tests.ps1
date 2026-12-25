# The metric answers kept on disk while a subscription is collected
# (Functions/MetricsProgress.Functions.ps1), and Extension/Metrics.ps1 going on
# from them.
#
# Extension/Metrics.ps1 runs in this process against a stand-in Get-AzMetric
# that writes one file for each request. A start that is stopped ends where a
# test says, with or without the last save; the start after it reads what was
# kept. Its records, its counts and what it says about the subscription are
# compared with those of a start that was never stopped.
#
# Runs stopped as real processes are in MetricsProgress.Tests.ps1.
#
# Run with: Invoke-Pester ./Tests/MetricsProgressStore.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:MetricsScript = Join-Path $script:RepoRoot 'Extension/Metrics.ps1'
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/MetricsProgress.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    $script:SubId = '12345678-1234-1234-1234-123456789012'
    $script:SavedDebugLogFile = $Global:DebugLogFile
    $script:SavedModulePath = $env:PSModulePath
    $script:SavedFailedSubs = $Global:MetricsFailedSubs

    $StubDir = Join-Path $TestDrive 'Modules/RdaMetricStub'
    New-Item -ItemType Directory -Path $StubDir -Force | Out-Null
    # The values depend on the resource, the metric and the hour only. A
    # resource named *-refused is refused, *-slow answers after a second, for as
    # long as the file 'healed' is not there.
    @'
function Get-AzMetric
{
    param($ResourceId, $MetricName, $StartTime, $EndTime, $TimeGrain, $AggregationType, $DefaultProfile)
    $Row = [ordered]@{ Id = $ResourceId.ToLowerInvariant(); Names = @($MetricName); Start = ([datetime]$StartTime).ToUniversalTime().Ticks; End = ([datetime]$EndTime).ToUniversalTime().Ticks }
    [System.IO.File]::WriteAllText((Join-Path $env:RDA_METRIC_CALLS ([guid]::NewGuid().ToString('N') + '.json')), (ConvertTo-Json -InputObject $Row -Compress))
    $Healed = [System.IO.File]::Exists((Join-Path $env:RDA_METRIC_CALLS 'healed'))
    if ($ResourceId -like '*-refused' -and -not $Healed) { throw "Operation returned an invalid status code 'Forbidden'" }
    if ($ResourceId -like '*-slow' -and -not $Healed) { Start-Sleep -Milliseconds 1500 }
    foreach ($Name in @($MetricName))
    {
        $Seed = 0
        foreach ($Char in ($ResourceId.ToLowerInvariant() + $Name).ToCharArray()) { $Seed = ($Seed * 31 + [int]$Char) % 100003 }
        $Data = foreach ($Hour in 0..5) { $V = [double](($Seed + $Hour * 37) % 1009) / 7; [pscustomobject]@{ TimeStamp = ([datetime]$StartTime).AddHours($Hour); Average = $V; Maximum = $V; Minimum = $V; Total = $V; Count = [double]$Hour } }
        [pscustomobject]@{ Id = $ResourceId; Name = [pscustomobject]@{ Value = $Name }; Data = @($Data) }
    }
}
Export-ModuleMember -Function Get-AzMetric
'@ | Set-Content -LiteralPath (Join-Path $StubDir 'RdaMetricStub.psm1') -Encoding utf8
    $env:PSModulePath = (Join-Path $TestDrive 'Modules') + [IO.Path]::PathSeparator + $env:PSModulePath

    function Get-AzContext { $null }
    # The masking of an id the run has not masked, as ResourceInventory.ps1 gives it.
    function Get-ObfuscatedResourceId { param([string]$ResourceId) '/masked/' + [guid]::NewGuid().ToString() }
    function Get-ObfuscationPrefix { param($Value) 'prod-' }

    function New-Resource([string]$Name, [string]$Type = 'microsoft.compute/disks')
    {
        [pscustomobject]@{
            TYPE = $Type; subscriptionId = $script:SubId; ResourceGroup = 'rg-data'; Name = $Name; Location = 'eastus'
            Id = '/subscriptions/{0}/resourceGroups/rg-data/providers/{1}/{2}' -f $script:SubId, $Type, $Name
            ManagedBy = '/subscriptions/{0}/resourceGroups/rg-data/providers/Microsoft.Compute/virtualMachines/vm-0' -f $script:SubId
        }
    }

    # 70 disks (4 metrics each, one request) and one registry, whose metric
    # covers one day: 281 definitions in 71 requests, in 2 batches (63 and 8).
    function New-Estate { @(1..70 | ForEach-Object { New-Resource ('disk-{0:D3}' -f $_) }) + @(New-Resource 'registry' 'microsoft.containerregistry/registries') }

    function New-Case
    {
        $script:Case = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Folder = Join-Path $script:Case ('.metrics-progress-0123456789ab-{0}' -f [guid]::NewGuid())
        $env:RDA_METRIC_CALLS = Join-Path $script:Case 'calls'
        New-Item -ItemType Directory -Path $env:RDA_METRIC_CALLS -Force | Out-Null
    }

    # One start of the subscription. -StopAtBatch ends it as that batch begins;
    # -Killed then leaves out the save that ResourceInventory.ps1 makes when the
    # metrics step ends early. -ClockAhead is a clock that many hours fast.
    function Invoke-Start([object[]]$Resources, [int]$StopAtBatch = 0, [switch]$Killed, [int]$EverySeconds = 300, [double]$ClockAhead = 0, [switch]$NoFolder, [hashtable]$More = @{})
    {
        $script:StartNumber++
        $Out = Join-Path $script:Case ('out-{0}' -f $script:StartNumber)
        New-Item -ItemType Directory -Path $Out -Force | Out-Null
        Get-ChildItem -LiteralPath $env:RDA_METRIC_CALLS -Filter '*.json' | Remove-Item -Force
        $Global:DebugLogFile = Join-Path $Out 'debug.log'
        $Global:MetricsFailedSubs = @()
        $Progress = if ($NoFolder) { $null } else { New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31 -EverySeconds $EverySeconds }
        $Params = @{ Subscriptions = @([pscustomobject]@{ id = $script:SubId; Name = 'Placeholder' }); Resources = $Resources; Task = 'Processing'; ConcurrencyLimit = 16; FilePath = (Join-Path $Out 'Metrics'); Obfuscate = $false; MetricsProgress = $Progress }
        foreach ($Name in $More.Keys) { $Params[$Name] = $More[$Name] }
        $Stopped = $false
        try
        {
            $Said = & {
                param($ScriptPath, $ScriptParams)
                $ProgressPreference = 'SilentlyContinue'
                function Write-RdaProgress { param([string]$Activity, [string]$CurrentItem, [int]$Index, [int]$Total, [switch]$BarOnly, [switch]$Completed) if ($StopAtBatch -gt 0 -and $CurrentItem -like ('batch {0} *' -f $StopAtBatch)) { throw 'stopped here' } }
                if ($ClockAhead -ne 0) { Set-Item -LiteralPath function:Get-Date -Value { (Microsoft.PowerShell.Utility\Get-Date).AddHours($ClockAhead) } }
                & $ScriptPath @ScriptParams 6>&1
            } $script:MetricsScript $Params
        }
        catch { if ($_.Exception.Message -ne 'stopped here') { throw }; $Stopped = $true }
        finally
        {
            if ($null -ne $Progress -and -not $Killed) { Save-RdaMetricsProgress -Progress $Progress }
            $Global:DebugLogFile = $script:SavedDebugLogFile
        }
        $Records = @(Get-ChildItem -LiteralPath $Out -Filter 'Metrics_*.json' | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json).Metrics })
        [pscustomobject]@{
            Stopped  = $Stopped
            Said     = @($Said | ForEach-Object { [string]$_ })
            Log      = @(if (Test-Path -LiteralPath (Join-Path $Out 'debug.log')) { Get-Content -LiteralPath (Join-Path $Out 'debug.log') | ForEach-Object { $_ -replace '^\[[^\]]*\] ', '' } })
            Records  = $Records
            Lines    = @($Records | ForEach-Object { $R = $_; $Row = [ordered]@{}; foreach ($N in 'ID', 'Metric', 'MetricAggregate', 'MetricTimeGrain', 'MetricMeasure', 'Name', 'Subscription', 'ResourceGroup', 'Location', 'Service', 'MetricPercentile', 'MetricValue', 'MetricCount', 'MetricTotalCount', 'MetricSeries', 'MetricError') { $Row[$N] = $R.$N }; ConvertTo-Json -InputObject $Row -Compress -Depth 4 } | Sort-Object)
            Calls    = @(Get-ChildItem -LiteralPath $env:RDA_METRIC_CALLS -Filter '*.json' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json })
            Failed   = @($Global:MetricsFailedSubs)
            Progress = $Progress
        }
    }

    function Get-SubFolder { Join-Path $script:Folder (Get-RdaMetricsProgressHash $script:SubId) }
    function Get-Kept([string]$Kind) { @(Get-ChildItem -LiteralPath (Get-SubFolder) -Filter "$Kind-*" -ErrorAction SilentlyContinue | Sort-Object -Property Name) }
    function Get-Summary($Run) { @($Run.Log | Where-Object { $_ -match 'Metric definitions: ' }) -replace '\| Elapsed.*$', '' }

    New-Case
    $script:Whole = Invoke-Start (New-Estate)
}

AfterAll {
    $env:PSModulePath = $script:SavedModulePath
    $Global:DebugLogFile = $script:SavedDebugLogFile
    $Global:MetricsFailedSubs = $script:SavedFailedSubs
    Remove-Item Env:RDA_METRIC_CALLS -ErrorAction SilentlyContinue
}

Describe 'A start that goes on from the answers an earlier one kept' {
    BeforeEach { New-Case }

    It 'without a stop: every request is sent once, the answers are kept, and nothing is said about it' {
        $Run = Invoke-Start (New-Estate)
        $Run.Calls.Count | Should -Be 71
        $Run.Lines.Count | Should -Be 281
        $Run.Said | Where-Object { $_ -match 'an earlier run|metrics end at' } | Should -BeNullOrEmpty
        (Get-Kept 'part').Count | Should -Be 2
        (Get-Kept 'start').Count | Should -Be 1
    }

    It 'stopped before its second batch (<How>): the same records, counts and outcome as an unbroken start, and only the rest is asked' -TestCases @(
        @{ How = 'with the last save'; Killed = $false },
        @{ How = 'killed'; Killed = $true }
    ) {
        param($Killed)
        $First = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed:$Killed
        $First.Stopped | Should -BeTrue
        $Next = Invoke-Start (New-Estate)
        $Next.Calls.Count | Should -Be 8
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        Get-Summary $Next | Should -BeExactly (Get-Summary $script:Whole)
        $Next.Failed.Count | Should -Be 0
        @($Next.Log | Where-Object { $_ -match 'Azure Monitor requests: ' }) | Should -BeLike '*Azure Monitor requests: 8 for * metric definition(s)*'
        @($Next.Said | Where-Object { $_ -match '^Metrics: 63 of 71 resources were already read by an earlier run; this run asks Azure for the rest\. All of them cover \d+ \w+ \d+ \d\d:\d\d UTC to \d+ \w+ \d+ \d\d:\d\d UTC\.$' }).Count | Should -Be 1
    }

    It 'stopped twice: the third start still has all that both kept, and asks for nothing that was answered' {
        $null = Invoke-Start (New-Estate | Select-Object -First 64) -StopAtBatch 2 -Killed
        $null = Invoke-Start (New-Estate | Select-Object -First 64)
        $Next = Invoke-Start (New-Estate | Select-Object -First 64)
        $Next.Calls.Count | Should -Be 0
        $Next.Lines.Count | Should -Be 256
        @($Next.Lines | Select-Object -Unique).Count | Should -Be 256
    }

    It 'says nothing of a rest when every resource was read before' {
        $null = Invoke-Start (New-Estate)
        $Next = Invoke-Start (New-Estate)
        $Next.Calls.Count | Should -Be 0
        @($Next.Said | Where-Object { $_ -match '^Metrics: 71 of 71 resources were already read by an earlier run\. All of them cover \d+ \w+ \d+ \d\d:\d\d UTC to \d+ \w+ \d+ \d\d:\d\d UTC\.$' }).Count | Should -Be 1
    }

    It 'gives a resource that is new since the first start a window of its own, up to the start that found it' {
        $null = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed
        $Next = Invoke-Start (@(New-Estate) + @(New-Resource 'disk-new'))
        $Old = @($Next.Calls | Where-Object { $_.Id -notlike '*disk-new' -and $_.Id -notlike '*registry' })
        $New = @($Next.Calls | Where-Object { $_.Id -like '*disk-new' })
        $New.Count | Should -Be 1
        @($Old | ForEach-Object { $_.End } | Select-Object -Unique).Count | Should -Be 1
        $New[0].End | Should -BeGreaterThan $Old[0].End
        ($New[0].End - $New[0].Start) | Should -BeGreaterThan ([timespan]::FromDays(30.9).Ticks)
        @($Next.Said | Where-Object { $_ -like '*resources that are new since then are read up to the start that found them.' }).Count | Should -Be 1
        # And the start after it keeps both windows.
        Set-Content -LiteralPath (Join-Path $env:RDA_METRIC_CALLS 'healed') -Value ''
        (Invoke-Start (@(New-Estate) + @(New-Resource 'disk-new'))).Calls.Count | Should -Be 0
    }

    It 'leaves out a resource that is gone' {
        $null = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed
        $Next = Invoke-Start (New-Estate | Where-Object { $_.Name -ne 'disk-001' })
        $Next.Lines.Count | Should -Be 277
        $Next.Records | Where-Object { $_.Name -eq 'disk-001' } | Should -BeNullOrEmpty
    }

    It 'finds the answers of ids that Azure lists in other letter case, and writes the ids as listed' {
        $null = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed
        $Upper = New-Estate | ForEach-Object { $_.Id = $_.Id.Replace('resourceGroups', 'RESOURCEGROUPS'); $_ }
        $Next = Invoke-Start $Upper
        $Next.Calls.Count | Should -Be 8
        @($Next.Records | Where-Object { $_.ID -cnotlike '*/RESOURCEGROUPS/*' }).Count | Should -Be 0
    }

    It 'gives a resource that is listed twice its records twice, as an unbroken start does' {
        $Twice = @(New-Estate) + @(New-Resource 'disk-001')
        $null = Invoke-Start $Twice -StopAtBatch 2 -Killed
        $Next = Invoke-Start $Twice
        New-Case
        ($Next.Lines -join "`n") | Should -BeExactly ((Invoke-Start $Twice).Lines -join "`n")
    }

    It 'gives a resource that is listed twice its records once for each time it is listed, when both copies were answered before the stop' {
        $Twice = @(New-Estate) + @(New-Resource 'disk-001')
        # Killed after the last part: every answer is on disk.
        $First = Invoke-Start $Twice -Killed
        $Next = Invoke-Start $Twice
        $Next.Calls.Count | Should -Be 0
        $Next.Records.Count | Should -Be $First.Records.Count
        ($Next.Lines -join "`n") | Should -BeExactly ($First.Lines -join "`n")
        Get-Summary $Next | Should -Be (Get-Summary $First)
    }

    It 'keeps the first window when the clock went back between the starts' {
        $First = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed -ClockAhead 3
        $Next = Invoke-Start (New-Estate)
        $Next.Calls.Count | Should -Be 8
        @(@($First.Calls) + @($Next.Calls) | ForEach-Object { $_.End } | Select-Object -Unique).Count | Should -Be 1
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
    }

    It 'says first where the metrics end when the first start was more than a day ago (<Kind>)' -TestCases @(
        @{ Kind = 'plain'; Masked = $false }, @{ Kind = 'masked'; Masked = $true }
    ) {
        param($Masked)
        $More = if ($Masked) { @{ Obfuscate = $true; ResourceIdDictionary = @{}; ResourceNameDictionary = @{}; ResourceSubDictionary = @{}; ResourceGroupDictionary = @{} } } else { @{} }
        $null = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed -ClockAhead -145 -More $More
        $Next = Invoke-Start (New-Estate) -More $More
        $Lines = @($Next.Said | Where-Object { $_ -like 'Metrics: *' })
        $Lines[0] | Should -Match "^Metrics: this subscription's metrics end at \d+ \w+ \d+ \d\d:\d\d UTC, when its collection first started, not at the time of this run\.$"
        $Lines[1] | Should -BeLike 'Metrics: 63 of 71 resources were already read by an earlier run;*'
        ($Lines -join ' ') | Should -Not -Match 'Placeholder|disk-|rg-data|12345678'
    }

    It 'masks the kept answers with the tokens of the start that writes them, and keeps no id, name or token on disk' {
        $New = { @{ Obfuscate = $true; ResourceIdDictionary = @{}; ResourceNameDictionary = @{}; ResourceSubDictionary = @{}; ResourceGroupDictionary = @{} } }
        $null = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed -More (& $New)
        $Text = foreach ($File in @(Get-Kept 'part') + @(Get-Kept 'start')) { Read-RdaMetricsProgressFile -File $File | ConvertTo-Json -Depth 6 -Compress }
        ($Text -join '') | Should -Not -Match 'disk-|rg-data|Placeholder|subscriptions|12345678-|masked|prod-'
        $More = & $New
        $Next = Invoke-Start (New-Estate) -More $More
        $Next.Calls.Count | Should -Be 8
        $Next.Records.Count | Should -Be 281
        @($Next.Records | Where-Object { $_.ID -notin $More.ResourceIdDictionary.Values -or $_.Name -notin $More.ResourceNameDictionary.Values }).Count | Should -Be 0
        @($Next.Records | Group-Object -Property ID).Count | Should -Be 71
    }

    It 'asks again for a request that failed, and is incomplete, with the same entry and counts, as an unbroken start with the same failure' {
        $Estate = @(New-Estate) + @(New-Resource 'disk-refused')
        $null = Invoke-Start $Estate
        $Again = Invoke-Start $Estate
        @($Again.Calls | ForEach-Object { $_.Id } | Select-Object -Unique) | Should -BeLike '*disk-refused'
        $Failed = $Again
        New-Case
        $Unbroken = Invoke-Start $Estate
        $Failed.Failed.Count | Should -Be 1
        $Failed.Failed[0].Message | Should -BeExactly $Unbroken.Failed[0].Message
        $Failed.Failed[0].Complete | Should -Be $Unbroken.Failed[0].Complete
        Get-Summary $Failed | Should -BeExactly (Get-Summary $Unbroken)
        ($Failed.Lines -join "`n") | Should -BeExactly ($Unbroken.Lines -join "`n")
        # Once Azure answers, only the gap is asked for and the subscription is complete.
        Set-Content -LiteralPath (Join-Path $env:RDA_METRIC_CALLS 'healed') -Value ''
        $Healed = Invoke-Start $Estate
        $Healed.Calls.Count | Should -Be 1
        $Healed.Failed.Count | Should -Be 0
        @($Healed.Records | Where-Object { $_.MetricError }).Count | Should -Be 0
    }

    It 'saves inside a batch once the time between two saves is over' {
        $Seen = Invoke-Start (@(1..8 | ForEach-Object { New-Resource ('disk-{0:D3}' -f $_) }) + @(New-Resource 'disk-slow')) -EverySeconds 0 -Killed
        $Seen.Lines.Count | Should -Be 36
        (Get-Kept 'part').Count | Should -BeGreaterThan 1 -Because 'one batch ends with one save, the others were made inside it'
    }

    It 'writes nothing and says nothing without a folder' {
        $Run = Invoke-Start (New-Estate) -NoFolder
        ($Run.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        Test-Path -LiteralPath $script:Folder | Should -BeFalse
    }
}

Describe 'Kept answers that cannot be used' {
    BeforeEach {
        New-Case
        $null = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed
    }

    It 'a part that is <What> is dropped and its metrics are asked again' -TestCases @(
        @{ What = 'cut to half'; Damage = { param($B) [byte[]]$B[0..([int]($B.Length / 2))] } },
        @{ What = 'cut by its last 4 bytes'; Damage = { param($B) [byte[]]$B[0..($B.Length - 5)] } },
        @{ What = 'empty'; Damage = { , [byte[]]@() } },
        @{ What = 'changed in one byte'; Damage = { param($B) $B[100] = $B[100] -bxor 1; , $B } }
    ) {
        param($Damage)
        $Part = (Get-Kept 'part')[0].FullName
        [System.IO.File]::WriteAllBytes($Part, [byte[]](& $Damage ([System.IO.File]::ReadAllBytes($Part))))
        $Next = Invoke-Start (New-Estate)
        $Next.Calls.Count | Should -Be 71
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        # The new part can have the damaged one's name: a name is the hash of what was written.
        @(Get-Kept 'part' | Where-Object { $null -eq (Read-RdaMetricsProgressFile -File $_) }).Count | Should -Be 0
    }

    It 'a marker file that is <What> is written again, nothing is asked twice, and the folder goes at the end' -TestCases @(
        @{ What = 'empty'; Text = '' }, @{ What = 'not JSON'; Text = '{"Folder":' }, @{ What = 'of another folder'; Text = '{"Folder":".metrics-progress-0123456789ab-11111111-2222-4333-8444-555555555555"}' }, @{ What = 'gone'; Text = $null }
    ) {
        param($What, $Text)
        $Marker = Join-Path $script:Folder 'metrics-progress.json'
        if ($null -eq $Text) { Remove-Item -LiteralPath $Marker } else { [System.IO.File]::WriteAllText($Marker, $Text) }
        $Next = Invoke-Start (New-Estate)
        $Next.Calls.Count | Should -Be 8 -Because ('the answers before the stop are used, with a marker that was {0}' -f $What)
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        @($Next.Said | Where-Object { $_ -like 'WARNING*' }) | Should -BeNullOrEmpty
        Remove-RdaMetricsProgress -Folder $script:Folder
        Test-Path -LiteralPath $script:Folder | Should -BeFalse
    }

    It 'a marker file that cannot be written again (<What>): one warning, nothing is saved, and the records are right' -Skip:$IsWindows -TestCases @(
        @{ What = 'a link'; Reason = 'a file for the saved metrics is a link' }, @{ What = 'a folder of its name'; Reason = 'the inventory folder could not be written' }
    ) {
        param($What, $Reason)
        $Marker = Join-Path $script:Folder 'metrics-progress.json'
        Remove-Item -LiteralPath $Marker
        $Target = Join-Path $script:Case 'elsewhere.txt'
        Set-Content -LiteralPath $Target -Value 'not ours'
        if ($What -eq 'a link') { $null = New-Item -ItemType SymbolicLink -Path $Marker -Target $Target } else { $null = New-Item -ItemType Directory -Path $Marker }
        $Before = @(Get-ChildItem -LiteralPath $script:Folder -Recurse -File | ForEach-Object { $_.FullName })
        $Next = Invoke-Start (New-Estate) -EverySeconds 0
        $Next.Calls.Count | Should -Be 71
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        @($Next.Said | Where-Object { $_ -like 'WARNING*' }) | Should -Be @("WARNING: Metrics: could not save what was read so far ($Reason). If this run stops, this subscription's metrics are asked again.")
        @(Get-ChildItem -LiteralPath $script:Folder -Recurse -File | ForEach-Object { $_.FullName }) | Should -Be $Before
        Get-Content -LiteralPath $Target | Should -BeExactly 'not ours'
    }

    It 'gives no marker to a folder that is not this run''s: <What>' -TestCases @(
        @{ What = 'one of a near name, though the run is told to use it'; Leaf = '.metrics-progress-0123456789ab-copy' }, @{ What = 'one of another run of the same key'; Leaf = '.metrics-progress-0123456789ab-11111111-2222-4333-8444-555555555555' }
    ) {
        param($What, $Leaf)
        $Other = Join-Path $script:Case $Leaf
        $null = New-Item -ItemType Directory -Path (Join-Path $Other ('a' * 32)) -Force
        $Files = @{ 'metrics-progress.json' = 'theirs'; (Join-Path ('a' * 32) ('part-1-{0}.json.gz' -f ('b' * 32))) = 'theirs too' }
        foreach ($Name in $Files.Keys) { Set-Content -LiteralPath (Join-Path $Other $Name) -Value $Files[$Name] }
        if ($What -like 'one of a near name*') { $script:Folder = $Other }
        $Next = Invoke-Start (New-Estate) -EverySeconds 0
        Remove-RdaMetricsProgress -Folder $script:Folder
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        @(Get-ChildItem -LiteralPath $Other -Recurse -File).Count | Should -Be 2
        foreach ($Name in $Files.Keys) { Get-Content -LiteralPath (Join-Path $Other $Name) | Should -BeExactly $Files[$Name] }
    }

    It 'a file left between its write and its rename is not read, and goes with the folder' {
        $Part = (Get-Kept 'part')[0]
        $Temp = Join-Path (Get-SubFolder) ('write-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
        [System.IO.File]::Move($Part.FullName, $Temp)
        (Invoke-Start (New-Estate)).Calls.Count | Should -Be 71
        Remove-RdaMetricsProgress -Folder $script:Folder
        Test-Path -LiteralPath $script:Folder | Should -BeFalse
    }

    It '<What>: every metric is asked again in one new window, and one line says why' -TestCases @(
        @{ What = 'saved by another version of the tool'; Why = 'another version of the tool saved it' },
        @{ What = 'begins more than 90 days ago'; Why = 'it begins more than 90 days ago, which Azure Monitor does not keep' },
        @{ What = 'its window is damaged'; Why = 'a file of it is damaged' }
    ) {
        param($What, $Why)
        $Start = (Get-Kept 'start')[0]
        $Data = Read-RdaMetricsProgressFile -File $Start
        if ($What -like 'its window*') { [System.IO.File]::WriteAllBytes($Start.FullName, [byte[]]@(1, 2, 3)) }
        else
        {
            $Progress = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
            if ($What -like 'saved by*') { $Progress.Identity.Tool = 'f' * 32 } else { $Data.Data.LookbackStart = [datetime]::UtcNow.AddDays(-91).Ticks }
            Remove-Item -LiteralPath $Start.FullName
            Write-RdaMetricsProgressFile -Progress $Progress -Kind 'start' -Count 71 -Data ([ordered]@{ LookbackStart = $Data.Data.LookbackStart; OneDayStart = $Data.Data.OneDayStart; End = $Data.Data.End; Resources = $Data.Data.Resources })
        }
        $Next = Invoke-Start (New-Estate)
        $Next.Calls.Count | Should -Be 71
        @($Next.Calls | ForEach-Object { $_.End } | Select-Object -Unique).Count | Should -Be 1
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        @($Next.Said | Where-Object { $_ -ceq ('Metrics: what was read by an earlier run is not used ({0}); every metric is asked again.' -f $Why) }).Count | Should -Be 1
        (Get-Kept 'part').Count | Should -Be 2 -Because 'the parts that could not be used are gone'
    }

    It 'a folder that cannot be written: one warning, and the start goes on to the same records' {
        Remove-Item -LiteralPath $script:Folder -Recurse -Force
        Set-Content -LiteralPath $script:Folder -Value 'a file is in the way'
        $Next = Invoke-Start (New-Estate) -EverySeconds 0
        ($Next.Lines -join "`n") | Should -BeExactly ($script:Whole.Lines -join "`n")
        @($Next.Said | Where-Object { $_ -ceq "WARNING: Metrics: could not save what was read so far (the inventory folder could not be written). If this run stops, this subscription's metrics are asked again." }).Count | Should -Be 1
        $Next.Progress.Answered.Count | Should -Be 0 -Because 'answers that are not saved are not held in memory'
        @($Next.Log | Where-Object { $_ -cmatch '^\[Metrics\] could not save the answers so far: \w+ 0x[0-9A-F]{8}\z' }).Count | Should -Be 1
        @(@($Next.Said) + @($Next.Log) | Where-Object { $_.Contains($script:Folder) }) | Should -BeNullOrEmpty -Because 'the message of the system can hold a path'
    }
}

Describe 'The key of an answer' {
    It 'differs in every part the value depends on: <Field>' -TestCases @(
        @{ Field = 'StartTime'; Value = [datetime]::new(2026, 12, 24, 0, 0, 0, [System.DateTimeKind]::Utc) },
        @{ Field = 'EndTime'; Value = [datetime]::new(2026, 12, 26, 0, 0, 0, [System.DateTimeKind]::Utc) },
        @{ Field = 'Series'; Value = 'true' }, @{ Field = 'MetricName'; Value = 'other' }, @{ Field = 'Aggregation'; Value = 'Total' },
        @{ Field = 'Interval'; Value = '00:01:00' }, @{ Field = 'Measure'; Value = 'Sum' }, @{ Field = 'Id'; Value = '/b' }
    ) {
        param($Field, $Value)
        $New = { [pscustomobject]@{ Id = '/a'; MetricName = 'storage_percent'; Aggregation = 'Maximum'; Interval = '01:00:00'; Measure = 'Average'; StartTime = [datetime]::new(2026, 11, 24, 0, 0, 0, [System.DateTimeKind]::Utc); EndTime = [datetime]::new(2026, 12, 25, 0, 0, 0, [System.DateTimeKind]::Utc); Series = 'false' } }
        $One = & $New
        $Two = & $New
        Get-RdaMetricsProgressKey -Def $Two | Should -BeExactly (Get-RdaMetricsProgressKey -Def $One)
        $Two.$Field = $Value
        Get-RdaMetricsProgressKey -Def $Two | Should -Not -Be (Get-RdaMetricsProgressKey -Def $One)
    }

    It 'gives one metric name over both windows and both Series values its own value after a stop' {
        New-Case
        $Utc = { param([int]$Day) [datetime]::new(2026, 12, $Day, 0, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime() }
        $Lookback = & $Utc 1
        $OneDay = & $Utc 24
        $End = & $Utc 25
        $New = { foreach ($Start in $Lookback, $OneDay) { foreach ($Series in 'true', 'false') { [pscustomobject]@{ Id = '/a'; MetricName = 'storage_percent'; Aggregation = 'Maximum'; Interval = '01:00:00'; Measure = 'Average'; StartTime = $Start; EndTime = $End; Series = $Series } } } }
        $First = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
        $Defs = @(& $New)
        Initialize-RdaMetricsProgress -Progress $First -MetricDefs $Defs -LookbackStart $Lookback -OneDayStart $OneDay -End $End
        for ($i = 0; $i -lt 4; $i++) { $First.Answered.Add([pscustomobject]@{ Def = $Defs[$i]; Record = @{ MetricPercentile = $i; MetricValue = $i; MetricCount = 1; MetricTotalCount = 1; MetricSeries = 0 } }) }
        Save-RdaMetricsProgress -Progress $First
        # The next start makes its definitions with its own times.
        $Later = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
        $Defs = @(foreach ($Def in (& $New)) { $Def.StartTime = $Def.StartTime.AddHours(5); $Def.EndTime = $Def.EndTime.AddHours(5); $Def })
        Initialize-RdaMetricsProgress -Progress $Later -MetricDefs $Defs -LookbackStart $Lookback.AddHours(5) -OneDayStart $OneDay.AddHours(5) -End $End.AddHours(5)
        $Read = @(Get-RdaMetricsProgressFile -Progress $Later -Kind 'part' | ForEach-Object { Read-RdaMetricsProgressPart -Progress $Later -File $_ })
        $Read.Count | Should -Be 4
        foreach ($Answer in $Read) { $Answer.Values[2] | Should -Be $Answer.Place }
        $Defs[0].StartTime | Should -Be $Lookback
        $Defs[2].StartTime | Should -Be $OneDay
        $Defs[2].EndTime | Should -Be $End
    }
}

Describe 'Saving while requests are still answered' {
    It 'never keeps half an answer: each one is whole, and each is kept once' {
        New-Case
        $Text = [System.IO.File]::ReadAllText($script:MetricsScript)
        $Source = @([System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null).FindAll({ param($Node) $Node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $Node.Value -match '(?m)^function Add-MetricRecord' }, $true))[0].Value
        $Utc = [datetime]::new(2026, 12, 25, 0, 0, 0, [System.DateTimeKind]::Utc)
        $Progress = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31 -EverySeconds 0
        $AnsweredBag = $Progress.Answered
        1..3000 | ForEach-Object -Parallel {
            $DiagBag = [System.Collections.Concurrent.ConcurrentBag[object]]::new()
            $MetricBag = [System.Collections.Concurrent.ConcurrentBag[object]]::new()
            $AnsweredBag = $using:AnsweredBag
            $null = $DiagBag, $MetricBag, $AnsweredBag
            . ([scriptblock]::Create($using:Source))
            $N = $_
            $Def = [pscustomobject]@{ MetricIndex = $N; Id = "/r/$N"; MetricName = 'm'; Aggregation = 'Maximum'; Interval = '1:00:00'; Measure = 'Maximum'; StartTime = $using:Utc; EndTime = $using:Utc; Series = 'true'; Service = 's'; Name = 'n' }
            Add-MetricRecord -Def $Def -Request ([pscustomobject]@{ Succeeded = $true; Outcome = 'Success'; Attempts = 1; NotFound = $false }) -MetricQuery ([pscustomobject]@{ Data = @(1..5 | ForEach-Object { [pscustomobject]@{ Maximum = [double]$N } }) })
            $true
        } -ThrottleLimit 8 | ForEach-Object { Save-RdaMetricsProgress -Progress $Progress -IfDue }
        Save-RdaMetricsProgress -Progress $Progress
        $Kept = @(Get-RdaMetricsProgressFile -Progress $Progress -Kind 'part' | ForEach-Object { foreach ($Answer in (Read-RdaMetricsProgressFile -File $_).Data.Answers) { , $Answer } })
        $Kept.Count | Should -Be 3000
        @($Kept | ForEach-Object { $_[0] } | Select-Object -Unique).Count | Should -Be 3000
        $ByKey = @{}
        foreach ($N in 1..3000) { $ByKey[(Get-RdaMetricsProgressKey -Def ([pscustomobject]@{ Id = "/r/$N"; MetricName = 'm'; Aggregation = 'Maximum'; Interval = '1:00:00'; Measure = 'Maximum'; StartTime = $Utc; EndTime = $Utc; Series = 'true' }))] = $N }
        @($Kept | Where-Object { $N = $ByKey[[string]$_[0]]; $_.Count -ne 6 -or $_[1] -ne $N -or $_[2] -ne $N -or $_[3] -ne 5 -or $_[4] -ne 5 -or @($_[5]).Count -ne 5 }).Count | Should -Be 0
    }
}

Describe 'The time limit of the run between two batches' {
    AfterEach { $Global:RdaNetworkDown = $false }

    It 'ends the step only when the limit is over, this start saved a part and Azure can be reached: <Case>' -TestCases @(
        @{ Case = 'all three'; Minutes = -1; Parts = 1; Down = $false; Ends = $true },
        @{ Case = 'no limit'; Minutes = $null; Parts = 1; Down = $false; Ends = $false },
        @{ Case = 'not over'; Minutes = 5; Parts = 1; Down = $false; Ends = $false },
        @{ Case = 'no part saved'; Minutes = -1; Parts = 0; Down = $false; Ends = $false },
        @{ Case = 'Azure not reached'; Minutes = -1; Parts = 1; Down = $true; Ends = $false }
    ) {
        param($Case, $Minutes, $Parts, $Down, $Ends)
        $Limit = if ($null -ne $Minutes) { [datetime]::UtcNow.AddMinutes($Minutes) } else { $null }
        $Progress = New-RdaMetricsProgress -Folder (Join-Path $TestDrive 'none') -SubscriptionId $script:SubId -LookbackDays 31 -TimeLimitEnd $Limit
        $Progress.Parts = $Parts
        $Global:RdaNetworkDown = $Down
        $Ended = $null
        try { Stop-RdaMetricsAtTimeLimit -Progress $Progress } catch { $Ended = $_ }
        ($null -ne $Ended -and (Test-RdaTimeLimitStop -ErrorRecord $Ended)) | Should -Be $Ends
    }

    It 'takes no other error for that end' {
        $Other = try { throw 'The time limit of the run is over' } catch { $_ }
        Test-RdaTimeLimitStop -ErrorRecord $Other | Should -BeFalse
    }
}

Describe 'Removing the kept answers' {
    BeforeEach {
        New-Case
        $script:Inventory = Split-Path $script:Folder -Parent
        $null = Invoke-Start @(New-Resource 'disk-001')
        # An earlier run's folder of the same or of another run key. It is made in
        # a place of its own, as a start removes the other folders of its key.
        function New-Other([string]$Key, [int]$DaysOld = 0, [switch]$NoMarker)
        {
            $Own = $script:Folder
            $Place = Join-Path $script:Inventory ('made-{0}' -f [guid]::NewGuid().ToString('N'))
            $script:Folder = Join-Path $Place ('.metrics-progress-{0}-{1}' -f $Key, [guid]::NewGuid())
            $null = Invoke-Start @(New-Resource 'disk-001')
            $Made = Join-Path $script:Inventory (Split-Path $script:Folder -Leaf)
            [System.IO.Directory]::Move($script:Folder, $Made)
            Remove-Item -LiteralPath $Place
            $script:Folder = $Own
            if ($NoMarker) { Remove-Item -LiteralPath (Join-Path $Made 'metrics-progress.json') }
            if ($DaysOld -gt 0) { foreach ($Item in @(Get-ChildItem -LiteralPath $Made -Recurse) + @(Get-Item -LiteralPath $Made -Force)) { $Item.LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-$DaysOld) } }
            $Made
        }
    }

    It 'removes one subscription, or the whole folder' {
        Remove-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId.ToUpperInvariant()
        Test-Path -LiteralPath (Get-SubFolder) | Should -BeFalse
        Test-Path -LiteralPath $script:Folder | Should -BeTrue
        Remove-RdaMetricsProgress -Folder $script:Folder
        Test-Path -LiteralPath $script:Folder | Should -BeFalse
    }

    It 'a new run removes the folder of an earlier run of its key at once, and of another key after 90 days' {
        $Earlier = New-Other '0123456789ab'
        $OtherNew = New-Other 'ba9876543210'
        $OtherOld = New-Other 'ba9876543210' -DaysOld 91
        $null = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
        Test-Path -LiteralPath $Earlier | Should -BeFalse
        Test-Path -LiteralPath $OtherOld | Should -BeFalse
        Test-Path -LiteralPath $OtherNew | Should -BeTrue
        Test-Path -LiteralPath (Get-SubFolder) | Should -BeTrue
    }

    It 'removes the folder of a run that was killed before its marker was written, when it is <Holds>' -TestCases @(
        @{ Holds = 'empty' }, @{ Holds = 'holding a file under its temporary name' }
    ) {
        param($Holds)
        $New = {
            param([string]$Key, [int]$DaysOld)
            $Made = Join-Path $script:Inventory ('.metrics-progress-{0}-{1}' -f $Key, [guid]::NewGuid())
            $null = New-Item -ItemType Directory -Path $Made
            if ($Holds -ne 'empty') { Set-Content -LiteralPath (Join-Path $Made ('write-{0}.tmp' -f ('c' * 32))) -Value '{' }
            foreach ($Item in @(Get-ChildItem -LiteralPath $Made) + @(Get-Item -LiteralPath $Made -Force)) { $Item.LastWriteTimeUtc = [datetime]::UtcNow.AddDays(-$DaysOld) }
            $Made
        }
        $Earlier = & $New '0123456789ab' 0
        $OtherNew = & $New 'ba9876543210' 0
        $OtherOld = & $New 'ba9876543210' 91
        $null = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
        Test-Path -LiteralPath $Earlier | Should -BeFalse
        Test-Path -LiteralPath $OtherOld | Should -BeFalse
        Test-Path -LiteralPath $OtherNew | Should -BeTrue -Because 'another run can be about to write its marker'
        # What the run whose folder it is does for one subscription, and at its clean end.
        Remove-RdaMetricsProgress -Folder $OtherNew -SubscriptionId $script:SubId
        Test-Path -LiteralPath $OtherNew | Should -BeTrue
        Remove-RdaMetricsProgress -Folder $OtherNew
        Test-Path -LiteralPath $OtherNew | Should -BeFalse
    }

    It 'leaves a folder without its marker that holds anything else: <What>' -TestCases @(
        @{ What = 'a file of another name'; Type = 'File' }, @{ What = 'a folder'; Type = 'Directory' }
    ) {
        param($What, $Type)
        $Made = Join-Path $script:Inventory ('.metrics-progress-0123456789ab-{0}' -f [guid]::NewGuid())
        $null = New-Item -ItemType Directory -Path $Made
        Set-Content -LiteralPath (Join-Path $Made ('write-{0}.tmp' -f ('c' * 32))) -Value '{'
        $null = New-Item -ItemType $Type -Path (Join-Path $Made 'notes')
        Remove-RdaMetricsProgress -Folder $Made
        @(Get-ChildItem -LiteralPath $Made).Count | Should -Be 2 -Because $What
    }

    It 'writes its marker before it makes the folder of a subscription' {
        Remove-RdaMetricsProgress -Folder $script:Folder
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Folder 'metrics-progress.json')
        $Progress = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
        { Write-RdaMetricsProgressFile -Progress $Progress -Kind 'part' -Count 1 -Data @{ Answers = @() } } | Should -Throw
        Test-Path -LiteralPath (Get-SubFolder) | Should -BeFalse
    }

    It 'leaves what is not its own: a folder of a near name, one without its marker, and a file of another name' {
        $Near = Join-Path $script:Inventory '.metrics-progress-0123456789ab-copy'
        New-Item -ItemType Directory -Path $Near | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:Folder 'metrics-progress.json') -Destination $Near
        $Unmarked = New-Other '0123456789ab' -NoMarker
        $WithForeign = New-Other '0123456789ab'
        $Foreign = Join-Path (Get-ChildItem -LiteralPath $WithForeign -Directory)[0].FullName 'notes.txt'
        Set-Content -LiteralPath $Foreign -Value 'kept'
        $null = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
        Test-Path -LiteralPath (Join-Path $Near 'metrics-progress.json') | Should -BeTrue
        @(Get-ChildItem -LiteralPath $Unmarked -Recurse -File).Count | Should -Be 2
        Get-Content -LiteralPath $Foreign | Should -BeExactly 'kept'
        @(Get-ChildItem -LiteralPath (Split-Path $Foreign -Parent)).Count | Should -Be 1 -Because 'only its own files go'
    }

    It 'never follows a link: <Where>' -Skip:$IsWindows -TestCases @(
        @{ Where = 'the folder of a run' }, @{ Where = 'the folder of a subscription' }, @{ Where = 'a kept file' }
    ) {
        param($Where)
        $Target = New-Other 'ba9876543210'
        $Before = @(Get-ChildItem -LiteralPath $Target -Recurse -File | ForEach-Object { $_.FullName })
        $TargetSub = (Get-ChildItem -LiteralPath $Target -Directory)[0].FullName
        $Link = switch -Wildcard ($Where)
        {
            '*of a run' { Join-Path $script:Inventory ('.metrics-progress-0123456789ab-{0}' -f [guid]::NewGuid()) }
            '*subscription' { Join-Path $script:Folder ('a' * 32) }
            default { Join-Path (Get-SubFolder) ('part-1-{0}.json.gz' -f ('b' * 32)) }
        }
        $To = switch -Wildcard ($Where) { '*of a run' { $Target } '*subscription' { $TargetSub } default { $Before[0] } }
        New-Item -ItemType SymbolicLink -Path $Link -Target $To | Out-Null
        $null = New-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId -LookbackDays 31
        Remove-RdaMetricsProgress -Folder $script:Folder
        Remove-RdaMetricsProgress -Folder $Link
        @(Get-ChildItem -LiteralPath $Target -Recurse -File | ForEach-Object { $_.FullName }) | Should -Be $Before
        (Get-Item -LiteralPath $Link -Force).LinkType | Should -Be 'SymbolicLink'
    }

    It 'refuses a run folder that is a link to a folder whose marker holds the name of the link: what is behind it stays' -Skip:$IsWindows {
        $Moved = Join-Path $script:Inventory 'moved'
        [System.IO.Directory]::Move($script:Folder, $Moved)
        $null = New-Item -ItemType SymbolicLink -Path $script:Folder -Target $Moved
        $Before = @(Get-ChildItem -LiteralPath $Moved -Recurse -File | ForEach-Object { '{0} {1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName).Hash })
        $Before.Count | Should -Be 3
        (Get-Content -LiteralPath (Join-Path $Moved 'metrics-progress.json') -Raw | ConvertFrom-Json).Folder | Should -BeExactly (Split-Path $script:Folder -Leaf)
        $Next = Invoke-Start @(New-Resource 'disk-001')
        $Next.Calls.Count | Should -Be 1 -Because 'nothing behind the link is read'
        Remove-RdaMetricsProgress -Folder $script:Folder -SubscriptionId $script:SubId
        Remove-RdaMetricsProgress -Folder $script:Folder
        @(Get-ChildItem -LiteralPath $Moved -Recurse -File | ForEach-Object { '{0} {1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName).Hash }) | Should -Be $Before
        (Get-Item -LiteralPath $script:Folder -Force).LinkType | Should -Be 'SymbolicLink'
    }

    It 'names no folder for a run without a run id of the usual form' {
        Get-RdaMetricsProgressPath -InventoryRoot $script:Inventory -Key '0123456789ab' -RunId '' | Should -BeExactly ''
        Get-RdaMetricsProgressPath -InventoryRoot $script:Inventory -Key '0123456789ab' -RunId '../elsewhere' | Should -BeExactly ''
    }
}

Describe 'The estimate at the start of a run' {
    It 'takes the kept requests off, and counts them again when they will not be used' {
        New-Case
        $null = Invoke-Start (New-Estate) -StopAtBatch 2 -Killed
        Get-RdaMetricsProgressRequestCount -Folder $script:Folder -SubscriptionId $script:SubId | Should -Be 63
        Get-RdaMetricsProgressRequestCount -Folder $script:Folder -SubscriptionId ([guid]::NewGuid().ToString()) | Should -Be 0
        Mock Get-RdaMetricsRequestEstimate { [pscustomobject]@{ Skipped = $null; Subscriptions = @([pscustomobject]@{ SubscriptionId = $script:SubId; Requests = [long]71; BatchRequests = [long]3 }) } }
        $Say = { param([bool]$Batch) [string](Write-RdaMetricsEstimate -SubscriptionIds $script:SubId -MetricsScript $script:MetricsScript -UseBatchMetrics $Batch -MetricsProgressFolder $script:Folder 6>&1) }
        & $Say $false | Should -BeLike 'Metrics: about 8 Azure Monitor requests in 1 subscription*'
        Mock Get-RdaMetricsProgressTool { 'f' * 32 }
        & $Say $false | Should -BeLike 'Metrics: about 71 Azure Monitor requests in 1 subscription*'
        Get-RdaMetricsProgressRequestCount -Folder $script:Folder -SubscriptionId $script:SubId | Should -Be 0
    }
}
