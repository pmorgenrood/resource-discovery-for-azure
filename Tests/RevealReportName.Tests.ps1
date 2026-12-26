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

Describe 'Reveal with the dictionary of another run' {
    BeforeAll {
        # The dictionary of another run: the same form, no token of this report.
        function Set-OtherToken
        {
            param([string]$Path)
            $Text = Get-Content -LiteralPath $Path -Raw
            foreach ($Token in $script:TokSub, $script:TokRg, $script:TokName, $script:TokFree) { $Text = $Text.Replace($Token, ($Token -replace '.{4}$', '4321')) }
            Set-Content -LiteralPath $Path -Value $Text -Encoding utf8 -NoNewline
        }
    }

    It 'all subscriptions: names the report, does not count it, reveals the others, ends with exit 4, and -Resume with the right dictionary completes it' {
        $Root = Join-Path $TestDrive 'other_run'
        Write-ReportFolder -Folder (Join-Path $Root 'sub-a') -Word 'alpha' -ZipName 'ResourcesReport_20261121125000.zip'
        Write-ReportFolder -Folder (Join-Path $Root 'sub-b') -Word 'beta' -ZipName 'ResourcesReport_20261122125000.zip'
        $DictB = Join-Path $Root 'sub-b/ObfuscationDictionary_ResourcesReport_20261122125000.json'
        Set-OtherToken $DictB
        $Out = Join-Path $TestDrive 'other_run.zip'
        $Staging = Join-Path $TestDrive 'other_run_staging'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        $R.ExitCode | Should -Be 4 -Because $R.Output
        $R.Output | Should -Match 'Revealed successfully            : 1\r?\n'
        $R.Output | Should -Match ([regex]::Escape('FAIL: sub-b - This dictionary does not belong to this report: none of its tokens stands in ResourcesReport_20261122125000.zip. Use the ObfuscationDictionary_*.json of the run that wrote this report.'))
        @((Get-OuterZipContent -Path $Out).Keys) | Should -Be @('ResourcesReport_20261121125000.zip')

        Write-RevealDictionary -Path $DictB -Word 'beta'
        $Again = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-Resume', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        $Again.ExitCode | Should -Be 0 -Because $Again.Output
        $Again.Output | Should -Match 'already revealed-resume\): 1\r?\n'
        $Got = Get-OuterZipContent -Path $Out
        @($Got.Keys).Count | Should -Be 2
        $Got['ResourcesReport_20261122125000.zip']['Inventory_Test.json'] | Should -Match 'rg-beta'
    }

    It 'one report: stops with an error that names the report, and writes no zip' {
        $Folder = Join-Path $TestDrive 'other_run_single'
        Write-ReportFolder -Folder $Folder -Word 'real'
        $Dict = Join-Path $Folder 'ObfuscationDictionary_ResourcesReport_Test.json'
        Set-OtherToken $Dict
        $Out = Join-Path $TestDrive 'other_run_single.zip'
        $R = Invoke-RevealChild @('-InputZip', (Join-Path $Folder 'ResourcesReport_Test.zip'), '-DictionaryPath', $Dict, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 1 -Because $R.Output
        ($R.Output -replace '\s+\|?\s*', ' ') | Should -Match 'This dictionary does not belong to this report: none of its tokens stands in ResourcesReport_Test\.zip'
        Test-Path -LiteralPath $Out | Should -BeFalse
        @(Get-ChildItem -LiteralPath $TestDrive -Filter 'other_run_single*.partial.zip').Count | Should -Be 0
    }

    It 'the right dictionary with -Fields that give nothing back in this report is no other run''s: a copy, exit 0' {
        $Root = Join-Path $TestDrive 'right_no_field'
        Write-ReportFolder -Folder (Join-Path $Root 'sub-a') -Word 'real'
        $Out = Join-Path $TestDrive 'right_no_field.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-Fields', 'FreeText', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $R.Output | Should -Match 'Revealed successfully            : 1\r?\n'
        (Get-OuterZipContent -Path $Out)['ResourcesReport_Test.zip']['Inventory_Test.json'] | Should -Match ([regex]::Escape($script:TokRg))
    }

    It 'one report: a whole revealed copy with a name in the form of a token is copied again with its dictionary, and the dictionary of another run is still named' {
        $Folder = Join-Path $TestDrive 'token_like_name'
        Write-ReportFolder -Folder $Folder -Word 'real'
        $Zip = Join-Path $Folder 'ResourcesReport_Test.zip'
        $Dict = Join-Path $Folder 'ObfuscationDictionary_ResourcesReport_Test.json'
        $LikeToken = 'prod_99999999-8888-7777-6666-555555555555'
        Set-Content -LiteralPath $Dict -Value ((Get-Content -LiteralPath $Dict -Raw).Replace('vm-real', $LikeToken)) -Encoding utf8 -NoNewline
        $First = Join-Path $TestDrive 'token_like_name_1.zip'
        $R = Invoke-RevealChild @('-InputZip', $Zip, '-DictionaryPath', $Dict, '-All', '-OutputZip', $First)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        (Get-ZipContent -Path $First)['Inventory_Test.json'] | Should -Match $LikeToken
        $Second = Join-Path $TestDrive 'token_like_name_2.zip'
        $R = Invoke-RevealChild @('-InputZip', $First, '-DictionaryPath', $Dict, '-All', '-OutputZip', $Second)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        (Get-ZipContent -Path $Second)['Inventory_Test.json'] | Should -Be (Get-ZipContent -Path $First)['Inventory_Test.json']

        # A masked report that shows that name in clear, with a dictionary of another run that holds the name too.
        Write-RevealZip -Path $Zip -Marker $LikeToken
        Set-OtherToken $Dict
        $Wrong = Join-Path $TestDrive 'token_like_name_3.zip'
        $R = Invoke-RevealChild @('-InputZip', $Zip, '-DictionaryPath', $Dict, '-All', '-OutputZip', $Wrong)
        $R.ExitCode | Should -Be 1 -Because $R.Output
        ($R.Output -replace '\s+\|?\s*', ' ') | Should -Match 'This dictionary does not belong to this report'
        Test-Path -LiteralPath $Wrong | Should -BeFalse
    }

    It 'a report that holds no token is copied with any dictionary beside it, exit 0' {
        $Root = Join-Path $TestDrive 'no_token'
        $Folder = Join-Path $Root 'sub-a'
        Write-ReportFolder -Folder $Folder -Word 'real'
        $Stage = Join-Path $TestDrive 'no_token_stage'
        New-Item -ItemType Directory -Path $Stage -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Stage 'Inventory_Test.json') -Value '{"VirtualMachines":[]}' -Encoding utf8
        $Zip = Join-Path $Folder 'ResourcesReport_Test.zip'
        Remove-Item -LiteralPath $Zip -Force
        [System.IO.Compression.ZipFile]::CreateFromDirectory($Stage, $Zip)
        $Out = Join-Path $TestDrive 'no_token.zip'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        @((Get-OuterZipContent -Path $Out).Keys) | Should -Be @('ResourcesReport_Test.zip')
    }
}

Describe 'Reveal of two folders whose reports have one zip name' {
    It 'writes both, counts both, and -Resume finds both done' {
        $Root = Join-Path $TestDrive 'one_name'
        foreach ($Word in 'first', 'second', 'third') { Write-ReportFolder -Folder (Join-Path $Root ("sub-$Word")) -Word $Word }
        $Out = Join-Path $TestDrive 'one_name.zip'
        $Staging = Join-Path $TestDrive 'one_name_staging'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-ParallelStreams', '3', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $R.Output | Should -Match 'Revealed successfully            : 3\r?\n'
        $R.Output | Should -Match 'Consolidated 3 revealed report\(s\)'
        $Got = Get-OuterZipContent -Path $Out
        @($Got.Keys).Count | Should -Be 3
        $Groups = @($Got.Values | ForEach-Object { [regex]::Match($_['Inventory_Test.json'], 'rg-(first|second|third)').Value } | Sort-Object)
        $Groups | Should -Be @('rg-first', 'rg-second', 'rg-third')

        $Again = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-Resume', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        $Again.ExitCode | Should -Be 0 -Because $Again.Output
        $Again.Output | Should -Match 'already revealed-resume\): 3\r?\n'
        @((Get-OuterZipContent -Path $Out).Keys).Count | Should -Be 3
    }

    It 'takes the second report as not done when it failed, and -Resume reveals it' {
        $Root = Join-Path $TestDrive 'one_name_fail'
        foreach ($Word in 'first', 'second') { Write-ReportFolder -Folder (Join-Path $Root ("sub-$Word")) -Word $Word }
        $Dict = Join-Path $Root 'sub-second/ObfuscationDictionary_ResourcesReport_Test.json'
        Set-Content -LiteralPath $Dict -Value '{ not json' -Encoding utf8
        $Out = Join-Path $TestDrive 'one_name_fail.zip'
        $Staging = Join-Path $TestDrive 'one_name_fail_staging'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        $R.ExitCode | Should -Be 4 -Because $R.Output
        $R.Output | Should -Match 'FAIL: sub-second - '
        Write-RevealDictionary -Path $Dict -Word 'second'
        $Again = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-Resume', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        $Again.ExitCode | Should -Be 0 -Because $Again.Output
        $Again.Output | Should -Match 'already revealed-resume\): 1\r?\n'
        $Again.Output | Should -Match 'Revealed successfully            : 1\r?\n'
        $Groups = @((Get-OuterZipContent -Path $Out).Values | ForEach-Object { [regex]::Match($_['Inventory_Test.json'], 'rg-(first|second)').Value } | Sort-Object)
        $Groups | Should -Be @('rg-first', 'rg-second')
    }

    It 'keeps apart a report whose own name is that of another copy, in a folder <Where>' -ForEach @(
        @{ Where = 'after the two'; Third = 'sub-z' }
        @{ Where = 'before the two'; Third = 'sub-a' }
    ) {
        $Root = Join-Path $TestDrive ('one_name_' + $Third)
        foreach ($Word in 'first', 'second') { Write-ReportFolder -Folder (Join-Path $Root ("sub-$Word")) -Word $Word }
        Write-ReportFolder -Folder (Join-Path $Root $Third) -Word 'third' -ZipName 'sub-second_ResourcesReport_Test.zip'
        $Out = Join-Path $TestDrive ('one_name_' + $Third + '.zip')
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $Groups = @((Get-OuterZipContent -Path $Out).Values | ForEach-Object { [regex]::Match($_['Inventory_Test.json'], 'rg-(first|second|third)').Value } | Sort-Object)
        $Groups | Should -Be @('rg-first', 'rg-second', 'rg-third')
    }

    It 'gives a report its own name beside the staging folder of an earlier reveal, and -Resume finds it done when that folder is gone' {
        $Root = Join-Path $TestDrive 'older_staging'
        # A folder that comes after RevealedStaging_ in the list.
        Write-ReportFolder -Folder (Join-Path $Root 'zone-west') -Word 'first'
        $Older = Join-Path $Root 'RevealedStaging_2026-11-21_12-00-00'
        $Newer = Join-Path $Root 'RevealedStaging_2026-11-21_13-00-00'
        $Out = Join-Path $TestDrive 'older_staging.zip'
        $Runs = foreach ($Staging in $Older, $Newer)
        {
            $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-StagingDirectory', $Staging, '-OutputZip', $Out)
            $R.ExitCode | Should -Be 0 -Because $R.Output
            [pscustomobject]@{ Output = $R.Output; Names = @((Get-OuterZipContent -Path $Out).Keys) }
        }
        Remove-Item -LiteralPath $Older -Recurse -Force
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-Resume', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        @((Get-OuterZipContent -Path $Out).Keys) | Should -Be @('ResourcesReport_Test.zip')
        $R.Output | Should -Match 'already revealed-resume\): 1\r?\n'
        foreach ($Run in $Runs)
        {
            $Run.Names | Should -Be @('ResourcesReport_Test.zip')
            $Run.Output | Should -Not -Match 'SKIP:'
        }
    }

    It 'names a report folder that has the name of a staging folder and says to rename it, <Where>' -ForEach @(
        @{ Where = 'alone'; Beside = $false; Exit = 1; Skips = 1 }
        @{ Where = 'beside another report'; Beside = $true; Exit = 0; Skips = 1 }
    ) {
        $Root = Join-Path $TestDrive "staging_name_$Beside"
        Write-ReportFolder -Folder (Join-Path $Root 'RevealedStaging_Contoso') -Word 'first'
        # The staging folder of an earlier reveal holds a zip and no dictionary: no word on it.
        $Earlier = Join-Path $Root 'RevealedStaging_2026-11-21_12-00-00'
        New-Item -ItemType Directory -Path $Earlier -Force | Out-Null
        Write-RevealZip -Path (Join-Path $Earlier 'ResourcesReport_Test.zip') -Marker 'earlier'
        if ($Beside) { Write-ReportFolder -Folder (Join-Path $Root 'sub-b') -Word 'second' }
        $Out = Join-Path $TestDrive "staging_name_$Beside.zip"
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be $Exit -Because $R.Output
        @([regex]::Matches($R.Output, 'SKIP: ')).Count | Should -Be $Skips -Because $R.Output
        $R.Output | Should -Match 'SKIP: RevealedStaging_Contoso - its name is that of a staging folder .*Its report was not revealed: rename the folder'
        Test-Path -LiteralPath $Out | Should -Be $Beside
        if ($Beside) { @((Get-OuterZipContent -Path $Out).Values | ForEach-Object { [regex]::Match($_['Inventory_Test.json'], 'rg-(first|second)').Value }) | Should -Be @('rg-second') }

        # With another name it is revealed, and nothing is left out.
        Rename-Item -LiteralPath (Join-Path $Root 'RevealedStaging_Contoso') -NewName 'Contoso'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $R.Output | Should -Not -Match 'SKIP:'
        @((Get-OuterZipContent -Path $Out).Keys).Count | Should -Be ([int]$Beside + 1)
    }

    It 'names such a folder when -Resume takes it for the staging folder too' {
        $Root = Join-Path $TestDrive 'staging_name_resume'
        Write-ReportFolder -Folder (Join-Path $Root 'RevealedStaging_Contoso') -Word 'first'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-Resume', '-OutputZip', (Join-Path $TestDrive 'staging_name_resume.zip'))
        $R.Output | Should -Match 'SKIP: RevealedStaging_Contoso - .*Its report was not revealed'
    }

    It 'keeps the name of each copy when the first folder gets its dictionary only before -Resume' {
        $Root = Join-Path $TestDrive 'one_name_late'
        foreach ($Word in 'first', 'second') { Write-ReportFolder -Folder (Join-Path $Root ("sub-$Word")) -Word $Word }
        $Late = Join-Path $Root 'sub-first/ObfuscationDictionary_ResourcesReport_Test.json'
        Remove-Item -LiteralPath $Late -Force
        $Out = Join-Path $TestDrive 'one_name_late.zip'
        $Staging = Join-Path $TestDrive 'one_name_late_staging'
        $null = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        @((Get-OuterZipContent -Path $Out).Keys).Count | Should -Be 1
        Write-RevealDictionary -Path $Late -Word 'first'
        $R = Invoke-RevealChild @('-InventoryRoot', $Root, '-All', '-Resume', '-StagingDirectory', $Staging, '-OutputZip', $Out)
        $R.ExitCode | Should -Be 0 -Because $R.Output
        $Groups = @((Get-OuterZipContent -Path $Out).Values | ForEach-Object { [regex]::Match($_['Inventory_Test.json'], 'rg-(first|second)').Value } | Sort-Object)
        $Groups | Should -Be @('rg-first', 'rg-second')
    }
}
