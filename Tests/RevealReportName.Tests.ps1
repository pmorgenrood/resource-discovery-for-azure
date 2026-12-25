#Requires -Version 7.0
# Reveal.ps1, all-subscriptions mode, must find a report written with -ReportName. A run names its report
# zip <ReportName>_<stamp>.zip and writes ObfuscationDictionary_<ReportName>_<stamp>.json beside it
# ($Global:ZipOutputFile and $Global:DictionaryFile in ResourceInventory.ps1), ResourcesReport by default. A zip counts as a report when it is named
# ResourcesReport_* or the dictionary of its own run is beside it; a *_revealed.zip never does.

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:RevealScript = Join-Path $script:RepoRoot 'Reveal.ps1'
    $script:Pwsh = (Get-Process -Id $PID).Path

    $SubGuid = '12345678-1234-1234-1234-123456789012'   # Azure docs placeholder
    $script:TokSub = 'prod_11111111-2222-3333-4444-555555555555'
    $script:TokRg = 'nonprod_66666666-7777-8888-9999-000000000000'
    $script:TokName = 'prod_aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
    $script:TokFree = 'prod_abcdefab-cdef-abcd-efab-cdefabcdefab'

    function Write-RevealDictionary
    {
        param([string]$Path, [string]$Word)
        $Id = "/subscriptions/$SubGuid/resourceGroups/rg-$Word/providers/Microsoft.Compute/virtualMachines/vm-$Word"
        [ordered]@{
            GeneratedAt         = '2026-06-30 00:00:00'
            ResourceIdMap       = [ordered]@{}
            ResourceNameMap     = [ordered]@{ $script:TokName = $Id }
            SubscriptionMap     = [ordered]@{ $script:TokSub = $Id }
            ResourceGroupMap    = [ordered]@{ $script:TokRg = $Id }
            SubscriptionNameMap = [ordered]@{ $script:TokSub = "sub-$Word" }
            TagMap              = [ordered]@{}
            FreeTextMap         = [ordered]@{ $script:TokFree = "text-$Word" }
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding utf8
    }

    function Get-DictionaryName
    {
        # A run writes <report name>_<stamp>.zip and
        # ObfuscationDictionary_<report name>_<stamp>.json.
        param([string]$ZipName)
        'ObfuscationDictionary_' + [System.IO.Path]::GetFileNameWithoutExtension($ZipName) + '.json'
    }

    function Write-RevealZip
    {
        # Members: an inventory JSON and a consumption CSV that carry the tokens.
        param([string]$Path, [string]$Marker)
        $Stage = Join-Path $TestDrive ('stage_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Stage -Force | Out-Null
        [ordered]@{
            VirtualMachines = @(
                [ordered]@{ ID = $script:TokName; Name = $script:TokName; Subscription = $script:TokSub; ResourceGroup = $script:TokRg; Marker = $Marker }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Stage 'Inventory_Test.json') -Encoding utf8
        @([pscustomobject]@{
                ResourceId = "/subscriptions/$($script:TokSub)/resourcegroups/$($script:TokRg)/providers/microsoft.compute/virtualmachines/$($script:TokName)"
                Marker     = $Marker
            }) | Export-Csv -LiteralPath (Join-Path $Stage 'Consumption_Test.csv') -NoTypeInformation -Encoding utf8
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
        [System.IO.Compression.ZipFile]::CreateFromDirectory($Stage, $Path)
    }

    function Get-ZipContent
    {
        # Member name -> text, read straight from the archive.
        param([string]$Path)
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Map = [ordered]@{}
        $Zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
        try
        {
            foreach ($Entry in ($Zip.Entries | Sort-Object FullName))
            {
                $Reader = [System.IO.StreamReader]::new($Entry.Open())
                try { $Map[$Entry.FullName] = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
            }
        }
        finally { $Zip.Dispose() }
        return $Map
    }

    function Get-OuterZipContent
    {
        # Outer all-subscriptions zip: member name -> inner member map.
        param([string]$Path)
        $Map = [ordered]@{}
        $Ex = Join-Path $TestDrive ('outer_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Ex -Force | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($Path, $Ex)
        foreach ($Inner in (Get-ChildItem -LiteralPath $Ex -File | Sort-Object Name))
        {
            $Map[$Inner.Name] = Get-ZipContent -Path $Inner.FullName
        }
        return $Map
    }

    function Write-ReportFolder
    {
        # A folder holding one obfuscated report zip and its dictionary.
        param([string]$Folder, [string]$Word, [string]$ZipName = 'ResourcesReport_Test.zip')
        New-Item -ItemType Directory -Path $Folder -Force | Out-Null
        Write-RevealZip -Path (Join-Path $Folder $ZipName) -Marker $Word
        Write-RevealDictionary -Path (Join-Path $Folder (Get-DictionaryName $ZipName)) -Word $Word
    }

    function Invoke-RevealChild
    {
        # Run Reveal.ps1 in its own pwsh so a terminating error or exit code is contained and visible. The
        # arguments travel in a JSON file, as PowerShell on Unix glob-expands native command arguments.
        param([string[]]$Arguments)
        $Splat = [ordered]@{}
        for ($i = 0; $i -lt $Arguments.Count; $i++)
        {
            $Key = $Arguments[$i].TrimStart('-')
            if ($i + 1 -lt $Arguments.Count -and -not $Arguments[$i + 1].StartsWith('-')) { $Splat[$Key] = $Arguments[$i + 1]; $i++ }
            else { $Splat[$Key] = $true }
        }
        $ArgFile = Join-Path $TestDrive ('args_' + [guid]::NewGuid().ToString('N') + '.json')
        $Splat | ConvertTo-Json | Set-Content -LiteralPath $ArgFile -Encoding utf8
        $Command = "`$a = Get-Content -LiteralPath '$ArgFile' -Raw | ConvertFrom-Json -AsHashtable; & '$($script:RevealScript)' @a; exit `$LASTEXITCODE"
        $Encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Command))
        $Output = & $script:Pwsh -NoProfile -NonInteractive -EncodedCommand $Encoded 2>&1
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($Output | Out-String) }
    }
}

Describe 'Reveal finds a report written with -ReportName by the dictionary of its own run' {

    It 'all subscriptions: a report written with -ReportName is found by its own dictionary and revealed' {
        $Root = Join-Path $TestDrive 'custom_name'
        Write-ReportFolder -Folder (Join-Path $Root 'sub-a') -Word 'real' -ZipName 'CompanyName_20261121125000.zip'
        $Out = Join-Path $TestDrive 'custom_name.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $Got = Get-OuterZipContent -Path $Out
        @($Got.Keys) | Should -Be @('CompanyName_20261121125000.zip')
        $Got['CompanyName_20261121125000.zip']['Inventory_Test.json'] | Should -Match 'rg-real'
    }

    It 'all subscriptions: a zip with no dictionary of its own run, a revealed zip and an outer zip are not reports' {
        $Root = Join-Path $TestDrive 'custom_other_zips'
        $Sub = Join-Path $Root 'sub-a'
        Write-ReportFolder -Folder $Sub -Word 'real' -ZipName 'CompanyName_20261121125000.zip'
        Write-RevealZip -Path (Join-Path $Sub 'notes.zip') -Marker 'notes'
        Write-RevealZip -Path (Join-Path $Sub 'CompanyName_20261121125000_revealed.zip') -Marker 'old'
        Write-RevealZip -Path (Join-Path $Sub 'AllSubscriptions_Revealed_2026-11-21_12-00-00.zip') -Marker 'outer'
        $Out = Join-Path $TestDrive 'custom_other_zips.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        @((Get-OuterZipContent -Path $Out).Keys) | Should -Be @('CompanyName_20261121125000.zip')
    }

    It 'all subscriptions: a ResourcesReport_*.zip report is found with the dictionary beside it, whatever its name, and a folder that holds only its revealed copy has none' {
        $Root = Join-Path $TestDrive 'default_name'
        # A ResourcesReport_*.zip is a report with any dictionary beside it, as a folder of the wrapper's run holds.
        New-Item -ItemType Directory -Path (Join-Path $Root 'sub-a') -Force | Out-Null
        Write-RevealZip -Path (Join-Path $Root 'sub-a/ResourcesReport_Test.zip') -Marker 'alpha'
        Write-RevealDictionary -Path (Join-Path $Root 'sub-a/ObfuscationDictionary_ResourcesReport_20261121125000.json') -Word 'alpha'
        $Only = Join-Path $Root 'sub-b'
        New-Item -ItemType Directory -Path $Only -Force | Out-Null
        Write-RevealZip -Path (Join-Path $Only 'ResourcesReport_Test_revealed.zip') -Marker 'old'
        Write-RevealDictionary -Path (Join-Path $Only 'ObfuscationDictionary_ResourcesReport_Test.json') -Word 'beta'
        $Out = Join-Path $TestDrive 'default_name.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $R.Output | Should -Match 'SKIP: sub-b - no obfuscated report zip in folder'
        $Got = Get-OuterZipContent -Path $Out
        @($Got.Keys) | Should -Be @('ResourcesReport_Test.zip')
        $Got['ResourcesReport_Test.zip']['Inventory_Test.json'] | Should -Match 'rg-alpha'
    }

    It 'all subscriptions: every report of a folder is revealed, each with its own dictionary' {
        $Root = Join-Path $TestDrive 'several'
        $Sub = Join-Path $Root 'sub-a'
        # Runs into one -OutputDirectory: two default names and one -ReportName.
        Write-ReportFolder -Folder $Sub -Word 'first' -ZipName 'ResourcesReport_20261121125000.zip'
        Write-ReportFolder -Folder $Sub -Word 'second' -ZipName 'ResourcesReport_20261122125000.zip'
        Write-ReportFolder -Folder $Sub -Word 'third' -ZipName 'CompanyName_20261123125000.zip'
        $Out = Join-Path $TestDrive 'several.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-ParallelStreams', '3', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $R.Output | Should -Match 'Paired \(zip \+ dictionary\)        : 3'
        $R.Output | Should -Not -Match 'SKIP:'
        $Got = Get-OuterZipContent -Path $Out
        @($Got.Keys) | Should -Be @('CompanyName_20261123125000.zip', 'ResourcesReport_20261121125000.zip', 'ResourcesReport_20261122125000.zip')
        $Got['ResourcesReport_20261121125000.zip']['Inventory_Test.json'] | Should -Match 'rg-first'
        $Got['ResourcesReport_20261122125000.zip']['Inventory_Test.json'] | Should -Match 'rg-second'
        $Got['CompanyName_20261123125000.zip']['Inventory_Test.json'] | Should -Match 'rg-third'
    }

    It 'all subscriptions: a report with no dictionary of its own beside one that has it is skipped by name, not revealed with the other''s' {
        $Root = Join-Path $TestDrive 'several_one_plain'
        $Sub = Join-Path $Root 'sub-a'
        Write-ReportFolder -Folder $Sub -Word 'real' -ZipName 'ResourcesReport_20261122125000.zip'
        Write-RevealZip -Path (Join-Path $Sub 'ResourcesReport_20261121125000.zip') -Marker 'plain'
        $Out = Join-Path $TestDrive 'several_one_plain.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $R.Output | Should -Match ([regex]::Escape('SKIP: sub-a (ResourcesReport_20261121125000.zip) - no obfuscation dictionary of its own (put ObfuscationDictionary_ResourcesReport_20261121125000.json beside it, or use -InputZip with -DictionaryPath)'))
        $Got = Get-OuterZipContent -Path $Out
        @($Got.Keys) | Should -Be @('ResourcesReport_20261122125000.zip')
        $Got['ResourcesReport_20261122125000.zip']['Inventory_Test.json'] | Should -Match 'rg-real'
    }

    It 'all subscriptions: with two reports and one dictionary of another name, none is guessed' {
        $Root = Join-Path $TestDrive 'several_unknown'
        $Sub = Join-Path $Root 'sub-a'
        New-Item -ItemType Directory -Path $Sub -Force | Out-Null
        foreach ($Name in 'ResourcesReport_A.zip', 'ResourcesReport_B.zip') { Write-RevealZip -Path (Join-Path $Sub $Name) -Marker $Name }
        Write-RevealDictionary -Path (Join-Path $Sub 'ObfuscationDictionary_Other.json') -Word 'other'
        $Out = Join-Path $TestDrive 'several_unknown.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 1 -Because $R.Output
        @([regex]::Matches($R.Output, 'SKIP: sub-a \(ResourcesReport_[AB]\.zip\) - no obfuscation dictionary of its own')).Count | Should -Be 2
        Test-Path -LiteralPath $Out | Should -BeFalse
    }
}
