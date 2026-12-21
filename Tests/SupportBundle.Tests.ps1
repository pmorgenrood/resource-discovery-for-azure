# Offline tests for New-RdaSupportBundle.ps1: build a fake inventory folder (a run stopped with
# Ctrl+C, a finished run, report data, sign-in files, links, odd names), run the script on it, and
# read the zip back with System.IO.Compression. Fake data only. Tests that make links, put '\' or
# ':' in file names or set mode 000 run on Linux and macOS only (root reads mode 000 files).

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:ScriptPath = Join-Path $script:RepoRoot 'New-RdaSupportBundle.ps1'
    if (-not (Test-Path -LiteralPath $script:ScriptPath -PathType Leaf)) { throw "Expected the script at $script:ScriptPath." }
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { [System.IO.Path]::GetTempPath() }
    $script:TestRoot = Join-Path $TmpBase ('SupportBundleTest_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $script:TestRoot -Force

    # Runs the script with its console output dropped. Returns $null on a non-zero exit, else the
    # zip path and the counts the script writes into README.txt.
    function Invoke-Bundle
    {
        param([string]$InventoryRoot, [string]$OutputPath, [datetime]$SinceTime)
        $Params = @{ InventoryRoot = $InventoryRoot; OutputPath = $OutputPath }
        if ($PSBoundParameters.ContainsKey('SinceTime')) { $Params['SinceTime'] = $SinceTime }
        $global:LASTEXITCODE = -1
        $Output = @(& $script:ScriptPath @Params 6>$null)
        if ($global:LASTEXITCODE -ne 0) { return $null }
        $Path = [string]$Output[-1]
        $Readme = Get-ZipEntryText $Path 'README.txt'
        $M = [regex]::Match($Readme, 'Copied: (\d+) logs, (\d+) resume files, (\d+) RunSummary\.log\. Listed only: (\d+)\. Not read: (\d+)\. Could not be read: (\d+)\.')
        if (-not $M.Success) { throw 'README.txt has no counts line.' }
        return [pscustomobject]@{
            Path       = $Path
            Logs       = [int]$M.Groups[1].Value
            Resume     = [int]$M.Groups[2].Value
            RunSummary = [int]$M.Groups[3].Value
            Listed     = [int]$M.Groups[4].Value
            NotRead    = [int]$M.Groups[5].Value
            Failed     = [int]$M.Groups[6].Value
        }
    }

    function Get-ZipEntryNames([string]$ZipPath)
    {
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try { return @($Archive.Entries | ForEach-Object { $_.FullName }) }
        finally { $Archive.Dispose() }
    }

    function Get-ZipEntryText([string]$ZipPath, [string]$EntryName)
    {
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try
        {
            $Entry = $Archive.Entries | Where-Object { $_.FullName -ceq $EntryName } | Select-Object -First 1
            if ($null -eq $Entry) { return $null }
            $Reader = [System.IO.StreamReader]::new($Entry.Open())
            try { return $Reader.ReadToEnd() } finally { $Reader.Dispose() }
        }
        finally { $Archive.Dispose() }
    }

    function Get-AllZipText([string]$ZipPath)
    {
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        try
        {
            $Parts = foreach ($Entry in $Archive.Entries)
            {
                $Reader = [System.IO.StreamReader]::new($Entry.Open())
                try { $Reader.ReadToEnd() } finally { $Reader.Dispose() }
            }
            return ($Parts -join "`n")
        }
        finally { $Archive.Dispose() }
    }

    # Every file and folder under a folder, with size, write time and SHA-256, links not followed.
    function Get-TreeState([string]$Path)
    {
        $Lines = foreach ($Item in @(Get-ChildItem -LiteralPath $Path -Recurse -Force | Sort-Object -Property FullName))
        {
            if ($Item.LinkTarget) { '{0} -> {1}' -f $Item.FullName, $Item.LinkTarget }
            elseif ($Item.PSIsContainer) { '{0}/' -f $Item.FullName }
            else { '{0} {1} {2} {3}' -f $Item.FullName, $Item.Length, $Item.LastWriteTimeUtc.Ticks, (Get-FileHash -LiteralPath $Item.FullName -Algorithm SHA256).Hash }
        }
        return ($Lines -join "`n")
    }

    function New-TestFile([string]$Path, [string]$Text)
    {
        # .NET calls, so a '\' in a Linux name stays part of the name.
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($Path))
        [System.IO.File]::WriteAllText($Path, $Text)
    }

    # A folder laid out as Run-AllSubscriptions.ps1 leaves it after Ctrl+C during consumption:
    # logs and resume state at the top, a report folder with its own logs and partial data,
    # report data and sign-in files that must never be copied. No RunSummary.log anywhere.
    function New-StoppedRunRoot([string]$Base)
    {
        $Root = Join-Path $Base ('InventoryReports ' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Report = Join-Path $Root 'ResourcesReport2026-12-02_22-00-00'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt') 'wrapper transcript'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_failures_2026-12-02_22-00-00-000_ab12.log') 'failures'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_failures_2026-12-02_22-00-00_runkey01_stream-1.log') 'stream failures'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_diagnostics_2026-12-02_22-00-00-000_cd34.log') 'access verdict'
        New-TestFile (Join-Path $Root 'DebugLog_ResourcesReport_2026-12-02_22-00-00_00000000-0000-0000-0000-000000000001.log') 'root debug log'
        New-TestFile (Join-Path $Root 'ErrorLog_ResourcesReport_2026-12-02_22-00-00_00000000-0000-0000-0000-000000000001.log') 'root error log'
        New-TestFile (Join-Path $Root '.resume-state-a3a8ee437933.json') '{"fake":"resume state"}'
        New-TestFile (Join-Path $Root '.resume-state-a3a8ee437933-stream-1.json') '{"fake":"stream state"}'
        New-TestFile (Join-Path $Root '.run-lock-a3a8ee437933.json') '{"fake":"lock"}'
        New-TestFile (Join-Path $Root '.rda-stream-runkey01-1-summary.json') '{"fake":"stream summary"}'
        New-TestFile (Join-Path $Report 'Transcript_Log_ResourcesReport_2026-12-02_22-00-00.txt') 'inner transcript'
        New-TestFile (Join-Path $Report 'Diagnostics_ResourcesReport_2026-12-02_22-00-00.log') 'shareable diagnostics'
        New-TestFile (Join-Path $Report 'Consumption_ResourcesReport_2026-12-02_22-00-00.csv') 'FAKE-CONSUMPTION-ROW'
        New-TestFile (Join-Path $Report 'Inventory_ResourcesReport_2026-12-02_22-00-00.json') 'FAKE-INVENTORY-ROW'
        New-TestFile (Join-Path $Report 'Metrics_ResourcesReport_2026-12-02_22-00-00.json') 'FAKE-METRICS-ROW'
        New-TestFile (Join-Path $Report 'Full_ResourcesReport_2026-12-02_22-00-00.json') 'FAKE-FULL-ROW'
        New-TestFile (Join-Path $Report 'ObfuscationDictionary_ResourcesReport_2026-12-02_22-00-00.json') 'FAKE-REVEAL-KEY'
        New-TestFile (Join-Path $Report 'ResourcesReport_2026-12-02_22-00-00.html') 'FAKE-HTML-REPORT'
        New-TestFile (Join-Path $Root 'MainSummary_2026-12-02_22-00-00.html') 'FAKE-MAIN-SUMMARY'
        New-TestFile (Join-Path $Root '.rda-stream-azcontext-host-123-20261202T220000000Z-0123456789abcdef0123456789abcdef.json') 'FAKE-AZ-CONTEXT-TOKEN'
        New-TestFile (Join-Path $Root 'msal_token_cache.json') 'FAKE-MSAL-TOKEN'
        New-TestFile (Join-Path $Root '.git-credentials') 'FAKE-GIT-CREDENTIAL'
        New-TestFile (Join-Path $Root '.env') 'FAKE-ENV-SECRET'
        New-TestFile (Join-Path $Root 'DebugLog_credentials.log') 'FAKE-NAMED-CREDENTIAL'
        New-TestFile (Join-Path $Root '.azure/azureProfile.json') 'FAKE-AZURE-PROFILE'
        New-TestFile (Join-Path $Root '.aws/credentials') 'FAKE-AWS-CREDENTIAL'
        New-TestFile (Join-Path $Report '.azure/DebugLog_inside.log') 'FAKE-INSIDE-AZURE-FOLDER'
        return $Root
    }

    # A finished run: its consolidated zip holds RunSummary.log next to report data.
    function Add-FinishedRun([string]$Root)
    {
        $ZipPath = Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_08-00-00.zip'
        $Stream = [System.IO.File]::Open($ZipPath, [System.IO.FileMode]::CreateNew)
        $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
        foreach ($Pair in @(@('RunSummary.log', 'FINISHED RUN SUMMARY'), @('ResourcesReport_2026-12-01_08-00-00.zip', 'FAKE-INNER-ZIP'), @('Inventory_x.json', 'FAKE-ZIPPED-INVENTORY'), @('HTML2026/RunSummary.log', 'FAKE-NESTED-SUMMARY')))
        {
            $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry($Pair[0]).Open())
            try { $Writer.Write($Pair[1]) } finally { $Writer.Dispose() }
        }
        $Archive.Dispose(); $Stream.Dispose()
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-01_08-00-00.txt') 'finished transcript'
        return $ZipPath
    }

    function New-OutputFolder { return (Join-Path $script:TestRoot ('out ' + [guid]::NewGuid().ToString('N').Substring(0, 6))) }
}

AfterAll {
    if ($script:TestRoot -and (Test-Path -LiteralPath $script:TestRoot))
    {
        Remove-Item -LiteralPath $script:TestRoot -Recurse -Force
    }
}

Describe 'New-RdaSupportBundle.ps1' {

    Context 'a run stopped with Ctrl+C (no RunSummary.log)' {
        BeforeAll {
            $script:Root = New-StoppedRunRoot $script:TestRoot
            $script:Out = New-OutputFolder
            $script:Before = Get-TreeState $script:Root
            $script:Result = Invoke-Bundle -InventoryRoot $script:Root -OutputPath $script:Out 3>$null
            $script:Names = Get-ZipEntryNames $script:Result.Path
            $script:AllText = Get-AllZipText $script:Result.Path
            $script:Manifest = @((Get-ZipEntryText $script:Result.Path 'manifest.csv') | ConvertFrom-Csv)
        }

        It 'writes one timestamped zip under -OutputPath' {
            Split-Path -Path $script:Result.Path -Parent | Should -Be ([System.IO.Path]::GetFullPath($script:Out))
            Split-Path -Path $script:Result.Path -Leaf | Should -Match '^RdaSupportLogs_\d{8}-\d{6}Z\.zip$'
            @(Get-ChildItem -LiteralPath $script:Out -Force).Count | Should -Be 1
        }

        It 'changes nothing in the inventory folder' {
            Get-TreeState $script:Root | Should -Be $script:Before
        }

        It 'copies the wrapper logs, the root and report-folder logs, and the resume evidence, byte for byte' {
            $Expected = [ordered]@{
                'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'                            = 'wrapper transcript'
                'logs/RunAllSubscriptions_failures_2026-12-02_22-00-00-000_ab12.log'                     = 'failures'
                'logs/RunAllSubscriptions_failures_2026-12-02_22-00-00_runkey01_stream-1.log'            = 'stream failures'
                'logs/RunAllSubscriptions_diagnostics_2026-12-02_22-00-00-000_cd34.log'                  = 'access verdict'
                'logs/DebugLog_ResourcesReport_2026-12-02_22-00-00_00000000-0000-0000-0000-000000000001.log' = 'root debug log'
                'logs/ErrorLog_ResourcesReport_2026-12-02_22-00-00_00000000-0000-0000-0000-000000000001.log' = 'root error log'
                'logs/ResourcesReport2026-12-02_22-00-00/Transcript_Log_ResourcesReport_2026-12-02_22-00-00.txt' = 'inner transcript'
                'logs/ResourcesReport2026-12-02_22-00-00/Diagnostics_ResourcesReport_2026-12-02_22-00-00.log'    = 'shareable diagnostics'
                'resume/.resume-state-a3a8ee437933.json'                                                 = '{"fake":"resume state"}'
                'resume/.resume-state-a3a8ee437933-stream-1.json'                                        = '{"fake":"stream state"}'
                'resume/.run-lock-a3a8ee437933.json'                                                     = '{"fake":"lock"}'
                'resume/.rda-stream-runkey01-1-summary.json'                                             = '{"fake":"stream summary"}'
            }
            foreach ($Key in $Expected.Keys) { Get-ZipEntryText $script:Result.Path $Key | Should -BeExactly $Expected[$Key] -Because $Key }
            $script:Result.Logs | Should -Be 8
            $script:Result.Resume | Should -Be 4
        }

        It 'holds only the allowed entries' {
            $Allowed = @('README.txt', 'manifest.csv') + @($script:Names | Where-Object { $_ -match '^(logs|resume)/' })
            @($script:Names | Where-Object { $_ -notin $Allowed }) | Should -BeNullOrEmpty
            $script:Names.Count | Should -Be 14
        }

        It 'copies no report data, no report and no sign-in file' {
            foreach ($Marker in 'FAKE-CONSUMPTION-ROW', 'FAKE-INVENTORY-ROW', 'FAKE-METRICS-ROW', 'FAKE-FULL-ROW', 'FAKE-REVEAL-KEY', 'FAKE-HTML-REPORT', 'FAKE-MAIN-SUMMARY',
                'FAKE-AZ-CONTEXT-TOKEN', 'FAKE-MSAL-TOKEN', 'FAKE-GIT-CREDENTIAL', 'FAKE-ENV-SECRET', 'FAKE-NAMED-CREDENTIAL', 'FAKE-AZURE-PROFILE', 'FAKE-AWS-CREDENTIAL', 'FAKE-INSIDE-AZURE-FOLDER')
            {
                $script:AllText | Should -Not -Match $Marker -Because $Marker
            }
        }

        It 'lists every report file in the manifest with its size, UTC write time and SHA-256' {
            $Csv = Join-Path $script:Root 'ResourcesReport2026-12-02_22-00-00/Consumption_ResourcesReport_2026-12-02_22-00-00.csv'
            $Row = $script:Manifest | Where-Object { $_.Path -ceq 'ResourcesReport2026-12-02_22-00-00/Consumption_ResourcesReport_2026-12-02_22-00-00.csv' }
            $Row.Action | Should -Be 'listed, not copied'
            $Row.Bytes | Should -Be ([string](Get-Item -LiteralPath $Csv).Length)
            $Row.Sha256 | Should -Be (Get-FileHash -LiteralPath $Csv -Algorithm SHA256).Hash.ToLowerInvariant()
            $Row.LastWriteUtc | Should -Be (Get-Item -LiteralPath $Csv).LastWriteTimeUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [cultureinfo]::InvariantCulture)
            foreach ($Name in 'Inventory_', 'Metrics_', 'Full_', 'ObfuscationDictionary_', 'ResourcesReport_2026-12-02_22-00-00.html')
            {
                ($script:Manifest | Where-Object { $_.Path -like "ResourcesReport2026-12-02_22-00-00/$Name*" }).Action | Should -Be 'listed, not copied' -Because $Name
            }
        }

        It 'lists sign-in files by name and size only, and does not enter sign-in folders' {
            foreach ($Path in '.rda-stream-azcontext-host-123-20261202T220000000Z-0123456789abcdef0123456789abcdef.json', 'msal_token_cache.json', '.git-credentials', '.env', 'DebugLog_credentials.log')
            {
                $Row = $script:Manifest | Where-Object { $_.Path -ceq $Path }
                $Row.Action | Should -Be 'not read (may hold a sign-in)' -Because $Path
                $Row.Sha256 | Should -BeNullOrEmpty -Because $Path
                $Row.Bytes | Should -Not -BeNullOrEmpty -Because $Path
            }
            foreach ($Folder in '.azure/', '.aws/', 'ResourcesReport2026-12-02_22-00-00/.azure/')
            {
                ($script:Manifest | Where-Object { $_.Path -ceq $Folder }).Action | Should -Be 'folder not read (may hold a sign-in)' -Because $Folder
            }
            @($script:Manifest | Where-Object { $_.Path -like '.azure/?*' -or $_.Path -like '.aws/?*' }) | Should -BeNullOrEmpty
        }

        It 'reports that no RunSummary.log was found, as normal for a stopped run' {
            $script:Result.RunSummary | Should -Be 0
            Get-ZipEntryText $script:Result.Path 'README.txt' | Should -Match 'stopped with Ctrl\+C'
        }

        It 'says in README.txt that the zip is private and what it leaves out' {
            $Readme = Get-ZipEntryText $script:Result.Path 'README.txt'
            $Readme | Should -Match 'PRIVATE'
            $Readme | Should -Match 'obfuscation dictionary'
            $Readme | Should -Match 'Consumption, Inventory and Metrics'
        }
    }

    Context 'a finished run' {
        It 'copies RunSummary.log out of the consolidated zip and nothing else of it' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $ZipPath = Add-FinishedRun $Root
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'run-summary/AllSubscriptions_ResourcesReport_2026-12-01_08-00-00.zip.RunSummary.log' | Should -BeExactly 'FINISHED RUN SUMMARY'
            $Result.RunSummary | Should -Be 1
            $All = Get-AllZipText $Result.Path
            $All | Should -Not -Match 'FAKE-INNER-ZIP|FAKE-ZIPPED-INVENTORY|FAKE-NESTED-SUMMARY'
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -ceq (Split-Path $ZipPath -Leaf) }
            $Row.Action | Should -Be 'listed, not copied; its RunSummary.log copied'
            $Row.Sha256 | Should -Be (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
        }

        It 'copies the RunSummary.log a run stopped while zipping left in its .rda-bundle folder' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root '.rda-bundle-runkey01-ab12/RunSummary.log') 'STAGED SUMMARY'
            New-TestFile (Join-Path $Root '.rda-bundle-runkey01-ab12/Inventory_staged.json') 'FAKE-STAGED-INVENTORY'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'run-summary/.rda-bundle-runkey01-ab12.RunSummary.log' | Should -BeExactly 'STAGED SUMMARY'
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-STAGED-INVENTORY'
        }

        It 'keeps going when the consolidated zip cannot be read' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_09-00-00.zip') 'not a zip'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.RunSummary | Should -Be 0
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -ceq 'AllSubscriptions_ResourcesReport_2026-12-01_09-00-00.zip' }
            $Row.Action | Should -Be 'listed, not copied; zip could not be read for RunSummary.log'
        }
    }

    Context 'links and path tricks' {
        It 'does not follow a file link or a folder link out of the inventory folder' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Outside = Join-Path $script:TestRoot ('outside-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-TestFile (Join-Path $Outside 'secret.bin') 'FAKE-LINKED-SECRET'
            New-TestFile (Join-Path $Outside 'DebugLog_outside.log') 'FAKE-LINKED-FOLDER-LOG'
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $Root 'DebugLog_link.log') -Target (Join-Path $Outside 'secret.bin')
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $Root 'ResourcesReport2026-12-03_00-00-00') -Target $Outside
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $Root '.resume-state-ffffffffffff.json') -Target (Join-Path $Outside 'secret.bin')
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-LINKED'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($Path in 'DebugLog_link.log', 'ResourcesReport2026-12-03_00-00-00', '.resume-state-ffffffffffff.json')
            {
                ($Manifest | Where-Object { $_.Path -ceq $Path }).Action | Should -Be 'link, not followed' -Because $Path
            }
        }

        It 'reads an inventory folder that is itself a link' -Skip:($IsWindows) {
            $Real = New-StoppedRunRoot $script:TestRoot
            $Link = Join-Path $script:TestRoot ('linked-root-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $null = New-Item -ItemType SymbolicLink -Path $Link -Target $Real
            $Result = Invoke-Bundle -InventoryRoot $Link -OutputPath (New-OutputFolder)
            Get-ZipEntryNames $Result.Path | Should -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
        }

        It 'refuses an -OutputPath that is the inventory folder or inside it, and writes nothing' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Before = Get-TreeState $Root
            Invoke-Bundle -InventoryRoot $Root -OutputPath $Root 3>$null | Should -BeNullOrEmpty
            Invoke-Bundle -InventoryRoot $Root -OutputPath (Join-Path $Root 'support') 3>$null | Should -BeNullOrEmpty
            Invoke-Bundle -InventoryRoot $Root -OutputPath ([System.IO.Path]::Combine($Root, '..', (Split-Path $Root -Leaf), 'x')) 3>$null | Should -BeNullOrEmpty
            Invoke-Bundle -InventoryRoot $Root -OutputPath ($Root.ToUpperInvariant() + [System.IO.Path]::DirectorySeparatorChar + 'x') 3>$null | Should -BeNullOrEmpty
            Get-TreeState $Root | Should -Be $Before
        }

        It 'refuses an -OutputPath that links into the inventory folder' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Before = Get-TreeState $Root
            $Link = Join-Path $script:TestRoot ('link-into-root-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $null = New-Item -ItemType SymbolicLink -Path $Link -Target $Root
            Invoke-Bundle -InventoryRoot $Root -OutputPath $Link 3>$null | Should -BeNullOrEmpty
            Get-TreeState $Root | Should -Be $Before
        }

        It 'takes paths literally: brackets, spaces and wildcard characters' {
            $Base = Join-Path $script:TestRoot 'reports [1] *'
            $Root = New-StoppedRunRoot $Base
            New-TestFile (Join-Path $Root 'DebugLog_[a] b.log') 'bracket log'
            $Sibling = Join-Path $Root 'DebugLog_a b.log'
            New-TestFile $Sibling 'sibling log'
            $Out = Join-Path $Base 'out [2]'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath $Out
            Split-Path -Path $Result.Path -Parent | Should -Be ([System.IO.Path]::GetFullPath($Out))
            Get-ZipEntryText $Result.Path 'logs/DebugLog_[a] b.log' | Should -BeExactly 'bracket log'
            Get-ZipEntryText $Result.Path 'logs/DebugLog_a b.log' | Should -BeExactly 'sibling log'
        }

        It 'makes zip entry names safe from separators and drive marks in file and folder names' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile ([System.IO.Path]::Combine($Root, 'ResourcesReport..\..\evil', 'DebugLog_x.log')) 'odd folder log'
            New-TestFile ([System.IO.Path]::Combine($Root, 'DebugLog_C:\x.log')) 'odd name log'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Names = Get-ZipEntryNames $Result.Path
            @($Names | Where-Object { $_ -match '\\|:' -or ($_ -split '/') -contains '..' }) | Should -BeNullOrEmpty
            Get-ZipEntryText $Result.Path 'logs/ResourcesReport.._.._evil/DebugLog_x.log' | Should -BeExactly 'odd folder log'
            Get-ZipEntryText $Result.Path 'logs/DebugLog_C__x.log' | Should -BeExactly 'odd name log'
        }
    }

    Context 'duplicate names' {
        It 'keeps same-named logs of two report folders apart' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'ResourcesReportA/Diagnostics_same.log') 'from A'
            New-TestFile (Join-Path $Root 'ResourcesReportB/Diagnostics_same.log') 'from B'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'logs/ResourcesReportA/Diagnostics_same.log' | Should -BeExactly 'from A'
            Get-ZipEntryText $Result.Path 'logs/ResourcesReportB/Diagnostics_same.log' | Should -BeExactly 'from B'
        }

        It 'gives names that differ only in case, or clash after making them safe, their own entries' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'DebugLog_Case.log') 'upper'
            New-TestFile (Join-Path $Root 'debuglog_case.log') 'lower'
            New-TestFile (Join-Path $Root 'DebugLog_a:b.log') 'colon'
            New-TestFile (Join-Path $Root 'DebugLog_a_b.log') 'underscore'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Names = Get-ZipEntryNames $Result.Path
            $Lower = @($Names | ForEach-Object { $_.ToLowerInvariant() })
            @($Lower | Group-Object | Where-Object { $_.Count -gt 1 }) | Should -BeNullOrEmpty
            $Texts = @($Names | Where-Object { $_ -match '(?i)^logs/debuglog_(case|a_b)(~\d+)?\.log$' } | ForEach-Object { Get-ZipEntryText $Result.Path $_ }) | Sort-Object
            $Texts | Should -Be @('colon', 'lower', 'underscore', 'upper')
        }

        It 'puts the number of a name that differs only in case before its extension on a host set to Thai (th-TH), whose text rules skip marks such as . and /' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'DebugLog_Case.log') 'upper'
            New-TestFile (Join-Path $Root 'debuglog_case.log') 'lower'
            $Saved = [cultureinfo]::CurrentCulture
            try
            {
                [cultureinfo]::CurrentCulture = [cultureinfo]::new('th-TH')
                $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            }
            finally { [cultureinfo]::CurrentCulture = $Saved }
            $Names = @(Get-ZipEntryNames $Result.Path | Where-Object { $_ -match '(?i)^logs/debuglog_case' })
            $Names.Count | Should -Be 2
            @($Names | Where-Object { $_ -notmatch '(?i)^logs/debuglog_case(~2)?\.log$' }) | Should -BeNullOrEmpty
        }

        It 'does not overwrite a bundle already in -OutputPath' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Out = New-OutputFolder
            $First = Invoke-Bundle -InventoryRoot $Root -OutputPath $Out
            $Hash = (Get-FileHash -LiteralPath $First.Path).Hash
            $Second = Invoke-Bundle -InventoryRoot $Root -OutputPath $Out
            $Second.Path | Should -Not -Be $First.Path
            (Get-FileHash -LiteralPath $First.Path).Hash | Should -Be $Hash
        }
    }

    Context 'missing files' {
        It 'returns $null for a missing inventory folder' {
            Invoke-Bundle -InventoryRoot (Join-Path $script:TestRoot 'does-not-exist') -OutputPath (New-OutputFolder) 3>$null | Should -BeNullOrEmpty
        }

        It 'returns $null and writes no zip for an empty inventory folder' {
            $Empty = Join-Path $script:TestRoot ('empty-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $null = New-Item -ItemType Directory -Path $Empty
            $Out = New-OutputFolder
            Invoke-Bundle -InventoryRoot $Empty -OutputPath $Out 3>$null | Should -BeNullOrEmpty
            @(Get-ChildItem -LiteralPath $Out -Force -ErrorAction SilentlyContinue).Count | Should -Be 0
        }

        It 'still writes the manifest when no log is left, only report data' {
            $Root = Join-Path $script:TestRoot ('dataonly-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-TestFile (Join-Path $Root 'ResourcesReportX/Consumption_ResourcesReport_x.csv') 'FAKE-CONSUMPTION-ROW'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryNames $Result.Path | Sort-Object | Should -Be @('manifest.csv', 'README.txt')
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-CONSUMPTION-ROW'
        }

        It 'lists a file it cannot open as could not be read and goes on' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Locked = Join-Path $Root 'DebugLog_locked.log'
            New-TestFile $Locked 'locked'
            & chmod 000 $Locked
            try { $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) }
            finally { & chmod 600 $Locked }
            ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'DebugLog_locked.log' }).Action | Should -Be 'could not be read'
            $Result.Failed | Should -Be 1
            Get-ZipEntryNames $Result.Path | Should -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
        }

        It 'honours -SinceTime: older files are neither copied nor listed' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Old = Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
            (Get-Item -LiteralPath $Old).LastWriteTime = (Get-Date).AddDays(-2)
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) -SinceTime (Get-Date).AddHours(-1)
            $Names = Get-ZipEntryNames $Result.Path
            $Names | Should -Not -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
            $Names | Should -Contain 'logs/RunAllSubscriptions_failures_2026-12-02_22-00-00-000_ab12.log'
            (Get-ZipEntryText $Result.Path 'manifest.csv') | Should -Not -Match 'RunAllSubscriptions_transcript_2026-12-02_22-00-00'
        }

        It 'returns $null when nothing is inside the -SinceTime window' {
            $Root = New-StoppedRunRoot $script:TestRoot
            Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) -SinceTime (Get-Date).AddDays(1) 3>$null | Should -BeNullOrEmpty
        }
    }
}

Describe 'New-RdaSupportBundle.ps1 console run' {
    It 'writes the zip, prints the summary and the private warning, and exits 0' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Out = New-OutputFolder
        $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath $Out 6>&1 | Out-String
        $global:LASTEXITCODE | Should -Be 0
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')
        $Zip.Count | Should -Be 1
        $Printed | Should -Match ([regex]::Escape($Zip[0].FullName))
        $Printed | Should -Match 'RunSummary\.log: +none found \(normal for a run stopped with Ctrl\+C'
        $Printed | Should -Match 'Logs copied: +8'
        $Printed | Should -Match 'PRIVATE'
    }

    It 'exits 1 and writes nothing when -OutputPath is inside the inventory folder' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Before = Get-TreeState $Root
        $null = & $script:ScriptPath -InventoryRoot $Root -OutputPath (Join-Path $Root 'support') 6>$null 3>$null
        $global:LASTEXITCODE | Should -Be 1
        Get-TreeState $Root | Should -Be $Before
    }
}
