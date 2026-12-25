# A data file that the disk had no room for is never in a report that counts as whole
# Run with: Invoke-Pester ./Tests/DirectRunFullDisk.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Set-Content, Out-File and Export-Csv say nothing when the disk is full and the last part
# of the text is still in their buffer: the error comes when the file is closed, where it is
# lost. A data file then has no end, or is empty, and when there is room again before the
# zip is made the run would end with exit 0 and a report without those rows. So each data
# file is written by Write-RdaDataFile (whole under its name, or not there) or, row by row,
# by Export-CsvRow (each call adds all its rows, or none), and both throw the reason.
#
# The whole runs are the REAL ResourceInventory.ps1 in a child pwsh, offline
# (Tests/Helpers/PlantedRun.ps1). prlimit gives the process a file size limit just for the
# one write, as a disk that fills up and has room again after it. Linux only.

BeforeDiscovery {
    $script:HasFullDevice = $IsLinux -and (Test-Path -LiteralPath '/dev/full')
    $script:HasSizeLimit = $IsLinux -and [bool](Get-Command -Name prlimit -CommandType Application -ErrorAction Ignore) -and [bool](Get-Command -Name bash -CommandType Application -ErrorAction Ignore)

    $Main = 'ResourceInventory.ps1'
    $Stopped = 'The run stopped on an error at line \d+ of Common\.Functions\.ps1: \S+ was not written: '
    $NoReport = 'No report was written: the run stopped before its end\. See the error above, fix the cause and re-run\.$'
    $NoZip = 'No report was written: \S+\.zip was not created\. See the errors above, fix the cause and re-run\.$'
    # Write: the text of the write, in the file once; Room: the bytes there is room for.
    $script:Files = @(
        @{ Data = 'the consumption file of a run with -SkipConsumption'; File = $Main; Write = 'Write-RdaDataFile -Path $Global:ConsumptionFileCsv -Text "InstanceData,'; Room = '20'; More = @('-SkipConsumption'); Says = $Stopped; Last = $NoReport }
        @{ Data = 'the metrics file of a run with -SkipMetrics'; File = $Main; Write = "if (`$SkipMetrics.IsPresent)`n{`n    Write-RdaDataFile -Path `$Global:MetricsJsonFile"; Room = '5'; More = @('-SkipMetrics'); Says = $Stopped; Last = $NoReport }
        @{ Data = 'the metrics file of a run with no metric'; File = $Main; Write = '        Write-RdaDataFile -Path $Global:MetricsJsonFile'; Room = '5'; More = @(); Says = $Stopped; Last = $NoReport }
        @{ Data = 'a part of the metrics'; File = 'Extension/Metrics.ps1'; Write = 'Write-RdaDataFile -Path $OutputPath'; Room = '10'; More = @('-UseBatchMetrics'); Says = 'The collection stopped before its end, so this run makes no report: '; Last = $NoZip }
        @{ Data = 'the obfuscation dictionary'; File = $Main; Write = 'Write-RdaDataFile -Path $Global:DictionaryFile'; Room = '10'; More = @('-Obfuscate'); Says = $Stopped; Last = $NoReport }
        @{ Data = 'the HTML report'; File = 'Extension/Summary.ps1'; Write = 'Write-RdaDataFile -Path $HtmlFile'; Room = '[System.Text.Encoding]::UTF8.GetByteCount($Html) - 10'; More = @(); Says = 'HTML report generation FAILED: \S+\.html was not written: '; Last = $NoZip }
        @{ Data = 'the inventory'; File = $Main; Write = 'Write-InventoryJson -InputObject $Global:SmaResources'; Room = '10'; More = @(); Says = 'Inventory write FAILED: \S+ was not written: '; Last = $NoZip }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers/PlantedRun.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $script:Folder = New-PlantedRunFolder
    $script:SubA = '12345678-1234-1234-1234-123456789012'
    $script:SubB = '12345678-1234-1234-1234-123456789013'
    $script:Append = 'Export-CsvRow -LiteralPath $Global:ConsumptionFileCsv'

    # The run with room for $Room bytes in a file while the line with $Write runs, when $When is true.
    function Invoke-FullDiskRun
    {
        param([string]$File = 'ResourceInventory.ps1', [string]$Write, [string]$Room, [string]$When = '$true', [string[]]$More = @())
        $Text = [System.IO.File]::ReadAllText((Join-Path $script:Folder.RepoRoot $File))
        $At = $Text.IndexOf($Write, [System.StringComparison]::Ordinal)
        if ($At -lt 0) { throw "This text is not in ${File}: $Write" }
        $LineStart = $Text.LastIndexOf("`n", $At + $Write.Length - 1) + 1
        $Line = $Text.Substring($LineStart, $Text.IndexOf("`n", $At + $Write.Length) - $LineStart)
        $Limited = "if ($When) { `$null = & prlimit --pid `$PID ('--fsize={0}:' -f [int64]($Room)) }`ntry { $Line } finally { `$null = & prlimit --pid `$PID '--fsize=unlimited:' }"
        $From = [System.Math]::Min($At, $LineStart)
        $Find = $Text.Substring($From, $LineStart + $Line.Length - $From)
        Invoke-PlantedRun -Folder $script:Folder -File $File -Find $Find -Replace ($Find.Substring(0, $LineStart - $From) + $Limited) -More $More
    }
}

AfterAll {
    if ($script:Folder -and (Test-Path -LiteralPath $script:Folder.WorkDir)) { Remove-Item -LiteralPath $script:Folder.WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Direct run whose disk has no room for <Data>' -Skip:(-not $script:HasSizeLimit) -ForEach $script:Files {
    It 'names the error, makes no report and exits 2' {
        $Run = Invoke-FullDiskRun -File $File -Write $Write -Room $Room -More $More
        $Run.Console | Should -Match ('(?m)' + $Says + '.*(too large|limit)')
        $Run.Last | Should -Match $Last
        $Run.Zips | Should -HaveCount 0
        @(Get-ChildItem -LiteralPath $Run.Out -Filter '*.tmp') | Should -HaveCount 0
        $Run.Exit | Should -Be 2
    }
}

Describe 'Direct run whose disk has no room for a page of the consumption file' -Skip:(-not $script:HasSizeLimit) {
    It 'names the subscription as incomplete, exits 3 and leaves the file whole up to that page' {
        $Room = '(Get-Item -LiteralPath $Global:ConsumptionFileCsv).Length + 5'
        $Run = Invoke-FullDiskRun -Write $script:Append -Room $Room -When "`$sub.Id -eq '$script:SubB'" -More '-AllSubs', '-SubIds', ($script:SubA + ',' + $script:SubB)
        $Run.Console | Should -Match 'Consumption query failed for Demo Subscription 2: .*(too large|limit).* \(stopped at consumption page 1, after 0 record\(s\); this subscription''s consumption is INCOMPLETE\)'
        $Run.Console | Should -Match ('(?m)^  - Demo Subscription 2 \({0}\)$' -f $script:SubB)
        $Run.Zips | Should -HaveCount 1
        $File = @(Get-ChildItem -LiteralPath $Run.Out -Filter 'Consumption_*.csv' -File)[0].FullName
        $Lines = [System.IO.File]::ReadAllText($File).Split([Environment]::NewLine)
        $Lines | Should -HaveCount 3
        $Lines[2] | Should -BeExactly ''
        $Run.Exit | Should -Be 3
    }
}

Describe 'Direct run whose disk gives its error only when it is told to keep the file' -Skip:$IsWindows {
    It 'names the subscription as incomplete and exits 3' {
        $Run = Invoke-PlantedRun -Folder $script:Folder -File 'Functions/Common.Functions.ps1' -Find 'if ($ToDisk) { $File.Flush($true) }' -Replace 'if ($ToDisk) { throw ''planted disk error'' }'
        $Run.Console | Should -Match 'Consumption query failed for Demo Subscription 1: planted disk error \(the consumption phase stopped before its end'
        $Run.Exit | Should -Be 3
    }
}

Describe 'Write-RdaDataFile' {
    It 'writes the bytes Set-Content writes, over a longer file' {
        $Want = Join-Path $TestDrive 'want.txt'
        $Got = Join-Path $TestDrive 'got [1].txt'
        $Text = "a`r`nb$([char]0xE9)`n"
        [System.IO.File]::WriteAllText($Got, 'old ' * 100)
        Set-Content -LiteralPath $Want -Value $Text -Encoding utf8
        Write-RdaDataFile -Path $Got -Text $Text
        [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Got)) | Should -BeExactly ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Want)))
    }

    It 'throws, keeps the file that was there and leaves no temporary file when the write fails' {
        $Path = Join-Path $TestDrive 'kept.txt'
        [System.IO.File]::WriteAllText($Path, 'good')
        Mock Write-RdaTextFile { [System.IO.File]::WriteAllText($Path, 'cut'); throw 'stand-in: disk full' }
        { Write-RdaDataFile -Path $Path -Text 'x' } | Should -Throw ('{0} was not written: stand-in: disk full' -f $Path)
        [System.IO.File]::ReadAllText($Path) | Should -BeExactly 'good'
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '*.tmp') | Should -HaveCount 0
    }
}

Describe 'Export-CsvRow' {
    It 'writes the bytes Export-Csv -Append writes: <Case>' -ForEach @(
        @{ Case = 'two pages in a new file'; Start = $null; Pages = @(2, 3) }
        @{ Case = 'an empty file'; Start = ''; Pages = @(1) }
        @{ Case = 'a file with a header'; Start = '"A","B","C","D"' + [Environment]::NewLine; Pages = @(2) }
        @{ Case = 'no rows, then a page'; Start = $null; Pages = @(0, 1) }
        @{ Case = 'no rows'; Start = $null; Pages = @(0) }
        @{ Case = 'a page longer than every buffer'; Start = $null; Pages = @(5000) }
    ) {
        $Want = Join-Path $TestDrive ('want-{0}.csv' -f [guid]::NewGuid().ToString('N'))
        $Got = Join-Path $TestDrive ('got-{0} [1].csv' -f [guid]::NewGuid().ToString('N'))
        if ($null -ne $Start) { foreach ($File in $Want, $Got) { [System.IO.File]::WriteAllText($File, $Start) } }
        foreach ($Count in $Pages)
        {
            $Rows = @(for ($I = 0; $I -lt $Count; $I++) { [pscustomobject]@{ A = "a`"$I`"$([char]0xE9)"; B = $null; C = ''; D = "1,5`nx" } })
            $Rows | Export-Csv -LiteralPath $Want -Encoding utf8 -Append
            $Rows | Export-CsvRow -LiteralPath $Got
        }
        [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Got)) | Should -BeExactly ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Want)))
    }

    It 'changes nothing when it is only told to put the file on the disk' {
        $Path = Join-Path $TestDrive 'disk.csv'
        [pscustomobject]@{ A = 1 } | Export-CsvRow -LiteralPath $Path
        $Before = [System.IO.File]::ReadAllText($Path)
        $null | Export-CsvRow -LiteralPath $Path -ToDisk
        [System.IO.File]::ReadAllText($Path) | Should -BeExactly $Before
    }

    It 'throws the reason on a full disk where errors are not to stop the caller' -Skip:(-not $script:HasFullDevice) {
        $ErrorActionPreference = 'SilentlyContinue'
        $Reason = 'no error'
        try { [pscustomobject]@{ A = 1 } | Export-CsvRow -LiteralPath '/dev/full' } catch { $Reason = $_.Exception.Message }
        $Reason | Should -BeLike 'No space left on device*'
    }
}

Describe 'Write-RdaSummaryPage' {
    BeforeAll { . (Join-Path $script:Folder.RepoRoot 'Functions/AllSubHtmlSummary.Functions.ps1') }

    It 'writes the text as it is, and throws the reason on a full disk' -Skip:(-not $script:HasFullDevice) {
        $File = Join-Path $TestDrive 'page.html'
        Write-RdaSummaryPage -Path $File -Text '<p>ü</p>'
        [System.IO.File]::ReadAllBytes($File) | Should -Be ([System.Text.Encoding]::UTF8.GetBytes('<p>ü</p>'))
        { Write-RdaSummaryPage -Path '/dev/full' -Text '<p>a</p>' } | Should -Throw '*No space left on device*'
    }
}

Describe 'The writes of the data files' {
    It 'has no write in <_> that says nothing when the disk is full' -ForEach 'ResourceInventory.ps1', 'Extension/Metrics.ps1', 'Extension/Summary.ps1', 'Functions/ResourceInventory.Functions.ps1', 'Functions/AllSubHtmlSummary.Functions.ps1' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Folder.RepoRoot $_), [ref]$null, [ref]$null)
        # The probe of the output folder is no data file: it is read back at once.
        $Found = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -in 'Set-Content', 'Add-Content', 'Out-File', 'Export-Csv', 'Tee-Object' }, $true) | Where-Object { $_.Extent.Text -notlike '*$ProbePath*' })
        $Found.Extent.Text | Should -BeNullOrEmpty
    }
}
