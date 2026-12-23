#Requires -Version 7.2
# =============================================================================
# MarketplaceMask.Tests.ps1
#
# Protect-RdaReport.ps1 and the consumption file's Marketplace columns: the
# offline mask takes a plain report in the 15 columns of an older version and
# masks its rows as it masks the same rows in 17 columns; it writes a
# Marketplace row with no id, and counts the rows whose usage is not counted,
# as a live -Obfuscate run does; and it refuses tags or a deployment type on a
# row that is not a Marketplace row, and tags that are not the shape a run
# writes.
#
# Offline: the synthetic estate (Tests/Helpers/SyntheticReportZip.ps1), run by
# the real ResourceInventory.ps1 in a child pwsh, and the mask run the same
# way. Each case edits the consumption file of a copy of the plain report zip.
# Placeholder ids and generic names only.
#
# Run with: Invoke-Pester ./Tests/MarketplaceMask.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:Pwsh = (Get-Process -Id $PID).Path
    . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:Plain = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain
    $script:PlainMp = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain -Marketplace
    foreach ($Fixture in $script:Plain, $script:PlainMp)
    {
        if ($Fixture.Exit -ne 0 -or -not $Fixture.ZipPath) { throw ('The synthetic plain run ended {0}: {1}' -f $Fixture.Exit, $Fixture.Console) }
    }
    $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaMarketplaceMask_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $script:Work
    $script:TokenText = (Get-RdaTokenPattern).TrimStart('^').TrimEnd('$')
    $script:MarketplaceHeader = '"InstanceData","MeterCategory","MeterId","MeterName","MeterRegion","MeterSubCategory","Quantity","Unit","UsageStartTime","UsageEndTime","ResourceId","ResourceLocation","ConsumptionMeter","ReservationId","ReservationOrderId","Tags","DeploymentSku"'

    # The text of the consumption file in a report zip.
    function script:Get-ConsumptionText([string]$Zip)
    {
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip)
        try
        {
            $Entry = @($Archive.Entries | Where-Object { $_.FullName -like 'Consumption_*.csv' })[0]
            $Reader = [System.IO.StreamReader]::new($Entry.Open())
            try { return $Reader.ReadToEnd() } finally { $Reader.Dispose() }
        }
        finally { $Archive.Dispose() }
    }

    # A copy of the report zip $Zip, under the same name in a folder of its own,
    # whose consumption file is the text & $Edit gives for its lines.
    function script:New-EditedReport([string]$Zip, [string]$Name, [scriptblock]$Edit)
    {
        $Dir = Join-Path $script:Work $Name
        $null = New-Item -ItemType Directory -Path $Dir
        $Copy = Join-Path $Dir (Split-Path -Path $Zip -Leaf)
        Copy-Item -LiteralPath $Zip -Destination $Copy
        $Archive = [System.IO.Compression.ZipFile]::Open($Copy, [System.IO.Compression.ZipArchiveMode]::Update)
        try
        {
            $Entry = @($Archive.Entries | Where-Object { $_.FullName -like 'Consumption_*.csv' })[0]
            $Reader = [System.IO.StreamReader]::new($Entry.Open())
            try { $Text = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
            $Lines = [string[]]($Text -split "`n")
            $NewText = [string](& $Edit $Lines)
            $FullName = $Entry.FullName
            $Entry.Delete()
            $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry($FullName).Open(), [System.Text.UTF8Encoding]::new($false))
            try { $Writer.Write($NewText) } finally { $Writer.Dispose() }
        }
        finally { $Archive.Dispose() }
        return $Copy
    }

    # The line $Line of a consumption file (header $Header) with its cells set
    # from $Set, written back as one CSV line.
    function script:Set-CsvLine([string]$Header, [string]$Line, [hashtable]$Set)
    {
        $Row = @(($Header.TrimEnd("`r"), $Line.TrimEnd("`r")) | ConvertFrom-Csv)[0]
        foreach ($Key in $Set.Keys) { $Row.$Key = $Set[$Key] }
        $End = if ($Line.EndsWith("`r")) { "`r" } else { '' }
        return (@($Row | ConvertTo-Csv)[1] + $End)
    }

    # Runs the mask on $Zip into a new folder; its exit code, console lines, and
    # the masked report zip.
    function script:Invoke-Mask([string]$Zip, [string]$Name)
    {
        $Out = Join-Path $script:Work ($Name + '-masked')
        $Text = @(& $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Protect-RdaReport.ps1') -Path $Zip -OutputDirectory $Out 2>&1 | ForEach-Object { [string]$_ })
        $Exit = $LASTEXITCODE
        $Folder = @(Get-ChildItem -LiteralPath $Out -Directory -ErrorAction SilentlyContinue)[0]
        $Masked = if ($null -ne $Folder) { @(Get-ChildItem -LiteralPath $Folder.FullName -Filter 'ResourcesReport_*.zip')[0].FullName } else { $null }
        [pscustomobject]@{ ExitCode = $Exit; Text = $Text; Zip = $Masked }
    }

    # The lines of a consumption text, tokens written as <t>, no empty last line.
    function script:Get-TokenFreeLines([string]$Text)
    {
        @($Text -split "`r?`n" | Where-Object { $_ -ne '' } | ForEach-Object { $_ -replace $script:TokenText, '<t>' })
    }
}

AfterAll {
    Remove-RdaTestReportZip $script:Plain
    Remove-RdaTestReportZip $script:PlainMp
    if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Protect-RdaReport.ps1 and a plain report in the older 15 columns' {
    It 'masks its rows as it masks the same rows in 17 columns, and keeps its 15 columns' {
        $Old = New-EditedReport -Zip $script:Plain.ZipPath -Name 'columns15' -Edit {
            param([string[]]$Lines)
            $Lines[0].TrimEnd("`r").TrimStart([char]0xFEFF) | Should -BeExactly $script:MarketplaceHeader
            @(for ($I = 0; $I -lt $Lines.Count; $I++)
                {
                    $L = $Lines[$I]
                    if ($I -eq 0) { $L -replace ',"Tags","DeploymentSku"(\r?)$', '$1' }
                    elseif ($L -eq '') { $L }
                    elseif ($L.TrimEnd("`r").EndsWith(',,')) { $L -replace ',,(\r?)$', '$1' }
                    else { throw ('plain consumption line {0} does not end with two empty cells' -f ($I + 1)) }
                }) -join "`n"
        }
        $New = script:Invoke-Mask -Zip $script:Plain.ZipPath -Name 'columns17'
        $Older = script:Invoke-Mask -Zip $Old -Name 'columns15'

        $New.ExitCode | Should -Be 0 -Because ($New.Text -join ' | ')
        $Older.ExitCode | Should -Be 0 -Because ($Older.Text -join ' | ')
        $NewLines = script:Get-TokenFreeLines (script:Get-ConsumptionText $New.Zip)
        $OldLines = script:Get-TokenFreeLines (script:Get-ConsumptionText $Older.Zip)
        $OldLines.Count | Should -Be $NewLines.Count
        $OldLines[0] | Should -BeExactly ($NewLines[0] -replace ',"Tags","DeploymentSku"$', '')
        for ($I = 1; $I -lt $NewLines.Count; $I++)
        {
            $OldLines[$I] | Should -BeExactly ($NewLines[$I] -replace ',,$', '') -Because ('line {0} of the consumption file' -f ($I + 1))
        }
    }
}

Describe 'Protect-RdaReport.ps1 writes a Marketplace row as a live -Obfuscate run writes it' {
    It 'keeps the empty id of a Marketplace row with no instanceId, and does not name it as a row whose usage is not counted' {
        $Edited = New-EditedReport -Zip $script:PlainMp.ZipPath -Name 'noid' -Edit {
            param([string[]]$Lines)
            $At = @(for ($I = 1; $I -lt $Lines.Count; $I++) { if ($Lines[$I] -match '^"[^"]*(""[^"]*)*","SaaS",') { $I } })
            $At.Count | Should -Be 1
            # A record with no instanceId, and a negative quantity: a live run writes
            # its id and region empty and counts neither (GetResorceConsumption).
            $Lines[$At[0]] = script:Set-CsvLine -Header $Lines[0] -Line $Lines[$At[0]] -Set @{
                InstanceData = '{"Microsoft.Resources":{"ResourceUri":"","Location":"","additionalInfo":{}}}'
                ResourceId = ''; ResourceLocation = ''; Quantity = '-1.5'
            }
            $Lines -join "`n"
        }

        $Run = script:Invoke-Mask -Zip $Edited -Name 'noid'

        $Run.ExitCode | Should -Be 0 -Because ($Run.Text -join ' | ')
        $Rows = @((script:Get-ConsumptionText $Run.Zip) | ConvertFrom-Csv | Where-Object { $_.MeterCategory -ceq 'SaaS' })
        $Rows.Count | Should -Be 1
        $Rows[0].ResourceId | Should -BeExactly ''
        $Rows[0].InstanceData | Should -BeExactly '{"Microsoft.Resources":{"ResourceUri":"","Location":"","additionalInfo":{}}}'
        $Rows[0].Quantity | Should -BeExactly '-1.5'
        $Rows[0].Tags | Should -BeExactly '{"model":"claude-sonnet-5","usage_type":"input-tokens"}'
        @($Run.Text | Where-Object { $_ -like '*is not counted*' }).Count | Should -Be 0 -Because ($Run.Text -join ' | ')
    }
}

Describe 'Protect-RdaReport.ps1 refuses tags a run does not write' {
    It 'refuses <Case>' -ForEach @(
        @{ Case = 'tags on a usage row'; Report = 'Plain'; Kind = 'Usage'; Set = @{ Tags = '{"model":"x"}' }; Refusal = '*has tags or a deployment type, which only a Marketplace row has*' }
        @{ Case = 'a deployment type on a usage row'; Report = 'Plain'; Kind = 'Usage'; Set = @{ DeploymentSku = 'GlobalStandard' }; Refusal = '*has tags or a deployment type, which only a Marketplace row has*' }
        @{ Case = 'tags on a SaaS usage row with a full additionalInfo and no meter'; Report = 'Plain'; Kind = 'UsageNoMeter'; Set = @{ MeterCategory = 'SaaS'; Tags = '{"model":"x","usage_type":"y"}' }; Refusal = '*has tags or a deployment type, which only a Marketplace row has*' }
        @{ Case = 'Marketplace tags with a value that is not text'; Report = 'PlainMp'; Kind = 'SaaS'; Set = @{ Tags = '{"model":1}' }; Refusal = '*has tags that are not the shape a run writes*' }
    ) {
        $Fixture = if ($Report -eq 'PlainMp') { $script:PlainMp } else { $script:Plain }
        $script:EditSet = $Set
        $script:EditKind = $Kind
        $Name = 'refuse-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $Edited = New-EditedReport -Zip $Fixture.ZipPath -Name $Name -Edit {
            param([string[]]$Lines)
            $Rows = @(($Lines | Where-Object { $_ -ne '' } | ForEach-Object { $_.TrimEnd("`r") }) | ConvertFrom-Csv)
            # The Marketplace row, or a usage row with a meter and no reservation.
            $At = if ($script:EditKind -eq 'SaaS') { @(for ($I = 0; $I -lt $Rows.Count; $I++) { if ($Rows[$I].MeterCategory -ceq 'SaaS') { $I } }) }
            else { @(for ($I = 0; $I -lt $Rows.Count; $I++) { $R = $Rows[$I]; if ($R.MeterCategory -cne 'SaaS' -and $R.MeterId -cne '' -and $R.ReservationId -ceq '' -and $R.ReservationOrderId -ceq '') { $I } }) }
            $At.Count | Should -BeGreaterThan 0
            $Set = $script:EditSet.Clone()
            if ($script:EditKind -eq 'UsageNoMeter')
            {
                # No meter of its own either, in the cell and in its additionalInfo
                # alike, so only its full additionalInfo tells it from a Marketplace row.
                $Instance = $Rows[$At[0]].InstanceData | ConvertFrom-Json
                $Instance.'Microsoft.Resources'.additionalInfo.ConsumptionMeter = ''
                $Set['InstanceData'] = $Instance | ConvertTo-Json -Compress -Depth 5
                $Set['ConsumptionMeter'] = ''
            }
            $Lines[$At[0] + 1] = script:Set-CsvLine -Header $Lines[0] -Line $Lines[$At[0] + 1] -Set $Set
            $Lines -join "`n"
        }

        $Run = script:Invoke-Mask -Zip $Edited -Name $Name

        $Run.ExitCode | Should -Be 1 -Because ($Run.Text -join ' | ')
        @($Run.Text | Where-Object { $_ -like $Refusal }).Count | Should -Be 1 -Because ($Run.Text -join ' | ')
    }
}
