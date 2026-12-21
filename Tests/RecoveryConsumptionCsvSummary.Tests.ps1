# Get-RdaConsumptionCsvSummary reads a consumption CSV one row at a time, so a
# file of a few million rows does not have to fit in memory. It takes the
# earliest start and the latest end by date, not by text order: text order is
# not date order for the text a run writes (12/31/2025 sorts after 1/1/2026),
# and two windows a few days apart could then give the same endpoints.

BeforeAll {
    $script:Lib = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RecoveryMerge.Functions.ps1'
    . $script:Lib
    $script:Header = '"InstanceData","MeterCategory","MeterId","MeterName","MeterRegion","MeterSubCategory","Quantity","Unit","UsageStartTime","UsageEndTime","ResourceId","ResourceLocation","ConsumptionMeter","ReservationId","ReservationOrderId"'
    function Write-TestCsv
    {
        param([string[]]$Lines)
        $Path = Join-Path ([System.IO.Path]::GetTempPath()) ('rda-stats-' + [guid]::NewGuid().ToString('N') + '.csv')
        [System.IO.File]::WriteAllLines($Path, [string[]]$Lines)
        $Path
    }
    function Get-TestRow
    {
        param([int]$Index, [string]$Start, [string]$End)
        '"x","Virtual Machines","m-' + $Index + '","D2 v5","EU West","Dv5","1.5","1 Hour","' + $Start + '","' + $End + '","/subscriptions/s/resourcegroups/rg/providers/microsoft.compute/virtualmachines/vm' + $Index + '","westeurope","","",""'
    }
    # One row per day for $Days days from $From, texts as an en-US run writes them.
    function Get-TestDayRow
    {
        param([datetime]$From, [int]$Days)
        for ($i = 0; $i -lt $Days; $i++) { Get-TestRow -Index $i -Start $From.AddDays($i).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) -End $From.AddDays($i + 1).ToString('M/d/yyyy h:mm:ss tt', [System.Globalization.CultureInfo]::InvariantCulture) }
    }
}

Describe 'Get-RdaConsumptionCsvSummary' {
    It 'counts the rows and reports the first start and the last end' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '11/2/2026 12:00:00 AM' -End '11/3/2026 12:00:00 AM'), (Get-TestRow -Index 2 -Start '11/1/2026 12:00:00 AM' -End '11/2/2026 12:00:00 AM'), (Get-TestRow -Index 3 -Start '11/2/2026 12:00:00 AM' -End '11/3/2026 12:00:00 AM'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.RowCount | Should -Be 3
            $R.MinStart | Should -BeExactly '11/1/2026 12:00:00 AM'
            $R.MaxEnd | Should -BeExactly '11/3/2026 12:00:00 AM'
            @($R.StartTimes).Count | Should -Be 2
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'gives no endpoints for a file with a header and no rows' {
        $Path = Write-TestCsv @($script:Header)
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.RowCount | Should -Be 0
            $R.MinStart | Should -BeNullOrEmpty
            $R.MaxEnd | Should -BeNullOrEmpty
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'gives the earliest start and the latest end by date when the window crosses a year' {
        $Path = Write-TestCsv (@($script:Header) + @(Get-TestDayRow -From ([datetime]'2025-12-15') -Days 30))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.RowCount | Should -Be 30
            $R.MinStart | Should -BeExactly '12/15/2025 12:00:00 AM'
            $R.MaxEnd | Should -BeExactly '1/14/2026 12:00:00 AM'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'tells apart two windows two days apart that have the same number of rows' {
        $A = Write-TestCsv (@($script:Header) + @(Get-TestDayRow -From ([datetime]'2025-12-15') -Days 30))
        $B = Write-TestCsv (@($script:Header) + @(Get-TestDayRow -From ([datetime]'2025-12-17') -Days 30))
        try
        {
            $SA = Get-RdaConsumptionCsvSummary -Path $A
            $SB = Get-RdaConsumptionCsvSummary -Path $B
            $SA.RowCount | Should -Be $SB.RowCount
            # Not the same instants, compared value by value.
            ($SA.StartTimes.Count -ne $SB.StartTimes.Count -or @(0..($SA.StartTimes.Count - 1) | Where-Object { $SA.StartTimes[$_] -ne $SB.StartTimes[$_] }).Count -gt 0) | Should -BeTrue
            $SA.MinStart | Should -Not -BeExactly $SB.MinStart
            $SA.MaxEnd | Should -Not -BeExactly $SB.MaxEnd
        }
        finally { Remove-Item -LiteralPath $A, $B -Force }
    }

    It 'gives the same window on a merge host whose culture reads dates day first (<Culture>)' -ForEach @(@{ Culture = 'en-GB' }) {
        $Path = Write-TestCsv (@($script:Header) + @(Get-TestDayRow -From ([datetime]'2025-12-15') -Days 30))
        $Old = [cultureinfo]::CurrentCulture
        try
        {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo($Culture)
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.MinStart | Should -BeExactly '12/15/2025 12:00:00 AM'
            $R.MaxEnd | Should -BeExactly '1/14/2026 12:00:00 AM'
            $R.UnreadTimes | Should -Be 0
        }
        finally { [cultureinfo]::CurrentCulture = $Old; Remove-Item -LiteralPath $Path -Force }
    }

    It 'reads a file with a byte order mark' {
        $Path = Join-Path ([System.IO.Path]::GetTempPath()) ('rda-bom-' + [guid]::NewGuid().ToString('N') + '.csv')
        [System.IO.File]::WriteAllLines($Path, @($script:Header, (Get-TestRow -Index 1 -Start '11/2/2026 12:00:00 AM' -End '11/3/2026 12:00:00 AM')), [System.Text.UTF8Encoding]::new($true))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.RowCount | Should -Be 1
            $R.MinStart | Should -BeExactly '11/2/2026 12:00:00 AM'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'counts a dotted day-first date as unread, and one date written two ways as one time' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '01.02.2026' -End '1/3/2026 12:00:00 AM'), (Get-TestRow -Index 2 -Start '1/2/2026 12:00:00 AM' -End '2026-01-03'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.UnreadTimes | Should -Be 1
            $R.MinStart | Should -BeExactly '1/2/2026 12:00:00 AM'
            @($R.EndTimes).Count | Should -Be 1
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'reads the en-US text a newer ICU writes, with U+202F before AM, as the same time' {
        $Narrow = '1/2/2026 12:00:00' + [char]0x202F + 'AM'
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start $Narrow -End '1/3/2026 12:00:00 AM'), (Get-TestRow -Index 2 -Start '1/2/2026 12:00:00 AM' -End '1/3/2026 12:00:00 AM'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.UnreadTimes | Should -Be 0
            @($R.StartTimes).Count | Should -Be 1 -Because 'one instant written two ways is one time'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'reads the en-US text with no space before AM as the same time' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '1/2/2026 12:00:00AM' -End '1/3/2026 12:00:00 AM'), (Get-TestRow -Index 2 -Start '1/2/2026 12:00:00 AM' -End '1/3/2026 12:00:00 AM'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.UnreadTimes | Should -Be 0
            @($R.StartTimes).Count | Should -Be 1 -Because 'one instant written two ways is one time'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'reads ISO times with a fraction of a second, with or without a zone offset' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '2026-01-01T00:00:00.1234567Z' -End '2026-01-02T00:00:00.5+00:00'), (Get-TestRow -Index 2 -Start '2026-01-01T00:00:00.5+00:00' -End '2026-01-02T00:00:00.5Z'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.UnreadTimes | Should -Be 0
            @($R.StartTimes).Count | Should -Be 2
            @($R.EndTimes).Count | Should -Be 1 -Because 'one instant written two ways is one time'
            $R.MinStart | Should -BeExactly '2026-01-01T00:00:00.1234567Z'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'keeps no unreadable time text while it reads the file' {
        # Every row holds two times that do not read, all different. The live heap is taken
        # at the first and at the last row, while the summary is reading.
        $script:RdaSummaryHeap = @()
        Mock Import-Csv {
            for ($i = 0; $i -lt 50000; $i++)
            {
                if ($i -eq 1 -or $i -eq 49999) { $script:RdaSummaryHeap += [System.GC]::GetTotalMemory($true) }
                [pscustomobject]@{ UsageStartTime = 'not a time ' + $i.ToString([cultureinfo]::InvariantCulture); UsageEndTime = 'not an end ' + $i.ToString([cultureinfo]::InvariantCulture) }
            }
        }
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path 'unused.csv'
            $R.RowCount | Should -Be 50000
            $R.UnreadTimes | Should -Be 100000
            # Holding the 100000 texts costs about 10 MB; holding none keeps the heap flat.
            ($script:RdaSummaryHeap[1] - $script:RdaSummaryHeap[0]) | Should -BeLessThan 3MB
        }
        finally { $script:RdaSummaryHeap = $null }
    }

    It 'reads an en-US time with a lower-case am as the same time' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '1/2/2026 12:00:00 am' -End '1/3/2026 12:00:00 AM'), (Get-TestRow -Index 2 -Start '1/2/2026 12:00:00 AM' -End '1/3/2026 12:00:00 AM'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.UnreadTimes | Should -Be 0
            @($R.StartTimes).Count | Should -Be 1
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'keeps at most the cap of distinct times, says so, and still finds the endpoints past it' {
        $From = [datetime]::new(2026, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        $Lines = for ($i = 0; $i -lt 50; $i++) { Get-TestRow -Index $i -Start $From.AddHours($i).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) -End $From.AddHours($i + 1).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) }
        $Path = Write-TestCsv (@($script:Header) + @($Lines))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path -TimeCap 10
            $R.TimesCapped | Should -BeTrue
            @($R.StartTimes).Count | Should -Be 10
            @($R.EndTimes).Count | Should -Be 10
            $R.MinStart | Should -BeExactly '2026-01-01T00:00:00Z'
            $R.MaxEnd | Should -BeExactly '2026-01-03T02:00:00Z'
            $R.UnreadTimes | Should -Be 0
            (Get-RdaConsumptionCsvSummary -Path $Path).TimesCapped | Should -BeFalse -Because 'the default cap holds 50 times'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'counts the cap in instants, not texts: two texts of one instant are one time' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '2026-01-01' -End '2026-01-02'), (Get-TestRow -Index 2 -Start '2026-01-01T00:00:00Z' -End '1/2/2026 12:00:00 AM'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path -TimeCap 1
            $R.TimesCapped | Should -BeFalse
            @($R.StartTimes).Count | Should -Be 1
            @($R.EndTimes).Count | Should -Be 1
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'gives the last new text at the latest end, past the cap as below it' {
        # The first end fills a cap of 1, so none of the texts of the latest end is kept.
        $Rows = @($script:Header, (Get-TestRow -Index 0 -Start '2026-01-01' -End '1/2/2026 12:00:00 AM'), (Get-TestRow -Index 1 -Start '2026-01-01' -End '1/3/2026 12:00:00 AM'), (Get-TestRow -Index 2 -Start '2026-01-01' -End '2026-01-03T00:00:00Z'), (Get-TestRow -Index 3 -Start '2026-01-01' -End '1/3/2026 12:00:00 AM'))
        $Path = Write-TestCsv $Rows
        try
        {
            (Get-RdaConsumptionCsvSummary -Path $Path).MaxEnd | Should -BeExactly '2026-01-03T00:00:00Z'
            (Get-RdaConsumptionCsvSummary -Path $Path -TimeCap 1).MaxEnd | Should -BeExactly '2026-01-03T00:00:00Z'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'keeps no more than the cap of read time texts while it reads the file' {
        # Every row holds two times that read, all different. The live heap is taken at the
        # first and at the last row, while the summary is reading.
        $script:RdaSummaryHeap = @()
        Mock Import-Csv {
            $From = [datetime]::new(2026, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
            for ($i = 0; $i -lt 50000; $i++)
            {
                if ($i -eq 1 -or $i -eq 49999) { $script:RdaSummaryHeap += [System.GC]::GetTotalMemory($true) }
                [pscustomobject]@{ UsageStartTime = $From.AddSeconds($i).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture); UsageEndTime = $From.AddSeconds($i + 1).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) }
            }
        }
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path 'unused.csv' -TimeCap 1000
            $R.RowCount | Should -Be 50000
            # Keeping all 100000 texts costs about 12 MB; keeping 2000 stays near flat.
            ($script:RdaSummaryHeap[1] - $script:RdaSummaryHeap[0]) | Should -BeLessThan 3MB
            $R.TimesCapped | Should -BeTrue
        }
        finally { $script:RdaSummaryHeap = $null }
    }

    It 'counts an ISO time written with a lower-case t or z as unread, and never uses it' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '2026-01-01t00:00:00z' -End '2026-01-02'), (Get-TestRow -Index 2 -Start '2026-01-01T00:00:00Z' -End '2026-01-02'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.UnreadTimes | Should -Be 1
            $R.MinStart | Should -BeExactly '2026-01-01T00:00:00Z'
            @($R.StartTimes).Count | Should -Be 1
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    # TZ sets the local zone on Linux and macOS only, so the test cannot prove the claim on Windows.
    It 'reads a time with no zone and the same time in UTC as one time, on a host in another time zone' -Skip:$IsWindows {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '2026-01-01' -End '2026-01-02T00:00:00Z'), (Get-TestRow -Index 2 -Start '2026-01-01T00:00:00+00:00' -End '1/2/2026 12:00:00 AM'))
        $OldTz = $env:TZ
        try
        {
            $env:TZ = 'America/New_York'
            [System.TimeZoneInfo]::ClearCachedData()
            [System.TimeZoneInfo]::Local.BaseUtcOffset | Should -Not -Be ([timespan]::Zero)
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            @($R.StartTimes).Count | Should -Be 1
            @($R.EndTimes).Count | Should -Be 1
        }
        finally { $env:TZ = $OldTz; [System.TimeZoneInfo]::ClearCachedData(); Remove-Item -LiteralPath $Path -Force }
    }

    It 'keeps memory flat for a large file (150000 rows)' {
        $Path = Write-TestCsv @($script:Header)
        try
        {
            $Lines = for ($i = 0; $i -lt 150000; $i++) { Get-TestRow -Index $i -Start ('11/' + (1 + ($i % 28)) + '/2026 12:00:00 AM') -End ('11/' + (2 + ($i % 28)) + '/2026 12:00:00 AM') }
            [System.IO.File]::AppendAllLines($Path, [string[]]$Lines)
            $Script = '. ''' + $script:Lib.Replace("'", "''") + '''; $r = Get-RdaConsumptionCsvSummary -Path ''' + $Path.Replace("'", "''") + '''; "{0}|{1}" -f $r.RowCount, [int]([System.Diagnostics.Process]::GetCurrentProcess().PeakWorkingSet64 / 1MB)'
            # Encoded, so no host's argument quoting (PowerShell 7.0 drops the inner double quotes) changes it.
            $Out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -EncodedCommand ([Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Script)))
            $RowCount, $PeakMb = "$Out".Trim() -split '\|'
            [int]$RowCount | Should -Be 150000
            # Holding every row costs about 650 MB here; one row at a time stays near 150 MB.
            [int]$PeakMb | Should -BeLessThan 350
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'counts an empty start or end as unread and skips it when it picks the endpoints' {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start '' -End ''), (Get-TestRow -Index 2 -Start '11/5/2026 12:00:00 AM' -End '11/6/2026 12:00:00 AM'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.MinStart | Should -BeExactly '11/5/2026 12:00:00 AM'
            $R.MaxEnd | Should -BeExactly '11/6/2026 12:00:00 AM'
            $R.UnreadTimes | Should -Be 2
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }

    It 'counts a time that does not read as a date, once per cell, and leaves it out of the endpoints: <Text>' -ForEach @(@{ Text = 'soon' }, @{ Text = '31/12/2025 00:00:00' }) {
        $Path = Write-TestCsv @($script:Header, (Get-TestRow -Index 1 -Start $Text -End '12/31/2025 12:00:00 AM'), (Get-TestRow -Index 2 -Start $Text -End '12/31/2025 12:00:00 AM'), (Get-TestRow -Index 3 -Start '12/30/2025 12:00:00 AM' -End '12/31/2025 12:00:00 AM'))
        try
        {
            $R = Get-RdaConsumptionCsvSummary -Path $Path
            $R.UnreadTimes | Should -Be 2
            $R.MinStart | Should -BeExactly '12/30/2025 12:00:00 AM'
        }
        finally { Remove-Item -LiteralPath $Path -Force }
    }
}
