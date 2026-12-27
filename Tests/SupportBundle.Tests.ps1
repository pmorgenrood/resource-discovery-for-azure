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
        $M = [regex]::Match($Readme, 'Copied: (\d+) logs, (\d+) resume files, (\d+) RunSummary\.log\. Listed only: (\d+)\. Not read: (\d+)\. Could not be read: (\d+)\. Withheld \(text looks like a token or key\): (\d+)\.')
        if (-not $M.Success) { throw 'README.txt has no counts line.' }
        return [pscustomobject]@{
            Path       = $Path
            Logs       = [int]$M.Groups[1].Value
            Resume     = [int]$M.Groups[2].Value
            RunSummary = [int]$M.Groups[3].Value
            Listed     = [int]$M.Groups[4].Value
            NotRead    = [int]$M.Groups[5].Value
            Failed     = [int]$M.Groups[6].Value
            Withheld   = [int]$M.Groups[7].Value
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
        $Report = Join-Path $Root 'ResourcesReport202612022200000001a2b'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt') 'wrapper transcript'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_failures_2026-12-02_22-00-00-000_ab12.log') 'failures'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_failures_2026-12-02_22-00-00_0123abcd_stream-1.log') 'stream failures'
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_diagnostics_2026-12-02_22-00-00-000_cd34.log') 'access verdict'
        New-TestFile (Join-Path $Root 'DebugLog_ResourcesReport_202612022200000001a2b_00000000-0000-0000-0000-000000000001.log') 'root debug log'
        New-TestFile (Join-Path $Root 'ErrorLog_ResourcesReport_202612022200000001a2b_00000000-0000-0000-0000-000000000001.log') 'root error log'
        New-TestFile (Join-Path $Root '.resume-state-a3a8ee437933.json') '{"fake":"resume state"}'
        New-TestFile (Join-Path $Root '.resume-state-a3a8ee437933-stream-1.json') '{"fake":"stream state"}'
        New-TestFile (Join-Path $Root '.run-lock-a3a8ee437933.json') '{"fake":"lock"}'
        New-TestFile (Join-Path $Root '.rda-stream-0123abcd-1-summary.json') '{"fake":"stream summary"}'
        New-TestFile (Join-Path $Report 'Transcript_Log_ResourcesReport_202612022200000001a2b.txt') 'inner transcript'
        New-TestFile (Join-Path $Report 'Diagnostics_ResourcesReport_202612022200000001a2b.log') 'shareable diagnostics'
        New-TestFile (Join-Path $Report 'Consumption_ResourcesReport_202612022200000001a2b.csv') 'FAKE-CONSUMPTION-ROW'
        New-TestFile (Join-Path $Report 'Inventory_ResourcesReport_202612022200000001a2b.json') 'FAKE-INVENTORY-ROW'
        New-TestFile (Join-Path $Report 'Metrics_ResourcesReport_202612022200000001a2b.json') 'FAKE-METRICS-ROW'
        New-TestFile (Join-Path $Report 'Full_ResourcesReport_202612022200000001a2b.json') 'FAKE-FULL-ROW'
        New-TestFile (Join-Path $Report 'ObfuscationDictionary_ResourcesReport_202612022200000001a2b.json') 'FAKE-REVEAL-KEY'
        New-TestFile (Join-Path $Report 'ResourcesReport_202612022200000001a2b.html') 'FAKE-HTML-REPORT'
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

    # A folder link: a symbolic link on Linux and macOS, a junction on Windows (no admin right needed).
    function New-FolderLink([string]$Path, [string]$Target)
    {
        $Type = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        $null = New-Item -ItemType $Type -Path $Path -Target $Target
    }

    # A root log name of the exact shape the tool writes: <kind>_ResourcesReport_<stamp>_<id>.log, a different id per tag.
    function Get-LogName([string]$Tag, [string]$Kind = 'DebugLog')
    {
        $Hash = [System.Security.Cryptography.MD5]::HashData([System.Text.Encoding]::UTF8.GetBytes($Kind + '/' + $Tag))
        return ('{0}_ResourcesReport_202612022200000001a2b_{1}.log' -f $Kind, [guid]::new($Hash).ToString())
    }

    function New-OutputFolder { return (Join-Path $script:TestRoot ('out ' + [guid]::NewGuid().ToString('N').Substring(0, 6))) }

    # A copy of the script with $Code run right after each assignment to $Held that runs the per-file token check:
    # it stands in for what can happen between that check and the copy, since the script runs as a whole.
    function New-HookedScript([string]$Code)
    {
        $Text = [System.IO.File]::ReadAllText($script:ScriptPath)
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $Sites = @($Ast.FindAll({ param($A) $A -is [System.Management.Automation.Language.AssignmentStatementAst] -and $A.Left.Extent.Text -eq '$Held' -and $A.Right.Extent.Text -match 'Test-RdaTokenText' }, $true) | Sort-Object { $_.Extent.EndOffset } -Descending)
        if ($Sites.Count -eq 0) { throw 'the per-file token check was not found in the script' }
        foreach ($Site in $Sites) { $Text = $Text.Insert($Site.Extent.EndOffset, '; ' + $Code) }
        $Path = Join-Path $script:TestRoot ('hooked-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
        [System.IO.File]::WriteAllText($Path, $Text)
        return $Path
    }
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
                'logs/RunAllSubscriptions_failures_2026-12-02_22-00-00_0123abcd_stream-1.log'            = 'stream failures'
                'logs/RunAllSubscriptions_diagnostics_2026-12-02_22-00-00-000_cd34.log'                  = 'access verdict'
                'logs/DebugLog_ResourcesReport_202612022200000001a2b_00000000-0000-0000-0000-000000000001.log' = 'root debug log'
                'logs/ErrorLog_ResourcesReport_202612022200000001a2b_00000000-0000-0000-0000-000000000001.log' = 'root error log'
                'logs/ResourcesReport202612022200000001a2b/Transcript_Log_ResourcesReport_202612022200000001a2b.txt' = 'inner transcript'
                'logs/ResourcesReport202612022200000001a2b/Diagnostics_ResourcesReport_202612022200000001a2b.log'    = 'shareable diagnostics'
                'resume/.resume-state-a3a8ee437933.json'                                                 = '{"fake":"resume state"}'
                'resume/.resume-state-a3a8ee437933-stream-1.json'                                        = '{"fake":"stream state"}'
                'resume/.run-lock-a3a8ee437933.json'                                                     = '{"fake":"lock"}'
                'resume/.rda-stream-0123abcd-1-summary.json'                                             = '{"fake":"stream summary"}'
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
            $Csv = Join-Path $script:Root 'ResourcesReport202612022200000001a2b/Consumption_ResourcesReport_202612022200000001a2b.csv'
            $Row = $script:Manifest | Where-Object { $_.Path -ceq 'ResourcesReport202612022200000001a2b/Consumption_ResourcesReport_202612022200000001a2b.csv' }
            $Row.Action | Should -Be 'listed, not copied'
            $Row.Bytes | Should -Be ([string](Get-Item -LiteralPath $Csv).Length)
            $Row.Sha256 | Should -Be (Get-FileHash -LiteralPath $Csv -Algorithm SHA256).Hash.ToLowerInvariant()
            $Row.LastWriteUtc | Should -Be (Get-Item -LiteralPath $Csv).LastWriteTimeUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [cultureinfo]::InvariantCulture)
            foreach ($Name in 'Inventory_', 'Metrics_', 'Full_', 'ObfuscationDictionary_', 'ResourcesReport_202612022200000001a2b.html')
            {
                ($script:Manifest | Where-Object { $_.Path -like "ResourcesReport202612022200000001a2b/$Name*" }).Action | Should -Be 'listed, not copied' -Because $Name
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
            foreach ($Folder in '.azure/', '.aws/', 'ResourcesReport202612022200000001a2b/.azure/')
            {
                ($script:Manifest | Where-Object { $_.Path -ceq $Folder }).Action | Should -Be 'folder not read (may hold a sign-in)' -Because $Folder
            }
            @($script:Manifest | Where-Object { $_.Path -like '.azure/?*' -or $_.Path -like '.aws/?*' }) | Should -BeNullOrEmpty
        }

        It 'counts report data as listed only and sign-in files and folders as not read' {
            $script:Result.Listed | Should -Be 7
            $script:Result.NotRead | Should -Be 8
            $script:Result.Failed | Should -Be 0
            $script:Result.Withheld | Should -Be 0
        }

        It 'gives each copied file its own size and SHA-256 in the manifest' {
            $Copied = @($script:Manifest | Where-Object { $_.Action -eq 'copied' })
            $Copied.Count | Should -Be 12
            foreach ($Row in $Copied)
            {
                $Source = Join-Path $script:Root $Row.Path
                $Row.Sha256 | Should -Be (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash.ToLowerInvariant() -Because $Row.Path
                $Row.Bytes | Should -Be ([string](Get-Item -LiteralPath $Source -Force).Length) -Because $Row.Path
            }
        }

        It 'names sign-in folders by name only, and says so' {
            foreach ($Folder in '.azure/', '.aws/') { ($script:Manifest | Where-Object { $_.Path -ceq $Folder }).Bytes | Should -BeNullOrEmpty -Because $Folder }
            Get-ZipEntryText $script:Result.Path 'README.txt' | Should -Match 'listed by name, a file also by size and time'
        }

        It 'says in README.txt which files hold real names, also for a masked run' {
            $Readme = (Get-ZipEntryText $script:Result.Path 'README.txt') -replace '\s+', ' '
            $Readme | Should -BeLike '*PRIVATE: the logs of a run without -Obfuscate or of an older version, and the resume files of every run, hold real names and ids*'
            $Readme | Should -BeLike '*Not in this zip:*PrivateNames_`*.csv (the real names of the tokens of a masked run)*'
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
            $Readme.Contains('  resume/        resume state, run lock and stream summary files, the per-stream state files a run moved aside too') | Should -BeTrue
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
            New-TestFile (Join-Path $Root '.rda-bundle-0123abcd-ab12/RunSummary.log') 'STAGED SUMMARY'
            New-TestFile (Join-Path $Root '.rda-bundle-0123abcd-ab12/Inventory_staged.json') 'FAKE-STAGED-INVENTORY'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'run-summary/.rda-bundle-0123abcd-ab12.RunSummary.log' | Should -BeExactly 'STAGED SUMMARY'
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-STAGED-INVENTORY'
        }

        It 'copies RunSummary.log from a consolidated zip still named rda-build-*.partial and from a -2 zip' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Made = Add-FinishedRun $Root
            $Partial = Join-Path $Root ('rda-build-' + ('0123456789abcdef' * 2) + '.partial')
            $Second = Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_08-00-00-2.zip'
            Copy-Item -LiteralPath $Made -Destination $Partial
            Copy-Item -LiteralPath $Made -Destination $Second
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.RunSummary | Should -Be 3
            Get-ZipEntryText $Result.Path ('run-summary/' + (Split-Path $Partial -Leaf) + '.RunSummary.log') | Should -BeExactly 'FINISHED RUN SUMMARY'
            Get-ZipEntryText $Result.Path 'run-summary/AllSubscriptions_ResourcesReport_2026-12-01_08-00-00-2.zip.RunSummary.log' | Should -BeExactly 'FINISHED RUN SUMMARY'
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-INNER-ZIP|FAKE-ZIPPED-INVENTORY'
        }

        It 'does not copy a RunSummary.log over 50 MB' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $ZipPath = Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_11-00-00.zip'
            $Stream = [System.IO.File]::Open($ZipPath, [System.IO.FileMode]::CreateNew)
            $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
            $Writer = $Archive.CreateEntry('RunSummary.log').Open()
            try { $Block = [byte[]]::new(1MB); for ($I = 0; $I -lt 51; $I++) { $Writer.Write($Block, 0, $Block.Length) } } finally { $Writer.Dispose() }
            $Archive.Dispose(); $Stream.Dispose()
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.RunSummary | Should -Be 0
            ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq (Split-Path $ZipPath -Leaf) }).Action | Should -Be 'listed, not copied; its RunSummary.log is over 50 MB, not copied'
        }

        It 'copies every resume state form a run leaves: temporary, set aside, stream summary, lock temporary' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Forms = @('.resume-state-a3a8ee437933.json.tmp', '.resume-state-a3a8ee437933.json.unreadable-20261202-220000',
                '.resume-state-a3a8ee437933-stream-summary-01234567-89ab-cdef-0123-456789abcdef.json', '.run-lock-a3a8ee437933.json.0123abcd.tmp', '.resume-state-a3a8ee437933.json.earlier-version',
                '.resume-state-ABCDEF01-2345-6789-ABCD-EF0123456789.json', '.resume-state-ABCDEF01-2345-6789-ABCD-EF0123456789-stream-2.json.tmp', '.resume-state-Contoso.onmicrosoft.com.json',
                '.resume-state-0123456789ab.json.earlier-version-2', '.resume-state-0123456789ab-stream-1.json.earlier-version-3', '.resume-state-0123456789ab.json.tmp.earlier-version',
                '.resume-state-0123456789ab.json.unreadable-20261202-220000.earlier-version', '.run-lock-0123456789ab.json.0123abcd.tmp.earlier-version',
                '.rda-stream-1-summary.json', '.resume-state-0123456789ab-stream-summary-.json', '.resume-state-0123456789ab-stream-summary-.json.tmp')
            foreach ($F in $Forms) { New-TestFile (Join-Path $Root $F) ('{"form":"' + $F + '"}') }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            foreach ($F in $Forms) { Get-ZipEntryText $Result.Path ('resume/' + $F) | Should -BeExactly ('{"form":"' + $F + '"}') -Because $F }
            $Result.Resume | Should -Be (4 + $Forms.Count)
        }

        It 'copies the per-stream state files a run moved aside as another run''s, also under the next free name' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Forms = @('.resume-state-a3a8ee437933-stream-1.json.other-run-20261216-125330', '.resume-state-a3a8ee437933-stream-1.json.other-run-20261216-125330-2',
                '.resume-state-a3a8ee437933-stream-summary-01234567-89ab-cdef-0123-456789abcdef.json.other-run-20261216-125330')
            foreach ($F in $Forms) { New-TestFile (Join-Path $Root $F) ('{"form":"' + $F + '"}') }
            # Not a name a run gives: the main state file is never moved aside this way, and -101 is past the names tried.
            $Others = @('.resume-state-a3a8ee437933.json.other-run-20261216-125330', '.resume-state-a3a8ee437933-stream-1.json.other-run-20261216-125330-101')
            foreach ($F in $Others) { New-TestFile (Join-Path $Root $F) 'NOT-A-RUN-NAME' }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            foreach ($F in $Forms) { Get-ZipEntryText $Result.Path ('resume/' + $F) | Should -BeExactly ('{"form":"' + $F + '"}') -Because $F }
            $Result.Resume | Should -Be (4 + $Forms.Count)
            Get-AllZipText $Result.Path | Should -Not -Match 'NOT-A-RUN-NAME'
        }

        It 'copies the transcript of a second run that started in the same second' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00-2.txt') 'second run'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00-2.txt' | Should -BeExactly 'second run'
        }

        It 'copies the per-stream failure log awslabs main writes, which has no run key' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_failures_2026-12-02_22-00-00_stream-1.log') 'main stream failures'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_failures_2026-12-02_22-00-00_stream-1.log' | Should -BeExactly 'main stream failures'
        }

        It 'does not copy report data named like a resume file' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root '.resume-state-a3a8ee437933.csv') 'FAKE-RESUME-NAMED-CSV'
            New-TestFile (Join-Path $Root '.run-lock-a3a8ee437933.zip') 'FAKE-RESUME-NAMED-ZIP'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-RESUME-NAMED'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($N in '.resume-state-a3a8ee437933.csv', '.run-lock-a3a8ee437933.zip') { ($Manifest | Where-Object { $_.Path -ceq $N }).Action | Should -Be 'listed, not opened (not a name the tool writes)' -Because $N }
        }

        It 'keeps going when the consolidated zip cannot be read' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_09-00-00.zip') 'not a zip'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.RunSummary | Should -Be 0
            $Result.Failed | Should -Be 1
            $Result.Listed | Should -Be 7
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -ceq 'AllSubscriptions_ResourcesReport_2026-12-01_09-00-00.zip' }
            $Row.Action | Should -Be 'listed, not copied; zip could not be read for RunSummary.log'
            $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String
            $Printed | Should -Match 'RunSummary\.log: +none copied: 1 summary source\(s\) could not be read'
            $Printed | Should -Not -Match 'normal for a run stopped with Ctrl\+C'
        }
    }

    Context 'links and path tricks' {
        It 'does not follow a file link or a folder link out of the inventory folder' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Outside = Join-Path $script:TestRoot ('outside-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-TestFile (Join-Path $Outside 'secret.bin') 'FAKE-LINKED-SECRET'
            New-TestFile (Join-Path $Outside 'DebugLog_outside.log') 'FAKE-LINKED-FOLDER-LOG'
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $Root (Get-LogName 'link')) -Target (Join-Path $Outside 'secret.bin')
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $Root 'ResourcesReport2026-12-03_00-00-00') -Target $Outside
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $Root '.resume-state-ffffffffffff.json') -Target (Join-Path $Outside 'secret.bin')
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-LINKED'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($Path in (Get-LogName 'link'), 'ResourcesReport2026-12-03_00-00-00', '.resume-state-ffffffffffff.json')
            {
                ($Manifest | Where-Object { $_.Path -ceq $Path }).Action | Should -Be 'link, not followed' -Because $Path
            }
        }

        It 'does not follow a folder link or junction out of the inventory folder' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Outside = Join-Path $script:TestRoot ('outside-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-TestFile (Join-Path $Outside 'DebugLog_ResourcesReport_20261202220000000cccc.log') 'FAKE-JUNCTION-LOG'
            New-FolderLink (Join-Path $Root 'ResourcesReport20261202220000000cccc') $Outside
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-JUNCTION'
            ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'ResourcesReport20261202220000000cccc' }).Action | Should -Be 'link, not followed'
        }

        It 'works with inventory and output paths longer than 260 characters' {
            $Deep = $script:TestRoot
            while ($Deep.Length -lt 300) { $Deep = Join-Path $Deep ('long-folder-name-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
            $Root = New-StoppedRunRoot $Deep
            $Out = Join-Path $Deep ('out-' + ('x' * 40))
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath $Out
            $Result.Path.Length | Should -BeGreaterThan 300
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt' | Should -BeExactly 'wrapper transcript'
        }

        It 'reads an inventory folder that is itself a link' {
            $Real = New-StoppedRunRoot $script:TestRoot
            $Link = Join-Path $script:TestRoot ('linked-root-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-FolderLink $Link $Real
            $Result = Invoke-Bundle -InventoryRoot $Link -OutputPath (New-OutputFolder)
            Get-ZipEntryNames $Result.Path | Should -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
        }

        It 'follows a root-relative link target on the link''s own drive (Windows only; not run on Linux or macOS)' -Skip:(-not $IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Drive = [System.IO.Path]::GetPathRoot($Root)
            $Link = Join-Path $script:TestRoot ('rootrel-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            # mklink /D <link> \<path>: Windows keeps the target as written and resolves it on the link's drive.
            $Said = & cmd /c mklink /D $Link ($Root.Substring($Drive.Length - 1)) 2>&1 | Out-String
            $Admin = [System.Security.Principal.WindowsPrincipal]::new([System.Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
            if (-not $Admin -and -not (Test-Path -LiteralPath $Link)) { Set-ItResult -Skipped -Because 'Windows lets this account make no symbolic link (by default only an administrator may)'; return }
            Test-Path -LiteralPath $Link | Should -BeTrue -Because $Said
            $Before = Get-TreeState $Root
            Invoke-Bundle -InventoryRoot $Root -OutputPath $Link 3>$null | Should -BeNullOrEmpty
            Get-TreeState $Root | Should -Be $Before
        }

        It 'follows a link whose target holds .. after another link the way the system does' -Skip:($IsWindows) {
            # x -> deep/sub and L -> x/../real: the system reaches deep/real, not real.
            $Base = Join-Path $script:TestRoot ('dotdot-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $null = [System.IO.Directory]::CreateDirectory((Join-Path $Base 'deep/sub'))
            $Real = New-StoppedRunRoot (Join-Path $Base 'deep/real')
            $Inv = Split-Path $Real -Leaf
            & ln -s 'deep/sub' (Join-Path $Base 'x')
            & ln -s 'x/../real' (Join-Path $Base 'L')
            $Typed = Join-Path (Join-Path $Base 'L') $Inv
            $Before = Get-TreeState $Real
            Invoke-Bundle -InventoryRoot $Typed -OutputPath (Join-Path $Real 'support') 3>$null | Should -BeNullOrEmpty
            Get-TreeState $Real | Should -Be $Before
            $Result = Invoke-Bundle -InventoryRoot $Typed -OutputPath (New-OutputFolder)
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

        It 'refuses an -OutputPath that links into the inventory folder' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Before = Get-TreeState $Root
            $Link = Join-Path $script:TestRoot ('link-into-root-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-FolderLink $Link $Root
            Invoke-Bundle -InventoryRoot $Root -OutputPath $Link 3>$null | Should -BeNullOrEmpty
            Get-TreeState $Root | Should -Be $Before
        }

        It 'takes paths literally: brackets, spaces and wildcard characters' {
            # A Windows name cannot hold '*'; the brackets are a wildcard there too.
            $Base = Join-Path $script:TestRoot $(if ($IsWindows) { 'reports [1]' } else { 'reports [1] *' })
            $Root = New-StoppedRunRoot $Base
            New-TestFile (Join-Path $Root 'Report [a] b20261202220000000aaaa/Diagnostics_Report [a] b_20261202220000000aaaa.log') 'bracket log'
            New-TestFile (Join-Path $Root 'Report a b20261202220000000aaaa/Diagnostics_Report a b_20261202220000000aaaa.log') 'sibling log'
            $Out = Join-Path $Base 'out [2]'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath $Out
            Split-Path -Path $Result.Path -Parent | Should -Be ([System.IO.Path]::GetFullPath($Out))
            Get-ZipEntryText $Result.Path 'logs/Report [a] b20261202220000000aaaa/Diagnostics_Report [a] b_20261202220000000aaaa.log' | Should -BeExactly 'bracket log'
            Get-ZipEntryText $Result.Path 'logs/Report a b20261202220000000aaaa/Diagnostics_Report a b_20261202220000000aaaa.log' | Should -BeExactly 'sibling log'
        }

        It 'makes zip entry names safe from separators and drive marks in file and folder names' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile ([System.IO.Path]::Combine($Root, 'ResourcesReport..\..\evil20261202220000000beef', 'DebugLog_ResourcesReport..\..\evil_20261202220000000beef.log')) 'odd folder log'
            New-TestFile ([System.IO.Path]::Combine($Root, 'C:\x20261202220000000beef', 'DebugLog_C:\x_20261202220000000beef.log')) 'odd name log'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Names = Get-ZipEntryNames $Result.Path
            @($Names | Where-Object { $_ -match '\\|:' -or ($_ -split '/') -contains '..' }) | Should -BeNullOrEmpty
            Get-ZipEntryText $Result.Path 'logs/ResourcesReport.._.._evil20261202220000000beef/DebugLog_ResourcesReport.._.._evil_20261202220000000beef.log' | Should -BeExactly 'odd folder log'
            Get-ZipEntryText $Result.Path 'logs/C__x20261202220000000beef/DebugLog_C__x_20261202220000000beef.log' | Should -BeExactly 'odd name log'
        }
    }

    Context 'sign-in words in names and token text in logs' {
        BeforeAll {
            # Built at run time, so this file holds no token-shaped text itself.
            $script:FakeJwt = 'eyJ' + ('a' * 12) + '.eyJ' + ('b' * 12) + '.' + ('c' * 12)
            $script:FakeKey = '-----BEGIN ' + 'PRIVATE KEY-----'
        }

        It 'never opens a file whose name holds a sign-in word, even when it is named like a log' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Report = Join-Path $Root 'ResourcesReport202612022200000001a2b'
            $Names = @('DebugLog_token.log', 'ErrorLog_auth.log', 'RunAllSubscriptions_failures_bearer.log', 'RunAllSubscriptions_transcript_cookie.txt',
                '.resume-state-apikey.json', '.run-lock-pass.json', 'DebugLog_private.log', 'ErrorLog_cert.log', 'token.json')
            foreach ($N in $Names) { New-TestFile (Join-Path $Root $N) ('FAKE-NAMED-' + $N) }
            New-TestFile (Join-Path $Report 'Diagnostics_api-key.log') 'FAKE-NAMED-FOLDER'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-NAMED-'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($N in $Names + @('ResourcesReport202612022200000001a2b/Diagnostics_api-key.log'))
            {
                $Row = $Manifest | Where-Object { $_.Path -ceq $N }
                $Row.Action | Should -Be 'not read (may hold a sign-in)' -Because $N
                $Row.Sha256 | Should -BeNullOrEmpty -Because $N
            }
        }

        It 'does not take a file only named like a log: the name must be the exact one the tool writes' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'DebugLog_accessKeys.log') 'FAKE-OPAQUE-ACCESS-KEY-0123456789'
            New-TestFile (Join-Path $Root 'ResourcesReport202612022200000001a2b/DebugLog_accessKeys.log') 'FAKE-OPAQUE-ACCESS-KEY-FOLDER'
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_failures_keys.log') 'FAKE-OPAQUE-ACCESS-KEY-FAILURES'
            New-TestFile (Join-Path $Root 'DebugLog_accessKeys_202612022200000001a2b_00000000-0000-0000-0000-000000000001.log') 'FAKE-OPAQUE-ACCESS-KEY-EXACT'
            # A report folder and the logs the tool writes in it carry the report name, where key or keys does not
            # count: these are the exact names the tool writes for the report names accessKeys, keys and storagekeys,
            # so they are copied, once their text is checked.
            New-TestFile (Join-Path $Root 'accessKeys202612022200000001a2b/DebugLog_accessKeys_202612022200000001a2b.log') 'log of report A'
            New-TestFile (Join-Path $Root 'keys202612022200000001a2b/Diagnostics_keys_202612022200000001a2b.log') 'log of report B'
            New-TestFile (Join-Path $Root 'storagekeys202612022200000001a2b/DebugLog_storagekeys_202612022200000001a2b.log') 'log of report C'
            # The wrapper's form at the root (<stamp>_<run id>) is taken only with the report name ResourcesReport,
            # the one the wrapper uses.
            New-TestFile (Join-Path $Root 'DebugLog_OtherName_202612022200000001a2b_00000000-0000-0000-0000-000000000002.log') 'FAKE-OPAQUE-ACCESS-KEY-OTHERNAME'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-OPAQUE-ACCESS-KEY'
            Get-ZipEntryText $Result.Path 'logs/accessKeys202612022200000001a2b/DebugLog_accessKeys_202612022200000001a2b.log' | Should -BeExactly 'log of report A'
            Get-ZipEntryText $Result.Path 'logs/keys202612022200000001a2b/Diagnostics_keys_202612022200000001a2b.log' | Should -BeExactly 'log of report B'
            Get-ZipEntryText $Result.Path 'logs/storagekeys202612022200000001a2b/DebugLog_storagekeys_202612022200000001a2b.log' | Should -BeExactly 'log of report C'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($N in 'DebugLog_accessKeys.log', 'ResourcesReport202612022200000001a2b/DebugLog_accessKeys.log', 'RunAllSubscriptions_failures_keys.log')
            {
                $Row = $Manifest | Where-Object { $_.Path -ceq $N }
                $Row.Action | Should -BeIn @('listed, not opened (not a name the tool writes)', 'not read (may hold a sign-in)') -Because $N
                $Row.Sha256 | Should -BeNullOrEmpty -Because $N
            }
        }

        It 'takes a resume or lock file of an older version named with the tenant domain, whatever the domain spells' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root '.run-lock-contosopass.onmicrosoft.com.json') '{"fake":"legacy lock"}'
            New-TestFile (Join-Path $Root '.resume-state-fabrikamcred.onmicrosoft.com.json') '{"fake":"legacy state"}'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'resume/.run-lock-contosopass.onmicrosoft.com.json' | Should -BeExactly '{"fake":"legacy lock"}'
            Get-ZipEntryText $Result.Path 'resume/.resume-state-fabrikamcred.onmicrosoft.com.json' | Should -BeExactly '{"fake":"legacy state"}'
        }

        It 'never opens a sign-in-named file, even one it could not read' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Secret = Join-Path $Root 'msal_token_cache.json'
            & chmod 000 $Secret
            try { $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) }
            finally { & chmod 600 $Secret }
            ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'msal_token_cache.json' }).Action | Should -Be 'not read (may hold a sign-in)'
        }

        It 'says in README.txt which names get a leading quote, after the manifest columns' {
            $Result = Invoke-Bundle -InventoryRoot (New-StoppedRunRoot $script:TestRoot) -OutputPath (New-OutputFolder)
            # Read as one line: the text is wrapped at about 100 characters.
            $Readme = (Get-ZipEntryText $Result.Path 'README.txt') -replace '\s+', ' '
            $Readme | Should -Match 'size, last write time \(UTC\), SHA-256, what was done'
            $Readme | Should -Match '= \+ - @, a tab or a carriage return is shown with a leading '''
        }

        It 'writes a name that starts like a spreadsheet formula with a leading quote' {
            $Root = New-StoppedRunRoot $script:TestRoot
            foreach ($N in '=2+3', '+cmd', '@sum', '-x') { New-TestFile (Join-Path $Root $N) 'x' }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Paths = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | ForEach-Object { $_.Path })
            foreach ($N in '=2+3', '+cmd', '@sum', '-x') { $Paths | Should -Contain ("'" + $N) -Because $N; $Paths | Should -Not -Contain $N -Because $N }
        }

        It 'writes a name that starts with a tab or a carriage return with a leading quote' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            foreach ($N in ("`t" + 'tab'), ("`r" + 'cr')) { New-TestFile ([System.IO.Path]::Combine($Root, $N)) 'x' }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Paths = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | ForEach-Object { $_.Path })
            foreach ($N in ("`t" + 'tab'), ("`r" + 'cr')) { $Paths | Should -Contain ("'" + $N) -Because 'a spreadsheet would read it as a formula' }
        }

        It 'opens report data for its SHA-256 only under the exact names the tool writes' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Report = 'ResourcesReport202612022200000001a2b'
            # Mode 000: a file that is opened shows as could not be read; one that is not opened is listed by name.
            $NotTool = @('Inventory_sp.json', 'MainSummary_notes.bin', 'ResourcesReport_notes.json', 'Consumption_export.csv', "$Report/Inventory_sp.json",
                "$Report/Metrics_ResourcesReport_202612022200000001a2b_x.json", "$Report/Metrics_ResourcesReport_202612022200000001a2b_3.json", "$Report/Consumption_ResourcesReport_202612022200000001a2b.json", "$Report/ResourcesReport_202612022200000001aaaa.zip",
                'ResourcesReportX/Inventory_ResourcesReportX_x.json', '.rda-bundle-not-from-rda/MainSummary.html', '.rda-bundle-0123abcd-ab12/HTML202612022200000001a2b/ResourcesReport_202612022200000001aaaa.html')
            # The metrics batches (Metrics_<name>_<stamp>__<n>.json) and the HTML a run stopped while zipping stages.
            $Tool = @('MainSummary_2026-12-02_22-00-00-2.html', "$Report/Metrics_ResourcesReport_202612022200000001a2b__3.json", "$Report/ResourcesReport_202612022200000001a2b.zip",
                '.rda-bundle-0123abcd-ab12/MainSummary.html', '.rda-bundle-0123abcd-ab12/HTML202612022200000001a2b/ResourcesReport_202612022200000001a2b.html')
            foreach ($N in ($NotTool + $Tool)) { New-TestFile (Join-Path $Root $N) 'FAKE-DATA-LIKE'; & chmod 000 (Join-Path $Root $N) }
            try { $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) }
            finally { foreach ($N in ($NotTool + $Tool)) { & chmod 600 (Join-Path $Root $N) } }
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($N in $NotTool)
            {
                $Row = $Manifest | Where-Object { $_.Path -ceq $N }
                $Row.Action | Should -Be 'listed, not opened (not a name the tool writes)' -Because $N
                $Row.Sha256 | Should -BeNullOrEmpty -Because $N
            }
            foreach ($N in $Tool) { ($Manifest | Where-Object { $_.Path -ceq $N }).Action | Should -Be 'could not be read' -Because $N }
        }

        It 'does not open a file whose name is not one the tool writes' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Names = @('putty.ppk', '.npmrc', 'service_principal_entries.json', 'pw.txt', 'notes.md', 'rootfile.csv', 'alice_export.csv', 'sheet.xlsx', 'backup.zip', 'notes.html')
            foreach ($N in $Names) { New-TestFile (Join-Path $Root $N) ('FAKE-UNKNOWN-' + $N) }
            # Mode 000 on Linux and macOS: an open shows as could not be read.
            if (-not $IsWindows -and [Environment]::UserName -ne 'root') { & chmod 000 (Join-Path $Root 'rootfile.csv') }
            try { $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) }
            finally { if (-not $IsWindows) { & chmod 600 (Join-Path $Root 'rootfile.csv') } }
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-UNKNOWN-'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($N in $Names)
            {
                $Row = $Manifest | Where-Object { $_.Path -ceq $N }
                $Row.Action | Should -Be 'listed, not opened (not a name the tool writes)' -Because $N
                $Row.Sha256 | Should -BeNullOrEmpty -Because $N
                $Row.Bytes | Should -Be ([string](Get-Item -LiteralPath (Join-Path $Root $N) -Force).Length) -Because $N
            }
            $Result.Listed | Should -Be (7 + $Names.Count)
        }

        It 'does not copy a log that holds <What>' -ForEach @(
            @{ What = 'a signed URL in JSON'; Text = ('{"uri":"https://x.blob.core.windows.net/c?sv=1\u0026sig=' + ('Ab1' * 12) + '"}') }
            @{ What = 'a signed URL inside another URL'; Text = ('https://y.example/?u=https%3A%2F%2Fx.blob.core.windows.net%2Fc%3Fsv%3D1%26sig%3D' + ('Ab1' * 12)) }
            @{ What = 'a signed URL in HTML'; Text = ('<a href="https://x.blob.core.windows.net/c?sv=1&amp;sig=' + ('Ab1' * 12) + '">') }
            @{ What = 'a refresh token on its own'; Text = ("work $ `$x`n1." + 'AXkA' + ('Ab1_' * 20)) }
            @{ What = 'a refresh token of the older form'; Text = ("`$rt = '0." + 'ARoA' + ('Ab1-' * 20) + "'") }
            @{ What = 'a 32-byte key in base64 on its own'; Text = ("work $ `$x`n" + ('Ab1+' * 10) + 'Ab1=') }
            @{ What = 'a 40-byte key in base64 in a table'; Text = ('primary   ' + ('Ab1/' * 13) + 'Ab==' + '   Full') }
            @{ What = 'an Azure key with the common key mark'; Text = ("work $ `$x`n" + ('Ab12' * 13) + 'JQQ' + 'J99' + ('Cd34' * 6) + 'Ef') }
            @{ What = 'a PFX in base64'; Text = ("work $ `$x`nMII" + ('Ab1/' * 30)) }
            @{ What = 'a short password in a connection string'; Text = 'Server=tcp:x.example;User ID=adm;Password=Abc1' + '234;Encrypt=True' }
            @{ What = 'a variable that names a password'; Text = ("work $ `$sp_" + "pass = 'Abc1" + "234'") }
            @{ What = 'a variable that names a key'; Text = ("work $ `$my" + "Key = `"Abc1" + "234`"") }
        ) {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root (Get-LogName 'form')) ("run line`n" + $Text + "`n")
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 1
            Get-ZipEntryNames $Result.Path | Should -Not -Contain ('logs/' + (Get-LogName 'form'))
        }

        It 'copies a log whose lines only look a little like a key' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Text = @(
                'GET https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/Rg1/providers/Microsoft.Compute/virtualMachines/Vm1?api-version=2024-07-01'
                'Report folder: /work/InventoryReports/ResourcesReport202612022200000001a2b/Inventory_ResourcesReport_202612022200000001a2b.json'
                'SHA-256: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
                'Run id 00000000000000000000000000000001; version 1.0.0; ratio 0.5; 1.Attempt'
                'VM ProductionWebServerEastUs2Number01InTheGroupForTheShop = running'
                'password=;pwd=***;'
                '$Path = "C:\InventoryReports"'
                'sig=short and &sig= none'
                ''
            ) -join "`n"
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt') $Text
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt' | Should -BeExactly $Text
        }

        It 'does not copy a log whose text holds a token, a private key or a signed URL, and says so' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root (Get-LogName 'jwt')) ("line one`nBearer $($script:FakeJwt)`n")
            New-TestFile (Join-Path $Root (Get-LogName 'key' 'ErrorLog')) ("x`n$($script:FakeKey)`n")
            New-TestFile (Join-Path $Root '.resume-state-0000000000aa.json') '{"refresh_token": "FAKE"}'
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_failures_2026-12-02_22-00-01-000_5a5a.log') ('https://x.blob.core.windows.net/c?sv=1&sig=' + ('A' * 30))
            New-TestFile (Join-Path $Root (Get-LogName 'storage')) ('DefaultEndpointsProtocol=https;AccountName=x;AccountKey=' + ('Q' * 24) + ';EndpointSuffix=core.windows.net')
            New-TestFile (Join-Path $Root (Get-LogName 'clientvalue' 'ErrorLog')) ('client_secret=' + ('s' * 16))
            New-TestFile (Join-Path $Root (Get-LogName 'header')) ('Authorization: Basic ' + ('d' * 16))
            New-TestFile (Join-Path $Root (Get-LogName 'opaque')) ('sent Bearer ' + ('o' * 24))
            New-TestFile (Join-Path $Root (Get-LogName 'camel')) ('{"refreshToken":"' + ('r' * 30) + '"}')
            New-TestFile (Join-Path $Root '.resume-state-0000000000bb.json') ('{"accessToken": "' + ('a' * 30) + '"}')
            New-TestFile (Join-Path $Root (Get-LogName 'hyphen' 'ErrorLog')) ('id-token=' + ('i' * 30))
            New-TestFile (Join-Path $Root (Get-LogName 'pascal')) ('{"RefreshToken": "0.AXoA' + ('p' * 30) + '"}')
            New-TestFile (Join-Path $Root (Get-LogName 'access')) ('{"AccessToken": "' + ('q' * 30) + '"}')
            New-TestFile (Join-Path $Root (Get-LogName 'form')) ('grant_type=refresh_token&refresh_token=0.AXoA' + ('f' * 30))
            New-TestFile (Join-Path $Root (Get-LogName 'client')) ('{"ClientSecret": "' + ('k' * 16) + '"}')
            New-TestFile (Join-Path $Root (Get-LogName 'cache')) ('{"Contexts":{"Default":{"TokenCache":{"CacheData":"' + ('z' * 40) + '"}}}}')
            New-TestFile (Join-Path $Root (Get-LogName 'envazure')) ('AZURE_CLIENT_SECRET=' + ('e' * 20))
            New-TestFile (Join-Path $Root (Get-LogName 'envarm')) ('ARM_CLIENT_SECRET=' + ('m' * 20))
            New-TestFile (Join-Path $Root (Get-LogName 'envaws')) ('aws_secret_access_key = ' + ('w' * 20))
            New-TestFile (Join-Path $Root (Get-LogName 'envstorage')) ('AZURE_STORAGE_KEY=' + ('t' * 20))
            New-TestFile (Join-Path $Root (Get-LogName 'servicebus')) ('Endpoint=sb://x.servicebus.windows.net/;SharedAccessKeyName=RootManageSharedAccessKey;SharedAccessKey=' + ('b' * 20))
            # Only the connection string key rule takes this one.
            New-TestFile (Join-Path $Root (Get-LogName 'sasstring')) ('Endpoint=sb://x.servicebus.windows.net/;SharedAccessSignature=' + ('h' * 20))
            $Out = New-OutputFolder
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath $Out
            $Result.Withheld | Should -Be 22
            foreach ($N in ('logs/' + (Get-LogName 'storage')), ('logs/' + (Get-LogName 'clientvalue' 'ErrorLog')), ('logs/' + (Get-LogName 'header')), ('logs/' + (Get-LogName 'opaque')), ('logs/' + (Get-LogName 'camel')), 'resume/.resume-state-0000000000bb.json', ('logs/' + (Get-LogName 'hyphen' 'ErrorLog'))) { Get-ZipEntryNames $Result.Path | Should -Not -Contain $N }
            Get-AllZipText $Result.Path | Should -Not -Match '(r{30}|a{30}|i{30}|p{30}|q{30}|f{30}|k{16}|z{40}|e{20}|m{20}|w{20}|t{20}|b{20}|h{20})'
            $Names = Get-ZipEntryNames $Result.Path
            foreach ($N in ('logs/' + (Get-LogName 'jwt')), ('logs/' + (Get-LogName 'key' 'ErrorLog')), 'resume/.resume-state-0000000000aa.json', 'logs/RunAllSubscriptions_failures_2026-12-02_22-00-01-000_5a5a.log') { $Names | Should -Not -Contain $N }
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            ($Manifest | Where-Object { $_.Path -ceq (Get-LogName 'jwt') }).Action | Should -Be 'not copied (its text looks like a token or key, first in line 2)'
            $Names | Should -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
        }

        It 'does not copy a log, resume file or RunSummary.log that holds a GitHub, GitLab or AWS key' {
            $Root = New-StoppedRunRoot $script:TestRoot
            # Built at run time, so this file holds no token-shaped text itself.
            $Fakes = [ordered]@{
                'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'                                    = ('pushed with github_' + 'pat_' + ('1' * 22) + '_' + ('x' * 59))
                (Get-LogName 'ghp')                                                                          = ('g' + 'hp_' + ('a' * 36))
                'ResourcesReport202612022200000001a2b/Diagnostics_ResourcesReport_202612022200000001a2b.log' = ('g' + 'ho_' + ('b' * 36))
                '.resume-state-0000000000cc.json'                                                            = ('{"note":"g' + 'hs_' + ('c' * 36) + '"}')
                '.rda-bundle-0123abcd-ab12/RunSummary.log'                                                   = ('g' + 'hu_' + ('d' * 36))
                'RunAllSubscriptions_failures_2026-12-02_22-00-01-000_5a5a.log'                              = ('g' + 'hr_' + ('e' * 36))
                (Get-LogName 'glpat' 'ErrorLog')                                                             = ('gl' + 'pat-' + ('f' * 20))
                (Get-LogName 'awsid')                                                                        = ('AK' + 'IA' + ('H' * 16))
                (Get-LogName 'cookie')                                                                       = ('Cookie: _gitlab' + '_session=' + ('0' * 32))
                (Get-LogName 'setcookie' 'ErrorLog')                                                         = ('Set-Cookie: session=' + ('w' * 24) + '; HttpOnly')
                (Get-LogName 'awsenv')                                                                       = ('export AWS_' + 'SESSION_TOKEN=' + ('1' * 40))
                (Get-LogName 'awsjson')                                                                      = ('{"Credentials":{"Session' + 'Token": "' + ('2' * 40) + '"}}')
                (Get-LogName 'amzheader' 'ErrorLog')                                                         = ('X-Amz-' + 'Security-Token: ' + ('3' * 40))
                # Commands typed after a Ctrl+C, while the wrapper's transcript still records, at a custom prompt
                # (a "PS <folder>> " prompt cuts the copy there; see the next tests).
                'RunAllSubscriptions_transcript_2026-12-02_22-00-01.txt'                                    = ("work $ `$s = ConvertTo-SecureString -String '" + ('4' * 24) + "' -AsPlainText -Force")
                (Get-LogName 'clientsecret')                                                                 = ("work $ Connect-Thing -ClientSecret '" + ('5' * 24) + "'")
                (Get-LogName 'azlogin')                                                                      = ("work $ az login --service-principal -u 0 -p '" + ('6' * 24) + "' --tenant x")
                (Get-LogName 'curlcookie' 'ErrorLog')                                                        = ('curl -b "_gitlab' + '_session=' + ('7' * 32) + '" https://gitlab.example.com')
                # The same forms with no prompt in front (a custom prompt is not told apart).
                (Get-LogName 'entra')                                                                        = ('abc8' + 'Q~' + ('8' * 34))
                (Get-LogName 'awsget' 'ErrorLog')                                                            = ("aws configure get aws_secret_access_key`n" + ('9' * 40))
                (Get-LogName 'awsgetprofile')                                                                = ("aws configure get prod.aws_session_token`n" + ('j' * 40))
                (Get-LogName 'camelsecret')                                                                  = ("`$AppSecret = '" + ('k' * 24) + "'")
                (Get-LogName 'storagekey' 'ErrorLog')                                                        = ("New-AzStorageContext -StorageAccountName sa1 -StorageAccountKey '" + ('l' * 40) + "'")
                (Get-LogName 'azaccountkey')                                                                 = ('az storage blob list --account-name sa1 --account-key ' + ('m' * 40))
                (Get-LogName 'azloginequals' 'ErrorLog')                                                     = ('az login --service-principal -u 0 -p=' + ('n' * 24))
                # Azure DevOps PATs (learn.microsoft.com, "PAT format") and storage account keys as Microsoft's
                # own commands print them.
                (Get-LogName 'adoenv')                                                                       = ("work $ `$env:AZURE_DEVOPS_EXT_" + "PAT = '" + ('o' * 20) + "'")
                (Get-LogName 'adocamel' 'ErrorLog')                                                          = ("work $ `$MyPat = '" + ('p' * 20) + "'")
                (Get-LogName 'adonew')                                                                       = (('q' * 76) + 'AZ' + 'DO' + 'qqqq')
                (Get-LogName 'adolegacy' 'ErrorLog')                                                         = ('r' * 52)
                (Get-LogName 'adologin' 'ErrorLog')                                                          = ("echo '" + ('x2' * 13) + "' | az devops login --organization https://dev.azure.com/org")
                (Get-LogName 'keytable')                                                                     = ('key1    ' + ('T' * 86) + '== Full')
                (Get-LogName 'keyjson' 'ErrorLog')                                                           = ('    "value": "' + ('U' * 86) + '=="')
                # Password arguments of Azure, container, SQL and AWS commands, typed as text.
                (Get-LogName 'adminpw')                                                                      = ('work $ az vm create -n vm1 -g rg1 --admin-password ' + ('Gg1' * 8))
                (Get-LogName 'sqlp' 'ErrorLog')                                                              = ('work $ az sql db create -n d1 -g rg1 -u sqladmin -p ' + ('Ii2' * 8))
                (Get-LogName 'acrp')                                                                         = ('work $ az acr login -n reg -u 0 -p ' + ('Yy3' * 8))
                (Get-LogName 'dockerp' 'ErrorLog')                                                           = ('work $ docker login reg.azurecr.io -u 0 -p ' + ('Zz4' * 8))
                (Get-LogName 'invokesql')                                                                    = ('work $ Invoke-Sqlcmd -Query x -Username u -Password ' + ('Gi5' * 8))
                (Get-LogName 'sqlcmd' 'ErrorLog')                                                            = ("work $ sqlcmd -S s1 -U sqladmin -P '" + ('Iy6' * 8) + "'")
                (Get-LogName 'awsset')                                                                       = ('work $ aws configure set aws_secret_access_key ' + ('Yz7' * 8))
                (Get-LogName 'dockerlong' 'ErrorLog')                                                        = ('work $ docker login reg.azurecr.io --username 0 --password ' + ('Zg8' * 8))
                (Get-LogName 'mysqlglued')                                                                   = ('work $ mysql -h db1.mysql.database.azure.com -u admin1 -p' + ('Gy9' * 8))
                (Get-LogName 'pgpassword' 'ErrorLog')                                                        = ("work $ `$env:PG" + "PASSWORD = '" + ('Iz0' * 8) + "'")
                (Get-LogName 'sqlcmdpassword')                                                               = ('work $ SET SQLCMD' + 'PASSWORD=' + ('Yg1' * 8))
                (Get-LogName 'mysqldash' 'ErrorLog')                                                         = ('work $ mysql -h db1 -u admin1 -p-' + ('Zi2' * 8))
                (Get-LogName 'vmuser')                                                                       = ('work $ az vm user update -n vm1 -g rg1 -u azureuser -p ' + ('Gz3' * 8))
                (Get-LogName 'webappreg' 'ErrorLog')                                                         = ('work $ az webapp config container set -n app -g rg -r https://reg.azurecr.io -u reg -p ' + ('Iy4' * 8))
                # Commands that print or set a secret with no secret word next to the value.
                (Get-LogName 'acrshow')                                                                      = ("work $ az acr credential show -n reg1`n{`n  `"passwords`": [`n    {`n      `"name`": `"password`",`n      `"value`": `"" + ('Zy5' * 8) + "`"`n    }`n  ]`n}")
                (Get-LogName 'acrquery' 'ErrorLog')                                                          = ("work $ az acr credential show -n reg1 --query passwords[0].value -o tsv`n" + ('Gi6' * 8))
                (Get-LogName 'acrjson')                                                                      = ("    {`n      `"name`": `"password2`",`n      `"value`": `"" + ('Iz7' * 8) + "`"`n    }")
                (Get-LogName 'kvset' 'ErrorLog')                                                             = ('work $ az keyvault secret set --vault-name kv1 --name Example --value "' + ('Yg8' * 8) + '"')
                (Get-LogName 'kvshow')                                                                       = ("work $ az keyvault secret show --vault-name kv1 -n Example --query value -o tsv`n" + ('Zg9' * 8))
                (Get-LogName 'kvplain' 'ErrorLog')                                                           = ("work $ Get-AzKeyVaultSecret -VaultName kv1 -Name Example -AsPlainText`n" + ('Gy0' * 8))
                (Get-LogName 'casecret')                                                                     = ('work $ az containerapp secret set -n app1 -g rg1 --secrets dbpass=' + ('Iy1' * 8))
                (Get-LogName 'cacreate' 'ErrorLog')                                                          = ('work $ az containerapp create -n app1 -g rg1 --image x -s dbpass=' + ('Yz2' * 8))
                # Key-list commands and their output, and commands that print a secret as plain text.
                (Get-LogName 'sbcmd')                                                                        = ("work $ Get-AzServiceBusKey -ResourceGroupName rg1 -Namespace ns1 -Name Root`n" + ('Gq1' * 8))
                (Get-LogName 'sbjson' 'ErrorLog')                                                            = ('  "primary' + 'Key": "' + ('Iq2' * 8) + '",')
                (Get-LogName 'sbcli')                                                                        = ("work $ az servicebus namespace authorization-rule keys list -g rg1 --namespace-name ns1 -n Root --query primaryKey -o tsv`n" + ('Yq3' * 8))
                (Get-LogName 'ehcli' 'ErrorLog')                                                             = ("work $ az eventhubs namespace authorization-rule keys list -g rg1 --namespace-name ns1 -n Root`n" + ('Zq4' * 8))
                (Get-LogName 'key1json')                                                                     = ('  "key' + '1": "' + ('ab12' * 9) + '",')
                (Get-LogName 'key2list' 'ErrorLog')                                                          = ('Key' + '2 : ' + ('cd34' * 9))
                (Get-LogName 'cogcmd')                                                                       = ("work $ az cognitiveservices account keys list -n ai1 -g rg1 --query key1 -o tsv`n" + ('Gq5' * 8))
                (Get-LogName 'masterkey' 'ErrorLog')                                                         = ('  "master' + 'Key": "' + ('Iq6' * 8) + '",')
                (Get-LogName 'secondarylist')                                                                = ('Secondary' + 'Key   : ' + ('Yq7' * 8))
                (Get-LogName 'redis' 'ErrorLog')                                                             = ("work $ az redis list-keys -n r1 -g rg1 --query primaryKey -o tsv`n" + ('Zq8' * 8))
                (Get-LogName 'getazredis')                                                                   = ("work $ (Get-AzRedisCacheKey -Name r1 -ResourceGroupName rg1).PrimaryKey`n" + ('Gq9' * 8))
                (Get-LogName 'acrtoken' 'ErrorLog')                                                          = ("work $ az acr token credential generate -n t1 -r reg1 --password1 --query 'passwords[0].value' -o tsv`n" + ('Iq0' * 8))
                (Get-LogName 'acrtokenjson')                                                                 = ("      `"name`": `"password" + "1`",`n      `"value`": `"" + ('Yr1' * 8) + "`"")
                (Get-LogName 'convertfrom' 'ErrorLog')                                                       = ("work $ `$kv.SecretValue | ConvertFrom-SecureString -AsPlainText`n" + ('Zr2' * 8))
                (Get-LogName 'getsecret')                                                                    = ("work $ Get-Secret -Name db -AsPlainText`n" + ('Gr3' * 8))
                (Get-LogName 'netcred' 'ErrorLog')                                                           = ("work $ `$cred.GetNetworkCredential().Password`n" + ('Ir4' * 8))
                (Get-LogName 'secretvaluetext')                                                              = ("work $ `$kv.SecretValueText`n" + ('Yr5' * 8))
                (Get-LogName 'appsettings' 'ErrorLog')                                                       = ("work $ az webapp config appsettings list -n app -g rg`n    `"name`": `"DB_CONN`",`n    `"value`": `"" + ('Zr6' * 8) + "`"")
                (Get-LogName 'funcappsettings')                                                              = ("work $ az functionapp config appsettings list -n app -g rg`n    `"value`": `"" + ('Gr7' * 8) + "`"")
                (Get-LogName 'casecretlist' 'ErrorLog')                                                      = ("work $ az containerapp secret list -n app -g rg --show-values`n    `"value`": `"" + ('Ir8' * 8) + "`"")
                (Get-LogName 'casecretshow')                                                                 = ("work $ az containerapp secret show -n app -g rg --secret-name db`n    `"value`": `"" + ('Yr9' * 8) + "`"")
                # Secret environment variables read at the prompt, and more ways to print a SecureString.
                (Get-LogName 'envread' 'ErrorLog')                                                           = ("work $ `$Env:AZURE_CLIENT_" + "SECRET`n" + ('Zs1' * 8))
                (Get-LogName 'envbash')                                                                      = ("work $ echo `$ARM_CLIENT_" + "SECRET`n" + ('Gs2' * 8))
                (Get-LogName 'envlist' 'ErrorLog')                                                           = ("work $ Get-ChildItem env:`nAZURE_CLIENT_" + "SECRET            " + ('Is3' * 8))
                (Get-LogName 'printenv')                                                                     = ("work $ printenv | sort`nAZURE_TENANT_ID " + ('Ys4' * 8))
                (Get-LogName 'getenvvar' 'ErrorLog')                                                         = ("work $ [Environment]::GetEnvironmentVariable('AZURE_CLIENT_" + "SECRET')`n" + ('Zs5' * 8))
                (Get-LogName 'searchpair')                                                                   = ("work $ Get-AzSearchAdminKeyPair -ResourceGroupName rg1 -ServiceName s1`n`nPrimary                          Secondary`n-------                          ---------`n" + ('Gs6' * 8) + ' ' + ('Is7' * 8))
                (Get-LogName 'bstr' 'ErrorLog')                                                              = ("work $ `$p = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR(`$kv.SecretValue)`nwork $ [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR(`$p)`n" + ('Ys8' * 8))
                (Get-LogName 'netcredctor')                                                                  = ("work $ [System.Net.NetworkCredential]::new('', `$kv.SecretValue).Password`n" + ('Zs9' * 8))
                (Get-LogName 'gcenv' 'ErrorLog')                                                             = ("work $ Get-Content Env:AZURE_CLIENT_" + "SECRET`n" + ('Gt1' * 8))
                (Get-LogName 'gcalias')                                                                      = ("work $ gc env:AWS_SESSION_" + "TOKEN`n" + ('It2' * 8))
                (Get-LogName 'gienv' 'ErrorLog')                                                             = ("work $ (gi env:ARM_CLIENT_" + "SECRET).Value`n" + ('Yt3' * 8))
                (Get-LogName 'literalenv')                                                                   = ("work $ Get-ChildItem -LiteralPath env:`nVAULT_ADDR   " + ('Zt4' * 8))
                (Get-LogName 'cdenv' 'ErrorLog')                                                             = ("work $ cd env:`nwork $ ls`nVAULT_ADDR   " + ('Gt5' * 8))
                (Get-LogName 'bareenv')                                                                      = ("work $ env`nVAULT_" + "TOKEN_X=" + ('It6' * 8))
                (Get-LogName 'baresecret' 'ErrorLog')                                                        = ("work $ echo `$SECRET`n" + ('Yt7' * 8))
                (Get-LogName 'marshalansi')                                                                  = ("work $ `$p = [Runtime.InteropServices.Marshal]::SecureStringToCoTaskMemAnsi(`$kv.SecretValue)`nwork $ [Runtime.InteropServices.Marshal]::PtrToStringAnsi(`$p)`n" + ('Zt8' * 8))
                (Get-LogName 'irkey' 'ErrorLog')                                                             = ("work $ Get-AzDataFactoryV2IntegrationRuntimeKey -ResourceGroupName rg1 -DataFactoryName df1 -Name ir1`n`nAuthKey1  AuthKey2`n--------  --------`n" + ('Gt9' * 8) + ' ' + ('It0' * 8))
                (Get-LogName 'irjson')                                                                       = ('  "authKey1": "IR@0123abcd-0123-0123-0123-0123456789ab@df1@ServiceEndpoint=x@' + ('Yu1' * 8) + '",')
                (Get-LogName 'iraz' 'ErrorLog')                                                              = ("work $ az datafactory integration-runtime list-auth-key -g rg1 --factory-name df1 -n ir1 --query authKey1 -o tsv`n" + ('Zu2' * 8))
                (Get-LogName 'aksfile')                                                                      = ("work $ az aks get-credentials -g rg1 -n aks1 --admin --file -`nusers:`n- name: x`n  user:`n    client-key-data: LS0t" + 'LS1CRUdJTi' + ('Gu3' * 8))
                (Get-LogName 'kubectlraw' 'ErrorLog')                                                        = ("work $ kubectl config view --raw`n    " + "token: " + ('Iu4' * 8))
                (Get-LogName 'signalr')                                                                      = ("work $ az signalr key list -n sig1 -g rg1 --query primaryKey -o tsv`n" + ('Zv1' * 8))
                (Get-LogName 'batchkeys' 'ErrorLog')                                                         = ("work $ az batch account keys list -n b1 -g rg1 --query primary -o tsv`n" + ('Gv2' * 8))
                (Get-LogName 'mapskeys')                                                                     = ("work $ az maps account keys list -n m1 -g rg1 --query primaryKey -o tsv`n" + ('Iv3' * 8))
                (Get-LogName 'anykeys' 'ErrorLog')                                                           = ("work $ az webpubsub key show -n w1 -g rg1 --query primaryKey -o tsv`n" + ('Yv4' * 8))
                (Get-LogName 'akscert')                                                                      = ("work $ az aks get-credentials -g rg1 -n aks1 --admin -f -`n    client-certificate-data: " + ('Zv5' * 8))
                (Get-LogName 'envout' 'ErrorLog')                                                            = ("DATABRICKS_" + "TOKEN=" + ('Gv6' * 8) + "`nAZURE_OPENAI_" + "KEY=" + ('Iv7' * 8))
                (Get-LogName 'envtable')                                                                     = ("AZURE_CLIENT_" + "SECRET            " + ('Yv8' * 8))
                (Get-LogName 'glyphenv' 'ErrorLog')                                                          = ([string][char]0x00BB + " env`nVAULT_ADDR=" + ('Zv9' * 8))
                (Get-LogName 'usrbinenv')                                                                    = ("work $ /usr/bin/env`nVAULT_ADDR=" + ('Gw1' * 8))
                (Get-LogName 'quotedls' 'ErrorLog')                                                          = ("work $ ls 'env:'`nVAULT_ADDR     " + ('Iw2' * 8))
                (Get-LogName 'getenvvars')                                                                   = ("work $ [Environment]::GetEnvironmentVariables('Process')`nVAULT_ADDR     " + ('Yw3' * 8))
                (Get-LogName 'cmdset' 'ErrorLog')                                                            = ("at C:\work> cmd /c set`nVAULT_ADDR=" + ('Zw4' * 8))
                (Get-LogName 'kubesecret')                                                                   = ("work $ kubectl get secret db-credentials -o jsonpath='{.data.password}' | base64 -d`n" + ('Gw5' * 8))
                (Get-LogName 'kubetls' 'ErrorLog')                                                           = ("work $ kubectl -n prod get secrets tls1 -o jsonpath='{.data.tls\.key}'`n" + ('Iw6' * 8))
                (Get-LogName 'acslistkey')                                                                   = ("work $ az communication list-key -n acs1 -g rg1 --query primaryKey -o tsv`n" + ('Yw7' * 8))
                (Get-LogName 'acsregen' 'ErrorLog')                                                          = ("work $ az communication regenerate-key -n acs1 -g rg1 --key-type primary --query primaryKey -o tsv`n" + ('Zw8' * 8))
                (Get-LogName 'egkey')                                                                        = ("work $ Get-AzEventGridTopicKey -ResourceGroupName rg1 -TopicName topic1`nKey1   Key2`n----   ----`n" + ('Gw9' * 8) + ' ' + ('Ix1' * 8))
                (Get-LogName 'iotkey' 'ErrorLog')                                                            = ("work $ Get-AzIotHubKey -ResourceGroupName rg1 -Name hub1`n" + ('Yx2' * 8))
                (Get-LogName 'localuser')                                                                    = ("work $ az storage account local-user regenerate-password --account-name sa1 -g rg1 -n user1 --query sshPassword -o tsv`n" + ('Zx3' * 8))
                (Get-LogName 'kubens' 'ErrorLog')                                                            = ("work $ kubectl get -n prod secret tls1 -o yaml`n  tls.key: " + ('Gx4' * 8))
                (Get-LogName 'kubeoutfirst')                                                                 = ("work $ kubectl get -o jsonpath='{.data.dbpass}' secret db1`n" + ('Ix5' * 8))
                (Get-LogName 'kubekinds' 'ErrorLog')                                                         = ("work $ kubectl get configmap,secret -n prod -o yaml`n  dbpass: " + ('Yx6' * 8))
                (Get-LogName 'kuberaw')                                                                      = ("work $ kubectl get --raw /api/v1/namespaces/prod/secrets/db1`n{`"data`":{`"dbpass`":`"" + ('Zx7' * 8) + "`"}}")
                (Get-LogName 'pubcreds' 'ErrorLog')                                                          = ("work $ az webapp deployment list-publishing-credentials -n app1 -g rg1 --query publishingPassword -o tsv`n" + ('Gx8' * 8))
                (Get-LogName 'pubprofiles')                                                                  = ("work $ az functionapp deployment list-publishing-profiles -n app1 -g rg1 --query `"[0].userPWD`" -o tsv`n" + ('Ix9' * 8))
                (Get-LogName 'appconfig' 'ErrorLog')                                                         = ("work $ az appconfig credential list -n cfg1 -g rg1 --query `"[0].value`" -o tsv`n" + ('Yy1' * 8))
                (Get-LogName 'iotpolicy')                                                                    = ("work $ az iot hub policy show --hub-name hub1 -n iothubowner --query primaryKey -o tsv`n" + ('Zy2' * 8))
                (Get-LogName 'rbac' 'ErrorLog')                                                              = ("work $ az ad sp create-for-rbac -n app1 --query password -o tsv`n" + ('Gy3' * 8))
                (Get-LogName 'spreset')                                                                      = ("work $ az ad sp credential reset --id 0 --query password -o tsv`n" + ('Iy4' * 8))
                (Get-LogName 'spacedpw' 'ErrorLog')                                                          = ("work $ `$Password = 'red fox " + "runs freely'")
                (Get-LogName 'spacedjson')                                                                   = ('  "client_secret": "blue ' + 'sky over hills",')
                (Get-LogName 'spacedenv' 'ErrorLog')                                                         = ("work $ PGPASSWORD='green " + "tree by lake' psql -h db1")
                (Get-LogName 'kubelongopts')                                                                 = ("work $ kubectl --kubeconfig /work/kube/aks-contoso-prod-admin-config.yaml --context aks-contoso-prod-admin-context get secret db1 -o jsonpath='{.data.password}' | base64 -d`n" + ('Zy9' * 8))
                (Get-LogName 'cmdpercent' 'ErrorLog')                                                        = ("work $ cmd /c echo %AZURE_CLIENT_" + "SECRET%`n" + ('Gz1' * 8))
                (Get-LogName 'cmdpg')                                                                        = ("at C:\work> echo %PG" + "PASSWORD%`n" + ('Iz2' * 8))
                (Get-LogName 'optquoted' 'ErrorLog')                                                         = ("work $ az vm create -n vm1 -g rg1 --admin-username azadmin --admin-password 'Red fox " + "runs 1!'")
                (Get-LogName 'optquotedeq')                                                                  = ('work $ az cosmosdb create -g rg1 -n c1 --admin-password="Blue sky ' + 'over 2 hills"')
                (Get-LogName 'kuberawpath')                                                                  = ("work $ kubectl config view --raw -o jsonpath='{.users[0].user.client-key-data}'`nLS0t" + 'LS1CRUdJTiBFQyBQUklWQVRFIEtFWS0' + ('Yz3' * 8))
                (Get-LogName 'databricks')                                                                   = ("work $ databricks tokens create --comment support --lifetime-seconds 3600`n{`n  `"token_value`": `"da" + 'pi' + ('0a1b2c3d' * 4) + "`"`n}")
                # A short quoted password, which only the quoted-argument rule takes.
                (Get-LogName 'shortquoted' 'ErrorLog')                                                       = ("work $ Connect-Thing -Password '" + 'Qz7' + "!'")
            }
            foreach ($K in $Fakes.Keys) { New-TestFile (Join-Path $Root $K) $Fakes[$K] }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be $Fakes.Count
            Get-AllZipText $Result.Path | Should -Not -Match '(x{59}|a{36}|b{36}|c{36}|d{36}|e{36}|f{20}|H{16}|u{20}|(Vw3){18}|0{32}|w{24}|1{40}|2{40}|3{40}|4{24}|5{24}|6{24}|7{32}|8{34}|9{40}|j{40}|k{24}|l{40}|m{40}|n{24}|o{20}|p{20}|q{76}|r{52}|(Ab1){18}|(x2){13}|T{86}|U{86}|(Gg1){8}|(Ii2){8}|(Yy3){8}|(Zz4){8}|(Gi5){8}|(Iy6){8}|(Yz7){8}|(Zg8){8}|(Gy9){8}|(Iz0){8}|(Yg1){8}|(Zi2){8}|(Gz3){8}|(Iy4){8}|(Zy5){8}|(Gi6){8}|(Iz7){8}|(Yg8){8}|(Zg9){8}|(Gy0){8}|(Iy1){8}|(Yz2){8}|(Gq1){8}|(Iq2){8}|(Yq3){8}|(Zq4){8}|(ab12){9}|(cd34){9}|(Gq5){8}|(Iq6){8}|(Yq7){8}|(Zq8){8}|(Gq9){8}|(Iq0){8}|(Yr1){8}|(Zr2){8}|(Gr3){8}|(Ir4){8}|(Yr5){8}|(Zr6){8}|(Gr7){8}|(Ir8){8}|(Yr9){8}|(Zs1){8}|(Gs2){8}|(Is3){8}|(Ys4){8}|(Zs5){8}|(Gs6){8}|(Is7){8}|(Ys8){8}|(Zs9){8}|(Gt1){8}|(It2){8}|(Yt3){8}|(Zt4){8}|(Gt5){8}|(It6){8}|(Yt7){8}|(Zt8){8}|(Gt9){8}|(It0){8}|(Yu1){8}|(Zu2){8}|(Gu3){8}|(Iu4){8}|(Zv1){8}|(Gv2){8}|(Iv3){8}|(Yv4){8}|(Zv5){8}|(Gv6){8}|(Iv7){8}|(Yv8){8}|(Zv9){8}|(Gw1){8}|(Iw2){8}|(Yw3){8}|(Zw4){8}|(Gw5){8}|(Iw6){8}|(Yw7){8}|(Zw8){8}|(Gw9){8}|(Ix1){8}|(Yx2){8}|(Zx3){8}|(Gx4){8}|(Ix5){8}|(Yx6){8}|(Zx7){8}|(Gx8){8}|(Ix9){8}|(Yy1){8}|(Zy2){8}|(Gy3){8}|(Iy4){8}|Qz7!|(0a1b2c3d){4}|runs freely|over hills|by lake|(Zy9){8}|(Gz1){8}|(Iz2){8}|runs 1!|over 2 hills|(Yz3){8})'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($K in $Fakes.Keys) { ($Manifest | Where-Object { $_.Path -ceq $K }).Action | Should -BeLike '*not copied*token or key*' -Because $K }
        }

        It 'replaces the user and password of a web address by *** and copies the log: <What>' -ForEach @(
            @{ What = 'a short password'; Text = ('proxy http://made-user:sho' + 'rt@proxy.example.test:8080/ failed'); Want = 'proxy http://***@proxy.example.test:8080/ failed'; Count = 1 }
            @{ What = 'a user only'; Text = 'proxy http://made-user@proxy.example.test:8080/ failed'; Want = 'proxy http://***@proxy.example.test:8080/ failed'; Count = 1 }
            @{ What = 'a long password as .NET writes it'; Text = ("The proxy tunnel request to proxy 'http://made-user:q1%40x7" + "%2Fz3@proxy.example.test:8080/' failed with status code '407'."); Want = "The proxy tunnel request to proxy 'http://***@proxy.example.test:8080/' failed with status code '407'."; Count = 1 }
            @{ What = 'an @ in the password'; Text = ('HTTPS_PROXY is http://made-user:p@ss' + 'word1@proxy.example.test'); Want = 'HTTPS_PROXY is http://***@proxy.example.test'; Count = 1 }
            @{ What = 'two in one line'; Text = ('http://a:b' + 'c1@one.example.test, then http://d:e' + 'f2@two.example.test'); Want = 'http://***@one.example.test, then http://***@two.example.test'; Count = 2 }
            @{ What = 'a letter that is no ASCII letter'; Text = ('http://made-user:' + [char]0x00E0 + [char]0x00E9 + 'x@proxy.example.test ' + [char]0x00E9); Want = ('http://***@proxy.example.test ' + [char]0x00E9); Count = 1 }
            @{ What = 'a git address with a password'; Text = ('cloned https://user:' + ('u' * 20) + '@example.com/x.git'); Want = 'cloned https://***@example.com/x.git'; Count = 1 }
            @{ What = 'a git address with no user'; Text = ('git remote https://:' + ('Vw3' * 18) + '@dev.azure.com/org/p/_git/r'); Want = 'git remote https://***@dev.azure.com/org/p/_git/r'; Count = 1 }
            @{ What = 'a git address with a token alone'; Text = ('git remote add origin https://' + ('Ab1' * 18) + '@dev.azure.com/org/p/_git/r'); Want = 'git remote add origin https://***@dev.azure.com/org/p/_git/r'; Count = 1 }
        ) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $File = Join-Path $Root (Get-LogName 'proxy')
            New-TestFile $File ("first line`r`n" + $Text + "`nlast line")
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            Get-ZipEntryText $Result.Path ('logs/' + (Get-LogName 'proxy')) | Should -BeExactly ("first line`r`n" + $Want + "`nlast line")
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -ceq (Get-LogName 'proxy') }
            $Row.Action | Should -BeExactly ('copied, the user and password of {0} web address(es) replaced by ***' -f $Count)
            # The size and the SHA-256 stay those of the file on disk.
            $Row.Sha256 | Should -Be (Get-FileHash -LiteralPath $File -Algorithm SHA256).Hash.ToLowerInvariant()
            $Row.Bytes | Should -Be ([string](Get-Item -LiteralPath $File).Length)
        }

        It 'replaces them in a resume file and in both kinds of RunSummary.log too' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Secret = 'sho' + 'rt'
            $Text = '{"Reason":"proxy http://made-user:' + $Secret + '@proxy.example.test:8080/ failed"}'
            $Want = '{"Reason":"proxy http://***@proxy.example.test:8080/ failed"}'
            New-TestFile (Join-Path $Root '.resume-state-a3a8ee437933.json') $Text
            New-TestFile (Join-Path $Root '.rda-bundle-0123abcd-ab12/RunSummary.log') $Text
            $Stream = [System.IO.File]::Open((Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_10-00-00.zip'), [System.IO.FileMode]::CreateNew)
            $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
            $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry('RunSummary.log').Open())
            try { $Writer.Write($Text) } finally { $Writer.Dispose() }
            $Archive.Dispose(); $Stream.Dispose()
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            foreach ($Name in 'resume/.resume-state-a3a8ee437933.json', 'run-summary/.rda-bundle-0123abcd-ab12.RunSummary.log', 'run-summary/AllSubscriptions_ResourcesReport_2026-12-01_10-00-00.zip.RunSummary.log')
            {
                Get-ZipEntryText $Result.Path $Name | Should -BeExactly $Want -Because $Name
            }
            Get-AllZipText $Result.Path | Should -Not -Match "made-user|:$Secret@"
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -like 'AllSubscriptions_*' }
            $Row.Action | Should -BeExactly 'listed, not copied; its RunSummary.log copied, the user and password of 1 web address(es) replaced by ***'
        }

        It 'replaces one that a 1 MB block of the file ends in, wherever the block ends' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Address = 'http://made-user:sho' + 'rt@proxy.example.test:8080/'
            # The block ends in '://', in the user, in the password and just before the @.
            $Cuts = @(5, 6, 10, 18, ($Address.IndexOf([char]'@')))
            foreach ($Cut in $Cuts)
            {
                New-TestFile (Join-Path $Root (Get-LogName ('block' + $Cut))) (('x' * (1MB - $Cut - 1)) + ' ' + $Address + " end`n")
                # The same with no space before the address in the whole block.
                New-TestFile (Join-Path $Root (Get-LogName ('glued' + $Cut))) (('x' * (1MB - $Cut)) + $Address + " end`n")
            }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            foreach ($Cut in $Cuts)
            {
                foreach ($Kind in 'block', 'glued')
                {
                    $Text = Get-ZipEntryText $Result.Path ('logs/' + (Get-LogName ($Kind + $Cut)))
                    $Text.EndsWith("http://***@proxy.example.test:8080/ end`n", [System.StringComparison]::Ordinal) | Should -BeTrue -Because ('{0} {1}' -f $Kind, $Cut)
                    $Text.Contains('made-user', [System.StringComparison]::Ordinal) | Should -BeFalse
                }
            }
        }

        It 'leaves an @ outside the sign-in part of an address as it is' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Text = @(
                'someone@example.test signed in'
                '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg/providers/Microsoft.Web/sites/a@b'
                'GET https://management.azure.com/subscriptions/x/providers/Microsoft.Web/sites/a@b?x=c@d'
                'GET https://example.test?user=a@b and https://example.test#a@b'
                'proxy http://***@proxy.example.test:8080/ failed'
            ) -join "`n"
            New-TestFile (Join-Path $Root (Get-LogName 'plain')) $Text
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path ('logs/' + (Get-LogName 'plain')) | Should -BeExactly $Text
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -ceq (Get-LogName 'plain') }
            $Row.Action | Should -BeExactly 'copied'
        }

        It 'does not copy a log whose address holds a password that cannot be told apart, or that holds the replaced password once more' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Secret = 'Rk4%40' + 'moon77'
            $Files = [ordered]@{
                (Get-LogName 'quote')   = ("a`nproxy http://made-user:it'" + "s1@proxy.example.test")
                (Get-LogName 'again')   = ("proxy http://made-user:$Secret@proxy.example.test`nretry`nsign-in used $Secret")
                (Get-LogName 'decoded') = ("proxy http://made-user:$Secret@proxy.example.test`nsign-in used " + $Secret.Replace('%40', '@'))
                # Every other rule still holds after the address is replaced.
                (Get-LogName 'other')   = ("proxy http://made-user:$Secret@proxy.example.test Bearer $($script:FakeJwt)")
            }
            foreach ($K in $Files.Keys) { New-TestFile (Join-Path $Root $K) $Files[$K] }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 4
            Get-AllZipText $Result.Path | Should -Not -Match 'moon77|proxy\.example\.test'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            $Lines = @{ quote = 2; again = 3; decoded = 2; other = 1 }
            foreach ($Tag in $Lines.Keys)
            {
                $Why = if ($Tag -eq 'quote') { 'a web address in it holds a user or password that could not be replaced whole' } else { 'its text looks like a token or key' }
                ($Manifest | Where-Object { $_.Path -ceq (Get-LogName $Tag) }).Action | Should -BeExactly ('not copied ({0}, first in line {1})' -f $Why, $Lines[$Tag])
            }
        }

        It 'does not copy a log whose address holds a password with an @ and then <What>' -ForEach @(
            @{ What = 'a #'; Rest = 'tovik#hurna' }
            @{ What = 'a /'; Rest = 'tovik/hurna' }
            @{ What = 'a ?'; Rest = 'tovik?hurna' }
            @{ What = 'a quote'; Rest = "tovik'hurna" }
            @{ What = 'a double quote'; Rest = 'tovik"hurna' }
            @{ What = 'a <'; Rest = 'tovik<hurna' }
            @{ What = 'a space'; Rest = 'tovik hurna' }
            @{ What = 'a dot and a /'; Rest = 'tovik.x/hurna' }
            @{ What = 'a line break'; Rest = "tovik.x`nhurna" }
            @{ What = 'the end of the text'; Rest = 'tovik'; End = '' }
            @{ What = 'a second address in the line'; Rest = 'tovik/hurna'; End = '@proxy.example.test and http://d:ef2@two.example.test' }
        ) {
            $Tail = if ($null -eq $End) { '@proxy.example.test:8080/ failed' } else { $End }
            foreach ($Password in ('lon' + 'gmoon77'), 'p')
            {
                $Root = New-StoppedRunRoot $script:TestRoot
                $Text = 'proxy http://made-user:' + $Password + '@' + $Rest + $Tail
                New-TestFile (Join-Path $Root (Get-LogName 'open')) ("first line`n" + $Text + "`nlast line")
                $Stream = [System.IO.File]::Open((Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_10-00-00.zip'), [System.IO.FileMode]::CreateNew)
                $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
                $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry('RunSummary.log').Open())
                try { $Writer.Write("first line`n" + $Text + "`nlast line") } finally { $Writer.Dispose() }
                $Archive.Dispose(); $Stream.Dispose()
                $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
                $Result.Withheld | Should -Be 2
                Get-AllZipText $Result.Path | Should -Not -Match 'tovik|hurna|gmoon'
                $Why = 'not copied (a web address in it holds a user or password that could not be replaced whole, first in line {0})' -f $(if ($What -eq 'a line break') { 3 } else { 2 })
                $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
                ($Manifest | Where-Object { $_.Path -ceq (Get-LogName 'open') }).Action | Should -BeExactly $Why
                ($Manifest | Where-Object { $_.Path -like 'AllSubscriptions_*' }).Action | Should -BeExactly ('listed, not copied; its RunSummary.log ' + $Why)
            }
        }

        It 'does not copy a log where the rest of a password stands on the next line, or after a *** the log holds itself' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root (Get-LogName 'wrap')) ('proxy http://made-user:lon' + "gm`n      oon77@proxy.example.test:8080/ failed")
            New-TestFile (Join-Path $Root (Get-LogName 'stars')) ('proxy http://***@made-user:lon' + 'gmoon77@proxy.example.test:8080/ failed')
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 2
            Get-AllZipText $Result.Path | Should -Not -Match 'longm|oon77'
        }

        It 'does not copy a log whose token or key is cut in two by the ***' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root (Get-LogName 'cut')) ('bus sb://bus.example.test;Shared' + 'AccessKey=ab@tovik.hurna77 failed')
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 1
            Get-AllZipText $Result.Path | Should -Not -Match 'hurna77'
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -ceq (Get-LogName 'cut') }
            $Row.Action | Should -BeExactly 'not copied (its text looks like a token or key, first in line 1)'
        }

        It 'does not copy a log that holds the replaced password once more <What>' -ForEach @(
            @{ What = 'and it is short'; SignIn = 'made-user:Kx' + '9vQ'; Again = 'password Kx' + '9vQ refused' }
            @{ What = 'in small letters of the escape'; SignIn = 'made-user:lon' + 'g%2Fmoon'; Again = 'used lon' + 'g%2fmoon' }
            @{ What = 'in capitals'; SignIn = 'made-user:lon' + 'gmoon'; Again = 'USED LON' + 'GMOON' }
            @{ What = 'without the escape of JSON'; SignIn = 'made-user:lon' + 'g\u0026moon'; Again = 'used lon' + 'g&moon' }
            @{ What = 'without the escape of HTML'; SignIn = 'made-user:lon' + 'g&amp;moon'; Again = 'used lon' + 'g&moon' }
            @{ What = 'with the escape of JSON'; SignIn = 'made-user:lon' + 'g&moon'; Again = 'used lon' + 'g\u0026moon' }
            @{ What = 'in base64 with its user'; SignIn = 'made-user:lon' + 'gmoon'; Again = 'sent ' + [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('made-user:lon' + 'gmoon')) }
            @{ What = 'as a token given as the user'; SignIn = ('Ab1' * 8) + ':x'; Again = 'token is ' + ('Ab1' * 8) }
        ) {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root (Get-LogName 'more')) ('proxy http://' + $SignIn + "@proxy.example.test:8080/ failed`n" + $Again)
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 1
            $Row = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv) | Where-Object { $_.Path -ceq (Get-LogName 'more') }
            $Row.Action | Should -BeExactly 'not copied (its text looks like a token or key, first in line 2)'
        }

        It 'copies a log with a replaced address whatever stands after its host' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Lines = @('192.0.2.7:8080', '[2001:db8::7]:8080/', 'localhost:8080', 'proxy:8080/x?y#z', 'proxy.example.test.', 'proxy.example.test: refused', "proxy.example.test' said no", '(proxy.example.test), next', 'proxy.example.test\n', 'proxy.example.test')
            $Text = @($Lines | ForEach-Object { if ($_.StartsWith('(')) { '(http://made-user:p1@' + $_.Substring(1) } else { 'http://made-user:p1@' + $_ } }) -join "`n"
            New-TestFile (Join-Path $Root (Get-LogName 'hosts')) $Text
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            Get-ZipEntryText $Result.Path ('logs/' + (Get-LogName 'hosts')) | Should -BeExactly $Text.Replace('made-user:p1@', '***@')
        }

        It 'copies a transcript only up to the first command typed at the prompt after a stop' {
            $Root = New-StoppedRunRoot $script:TestRoot
            # The run's own lines, then the session the transcript went on recording after a Ctrl+C.
            $Run = "**********************`nPowerShell transcript start`nCollecting subscription 1 of 3`r`nPS>TerminatingError(): `"The pipeline has been stopped.`"`n"
            $Typed = "PS /work>prod> `$sp.PasswordCredentials.SecretText`n" + ('abc8' + 'Q~' + ('s' * 34)) + "`nPS /work>prod> exit`n"
            $Transcript = Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
            New-TestFile $Transcript ($Run + $Typed)
            # A report folder's transcript on Windows, with a line that ends in a carriage return only.
            $Inner = Join-Path $Root 'ResourcesReport202612022200000001a2b/Transcript_Log_ResourcesReport_202612022200000001a2b.txt'
            $InnerRun = "inventory line one`rinventory line two`r"
            New-TestFile $Inner ($InnerRun + "PS C:\Users\x> Get-Secret`r" + ('t' * 30) + "`r")
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt' | Should -BeExactly $Run
            Get-ZipEntryText $Result.Path 'logs/ResourcesReport202612022200000001a2b/Transcript_Log_ResourcesReport_202612022200000001a2b.txt' | Should -BeExactly $InnerRun
            Get-AllZipText $Result.Path | Should -Not -Match '(s{34}|t{30}|SecretText|Get-Secret)'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            $Row = $Manifest | Where-Object { $_.Path -ceq 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt' }
            $Row.Action | Should -Be ('copied up to the first command typed at the prompt ({0} of {1} bytes)' -f [System.Text.Encoding]::UTF8.GetByteCount($Run), (Get-Item -LiteralPath $Transcript).Length)
            $Row.Sha256 | Should -Be (Get-FileHash -LiteralPath $Transcript -Algorithm SHA256).Hash.ToLowerInvariant()
            $Row.Bytes | Should -Be ([string](Get-Item -LiteralPath $Transcript).Length)
        }

        It 'copies a transcript only up to the first command typed at a custom prompt: <What>' -ForEach @(
            @{ What = 'the debugger'; Prompt = '[DBG]: PS /work>> ' }
            @{ What = 'Starship'; Prompt = ([string][char]0x276F + ' ') }
            @{ What = 'bash'; Prompt = 'adm@host1:~$ ' }
        ) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Run = "PowerShell transcript start`nCollecting subscription 1 of 3`n"
            # A value no rule knows as a key: only the cut keeps it out.
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt') ($Run + $Prompt + "type notes`nFAKE-TYPED-VALUE`n")
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt' | Should -BeExactly $Run
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-TYPED-VALUE'
        }

        It 'still withholds a transcript whose run part, before the first typed command, holds a token' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt') ("run line`nsent Bearer " + ('o' * 24) + "`nPS /work> exit`n")
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 1
            Get-AllZipText $Result.Path | Should -Not -Match 'o{24}'
        }

        It 'does not copy a log that holds a token wrapped over several lines by Format-List' {
            $Root = New-StoppedRunRoot $script:TestRoot
            # A JWT header on its own: {"typ":"JWT" / {"alg": / {"kid": in base64url, built at run time.
            $Heads = @(('eyJ0eXAi' + 'OiJKV1QiLCJhbGciOiJSUzI1NiJ9'), ('eyJhbGci' + 'OiJSUzI1NiIsInR5cCI6IkpXVCJ9'), ('eyJraWQi' + 'OiJhYmMiLCJhbGciOiJSUzI1NiJ9'))
            $I = 0
            foreach ($H in $Heads)
            {
                $I++
                $Text = "work $ Get-AzAccessToken`n`nToken     : " + $H + "`n            " + ('.eyJ' + ('z' * 60)) + "`n            " + ('.' + ('y' * 40)) + "`nType      : Bearer`n"
                New-TestFile (Join-Path $Root (Get-LogName ('wrapped' + $I))) $Text
            }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be $Heads.Count
            Get-AllZipText $Result.Path | Should -Not -Match '(z{60}|y{40})'
        }

        It 'takes RunSummary.log only from a consolidated zip or staging folder with the exact name a run gives it' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root '.rda-bundle-not-from-rda/RunSummary.log') 'ARBITRARY-STAGED-FILE'
            New-TestFile (Join-Path $Root '.rda-bundle-0123abcd-ab12x/RunSummary.log') 'ARBITRARY-STAGED-FILE'
            foreach ($Z in 'AllSubscriptions_personal-backup.zip', 'AllSubscriptions_ResourcesReport_2026-12-01_10-00-00-x.zip')
            {
                $Stream = [System.IO.File]::Open((Join-Path $Root $Z), [System.IO.FileMode]::CreateNew)
                $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
                $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry('RunSummary.log').Open())
                try { $Writer.Write('ARBITRARY-ZIP-ENTRY') } finally { $Writer.Dispose() }
                $Archive.Dispose(); $Stream.Dispose()
            }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.RunSummary | Should -Be 0
            Get-AllZipText $Result.Path | Should -Not -Match 'ARBITRARY-'
        }

        It 'takes a next free name only in the range a run uses, -2 to -100' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Good = @('', '-2', '-100'); $Bad = @('-0', '-1', '-101', '-999')
            $MakeZip = {
                param([string]$Path, [string]$Text)
                $Stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew)
                $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
                $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry('RunSummary.log').Open())
                try { $Writer.Write($Text) } finally { $Writer.Dispose() }
                $Archive.Dispose(); $Stream.Dispose()
            }
            foreach ($N in ($Good + $Bad))
            {
                $Tag = if ($Good -contains $N) { 'GOOD' } else { 'BAD' }
                New-TestFile (Join-Path $Root ('RunAllSubscriptions_transcript_2026-12-01_10-00-00{0}.txt' -f $N)) ('{0} TRANSCRIPT {1}' -f $Tag, $N)
                & $MakeZip (Join-Path $Root ('AllSubscriptions_ResourcesReport_2026-12-01_10-00-00{0}.zip' -f $N)) ('{0} SUMMARY {1}' -f $Tag, $N)
                if ($N) { New-TestFile (Join-Path $Root ('.resume-state-0000000000dd.json.earlier-version{0}' -f $N)) ('{0} ASIDE {1}' -f $Tag, $N) }
                New-TestFile (Join-Path $Root ('.resume-state-0000000000dd.json.unreadable-20261202-220000{0}' -f $N)) ('{0} UNREADABLE {1}' -f $Tag, $N)
            }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Text = Get-AllZipText $Result.Path
            $Text | Should -Not -Match 'BAD (TRANSCRIPT|SUMMARY|ASIDE|UNREADABLE)'
            foreach ($N in $Good) { $Text | Should -Match ('GOOD TRANSCRIPT {0}' -f $N); $Text | Should -Match ('GOOD SUMMARY {0}' -f $N); $Text | Should -Match ('GOOD UNREADABLE {0}' -f $N) }
            foreach ($N in '-2', '-100') { $Text | Should -Match ('GOOD ASIDE {0}' -f $N) }
        }

        It 'takes RunSummary.log from a consolidated zip that took the next free name' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Stream = [System.IO.File]::Open((Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_10-00-00-2.zip'), [System.IO.FileMode]::CreateNew)
            $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
            $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry('RunSummary.log').Open())
            try { $Writer.Write('SECOND NAME SUMMARY') } finally { $Writer.Dispose() }
            $Archive.Dispose(); $Stream.Dispose()
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'run-summary/AllSubscriptions_ResourcesReport_2026-12-01_10-00-00-2.zip.RunSummary.log' | Should -BeExactly 'SECOND NAME SUMMARY'
        }

        It 'does not copy a log that holds any GitLab token prefix' {
            $Root = New-StoppedRunRoot $script:TestRoot
            # Every prefix in GitLab's "Token prefixes" table (docs.gitlab.com/security/tokens).
            $Prefixes = @('glpat', 'gloas', 'gldt', 'glrt', 'glrtr', 'glcbt', 'gljsrt', 'glptt', 'glft', 'glimt', 'glagent', 'glwt', 'glsoat', 'glffct')
            foreach ($P in $Prefixes) { New-TestFile (Join-Path $Root (Get-LogName ('gitlab' + $P))) ($P + '-' + ('g' * 24)) }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be $Prefixes.Count
            Get-AllZipText $Result.Path | Should -Not -Match 'g{24}'
        }

        It 'checks a long line that names an Azure database command in linear time' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root (Get-LogName 'longline')) ('az sql ' + ('x ' * 16000))
            # Many names of a command on one line, with no password option after any of them.
            New-TestFile (Join-Path $Root (Get-LogName 'manyhosts')) ((@(1..8000 | ForEach-Object { 'h{0}.mysql.database.azure.com' -f $_ }) -join ' ') + "`n" + ('az sql x ' * 8000) + "`n" + ('sqlcmd x ' * 8000) + "`n" + ('az login x ' * 8000) + "`n" + ('ConvertTo-SecureString x ' * 8000) + "`n" + ('Cookie:x' * 8000) + "`n" + ('eyJabc' * 16000) + "`n" + ('az keyvault secret x ' * 8000) + "`n" + ('az containerapp x ' * 8000) + "`n" + ('Get-AzKeyVaultSecret x ' * 8000) + "`n" + ('ConvertFrom-SecureString x ' * 8000) + "`n" + ('Get-Secret x ' * 8000) + "`n" + ('az servicebus x ' * 8000) + "`n" + ('Get-AzServiceBus x ' * 8000) + "`n" + ('primaryKey x ' * 8000) + "`n" + ('key1 x ' * 8000))
            $Watch = [System.Diagnostics.Stopwatch]::StartNew()
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Watch.Stop()
            $Result.Withheld | Should -Be 0
            # The whole run, loosely; each line's own time is checked in the last zip check tests.
            $Watch.Elapsed.TotalSeconds | Should -BeLessThan 20
        }

        It 'copies a -Verbose run''s transcript whose module load lines name key and secret commands' {
            $Root = New-StoppedRunRoot $script:TestRoot
            # PowerShell writes these lines when a -Verbose run loads its modules; they print no secret.
            $Names = @('Get-AzSshKey', 'New-AzSshKey', 'Get-AzStorageAccountKey', 'Get-AzServiceBusKey', 'Get-AzRedisCacheKey', 'Get-AzSearchAdminKeyPair', 'Get-AzContainerRegistryCredential',
                'Get-AzWebAppPublishingProfile', 'Get-AzFunctionAppSetting', 'Get-AzKeyVaultSecret', 'Get-AzKeyVaultKey', 'ConvertFrom-SecureString', 'ConvertTo-SecureString', 'Get-Secret', 'Get-AzAccessToken')
            $Lines = foreach ($N in $Names) { "VERBOSE: Exporting cmdlet '$N'."; "VERBOSE: Importing cmdlet '$N'."; "VERBOSE: Importing function '$N'." }
            $Text = "PowerShell transcript start`n" + ($Lines -join "`n") + "`nVERBOSE: Loading module from path 'Az.Compute.psm1'.`n"
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt') $Text
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt' | Should -BeExactly $Text
        }

        It 'still checks a VERBOSE line that is no module load line' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root (Get-LogName 'verboselogin')) ('VERBOSE: running docker login reg.azurecr.io -u 0 -p ' + ('Gu5' * 8))
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 1
            Get-AllZipText $Result.Path | Should -Not -Match '(Gu5){8}'
        }

        It 'copies a log whose names only start like a key prefix in another case' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Text = "Collecting storage account asiaeastprodstorage1 in eastasia`nVM AsiaPacificWebSrv001 stopped`nName: akiaprodstoragewest1 ok`nName: akiaprodstoragewestx ok`nGhp_abcdefghijklmnopqrstuvwxyz GLPAT-abcdefghijklmnopqrstuvwxyz`nVM ASIA" + "PACIFICWEBSRV001 stopped`nStorage AKIA" + "PRODUCTIONDATA01 listed`nUse -Secret (Read-Host -AsSecureString) to sign in`nGive -Secret and -Appid together`nssh -p 22 host1`nssh -p22 host1`nmysql -P 3306 -h db1`nmysql -u admin -p`nmysql -p --host db1`n  `"keyName`": `"key1`",`n  `"primaryKey`": null,`nVM masterkeyvault01 stopped`n  `"key1`": `"2026-01-18T00:15:52.1234567Z`",`nConvertFrom-SecureString was not called`nGet-Secret module not installed`nprimary key rotation done`ncd `$OLDPWD`nPath is `$env:PSModulePath`n`$X = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')`nVM sshkey01 uses Get-AzSshKey output`nRunning in the dev env`nThe cat sat on env: x`nResource type Microsoft.Web/sites tag env: prod`nls -la /tmp`nKubernetes token expired`nPWD=/work/x`nOLDPWD=/tmp`nPATH=/usr/bin`nSSH_AUTH_SOCK=/tmp/agent.1`naz keyvault list -g rg1`nThe set of keys`nwork $ kubectl get pods -n prod`nsecrets manager get done`nwork $ Get-AzSshKey -ResourceGroupName rg1`nwork $ Get-AzKeyVaultKey -VaultName kv1`nwork $ kubectl get pods mysecrets-app`nwork $ kubectl get pods my-secret`nwork $ az webapp list -g rg1`ndapi0a1b2c3d0a1b2c3d0a1b2c3d0a1b2c3`ndapiZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ`necho %PATH% %USERNAME% %TEMP%`n"
            New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt') $Text
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.Withheld | Should -Be 0
            Get-ZipEntryText $Result.Path 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt' | Should -BeExactly $Text
        }

        It 'does not copy a RunSummary.log whose text holds a token' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $ZipPath = Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_10-00-00.zip'
            $Stream = [System.IO.File]::Open($ZipPath, [System.IO.FileMode]::CreateNew)
            $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
            $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry('RunSummary.log').Open())
            try { $Writer.Write('summary "refreshToken": "' + ('r' * 30) + '"') } finally { $Writer.Dispose() }
            $Archive.Dispose(); $Stream.Dispose()
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result.RunSummary | Should -Be 0
            $Result.Withheld | Should -Be 1
            Get-AllZipText $Result.Path | Should -Not -Match 'r{30}'
        }
    }

    Context 'an -OutputPath reached through a linked parent folder' {
        It 'refuses an -OutputPath whose parent links into the inventory folder, new or existing, and writes nothing' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $null = New-Item -ItemType Directory -Path (Join-Path $Root 'already here')
            $Before = Get-TreeState $Root
            $Link = Join-Path $script:TestRoot ('parent-link-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-FolderLink $Link $Root
            Invoke-Bundle -InventoryRoot $Root -OutputPath (Join-Path $Link 'support') 3>$null | Should -BeNullOrEmpty
            Invoke-Bundle -InventoryRoot $Root -OutputPath (Join-Path $Link 'already here') 3>$null | Should -BeNullOrEmpty
            Invoke-Bundle -InventoryRoot $Root -OutputPath (Join-Path (Join-Path $Link 'already here') 'deeper') 3>$null | Should -BeNullOrEmpty
            Get-TreeState $Root | Should -Be $Before
        }

        It 'refuses the physical path of an inventory folder given through a linked parent' {
            $Real = New-StoppedRunRoot $script:TestRoot
            $LinkBase = Join-Path $script:TestRoot ('base-link-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-FolderLink $LinkBase (Split-Path $Real -Parent)
            $ViaLink = Join-Path $LinkBase (Split-Path $Real -Leaf)
            $Before = Get-TreeState $Real
            Invoke-Bundle -InventoryRoot $ViaLink -OutputPath (Join-Path $Real 'support') 3>$null | Should -BeNullOrEmpty
            Get-TreeState $Real | Should -Be $Before
            $Result = Invoke-Bundle -InventoryRoot $ViaLink -OutputPath (New-OutputFolder)
            Get-ZipEntryNames $Result.Path | Should -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
        }
    }

    Context 'depth, report-folder logs and a log still open' {
        It 'names a folder deeper than 3 levels without listing its files, and says so in README.txt' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile ([System.IO.Path]::Combine($Root, 'a', 'b', 'c', 'DebugLog_level3.log')) 'level three'
            New-TestFile ([System.IO.Path]::Combine($Root, 'a', 'b', 'c', 'd', 'DebugLog_deep.log')) 'too deep'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            ($Manifest | Where-Object { $_.Path -ceq 'a/b/c/d/' }).Action | Should -Be 'folder not listed (too deep)'
            ($Manifest | Where-Object { $_.Path -ceq 'a/b/c/DebugLog_level3.log' }).Action | Should -Be 'listed, not opened (not a name the tool writes)'
            @($Manifest | Where-Object { $_.Path -like 'a/b/c/d/?*' }) | Should -BeNullOrEmpty
            Get-ZipEntryText $Result.Path 'README.txt' | Should -Match 'up to 3 folders down'
        }

        It 'names the folder of kept metric answers, does not copy or list what is in it, and says so in README.txt' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Kept = '.metrics-progress-0123456789ab-11111111-2222-4333-8444-555555555555'
            New-TestFile ([System.IO.Path]::Combine($Root, $Kept, 'metrics-progress.json')) 'marker text'
            New-TestFile ([System.IO.Path]::Combine($Root, $Kept, ('a' * 32), ('part-1-{0}.json.gz' -f ('b' * 32)))) 'kept answers'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            ($Manifest | Where-Object { $_.Path -ceq "$Kept/" }).Action | Should -Be 'folder not listed (metric answers kept for a run that goes on: hashes and numbers, no names)'
            @($Manifest | Where-Object { $_.Path -like "$Kept/?*" }) | Should -BeNullOrEmpty
            Get-AllZipText $Result.Path | Should -Not -Match 'marker text|kept answers'
            Get-ZipEntryText $Result.Path 'README.txt' | Should -Match '\.metrics-progress-\* folders'
        }

        It 'copies DebugLog and ErrorLog files of a report folder' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'ResourcesReport202612022200000001a2b/DebugLog_ResourcesReport_202612022200000001a2b.log') 'inner debug'
            New-TestFile (Join-Path $Root 'ResourcesReport202612022200000001a2b/ErrorLog_ResourcesReport_202612022200000001a2b.log') 'inner error'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'logs/ResourcesReport202612022200000001a2b/DebugLog_ResourcesReport_202612022200000001a2b.log' | Should -BeExactly 'inner debug'
            Get-ZipEntryText $Result.Path 'logs/ResourcesReport202612022200000001a2b/ErrorLog_ResourcesReport_202612022200000001a2b.log' | Should -BeExactly 'inner error'
        }

        It 'copies a log another process still holds open for writing' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Open = Join-Path $Root (Get-LogName 'open')
            $Writer = [System.IO.File]::Open($Open, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
            try
            {
                $Bytes = [System.Text.Encoding]::UTF8.GetBytes('still writing')
                $Writer.Write($Bytes, 0, $Bytes.Length); $Writer.Flush()
                $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            }
            finally { $Writer.Dispose() }
            Get-ZipEntryText $Result.Path ('logs/' + (Get-LogName 'open')) | Should -BeExactly 'still writing'
        }
    }

    Context 'duplicate names' {
        It 'keeps the logs of two report folders apart' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $A = 'ResourcesReport20261202220000000aaaa'; $B = 'ResourcesReport20261202220000000bbbb'
            New-TestFile (Join-Path $Root "$A/Diagnostics_ResourcesReport_20261202220000000aaaa.log") 'from A'
            New-TestFile (Join-Path $Root "$B/Diagnostics_ResourcesReport_20261202220000000bbbb.log") 'from B'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path "logs/$A/Diagnostics_ResourcesReport_20261202220000000aaaa.log" | Should -BeExactly 'from A'
            Get-ZipEntryText $Result.Path "logs/$B/Diagnostics_ResourcesReport_20261202220000000bbbb.log" | Should -BeExactly 'from B'
        }

        It 'does not take logs from a folder the tool did not make, or that lack the folder stamp' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'not-a-report/Diagnostics_notes.log') 'FAKE-NONREPORT-A'
            New-TestFile (Join-Path $Root 'backup/DebugLog_ResourcesReport_202612022200000001a2b.log') 'FAKE-NONREPORT-B'
            New-TestFile (Join-Path $Root 'ResourcesReport202612022200000001a2b/Diagnostics_other.log') 'FAKE-NONREPORT-C'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-NONREPORT'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            ($Manifest | Where-Object { $_.Path -ceq 'backup/DebugLog_ResourcesReport_202612022200000001a2b.log' }).Action | Should -Be 'listed, not copied'
            foreach ($N in 'not-a-report/Diagnostics_notes.log', 'ResourcesReport202612022200000001a2b/Diagnostics_other.log')
            {
                ($Manifest | Where-Object { $_.Path -ceq $N }).Action | Should -Be 'listed, not opened (not a name the tool writes)' -Because $N
            }
        }

        It 'gives names that differ only in case, or clash after making them safe, their own entries' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Upper = Get-LogName 'Case'
            New-TestFile (Join-Path $Root $Upper) 'upper'
            New-TestFile (Join-Path $Root $Upper.ToLowerInvariant()) 'lower'
            New-TestFile (Join-Path $Root 'Re:port20261202220000000aaaa/Diagnostics_Re:port_20261202220000000aaaa.log') 'colon'
            New-TestFile (Join-Path $Root 'Re_port20261202220000000aaaa/Diagnostics_Re_port_20261202220000000aaaa.log') 'underscore'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Names = Get-ZipEntryNames $Result.Path
            $Lower = @($Names | ForEach-Object { $_.ToLowerInvariant() })
            @($Lower | Group-Object | Where-Object { $_.Count -gt 1 }) | Should -BeNullOrEmpty
            $Stem = ('logs/' + $Upper -replace '\.log$', '').ToLowerInvariant()
            $Texts = @($Names | Where-Object { $_.ToLowerInvariant().StartsWith($Stem) -or $_ -match '^logs/Re_port' } | ForEach-Object { Get-ZipEntryText $Result.Path $_ }) | Sort-Object
            $Texts | Should -Be @('colon', 'lower', 'underscore', 'upper')
        }

        It 'puts the number of a name that differs only in case before its extension on a host set to Thai (th-TH), whose text rules skip marks such as . and /' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            # Names of the shape the tool writes: the script copies no other log.
            $Upper = Get-LogName 'Case'
            New-TestFile (Join-Path $Root $Upper) 'upper'
            New-TestFile (Join-Path $Root $Upper.ToLowerInvariant()) 'lower'
            $Saved = [cultureinfo]::CurrentCulture
            try
            {
                [cultureinfo]::CurrentCulture = [cultureinfo]::new('th-TH')
                $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            }
            finally { [cultureinfo]::CurrentCulture = $Saved }
            $Stem = '(?i)^logs/' + [regex]::Escape(($Upper -replace '\.log$', ''))
            $Names = @(Get-ZipEntryNames $Result.Path | Where-Object { $_ -match $Stem })
            $Names.Count | Should -Be 2
            @($Names | Where-Object { $_ -notmatch ($Stem + '(~2)?\.log$') }) | Should -BeNullOrEmpty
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
        It 'refuses an -OutputPath that is a file' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $File = Join-Path $script:TestRoot ('a-file-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            [System.IO.File]::WriteAllText($File, 'x')
            Invoke-Bundle -InventoryRoot $Root -OutputPath $File 3>$null | Should -BeNullOrEmpty
            [System.IO.File]::ReadAllText($File) | Should -BeExactly 'x'
        }

        It 'counts a report folder it cannot read as could not be read, and says so' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Locked = Join-Path $Root 'ResourcesReportLocked'
            New-TestFile (Join-Path $Locked 'DebugLog_inside.log') 'locked folder'
            & chmod 000 $Locked
            try { $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String }
            finally { & chmod 700 $Locked }
            $Zip = ($Printed -split "`n" | Where-Object { $_ -match 'RdaSupportLogs_.*\.zip\s*$' } | Select-Object -Last 1).Trim()
            ((Get-ZipEntryText $Zip 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'ResourcesReportLocked/' }).Action | Should -Be 'folder could not be read'
            $Printed | Should -Match 'Could not be read: +1 \(files or folders'
        }

        It 'does not take a log whose name ends in a line break' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile ([System.IO.Path]::Combine($Root, (Get-LogName 'a') + "`n")) 'line break name'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            $Result | Should -Not -BeNullOrEmpty
            Get-AllZipText $Result.Path | Should -Not -Match 'line break name'
        }

        It 'still names old links and sign-in folders under -SinceTime' -Skip:($IsWindows) {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Outside = Join-Path $script:TestRoot ('since-out-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-TestFile (Join-Path $Outside 'x.log') 'x'
            $Link = Join-Path $Root (Get-LogName 'oldlink')
            $null = New-Item -ItemType SymbolicLink -Path $Link -Target (Join-Path $Outside 'x.log')
            & touch -h -d '2020-01-01' $Link
            $OldPipe = Join-Path $Root (Get-LogName 'oldpipe')
            & mkfifo $OldPipe
            & touch -d '2020-01-01' $OldPipe
            (Get-Item -LiteralPath (Join-Path $Root '.azure') -Force).LastWriteTimeUtc = [datetime]'2020-01-01'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) -SinceTime ([datetime]::UtcNow.AddHours(-1))
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            ($Manifest | Where-Object { $_.Path -ceq (Get-LogName 'oldlink') }).Action | Should -Be 'link, not followed'
            ($Manifest | Where-Object { $_.Path -ceq (Split-Path $OldPipe -Leaf) }).Action | Should -Be 'not a regular file, not read'
            ($Manifest | Where-Object { $_.Path -ceq '.azure/' }).Action | Should -Be 'folder not read (may hold a sign-in)'
        }

        It 'still names folders it could not read and folders too deep under -SinceTime' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile ([System.IO.Path]::Combine($Root, 'a', 'b', 'c', 'd', 'x.log')) 'deep'
            $Locked = Join-Path $Root 'LockedOld'
            $null = New-Item -ItemType Directory -Path $Locked
            & chmod 000 $Locked
            try { $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) -SinceTime ([datetime]::UtcNow.AddHours(-1)) }
            finally { & chmod 700 $Locked }
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            ($Manifest | Where-Object { $_.Path -ceq 'a/b/c/d/' }).Action | Should -Be 'folder not listed (too deep)'
            ($Manifest | Where-Object { $_.Path -ceq 'LockedOld/' }).Action | Should -Be 'folder could not be read'
        }

        It 'keeps going past a folder find(1) may not read, also when the session makes native errors stop' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Locked = Join-Path $Root 'ResourcesReportLocked2'
            New-TestFile (Join-Path $Locked 'DebugLog_inside.log') 'locked folder'
            & chmod 000 $Locked
            $PSNativeCommandUseErrorActionPreference = $true
            try { $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) }
            finally { $PSNativeCommandUseErrorActionPreference = $false; & chmod 700 $Locked }
            $Result | Should -Not -BeNullOrEmpty
            ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'ResourcesReportLocked2/' }).Action | Should -Be 'folder could not be read'
        }

        It 'honours a -SinceTime given in UTC' {
            $Root = New-StoppedRunRoot $script:TestRoot
            $Old = Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
            (Get-Item -LiteralPath $Old).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-3)
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) -SinceTime ([datetime]::UtcNow.AddHours(-1))
            Get-ZipEntryNames $Result.Path | Should -Not -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
            Get-ZipEntryNames $Result.Path | Should -Contain 'logs/RunAllSubscriptions_failures_2026-12-02_22-00-00-000_ab12.log'
        }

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
            $Locked = Join-Path $Root (Get-LogName 'locked')
            New-TestFile $Locked 'locked'
            & chmod 000 $Locked
            try { $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder) }
            finally { & chmod 600 $Locked }
            ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq (Get-LogName 'locked') }).Action | Should -Be 'could not be read'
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

        It 'copies the logs a direct ResourceInventory.ps1 run writes into its -OutputDirectory, given as the root' {
            # ResourceInventory.ps1 -OutputDirectory <folder> without -RunAllSubs: <kind>_<report name>_<stamp>.log beside the report data.
            $Root = Join-Path $script:TestRoot ('direct-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-TestFile (Join-Path $Root 'DebugLog_ResourcesReport_202612022200000001a2b.log') 'direct debug log'
            New-TestFile (Join-Path $Root 'ErrorLog_ContosoReport_202612022200000001a2b.log') 'direct error log'
            New-TestFile (Join-Path $Root 'Transcript_Log_ResourcesReport_202612022200000001a2b.txt') 'direct transcript'
            New-TestFile (Join-Path $Root 'Diagnostics_ResourcesReport_202612022200000001a2b.log') 'direct diagnostics'
            New-TestFile (Join-Path $Root 'Inventory_ResourcesReport_202612022200000001a2b.json') 'FAKE-INVENTORY-ROW'
            New-TestFile (Join-Path $Root 'ResourcesReport_202612022200000001a2b.zip') 'FAKE-REPORT-ZIP'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'logs/DebugLog_ResourcesReport_202612022200000001a2b.log' | Should -BeExactly 'direct debug log'
            Get-ZipEntryText $Result.Path 'logs/ErrorLog_ContosoReport_202612022200000001a2b.log' | Should -BeExactly 'direct error log'
            Get-ZipEntryText $Result.Path 'logs/Transcript_Log_ResourcesReport_202612022200000001a2b.txt' | Should -BeExactly 'direct transcript'
            Get-ZipEntryText $Result.Path 'logs/Diagnostics_ResourcesReport_202612022200000001a2b.log' | Should -BeExactly 'direct diagnostics'
            $Result.Logs | Should -Be 4
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-INVENTORY-ROW|FAKE-REPORT-ZIP'
        }

        It 'copies a direct run''s logs at the top whose report name holds a word such as pass, auth or key (a company name), once their text is checked' {
            $Root = Join-Path $script:TestRoot ('direct-company-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $Logs = @('Transcript_Log_Compass_202612022200000001a2b.txt', 'Diagnostics_Compass_202612022200000001a2b.log', 'DebugLog_AuthorityKeys_202612022200000001a2b.log', 'ErrorLog_Compass_202612022200000001a2b.log')
            foreach ($N in $Logs) { New-TestFile (Join-Path $Root $N) ('text of ' + $N) }
            # The text check holds for them too.
            New-TestFile (Join-Path $Root 'DebugLog_Compass_202612022200000001a2b.log') ('sent Bearer ' + ('o' * 24))
            # A word no company name holds, and a name that is not the tool's exact one, stay closed.
            New-TestFile (Join-Path $Root 'DebugLog_ContosoKeyVault_202612022200000001a2b.log') 'FAKE-KEYVAULT-LOG'
            New-TestFile (Join-Path $Root 'DebugLog_Compass.log') 'FAKE-NO-STAMP'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            foreach ($N in $Logs) { Get-ZipEntryText $Result.Path ('logs/' + $N) | Should -BeExactly ('text of ' + $N) }
            $Result.Logs | Should -Be 4
            $Result.Withheld | Should -Be 1
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-KEYVAULT-LOG|FAKE-NO-STAMP|o{24}'
            $Manifest = @((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv)
            foreach ($N in 'DebugLog_ContosoKeyVault_202612022200000001a2b.log', 'DebugLog_Compass.log') { ($Manifest | Where-Object { $_.Path -ceq $N }).Action | Should -Be 'not read (may hold a sign-in)' -Because $N }
        }

        It 'says once, in yellow, how many logs it left in a folder that is neither the root nor a report folder, and how to take them' {
            $Root = New-StoppedRunRoot $script:TestRoot
            foreach ($N in 'Transcript_Log_Compass_202612022200000001a2b.txt', 'Diagnostics_Compass_202612022200000001a2b.log', 'DebugLog_Compass_202612022200000001a2b.log') { New-TestFile (Join-Path $Root ('contoso-direct/' + $N)) 'FAKE-LEFT-OUT' }
            New-TestFile (Join-Path $Root 'contoso-direct/notes.log') 'FAKE-LEFT-OUT'
            New-TestFile (Join-Path $Root 'contoso-direct/DebugLog_ContosoKeyVault_202612022200000001a2b.log') 'FAKE-LEFT-OUT'
            $Records = @(& $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1)
            $global:LASTEXITCODE | Should -Be 0
            Get-AllZipText ([string]$Records[-1]) | Should -Not -Match 'FAKE-LEFT-OUT'
            $Said = @($Records | Where-Object { $_ -is [System.Management.Automation.InformationRecord] -and [string]$_.MessageData.Message -match 'Logs left out' })
            $Said.Count | Should -Be 1
            [string]$Said[0].MessageData.ForegroundColor | Should -Be 'Yellow'
            [string]$Said[0].MessageData.Message | Should -Match 'Logs left out: +3 .*run this script again with that folder as -InventoryRoot'
            [string]$Said[0].MessageData.Message | Should -Not -Match 'contoso|compass'
            # The way out it names: that folder as the root takes all three.
            $Second = Invoke-Bundle -InventoryRoot (Join-Path $Root 'contoso-direct') -OutputPath (New-OutputFolder)
            $Second.Logs | Should -Be 3
        }

        It 'names each withheld log with the line to look at, in yellow, and says what to do' {
            $Root = New-StoppedRunRoot $script:TestRoot
            # One false hit: a word that ends in "key" after env:.
            New-TestFile (Join-Path $Root (Get-LogName 'falsehit')) ("run line`nrun line two`ntag env:monkey`n")
            $Records = @(& $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1)
            $global:LASTEXITCODE | Should -Be 0
            $Said = @($Records | Where-Object { $_ -is [System.Management.Automation.InformationRecord] -and [string]$_.MessageData.ForegroundColor -eq 'Yellow' } | ForEach-Object { [string]$_.MessageData.Message })
            $Said | Should -Contain ('    {0}, line 3: its text looks like a token or key' -f (Get-LogName 'falsehit'))
            $Said | Should -Contain '    Look at that line: if it holds no key and no password, send that file by hand. A file can hold more such lines.'
            ($Said -join "`n") | Should -Not -Match 'monkey|more: manifest'
        }

        It 'says on the screen why each log was withheld, as manifest.csv does, and how many more there are than the ten it names' {
            $Root = New-StoppedRunRoot $script:TestRoot
            # First by name, so it is one of the ten.
            New-TestFile (Join-Path $Root ('DebugLog_ResourcesReport_202612022200000001a2b_{0}.log' -f [guid]::Empty)) ("run line`nproxy http://tovik:pa@ss/wo@proxy.example:80`n")
            foreach ($N in 1..11) { New-TestFile (Join-Path $Root (Get-LogName ('hit{0:d2}' -f $N))) ("run line`nrun line two`ntag env:monkey`n") }
            $Records = @(& $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1)
            $global:LASTEXITCODE | Should -Be 0
            $Said = @($Records | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData.Message })
            @($Said | Where-Object { $_ -match '^    \S+, line \d+: ' }).Count | Should -Be 10
            $Said | Should -Contain '    and 2 more: manifest.csv names each with its line and reason'
            $Manifest = @(Get-ZipEntryText ([string]$Records[-1]) 'manifest.csv' | ConvertFrom-Csv)
            foreach ($Line in @($Said | Where-Object { $_ -match '^    \S+, line \d+: ' }))
            {
                $Name, $At, $Why = [regex]::Match($Line, '^    (\S+), line (\d+): (.*)$').Groups[1..3].Value
                @($Manifest | Where-Object { $_.Path -ceq $Name })[0].Action | Should -BeExactly ('not copied ({0}, first in line {1})' -f $Why, $At)
            }
            ($Said -join "`n") | Should -Match 'line 2: a web address in it holds a user or password that could not be replaced whole'
        }

        It 'counts, in yellow, a log, a resume file and a report folder it did not take because of their names' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'ContosoSecretLab202612022200000001a2b/DebugLog_ContosoSecretLab_202612022200000001a2b.log') 'FAKE-NOT-TAKEN'
            New-TestFile (Join-Path $Root 'DebugLog_ContosoKeyVault_202612022200000001a2b.log') 'FAKE-NOT-TAKEN'
            New-TestFile (Join-Path $Root 'DebugLog_ResourcesReport_202612022200.log') 'FAKE-NOT-TAKEN'
            New-TestFile (Join-Path $Root '.resume-state-0000000000ee.json.other-form') 'FAKE-NOT-TAKEN'
            # Not like a log of the tool: not counted.
            New-TestFile (Join-Path $Root 'secret-notes/a.txt') 'FAKE-NOT-TAKEN'
            $Records = @(& $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1)
            $global:LASTEXITCODE | Should -Be 0
            Get-AllZipText ([string]$Records[-1]) | Should -Not -Match 'FAKE-NOT-TAKEN'
            $Said = @($Records | Where-Object { $_ -is [System.Management.Automation.InformationRecord] -and [string]$_.MessageData.Message -match 'Not taken by name' })
            $Said.Count | Should -Be 1
            [string]$Said[0].MessageData.ForegroundColor | Should -Be 'Yellow'
            [string]$Said[0].MessageData.Message | Should -Match 'Not taken by name: +4 '
            [string]$Said[0].MessageData.Message | Should -Not -Match 'contoso'
        }

        It 'copies the RunSummary.log and the unread resume state of an older version, by their exact names' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root '.rda-bundle-0123abcd/RunSummary.log') 'OLDER SUMMARY'
            New-TestFile (Join-Path $Root '.resume-state-0000000000ff.json.unreadable-20261202220000123') 'OLDER STATE'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'run-summary/.rda-bundle-0123abcd.RunSummary.log' | Should -BeExactly 'OLDER SUMMARY'
            Get-ZipEntryText $Result.Path 'resume/.resume-state-0000000000ff.json.unreadable-20261202220000123' | Should -BeExactly 'OLDER STATE'
        }

        It 'says nothing of logs left out when every log of the tool was taken' {
            $Root = New-StoppedRunRoot $script:TestRoot
            New-TestFile (Join-Path $Root 'not-a-report/Diagnostics_notes.log') 'not a log of the tool'
            $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String
            $Printed | Should -Match 'Logs copied: +8'
            $Printed | Should -Not -Match 'left out|Not taken by name'
        }

        It 'copies every log under the name the tool''s own code gives it (a renamed log fails here)' {
            # Each statement of the scripts that names a .log or .txt file is run on its own, with the values a run has,
            # and the file it names is made at the root, where a direct run and Run-AllSubscriptions.ps1 write them.
            $Root = Join-Path $script:TestRoot ('writers-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $null = [System.IO.Directory]::CreateDirectory($Root)
            $Parse = { param($Name) [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $Name), [ref]$null, [ref]$null) }
            $GetStatement = {
                param($Ast, [string[]]$Also)
                $Ast.FindAll({
                        param($A)
                        $A -is [System.Management.Automation.Language.AssignmentStatementAst] -and ($A.Left.Extent.Text -in $Also -or
                            @($A.Right.FindAll({ param($S) $S -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $S.Value -match '\.(log|txt)\z' }, $true)).Count -gt 0)
                    }, $true) | Where-Object { $null -eq $_.Right.Find({ param($S) $S -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) } | Sort-Object { $_.Extent.StartOffset }
            }
            $Inventory = & $Parse 'ResourceInventory.ps1'
            $Wrapper = & $Parse 'Run-AllSubscriptions.ps1'
            $WrapperFunctions = & $Parse 'Functions/RunAllSubscriptions.Functions.ps1'
            $NewFile = $WrapperFunctions.Find({ param($A) $A -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $A.Name -eq 'New-RunOutputFile' }, $true)
            $Statements = @(& $GetStatement $Inventory @('$Global:CurrentDateTime')) + @(& $GetStatement (& $Parse 'Functions/ResourceInventory.Functions.ps1') @()) + @(& $GetStatement $Wrapper @('$WrapperTranscriptStem'))
            $Names = & {
                . ([scriptblock]::Create($NewFile.Extent.Text))
                $ProcDiscriminator = '1a2b'; $RunKey = '0123abcd'; $S = 1; $ReportName = 'ResourcesReport'
                $DefaultPath = $Root + [System.IO.Path]::DirectorySeparatorChar
                $ErrorLogDir = $DebugLogDir = $InventoryRoot = $Root
                foreach ($SubTag in '00000000-0000-0000-0000-000000000001', $null)
                {
                    foreach ($Statement in $Statements)
                    {
                        $ErrorLogSubTag = $DebugLogSubTag = if ($SubTag) { $SubTag } else { $CurrentDateTime }
                        . ([scriptblock]::Create(($Statement.Extent.Text -replace '\$Global:', '$')))
                        $RunDateTime = $CurrentDateTime
                        $Left = Get-Variable -Name ($Statement.Left.Extent.Text -replace '^\$(Global:)?', '') -ValueOnly
                        if ($Left -match '\.(log|txt)\z') { Split-Path -Path $Left -Leaf }
                    }
                }
                $null = $ErrorLogDir, $DebugLogDir, $InventoryRoot, $DefaultPath, $ReportName, $RunKey, $S, $ProcDiscriminator, $ErrorLogSubTag, $DebugLogSubTag, $RunDateTime
            }
            $Names = @($Names | Sort-Object -Unique)
            # ResourceInventory.ps1 5, its functions 1, Run-AllSubscriptions.ps1 7: fewer means a name the search cannot see.
            @($Statements | Where-Object { $_.Left.Extent.Text -notin '$Global:CurrentDateTime', '$WrapperTranscriptStem' }).Count | Should -Be 13 -Because 'a log added, or one no longer named by a .log or .txt text, needs a look here'
            foreach ($N in $Names) { New-TestFile (Join-Path $Root $N) ('text of ' + $N) }
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            foreach ($N in $Names) { Get-ZipEntryText $Result.Path ('logs/' + $N) | Should -BeExactly ('text of ' + $N) -Because $N }
            $Result.Logs | Should -Be $Names.Count
        }

        It 'enters a report folder whose report name holds words such as pass or auth (a company name), and copies its logs' {
            $Root = Join-Path $script:TestRoot ('company-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $Report = Join-Path $Root 'PassportAuthority202612022200000001a2b'
            New-TestFile (Join-Path $Report 'Transcript_Log_PassportAuthority_202612022200000001a2b.txt') 'company transcript'
            New-TestFile (Join-Path $Report 'DebugLog_PassportAuthority_202612022200000001a2b.log') 'company debug log'
            New-TestFile (Join-Path $Report 'Inventory_PassportAuthority_202612022200000001a2b.json') 'FAKE-INVENTORY-ROW'
            # A word no company name holds still keeps the folder closed.
            New-TestFile (Join-Path $Root 'ContosoKeyVault202612022200000001a2b/DebugLog_ContosoKeyVault_202612022200000001a2b.log') 'FAKE-KEYVAULT-FOLDER'
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
            Get-ZipEntryText $Result.Path 'logs/PassportAuthority202612022200000001a2b/Transcript_Log_PassportAuthority_202612022200000001a2b.txt' | Should -BeExactly 'company transcript'
            Get-ZipEntryText $Result.Path 'logs/PassportAuthority202612022200000001a2b/DebugLog_PassportAuthority_202612022200000001a2b.log' | Should -BeExactly 'company debug log'
            $Result.Logs | Should -Be 2
            Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-INVENTORY-ROW|FAKE-KEYVAULT-FOLDER'
            ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'ContosoKeyVault202612022200000001a2b/' }).Action | Should -Be 'folder not read (may hold a sign-in)'
        }
    }
}

Describe 'New-RdaSupportBundle.ps1 last zip check' {
    BeforeAll {
        # The check and the patterns it reads, taken from the script itself (the script runs as a whole, so its
        # check cannot be reached with a bad entry from outside).
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
        $Wanted = @('IgnoreCase', 'StrongSecretPattern', 'SecretPattern', 'OtherTokenPattern', 'OpenSignInPattern', 'CutSignInPattern', 'TokenTextPattern', 'DataPattern', 'GuidPart', 'StampPart', 'TimePart', 'RootLogPattern', 'FolderLogPattern', 'ReportFolderPattern', 'NextNamePart', 'TenantPart', 'AsidePart', 'ResumePattern', 'SummaryZipPattern', 'BundleFolderPattern')
        $Parts = @($Ast.EndBlock.Statements | Where-Object {
                ($_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and $_.Left.VariablePath.UserPath -in $Wanted) -or
                ($_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in @('Get-RdaPlainForm', 'Test-RdaTokenText', 'Get-RdaBundleEntryProblem', 'ConvertTo-RdaEntryPart', 'Test-RdaInside', 'Test-RdaReportLog', 'Test-RdaSignInName'))
            } | ForEach-Object { $_.Extent.Text })
        if ($Parts.Count -ne 27) { throw "expected 20 patterns and 7 functions in the script, found $($Parts.Count)" }
        $script:ScriptAst = $Ast
        . ([scriptblock]::Create($Parts -join "`n"))
        $script:CheckZip = {
            param([string[]]$Entries)
            $Stream = [System.IO.MemoryStream]::new()
            $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create, $true)
            for ($I = 0; $I -lt $Entries.Count; $I += 2)
            {
                $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry($Entries[$I]).Open())
                try { $Writer.Write($Entries[$I + 1]) } finally { $Writer.Dispose() }
            }
            $Archive.Dispose()
            $null = $Stream.Seek(0, 'Begin')
            $Read = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Read)
            try { foreach ($E in $Read.Entries) { [pscustomobject]@{ Name = $E.FullName; Problem = (Get-RdaBundleEntryProblem $E) } } }
            finally { $Read.Dispose() }
        }
    }

    It 'passes the entries the script writes' {
        $Got = & $script:CheckZip @('README.txt', 'x', 'manifest.csv', 'x', ('logs/' + (Get-LogName 'a')), 'ok', 'logs/ResourcesReport20261202220000000aaaa/Transcript_Log_ResourcesReport_20261202220000000aaaa.txt', 'ok',
            ('logs/' + ((Get-LogName 'a') -replace '\.log$', '~2.log')), 'ok', 'resume/.resume-state-0000000000cc.json', '{}', 'run-summary/AllSubscriptions_ResourcesReport_2026-12-01_10-00-00.zip.RunSummary.log', 'ok',
            'run-summary/.rda-bundle-0123abcd-ab12.RunSummary.log', 'ok', ('run-summary/rda-build-' + ('0' * 32) + '.partial.RunSummary.log'), 'ok')
        @($Got | Where-Object { $null -ne $_.Problem }) | Should -BeNullOrEmpty
    }

    It 'reads the names of a direct run''s logs at the top as those of a report folder: a company''s word passes, a strong one does not' {
        $Got = @(& $script:CheckZip @('logs/Transcript_Log_Compass_202612022200000001a2b.txt', 'ok', 'logs/Diagnostics_Compass_202612022200000001a2b~2.log', 'ok', 'logs/DebugLog_ContosoKeyVault_202612022200000001a2b.log', 'ok'))
        $Got[0].Problem | Should -BeNullOrEmpty
        $Got[1].Problem | Should -BeNullOrEmpty
        $Got[2].Problem | Should -Match 'can hold a sign-in'
    }

    It 'tells a path inside a folder, also when the folder is a file-system root' {
        $S = [string][System.IO.Path]::DirectorySeparatorChar
        $RootDir = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetTempPath())
        Test-RdaInside ($RootDir + 'tmp' + $S + 'out') @($RootDir) | Should -BeTrue
        Test-RdaInside $RootDir @($RootDir) | Should -BeTrue
        Test-RdaInside ($S + 'a' + $S + 'b') @(($S + 'a')) | Should -BeTrue
        Test-RdaInside ($S + 'A' + $S + 'b') @(($S + 'a')) | Should -BeTrue
        Test-RdaInside ($S + 'ab' + $S + 'c') @(($S + 'a')) | Should -BeFalse
        Test-RdaInside ($S + 'b') @(($S + 'a'), ($S + 'b')) | Should -BeTrue
    }

    It 'makes a name safe from a last dot or space, which Windows drops on unzip' {
        ConvertTo-RdaEntryPart 'ResourcesReportA.' | Should -BeExactly 'ResourcesReportA_'
        ConvertTo-RdaEntryPart 'ResourcesReportA ' | Should -BeExactly 'ResourcesReportA_'
        ConvertTo-RdaEntryPart (Get-LogName 'a') | Should -BeExactly (Get-LogName 'a')
    }

    It 'checks a long line that names a command or field many times in linear time, each line on its own' {
        $Lines = @(((@(1..8000 | ForEach-Object { 'h{0}.mysql.database.azure.com' -f $_ }) -join ' ')), ('az sql ' + ('x ' * 16000)))
        foreach ($W in 'az sql x ', 'sqlcmd x ', 'az login x ', 'ConvertTo-SecureString x ', 'Cookie:x', 'az keyvault secret x ', 'az containerapp x ',
            'Get-AzKeyVaultSecret x ', 'ConvertFrom-SecureString x ', 'Get-Secret x ', 'az servicebus x ', 'az acr x ', 'az webapp x ', 'Get-AzServiceBus x ', 'primaryKey x ', 'key1 x ',
            'SecureStringTo x ', 'NetworkCredential x ', 'Get-ChildItem x ', 'Get-AzSearchAdmin x ', '$env:X x ', 'VERBOSE: x ',
            'ls x ', 'cat x ', 'gc x ', 'cd x ', 'type x ', 'env x ', '> env x ', 'kubectl config view x ', 'az aks get-credentials x ', 'IR@x ', 'env:x ',
            'az signalr x ', 'az batch account x ', 'az a b c d x ', 'cmd /c x ', 'GetEnvironmentVariables x ', 'AZURE_KEY x ',
            'kubectl x ', 'kubectl get x ', 'az communication x ', 'Get-AzEventGrid x ', 'Get-AzIotHubKe x ',
            'kubectl get -n x ', 'kubectl get --raw x ', 'kubectl get get get ', '--x-password x ', '%X_SECRET x ', 'az storage account local-user x ', 'az webapp deployment x ', 'az appconfig x ', 'az iot hub x ')
        { $Lines += ($W * 8000) }
        $Lines += ('eyJabc' * 16000)
        # Longer runs for the two rules whose time would grow with the square of the run.
        $Lines += ('Cookie:x' * 24000)
        $Lines += ('eyJabc' * 48000)
        # The same for the rules of a key on its own, a variable and a connection string.
        $Lines += ('Ab1/' * 40000)
        $Lines += ('Ab1.' * 40000)
        $Lines += ('$pass ' * 20000)
        $Lines += ('$' + ('pass' * 30000))
        $Lines += ('password=a ' * 20000)
        $Lines += ('&sig=' * 20000)
        $Lines += ('0.A' * 40000)
        # The same for the rules of a web address.
        $Lines += ('http://***@h.x/ ' * 8000)
        $Lines += ('http://***@' + ('a.' * 40000) + 'x/')
        $Lines += ('http://' * 16000)
        $Lines += ('http://a:' * 16000)
        $Regex = [regex]::new($TokenTextPattern, $IgnoreCase)
        foreach ($L in $Lines)
        {
            $Watch = [System.Diagnostics.Stopwatch]::StartNew()
            $Hit = $Regex.IsMatch($L)
            $Watch.Stop()
            $Hit | Should -BeFalse -Because $L.Substring(0, 30)
            $Watch.Elapsed.TotalSeconds | Should -BeLessThan 1.5 -Because $L.Substring(0, 30)
        }
    }

    It 'refuses an entry outside the lists, a sign-in or data name, and token text' {
        $FakeJwt = 'eyJ' + ('a' * 12) + '.eyJ' + ('b' * 12) + '.' + ('c' * 12)
        $Bad = @('Inventory_x.json', 'x', 'logs/Inventory_x.json', 'x', ('logs/' + 'DebugLog_token.log'), 'x', 'resume/.resume-state-x.csv', 'x',
            'other/DebugLog_a.log', 'x', 'logs/a/b/DebugLog_a.log', 'x', ('logs/' + (Get-LogName 'jwt')), "Bearer $FakeJwt", 'run-summary/x.RunSummary.log', "s $FakeJwt",
            'run-summary/x.txt', 'x', 'run-summary/AllSubscriptions_personal-backup.zip.RunSummary.log', 'x', 'run-summary/.rda-bundle-not-from-rda.RunSummary.log', 'x',
            'run-summary/AllSubscriptions_ResourcesReport_2026-12-01_10-00-00-1.zip.RunSummary.log', 'x', 'logs/RunAllSubscriptions_transcript_2026-12-01_10-00-00-101.txt', 'x', 'resume/.resume-state-0000000000dd.json.earlier-version-0', 'x', 'resume/.resume-state-0000000000dd.json.unreadable-20261202-220000-101', 'x', 'logs/not-a-report/Diagnostics_x.log', 'x', 'logs/ResourcesReport20261202220000000aaaa/Diagnostics_other.log', 'x',
            'logs/not-a-report/Diagnostics_ResourcesReport_20261202220000000aaaa.log', 'x', 'logs/ResourcesReport20261202220000000aaaa/Diagnostics_ResourcesReport_20261202220000000bbbb.log', 'x',
            ('logs/' + (Get-LogName 'open')), ('proxy http://***@tovik/hurna@proxy.example.test:8080/'), ('logs/' + (Get-LogName 'k')), ('DefaultEndpointsProtocol=https;AccountName=x;AccountKey=' + ('Q' * 24) + ';EndpointSuffix=core.windows.net'))
        $Got = & $script:CheckZip $Bad
        foreach ($G in $Got) { $G.Problem | Should -Not -BeNullOrEmpty -Because $G.Name }
    }
}

Describe 'New-RdaSupportBundle.ps1 read once, checked before it is named' {
    It 'stops the bundle before its zip is named, leaving no zip and no .partial, when an entry fails it' {
        # The per-file check let through: the last check alone must find the token text.
        $Hooked = New-HookedScript '$Held = $false'
        $Root = New-StoppedRunRoot $script:TestRoot
        $FakeJwt = 'eyJ' + ('a' * 12) + '.eyJ' + ('b' * 12) + '.' + ('c' * 12)
        New-TestFile (Join-Path $Root (Get-LogName 'last')) "Bearer $FakeJwt"
        $Out = New-OutputFolder
        $global:LASTEXITCODE = -1
        $Printed = (& $Hooked -InventoryRoot $Root -OutputPath $Out 6>&1 | ForEach-Object { [string]$_ }) -join "`n"
        $LASTEXITCODE | Should -Be 1
        $Printed | Should -Match ([regex]::Escape(('ERROR: the support bundle was not written: the bundle check found text that looks like a token or key in: logs/{0}' -f (Get-LogName 'last'))))
        @(Get-ChildItem -LiteralPath $Out -Force -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty -Because 'no zip may be left under a finished name, and no .partial'
    }

    It 'copies a log as it was checked, when a live run adds a line after the check' {
        # A line with token text added to the log right after its per-file check.
        $FakeJwt = 'eyJ' + ('a' * 12) + '.eyJ' + ('b' * 12) + '.' + ('c' * 12)
        $Hooked = New-HookedScript ('if ($Item.Info.Name -ceq ''{0}'') {{ [System.IO.File]::AppendAllText($Item.Info.FullName, "`nBearer {1}") }}' -f (Get-LogName 'live'), $FakeJwt)
        $Root = New-StoppedRunRoot $script:TestRoot
        New-TestFile (Join-Path $Root (Get-LogName 'live')) 'live run line'
        $Out = New-OutputFolder
        $global:LASTEXITCODE = -1
        $Zip = @(& $Hooked -InventoryRoot $Root -OutputPath $Out 6>$null)[-1]
        $LASTEXITCODE | Should -Be 0
        Get-ZipEntryText $Zip ('logs/' + (Get-LogName 'live')) | Should -BeExactly 'live run line'
    }
}

Describe 'New-RdaSupportBundle.ps1 open file path checks' {
    BeforeAll {
        # The path checks, taken from the script itself, so the branch used off Linux can be run here too.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
        $Names = @('Get-RdaHandlePath', 'Get-RdaOpenedPath', 'Test-RdaSameFile', 'Resolve-RdaRealPath', 'Test-RdaInside', 'Open-RdaBundleFile')
        $Parts = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in $Names } | ForEach-Object { $_.Extent.Text })
        if ($Parts.Count -ne $Names.Count) { throw "expected $($Names.Count) functions in the script, found $($Parts.Count)" }
        $script:PathFunctions = $Parts
        . ([scriptblock]::Create($Parts -join "`n"))
        $script:LinkBase = Join-Path $script:TestRoot ('paths-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $script:RealDir = Join-Path $script:LinkBase 'real'
        $null = [System.IO.Directory]::CreateDirectory($script:RealDir)
        [System.IO.File]::WriteAllText((Join-Path $script:RealDir 'a.log'), 'x')
        $script:LinkDir = Join-Path $script:LinkBase 'link'
        New-FolderLink $script:LinkDir $script:RealDir
        $script:RealFile = Resolve-RdaRealPath (Join-Path $script:RealDir 'a.log')
        $script:OpenRead = { param([string]$Path) [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite) }
    }

    It 'reads the real path of a file opened through a linked folder' {
        $S = & $script:OpenRead (Join-Path $script:LinkDir 'a.log')
        try { Get-RdaOpenedPath $S (Join-Path $script:LinkDir 'a.log') | Should -BeExactly $script:RealFile }
        finally { $S.Dispose() }
    }

    It 'reads the open file''s own path from its handle on Linux, not from the path it was opened by' -Skip:(-not $IsLinux) {
        Mock Resolve-RdaRealPath { throw 'the path it was opened by is not read on Linux' }
        $S = & $script:OpenRead (Join-Path $script:LinkDir 'a.log')
        try
        {
            Get-RdaHandlePath $S | Should -BeExactly $script:RealFile
            Get-RdaOpenedPath $S (Join-Path $script:LinkDir 'a.log') | Should -BeExactly $script:RealFile
        }
        finally { $S.Dispose() }
    }

    It 'tells a file opened through a linked folder from the one the walk found' {
        $S = & $script:OpenRead (Join-Path $script:LinkDir 'a.log')
        try { Test-RdaSameFile -Stream $S -OpenedBy (Join-Path $script:LinkDir 'a.log') -Expected (Join-Path $script:LinkDir 'a.log') | Should -BeFalse }
        finally { $S.Dispose() }
        $S = & $script:OpenRead $script:RealFile
        try { Test-RdaSameFile -Stream $S -OpenedBy $script:RealFile -Expected $script:RealFile | Should -BeTrue }
        finally { $S.Dispose() }
    }

    It 'does the same where the open file''s own path cannot be read, as on Windows and macOS' {
        Mock Get-RdaHandlePath { return $null }
        $S = & $script:OpenRead (Join-Path $script:LinkDir 'a.log')
        try
        {
            Get-RdaOpenedPath $S (Join-Path $script:LinkDir 'a.log') | Should -BeExactly $script:RealFile
            Test-RdaSameFile -Stream $S -OpenedBy (Join-Path $script:LinkDir 'a.log') -Expected (Join-Path $script:LinkDir 'a.log') | Should -BeFalse
        }
        finally { $S.Dispose() }
        $S = & $script:OpenRead $script:RealFile
        try { Test-RdaSameFile -Stream $S -OpenedBy $script:RealFile -Expected $script:RealFile | Should -BeTrue }
        finally { $S.Dispose() }
        Should -Invoke Get-RdaHandlePath -Times 3 -Exactly
    }

    It 'keeps a backslash in a Linux or macOS name as part of the name, also where the open file''s own path cannot be read' -Skip:($IsWindows) {
        Mock Get-RdaHandlePath { return $null }
        $Odd = [System.IO.Path]::Combine((Split-Path $script:RealFile -Parent), 'C:\x')
        $null = [System.IO.Directory]::CreateDirectory($Odd)
        $File = [System.IO.Path]::Combine($Odd, 'DebugLog_a\b.log')
        [System.IO.File]::WriteAllText($File, 'x')
        Resolve-RdaRealPath $File | Should -BeExactly $File
        $S = & $script:OpenRead $File
        try { Test-RdaSameFile -Stream $S -OpenedBy $File -Expected $File | Should -BeTrue }
        finally { $S.Dispose() }
    }

    It 'tells a file reached through an inventory folder link turned elsewhere and left there, on every system' {
        # The walk found the file at its physical path in one folder; by the open, the link it was opened through leads to another.
        $Base = Join-Path $script:LinkBase ('retarget-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        foreach ($D in 'one', 'two') { $null = [System.IO.Directory]::CreateDirectory((Join-Path $Base $D)); [System.IO.File]::WriteAllText((Join-Path (Join-Path $Base $D) 'a.log'), $D) }
        $Link = Join-Path $Base 'inventory'
        New-FolderLink $Link (Join-Path $Base 'one')
        $Expected = Resolve-RdaRealPath (Join-Path $Link 'a.log')
        Remove-Item -LiteralPath $Link -Force
        New-FolderLink $Link (Join-Path $Base 'two')
        foreach ($Known in $true, $false)
        {
            if (-not $Known) { Mock Get-RdaHandlePath { return $null } }
            $S = & $script:OpenRead (Join-Path $Link 'a.log')
            try { Test-RdaSameFile -Stream $S -OpenedBy (Join-Path $Link 'a.log') -Expected $Expected | Should -BeFalse -Because "handle path known: $Known" }
            finally { $S.Dispose() }
        }
    }

    It 'checks each source file against the path it was opened by, which off Linux is read again after the open' {
        # The script runs as a whole, so this call is checked in its text: the open and the check name the same path.
        $Text = [System.IO.File]::ReadAllText($script:ScriptPath)
        $Text | Should -Match ([regex]::Escape('$Source = Open-RdaSourceFile $Item.Info.FullName'))
        $Text | Should -Match ([regex]::Escape('Test-RdaSameFile -Stream $Source -OpenedBy $Item.Info.FullName -Expected $Physical'))
    }

    It 'reads a handle''s path from /proc/self/fd on Linux only, never from a folder of that name on another system' {
        $Body = ($script:PathFunctions | Where-Object { $_ -like 'function Get-RdaHandlePath*' })
        $Body | Should -Match ([regex]::Escape('if (-not $IsLinux -or'))
    }

    It 'makes the bundle file and returns the path it really has' {
        $Opened = Open-RdaBundleFile -Path (Join-Path $script:LinkDir 'b.zip.partial') -Bases @((Join-Path $script:LinkBase 'other'))
        try { $Opened.Path | Should -BeExactly (Join-Path (Split-Path $script:RealFile -Parent) 'b.zip.partial') }
        finally { $Opened.Stream.Dispose(); [System.IO.File]::Delete($Opened.Path) }
    }

    It 'refuses and deletes a bundle file that is really in the inventory folder, read from the open file' {
        { Open-RdaBundleFile -Path (Join-Path $script:LinkDir 'c.zip.partial') -Bases @($script:RealDir) } | Should -Throw '*link into the inventory folder*'
        Test-Path -LiteralPath (Join-Path $script:RealDir 'c.zip.partial') | Should -BeFalse
    }

    It 'refuses and deletes it the same way where the open file''s own path cannot be read' {
        Mock Get-RdaHandlePath { return $null }
        { Open-RdaBundleFile -Path (Join-Path $script:LinkDir 'd.zip.partial') -Bases @($script:RealDir) } | Should -Throw '*link into the inventory folder*'
        Test-Path -LiteralPath (Join-Path $script:RealDir 'd.zip.partial') | Should -BeFalse
        Should -Invoke Get-RdaHandlePath -Times 1 -Exactly
    }
}

Describe 'New-RdaSupportBundle.ps1 prompt line finder' {
    BeforeAll {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
        $Parts = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq 'Get-RdaPromptOffset' } | ForEach-Object { $_.Extent.Text })
        if ($Parts.Count -ne 1) { throw 'expected Get-RdaPromptOffset in the script' }
        . ([scriptblock]::Create($Parts[0]))
        $script:Offset = { param([string]$Text) $S = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($Text)); try { Get-RdaPromptOffset $S } finally { $S.Dispose() } }
    }

    It 'finds a prompt line at the start, after \n, after \r and after \r\n, as a byte offset' {
        & $script:Offset 'PS /w> x' | Should -Be 0
        & $script:Offset "ab`nPS /w> x" | Should -Be 3
        & $script:Offset "ab`rPS C:\x> y" | Should -Be 3
        & $script:Offset "ab`r`nPS /w> x" | Should -Be 4
        & $script:Offset ("caf" + [char]0xE9 + "`nPS /w> x") | Should -Be 6
        # A Linux or macOS folder name may hold '>'; the default prompt still ends with '> '.
        & $script:Offset "ab`nPS /work>prod> x" | Should -Be 3
        & $script:Offset 'PS /a>b>c> x' | Should -Be 0
    }

    It 'finds the prompt of <What>' -ForEach @(
        @{ What = 'the debugger'; Line = '[DBG]: PS C:\work>> $x' }
        @{ What = 'a remote session'; Line = '[host1]: PS C:\Users\x\Documents> $x' }
        @{ What = 'the debugger in a remote session'; Line = '[host1]: [DBG]: PS C:\work>> $x' }
        @{ What = 'a Python environment'; Line = '(base) PS C:\work> $x' }
        @{ What = 'a colored prompt'; Line = ([char]27 + '[32mPS /work> $x') }
        @{ What = 'cmd.exe and short prompts, a drive folder'; Line = 'C:\work> echo x' }
        @{ What = 'a home folder'; Line = '~/work> echo x' }
        @{ What = 'a root folder'; Line = '/work/prod> echo x' }
        @{ What = 'bash'; Line = 'adm@host1:~/work$ echo x' }
        @{ What = 'zsh'; Line = 'adm@host1 work % echo x' }
        @{ What = 'Starship'; Line = ([string][char]0x276F + ' echo x') }
        @{ What = 'Starship, the glyph after a folder'; Line = ('work on main ' + [char]0x276F + ' echo x') }
        @{ What = 'Oh My Zsh'; Line = ([string][char]0x279C + '  work echo x') }
        @{ What = 'a Powerline theme'; Line = (' adm ' + [char]0xE0B0 + ' work ' + [char]0xE0B0 + ' echo x') }
        @{ What = 'a lambda theme'; Line = ('work ' + [char]0x03BB + ' echo x') }
    ) {
        & $script:Offset $Line | Should -Be 0
        & $script:Offset "run line`n$Line" | Should -Be 9
        & $script:Offset "run line`r`n$Line" | Should -Be 10
    }

    It 'finds no prompt in a line a run writes: <Line>' -ForEach @(
        @{ Line = 'Collecting subscription 1 of 3 > step 2' }
        @{ Line = '/work/InventoryReports -> /mnt/share' }
        @{ Line = 'C:\InventoryReports\ResourcesReport202612022200000001a2b' }
        @{ Line = '[INFO] Subscription (Sample) done > 5 rows' }
        @{ Line = ('Resource group: ' + [char]0x03BB + '-app') }
        @{ Line = 'Signed in as adm@contoso.example (tenant x)' }
        @{ Line = '2026-12-02 22:00:00Z adm@contoso.example: 12 % done' }
    ) {
        & $script:Offset "first`n$Line`nlast`n" | Should -Be -1
    }

    It 'finds no prompt inside a line, without its space, or without the closing > and space' {
        & $script:Offset 'run PS /w> x' | Should -Be -1
        & $script:Offset "PS>TerminatingError(): stopped`n" | Should -Be -1
        & $script:Offset "PS /w no prompt`n" | Should -Be -1
    }

    It 'finds a prompt that a 1 MB block end cuts in two' {
        $Head = ('a' * (1MB - 4)) + "`n"
        & $script:Offset ($Head + 'PS /w> x') | Should -Be $Head.Length
        & $script:Offset ($Head + 'PS /w>p>q> x') | Should -Be $Head.Length
    }

    It 'finds no prompt after a line longer than a block, and finds one on the line after it' {
        $Long = 'a' * (1MB + 10)
        & $script:Offset ($Long + 'PS /w> x') | Should -Be -1
        & $script:Offset ($Long + "`nPS /w> x") | Should -Be ($Long.Length + 1)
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
        $Printed | Should -BeLike '*PRIVATE: the zip holds real names and ids (the resume files do, also for an -Obfuscate run). Send it over a private channel only.*'
    }

    It 'leaves the private names of a masked run out, and does not ask to send them by hand' {
        $Root = New-StoppedRunRoot $script:TestRoot
        New-TestFile (Join-Path $Root 'PrivateNames_3f9a1c2e.csv') 'Token,Kind,Name,Id,sampleprivatename'
        $Out = New-OutputFolder
        $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath $Out 6>&1 | Out-String
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        $Row = @(Get-ZipEntryText $Zip 'manifest.csv' | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'PrivateNames_3f9a1c2e.csv' })
        $Row.Count | Should -Be 1
        $Row[0].Action | Should -BeLike 'not read*'
        $Row[0].Sha256 | Should -BeNullOrEmpty
        $Printed | Should -Not -Match 'Not taken by name'
    }

    It 'names a large file while it reads it for its SHA-256' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Big = Join-Path $Root 'ResourcesReport202612022200000001a2b/Consumption_ResourcesReport_202612022200000001a2b.csv'
        [System.IO.File]::Delete($Big)
        $Stream = [System.IO.File]::Open($Big, [System.IO.FileMode]::CreateNew)
        try { $Stream.SetLength(201MB) } finally { $Stream.Dispose() }
        $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String
        $Printed | Should -Match 'reading ResourcesReport202612022200000001a2b/Consumption_ResourcesReport_202612022200000001a2b\.csv \(201 MB\) for its SHA-256'
    }

    It 'reads the default inventory folder under HOME when -InventoryRoot is not given' -Skip:($IsWindows) {
        $FakeHome = Join-Path $script:TestRoot ('home-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $null = New-Item -ItemType Directory -Path $FakeHome
        $Root = New-StoppedRunRoot $FakeHome
        Rename-Item -LiteralPath $Root -NewName 'InventoryReports'
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        $OldHome = $env:HOME
        try { $env:HOME = $FakeHome; $null = & $Pwsh -NoProfile -NonInteractive -File $script:ScriptPath -OutputPath $Out; $Code = $LASTEXITCODE }
        finally { $env:HOME = $OldHome }
        $Code | Should -Be 0
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        Get-ZipEntryNames $Zip | Should -Contain 'logs/RunAllSubscriptions_transcript_2026-12-02_22-00-00.txt'
        Get-ZipEntryText $Zip 'README.txt' | Should -Match ([regex]::Escape((Join-Path $FakeHome 'InventoryReports')))
    }

    It 'treats upper-case sign-in and data names the same under a Turkish culture' {
        $Root = New-StoppedRunRoot $script:TestRoot
        foreach ($N in 'DebugLog_PRIVATE.log', 'DebugLog_COOKIE.log', 'ErrorLog_IDENTITYSERVICE.log', '.resume-state-APIKEY.json', '.run-lock-x.ZIP') { New-TestFile (Join-Path $Root $N) ('FAKE-UPPER-' + $N) }
        $Out = New-OutputFolder
        $Before = [cultureinfo]::CurrentCulture
        try { [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('tr-TR'); $null = & $script:ScriptPath -InventoryRoot $Root -OutputPath $Out 6>$null }
        finally { [cultureinfo]::CurrentCulture = $Before }
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        Get-AllZipText $Zip | Should -Not -Match 'FAKE-UPPER-'
        $Manifest = @((Get-ZipEntryText $Zip 'manifest.csv') | ConvertFrom-Csv)
        foreach ($N in 'DebugLog_PRIVATE.log', 'DebugLog_COOKIE.log', 'ErrorLog_IDENTITYSERVICE.log', '.resume-state-APIKEY.json') { ($Manifest | Where-Object { $_.Path -ceq $N }).Action | Should -Be 'not read (may hold a sign-in)' -Because $N }
        ($Manifest | Where-Object { $_.Path -ceq '.run-lock-x.ZIP' }).Action | Should -Be 'listed, not opened (not a name the tool writes)'
    }

    It 'does not open a named pipe in the inventory folder' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        & mkfifo (Join-Path $Root (Get-LogName 'pipe'))
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        # Start-Process joins its arguments with spaces, so each path is quoted (the test paths hold spaces).
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput (Join-Path $script:TestRoot ('fifo-' + [guid]::NewGuid().ToString('N') + '.out'))
        $Ended = $P.WaitForExit(90000)
        if (-not $Ended) { $P.Kill() }
        $Ended | Should -BeTrue -Because 'opening a named pipe would block until a writer comes'
        $P.ExitCode | Should -Be 0
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        ((Get-ZipEntryText $Zip 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq (Get-LogName 'pipe') }).Action | Should -Be 'not a regular file, not read'
    }

    It 'runs from a folder that holds only this script' {
        $Alone = Join-Path $script:TestRoot ('alone-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $null = New-Item -ItemType Directory -Path $Alone
        Copy-Item -LiteralPath $script:ScriptPath -Destination $Alone
        $Root = New-StoppedRunRoot $script:TestRoot
        $Out = New-OutputFolder
        $null = & (Join-Path $Alone 'New-RdaSupportBundle.ps1') -InventoryRoot $Root -OutputPath $Out 6>$null
        $global:LASTEXITCODE | Should -Be 0
        @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip').Count | Should -Be 1
    }

    It 'says a RunSummary.log was found and not copied when its text holds a token' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $ZipPath = Join-Path $Root 'AllSubscriptions_ResourcesReport_2026-12-01_12-00-00.zip'
        $Stream = [System.IO.File]::Open($ZipPath, [System.IO.FileMode]::CreateNew)
        $Archive = [System.IO.Compression.ZipArchive]::new($Stream, [System.IO.Compression.ZipArchiveMode]::Create)
        $Writer = [System.IO.StreamWriter]::new($Archive.CreateEntry('RunSummary.log').Open())
        try { $Writer.Write('summary eyJ' + ('a' * 12) + '.eyJ' + ('b' * 12) + '.' + ('c' * 12)) } finally { $Writer.Dispose() }
        $Archive.Dispose(); $Stream.Dispose()
        $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String
        $Printed | Should -Match 'RunSummary\.log: +1 found, none copied'
        $Printed | Should -Not -Match 'normal for a run stopped with Ctrl\+C'
    }

    It 'says a staged RunSummary.log was found and not copied when its text holds a token' {
        $Root = New-StoppedRunRoot $script:TestRoot
        New-TestFile (Join-Path $Root '.rda-bundle-0123abcd-ab12/RunSummary.log') ('summary eyJ' + ('a' * 12) + '.eyJ' + ('b' * 12) + '.' + ('c' * 12))
        $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String
        $Printed | Should -Match 'RunSummary\.log: +1 found, none copied'
    }

    It 'says a staged RunSummary.log could not be read' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Staged = Join-Path $Root '.rda-bundle-0123abcd-ab12/RunSummary.log'
        New-TestFile $Staged 'staged'
        & chmod 000 $Staged
        try { $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String }
        finally { & chmod 600 $Staged }
        $Printed | Should -Match 'RunSummary\.log: +none copied: 1 summary source\(s\) could not be read'
    }

    It 'stops, opening nothing, when find(1) is missing on Linux or macOS' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        & mkfifo (Join-Path $Root (Get-LogName 'pipe2'))
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        $OldPath = $env:PATH
        try
        {
            $env:PATH = Join-Path $script:TestRoot 'no-such-bin'
            $NoFindLog = Join-Path $script:TestRoot ('nofind-' + [guid]::NewGuid().ToString('N') + '.out')
            $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $NoFindLog
        }
        finally { $env:PATH = $OldPath }
        $Ended = $P.WaitForExit(60000)
        if (-not $Ended) { $P.Kill() }
        $Ended | Should -BeTrue -Because 'without find(1) the script must stop, not open the named pipe'
        $P.ExitCode | Should -Be 1
        Get-Content -LiteralPath $NoFindLog -Raw | Should -Match 'find\(1\) was not found'
        @(Get-ChildItem -LiteralPath $Out -Force -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
    }

    It 'stops when find(1) fails for a reason other than a folder it may not read' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Bin = Join-Path $script:TestRoot ('fake-bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-TestFile (Join-Path $Bin 'find') "#!/bin/sh`necho 'find: unknown predicate' >&2`nexit 2`n"
        & chmod 755 (Join-Path $Bin 'find')
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        $FindLog = Join-Path $script:TestRoot ('badfind-' + [guid]::NewGuid().ToString('N') + '.out')
        $OldPath = $env:PATH
        try
        {
            $env:PATH = $Bin
            $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $FindLog
        }
        finally { $env:PATH = $OldPath }
        $Ended = $P.WaitForExit(60000)
        if (-not $Ended) { $P.Kill() }
        $Ended | Should -BeTrue
        $P.ExitCode | Should -Be 1
        Get-Content -LiteralPath $FindLog -Raw | Should -Match 'find\(1\) could not list'
        @(Get-ChildItem -LiteralPath $Out -Force -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
    }

    It 'keeps going when a file is removed while find(1) runs (a live run''s temporary file)' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Bin = Join-Path $script:TestRoot ('fake-bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        # As GNU find prints a file that is gone by the time it is looked at, in the C locale.
        New-TestFile (Join-Path $Bin 'find') ("#!/bin/sh`necho `"find: '{0}/.write-probe-0a1b.tmp': No such file or directory`" >&2`nexit 1`n" -f $Root)
        & chmod 755 (Join-Path $Bin 'find')
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        $FindLog = Join-Path $script:TestRoot ('gonefind-' + [guid]::NewGuid().ToString('N') + '.out')
        $OldPath = $env:PATH
        try
        {
            $env:PATH = $Bin
            $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $FindLog
        }
        finally { $env:PATH = $OldPath }
        $Ended = $P.WaitForExit(60000)
        if (-not $Ended) { $P.Kill() }
        $Ended | Should -BeTrue
        $P.ExitCode | Should -Be 0
        Get-Content -LiteralPath $FindLog -Raw | Should -Match 'Support bundle written: '
        @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*Z.zip' -File).Count | Should -Be 1
    }

    It 'does not open a named pipe whose name holds a carriage return' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        & mkfifo ([System.IO.Path]::Combine($Root, ('DebugLog_' + "`r" + '.log')))
        & mkfifo ([System.IO.Path]::Combine($Root, ((Get-LogName 'cr') -replace '\.log$', ("`r" + '.log'))))
        # Names the tool's patterns would take but for the carriage return: report data and a report-folder log.
        & mkfifo ([System.IO.Path]::Combine($Root, ('Consumption_' + "`r" + '.csv')))
        $CrFolder = [System.IO.Path]::Combine($Root, ('Re' + "`r" + 'port20261202220000000aaaa'))
        $null = [System.IO.Directory]::CreateDirectory($CrFolder)
        & mkfifo ([System.IO.Path]::Combine($CrFolder, ('Diagnostics_Re' + "`r" + 'port_20261202220000000aaaa.log')))
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput (Join-Path $script:TestRoot ('cr-' + [guid]::NewGuid().ToString('N') + '.out'))
        $Ended = $P.WaitForExit(60000)
        if (-not $Ended) { $P.Kill() }
        $Ended | Should -BeTrue -Because 'opening a named pipe would block until a writer comes'
        $P.ExitCode | Should -Be 0
    }

    It 'does not open a named pipe in a folder whose name holds a carriage return' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        $CrFolder = [System.IO.Path]::Combine($Root, ('odd' + "`r" + 'folder'))
        $null = [System.IO.Directory]::CreateDirectory($CrFolder)
        # A plain name the tool would open for its SHA-256, below a folder find(1) cannot name back.
        & mkfifo ([System.IO.Path]::Combine($CrFolder, ('.rda-' + ('0' * 32) + '.partial')))
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput (Join-Path $script:TestRoot ('crdir-' + [guid]::NewGuid().ToString('N') + '.out'))
        $Ended = $P.WaitForExit(60000)
        if (-not $Ended) { $P.Kill() }
        $Ended | Should -BeTrue -Because 'opening a named pipe would block until a writer comes'
        $P.ExitCode | Should -Be 0
    }

    It 'opens the temporary file of an Inventory JSON write only for its SHA-256' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Temp = Join-Path $Root ('ResourcesReport202612022200000001a2b/rda-write-' + ('0123456789abcdef' * 2) + '.tmp')
        New-TestFile $Temp 'FAKE-INVENTORY-PART'
        $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
        $Row = (Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq ('ResourcesReport202612022200000001a2b/' + (Split-Path $Temp -Leaf)) }
        $Row.Action | Should -Be 'listed, not copied'
        $Row.Sha256 | Should -Be (Get-FileHash -LiteralPath $Temp -Algorithm SHA256).Hash.ToLowerInvariant()
        Get-AllZipText $Result.Path | Should -Not -Match 'FAKE-INVENTORY-PART'
    }

    It 'says a consolidated zip it may not open was not read for RunSummary.log' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
        $Root = New-StoppedRunRoot $script:TestRoot
        $ZipPath = Add-FinishedRun $Root
        & chmod 000 $ZipPath
        try { $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String }
        finally { & chmod 600 $ZipPath }
        $Printed | Should -Match 'RunSummary\.log: +none copied: 1 summary source\(s\) could not be read'
    }

    It 'does not follow a log that is swapped for a link to an outside file while the bundle is written' -Skip:(-not $IsLinux) {
        $Root = New-StoppedRunRoot $script:TestRoot
        # A name the tool writes at the top of the folder, sorted before the log, so it is read first.
        $Big = Join-Path $Root ('.rda-' + ('0' * 32) + '.partial')
        $Stream = [System.IO.File]::Open($Big, [System.IO.FileMode]::CreateNew)
        try { $Stream.SetLength(4GB) } finally { $Stream.Dispose() }
        $Swap = Join-Path $Root (Get-LogName 'swap')
        New-TestFile $Swap 'before the swap'
        $Outside = Join-Path $script:TestRoot ('swap-out-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-TestFile (Join-Path $Outside 'sensitive.txt') 'FAKE-OUTSIDE-SENSITIVE-TEXT'
        $Out = New-OutputFolder
        $Log = Join-Path $script:TestRoot ('swap-' + [guid]::NewGuid().ToString('N') + '.out')
        $Pwsh = (Get-Process -Id $PID).Path
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $Log
        # The swap comes after the walk found the log and while the large file before it is read.
        $Deadline = [datetime]::UtcNow.AddSeconds(60)
        while ([datetime]::UtcNow -lt $Deadline -and -not $P.HasExited -and -not ((Test-Path -LiteralPath $Log) -and ((Get-Content -LiteralPath $Log -Raw) -match '\.rda-0{32}\.partial'))) { Start-Sleep -Milliseconds 50 }
        $Swapped = -not $P.HasExited
        if ($Swapped) { Remove-Item -LiteralPath $Swap; $null = New-Item -ItemType SymbolicLink -Path $Swap -Target (Join-Path $Outside 'sensitive.txt') }
        $null = $P.WaitForExit(120000)
        $Swapped | Should -BeTrue -Because 'the swap must come while the bundle is being written'
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        Get-AllZipText $Zip | Should -Not -Match 'FAKE-OUTSIDE-SENSITIVE-TEXT'
        ((Get-ZipEntryText $Zip 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq (Split-Path $Swap -Leaf) }).Action | Should -BeIn @('not read (it was replaced after the folder was read)', 'could not be read')
    }

    It 'tells named pipes apart under a host charset other than UTF-8, also below a non-ASCII folder name' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot ([System.IO.Path]::Combine($script:TestRoot, ('jos' + [char]0xE9)))
        # Names the tool writes: one at the top, one in a report folder whose report name holds a non-ASCII letter.
        & mkfifo ([System.IO.Path]::Combine($Root, 'MainSummary_2026-12-02_22-00-01.html'))
        $Accented = 'R' + [char]0xE9 + 'port'
        $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::Combine($Root, ($Accented + '20261202220000000aaaa')))
        & mkfifo ([System.IO.Path]::Combine($Root, ($Accented + '20261202220000000aaaa'), ('Consumption_' + $Accented + '_20261202220000000aaaa.csv')))
        $Out = New-OutputFolder
        $Log = Join-Path $script:TestRoot ('charset-' + [guid]::NewGuid().ToString('N') + '.out')
        $Pwsh = (Get-Process -Id $PID).Path
        $OldLang = $env:LC_ALL
        try
        {
            # .NET reads the console charset from LC_ALL when pwsh starts; file names stay UTF-8.
            $env:LC_ALL = 'en_US.ISO-8859-1'
            $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $Log
        }
        finally { $env:LC_ALL = $OldLang }
        $Ended = $P.WaitForExit(60000)
        if (-not $Ended) { $P.Kill() }
        $Ended | Should -BeTrue -Because 'opening a named pipe would block until a writer comes'
        $P.ExitCode | Should -Be 0
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        $Rows = @((Get-ZipEntryText $Zip 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'MainSummary_2026-12-02_22-00-01.html' -or $_.Path -like '*/Consumption_*.csv' -and $_.Path -notlike 'ResourcesReport*' })
        $Rows.Count | Should -Be 2
        foreach ($R in $Rows) { $R.Action | Should -Be 'not a regular file, not read' -Because $R.Path }
    }

    It 'runs find(1) in the C locale, so a denied folder is told apart on any host language' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Bin = Join-Path $script:TestRoot ('lang-bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-TestFile (Join-Path $Bin 'find') "#!/bin/sh`nif [ `"`$LC_ALL`" = C ]; then echo `"find: 'x': Permission denied`" >&2; else echo `"find: 'x': Keine Berechtigung`" >&2; fi`nexit 1`n"
        & chmod 755 (Join-Path $Bin 'find')
        $Out = New-OutputFolder
        $Pwsh = (Get-Process -Id $PID).Path
        $OldPath = $env:PATH; $OldLang = $env:LC_ALL
        try
        {
            $env:PATH = $Bin; $env:LC_ALL = 'de_DE.UTF-8'
            $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput (Join-Path $script:TestRoot ('lang-' + [guid]::NewGuid().ToString('N') + '.out'))
        }
        finally { $env:PATH = $OldPath; $env:LC_ALL = $OldLang }
        $null = $P.WaitForExit(60000)
        $P.ExitCode | Should -Be 0
        @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip').Count | Should -Be 1
    }

    It 'goes on when a folder is swapped for a link to itself after it was found and before it is listed' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Early = Join-Path $Root 'aaa20261202220000000aaaa'
        $null = [System.IO.Directory]::CreateDirectory($Early)
        $Busy = Join-Path $Root 'zzz-many-files'
        $null = [System.IO.Directory]::CreateDirectory($Busy)
        for ($I = 0; $I -lt 20000; $I++) { [System.IO.File]::WriteAllText([System.IO.Path]::Combine($Busy, ('f{0}.dat' -f $I)), 'x') }
        $Out = New-OutputFolder
        $Log = Join-Path $script:TestRoot ('loop-' + [guid]::NewGuid().ToString('N') + '.out')
        $Pwsh = (Get-Process -Id $PID).Path
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $Log
        $Deadline = [datetime]::UtcNow.AddSeconds(60)
        while ([datetime]::UtcNow -lt $Deadline -and -not $P.HasExited -and -not ((Test-Path -LiteralPath $Log) -and ((Get-Content -LiteralPath $Log -Raw) -match 'Reading '))) { Start-Sleep -Milliseconds 20 }
        Start-Sleep -Milliseconds 700
        $Swapped = -not $P.HasExited
        if ($Swapped) { [System.IO.Directory]::Delete($Early); & ln -s 'aaa20261202220000000aaaa' $Early }
        $null = $P.WaitForExit(120000)
        $Swapped | Should -BeTrue -Because 'the swap must come while the folder is read'
        $P.ExitCode | Should -Be 0
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        ((Get-ZipEntryText $Zip 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq 'aaa20261202220000000aaaa/' }).Action | Should -Be 'folder not read (it was replaced after the folder was read)'
    }

    It 'stops, writing nothing, when the inventory folder link is turned elsewhere before the folder is listed' -Skip:($IsWindows) {
        $Real = New-StoppedRunRoot $script:TestRoot
        $Outside = Join-Path $script:TestRoot ('root-out-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-TestFile (Join-Path $Outside 'OUTSIDE-MARKER.txt') 'outside'
        $Link = Join-Path $script:TestRoot ('root-link-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-FolderLink $Link $Real
        # A find(1) that waits first keeps the gap between the first look at the folder and its listing open.
        $RealFind = (Get-Command -Name 'find' -CommandType Application | Select-Object -First 1).Source
        $Sleep = (Get-Command -Name 'sleep' -CommandType Application | Select-Object -First 1).Source
        $Bin = Join-Path $script:TestRoot ('slow-bin-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-TestFile (Join-Path $Bin 'find') ("#!/bin/sh`n'{1}' 3`nexec '{0}' `"`$@`"`n" -f $RealFind, $Sleep)
        & chmod 755 (Join-Path $Bin 'find')
        $Out = New-OutputFolder
        $Log = Join-Path $script:TestRoot ('root-' + [guid]::NewGuid().ToString('N') + '.out')
        $Pwsh = (Get-Process -Id $PID).Path
        $OldPath = $env:PATH
        try
        {
            $env:PATH = $Bin
            $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Link), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $Log
        }
        finally { $env:PATH = $OldPath }
        $Deadline = [datetime]::UtcNow.AddSeconds(60)
        while ([datetime]::UtcNow -lt $Deadline -and -not $P.HasExited -and -not ((Test-Path -LiteralPath $Log) -and ((Get-Content -LiteralPath $Log -Raw) -match 'Reading '))) { Start-Sleep -Milliseconds 20 }
        $Turned = -not $P.HasExited
        if ($Turned) { & ln -sfn $Outside $Link }
        $null = $P.WaitForExit(60000)
        $Turned | Should -BeTrue -Because 'the link must be turned while find(1) waits'
        $P.ExitCode | Should -Be 1
        Get-Content -LiteralPath $Log -Raw | Should -Match 'inventory folder was changed'
        Test-Path -LiteralPath $Out | Should -BeFalse
    }

    It 'does not list a folder that is swapped for a link after it was found and before it is listed' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        # The walk lists the later name first, so the busy folder keeps it busy while the earlier one waits.
        $Early = Join-Path $Root 'aaa20261202220000000aaaa'
        $null = [System.IO.Directory]::CreateDirectory($Early)
        $Busy = Join-Path $Root 'zzz-many-files'
        $null = [System.IO.Directory]::CreateDirectory($Busy)
        for ($I = 0; $I -lt 20000; $I++) { [System.IO.File]::WriteAllText([System.IO.Path]::Combine($Busy, ('f{0}.dat' -f $I)), 'x') }
        $Outside = Join-Path $script:TestRoot ('queued-out-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-TestFile (Join-Path $Outside 'OUTSIDE-MARKER.txt') 'outside'
        $Out = New-OutputFolder
        $Log = Join-Path $script:TestRoot ('queued-' + [guid]::NewGuid().ToString('N') + '.out')
        $Pwsh = (Get-Process -Id $PID).Path
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $Log
        $Deadline = [datetime]::UtcNow.AddSeconds(60)
        while ([datetime]::UtcNow -lt $Deadline -and -not $P.HasExited -and -not ((Test-Path -LiteralPath $Log) -and ((Get-Content -LiteralPath $Log -Raw) -match 'Reading '))) { Start-Sleep -Milliseconds 20 }
        # find(1) and the top folder take well under this; the busy folder takes seconds.
        Start-Sleep -Milliseconds 700
        $Swapped = -not $P.HasExited
        if ($Swapped) { [System.IO.Directory]::Delete($Early); $null = New-Item -ItemType SymbolicLink -Path $Early -Target $Outside }
        $null = $P.WaitForExit(120000)
        $Swapped | Should -BeTrue -Because 'the swap must come while the folder is read'
        $P.ExitCode | Should -Be 0
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'RdaSupportLogs_*.zip')[0].FullName
        $Manifest = (Get-ZipEntryText $Zip 'manifest.csv') | ConvertFrom-Csv
        @($Manifest | Where-Object { $_.Path -like '*OUTSIDE-MARKER*' }) | Should -BeNullOrEmpty
        ($Manifest | Where-Object { $_.Path -ceq 'aaa20261202220000000aaaa/' }).Action | Should -Be 'folder not read (it was replaced after the folder was read)'
    }

    It 'writes nothing into the inventory folder when an allowed -OutputPath link is turned to it during the walk' -Skip:(-not $IsLinux) {
        $Root = New-StoppedRunRoot $script:TestRoot
        # Many files keep the walk busy long enough for the link to be changed after the first check.
        $Many = Join-Path $Root 'many-files'
        $null = [System.IO.Directory]::CreateDirectory($Many)
        for ($I = 0; $I -lt 20000; $I++) { [System.IO.File]::WriteAllText([System.IO.Path]::Combine($Many, ('f{0}.dat' -f $I)), 'x') }
        $Outside = New-OutputFolder
        $null = New-Item -ItemType Directory -Path $Outside
        $Link = Join-Path $script:TestRoot ('retarget-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $null = New-Item -ItemType SymbolicLink -Path $Link -Target $Outside
        $Before = @(Get-ChildItem -LiteralPath $Root -Force | ForEach-Object { $_.Name }) -join '|'
        $Log = Join-Path $script:TestRoot ('retarget-' + [guid]::NewGuid().ToString('N') + '.out')
        $Pwsh = (Get-Process -Id $PID).Path
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Link)) -PassThru -RedirectStandardOutput $Log
        $Deadline = [datetime]::UtcNow.AddSeconds(60)
        while ([datetime]::UtcNow -lt $Deadline -and -not $P.HasExited -and -not ((Test-Path -LiteralPath $Log) -and ((Get-Content -LiteralPath $Log -Raw) -match 'Reading '))) { Start-Sleep -Milliseconds 20 }
        $Retargeted = -not $P.HasExited
        if ($Retargeted) { & ln -sfn $Root $Link }
        $null = $P.WaitForExit(120000)
        $Retargeted | Should -BeTrue -Because 'the link must be changed while the folder is read'
        (@(Get-ChildItem -LiteralPath $Root -Force | ForEach-Object { $_.Name }) -join '|') | Should -Be $Before
        $P.ExitCode | Should -Be 1
    }

    It 'does not open a socket in the inventory folder' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        $SocketPath = Join-Path $Root (Get-LogName 'socket')
        $Socket = [System.Net.Sockets.Socket]::new([System.Net.Sockets.AddressFamily]::Unix, [System.Net.Sockets.SocketType]::Stream, [System.Net.Sockets.ProtocolType]::Unspecified)
        # A socket path may be at most about 108 bytes, so it is bound by its name from inside the folder.
        $Here = [System.Environment]::CurrentDirectory
        try
        {
            [System.Environment]::CurrentDirectory = $Root
            $Socket.Bind([System.Net.Sockets.UnixDomainSocketEndPoint]::new((Get-LogName 'socket')))
            [System.Environment]::CurrentDirectory = $Here
            Test-Path -LiteralPath $SocketPath | Should -BeTrue
            $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath (New-OutputFolder)
        }
        finally { [System.Environment]::CurrentDirectory = $Here; $Socket.Dispose() }
        ((Get-ZipEntryText $Result.Path 'manifest.csv') | ConvertFrom-Csv | Where-Object { $_.Path -ceq (Get-LogName 'socket') }).Action | Should -Be 'not a regular file, not read'
    }

    It 'writes through an -OutputPath that is a link to a folder outside the inventory folder' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Target = New-OutputFolder
        $null = New-Item -ItemType Directory -Path $Target
        $Link = Join-Path $script:TestRoot ('out-link-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-FolderLink $Link $Target
        $Result = Invoke-Bundle -InventoryRoot $Root -OutputPath $Link
        $Result | Should -Not -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $Target -Filter 'RdaSupportLogs_*.zip').Count | Should -Be 1
    }

    It 'asks for PowerShell 7.2 or later, the first one whose .NET has every call it makes' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$null, [ref]$null)
        $Ast.ScriptRequirements.RequiredPSVersion | Should -BeGreaterOrEqual ([version]'7.2')
    }

    It 'leaves no file under a finished zip name when it is stopped part-way' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Big = Join-Path $Root 'ResourcesReport202612022200000001a2b/Consumption_ResourcesReport_202612022200000001a2b.csv'
        [System.IO.File]::Delete($Big)
        $Stream = [System.IO.File]::Open($Big, [System.IO.FileMode]::CreateNew)
        try { $Stream.SetLength(8GB) } finally { $Stream.Dispose() }
        $Out = New-OutputFolder
        $Log = Join-Path $script:TestRoot ('stop-' + [guid]::NewGuid().ToString('N') + '.out')
        $Pwsh = (Get-Process -Id $PID).Path
        $P = Start-Process -FilePath $Pwsh -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script:ScriptPath), '-InventoryRoot', ('"{0}"' -f $Root), '-OutputPath', ('"{0}"' -f $Out)) -PassThru -RedirectStandardOutput $Log
        # Stop it while it reads the large file: the zip has been started by then.
        $Deadline = [datetime]::UtcNow.AddSeconds(60)
        while ([datetime]::UtcNow -lt $Deadline -and -not $P.HasExited -and -not ((Test-Path -LiteralPath $Log) -and ((Get-Content -LiteralPath $Log -Raw) -match 'Consumption_ResourcesReport_202612022200000001a2b\.csv'))) { Start-Sleep -Milliseconds 100 }
        $WasReading = -not $P.HasExited
        if (-not $P.HasExited) { $P.Kill(); $P.WaitForExit() }
        $WasReading | Should -BeTrue -Because 'the stop must come while the bundle is being written'
        @(Get-ChildItem -LiteralPath $Out -Force -Filter '*.zip') | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $Out -Force -Filter '*.zip.partial').Count | Should -Be 1
    }

    It 'leaves only the finished zip, no .partial file' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Out = New-OutputFolder
        $null = & $script:ScriptPath -InventoryRoot $Root -OutputPath $Out 6>$null
        @(Get-ChildItem -LiteralPath $Out -Force | ForEach-Object { $_.Name -replace '\d{8}-\d{6}', 'T' }) | Should -Be @('RdaSupportLogs_TZ.zip')
    }

    It 'says in README.txt that a transcript can go on recording the session after a Ctrl+C' {
        $Result = Invoke-Bundle -InventoryRoot (New-StoppedRunRoot $script:TestRoot) -OutputPath (New-OutputFolder)
        ((Get-ZipEntryText $Result.Path 'README.txt') -replace '\s+', ' ') | Should -Match 'can go on recording the PowerShell session after a Ctrl\+C'
        ((Get-ZipEntryText $Result.Path 'README.txt') -replace '\s+', ' ') | Should -Match 'copied only up to the first command typed at the prompt'
        ((Get-ZipEntryText $Result.Path 'README.txt') -replace '\s+', ' ') | Should -Match 'environment variables \(this script reads none'
    }

    It 'says that files of a folder swapped in the instant before it is listed are opened only to be checked' {
        # The help block at the top of the script.
        $Text = [System.IO.File]::ReadAllText($script:ScriptPath)
        $Help = $Text.Substring(0, $Text.IndexOf('#>'))
        ($Help -replace '\s+', ' ') | Should -Match 'opened only to be checked, never read'
        ($Help -replace '\s+', ' ') | Should -Match 'a named pipe among them can make it wait'
    }

    It 'names replaced folders in the console''s not-read line' {
        $Printed = & $script:ScriptPath -InventoryRoot (New-StoppedRunRoot $script:TestRoot) -OutputPath (New-OutputFolder) 6>&1 | Out-String
        $Printed | Should -Match 'files and folders replaced after the folder was read'
    }

    It 'says when more than one run is in the folder and how to keep to one' {
        $Root = New-StoppedRunRoot $script:TestRoot
        New-TestFile (Join-Path $Root 'RunAllSubscriptions_transcript_2026-12-01_08-00-00.txt') 'older run'
        $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath (New-OutputFolder) 6>&1 | Out-String
        $Printed | Should -Match "2 runs' transcripts found; all runs are collected\. To keep to one run, add -SinceTime"
    }

    It 'stops, opening nothing, when the inventory folder''s own path holds a control character' -Skip:($IsWindows) {
        $Root = New-StoppedRunRoot ([System.IO.Path]::Combine($script:TestRoot, ('cr' + "`r" + 'parent')))
        $Out = New-OutputFolder
        $Printed = & $script:ScriptPath -InventoryRoot $Root -OutputPath $Out 6>&1 2>&1 | Out-String
        $global:LASTEXITCODE | Should -Be 1
        $Printed | Should -Match 'control character'
        Test-Path -LiteralPath $Out | Should -BeFalse
    }

    It 'exits 1 and writes nothing when -OutputPath is inside the inventory folder' {
        $Root = New-StoppedRunRoot $script:TestRoot
        $Before = Get-TreeState $Root
        $null = & $script:ScriptPath -InventoryRoot $Root -OutputPath (Join-Path $Root 'support') 6>$null 3>$null
        $global:LASTEXITCODE | Should -Be 1
        Get-TreeState $Root | Should -Be $Before
    }
}
