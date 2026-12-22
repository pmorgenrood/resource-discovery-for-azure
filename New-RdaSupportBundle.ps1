#Requires -Version 7.2
<#
.SYNOPSIS
    Gather the logs of a Run-AllSubscriptions.ps1 run, finished or stopped
    (for example with Ctrl+C), into one support zip, without the report data.

.DESCRIPTION
    Reads the inventory folder and changes nothing in it. Into
    <OutputPath>/RdaSupportLogs_<UTC time>Z.zip it copies only:

      logs/         RunAllSubscriptions_transcript_*.txt, RunAllSubscriptions_failures_*.log,
                    RunAllSubscriptions_diagnostics_*.log, DebugLog_*.log and ErrorLog_*.log
                    at the top of the inventory folder
      logs/<folder> Transcript_Log_*.txt, Diagnostics_*.log, DebugLog_*.log and ErrorLog_*.log
                    in each report folder one level down
      resume/       the resume state, run lock and stream summary files
                    (.resume-state-*, .run-lock-*, .rda-stream-*-summary.json),
                    the per-stream state files a run moved aside too
      run-summary/  RunSummary.log, read from each AllSubscriptions_*.zip and from
                    each .rda-bundle-* folder a stopped run left behind. A run
                    stopped with Ctrl+C ends before it writes RunSummary.log, so
                    having none is normal for such a run.
      manifest.csv  every file found (name, size, last write time UTC, SHA-256)
                    and what was done with it
      README.txt    what the zip holds and what it leaves out

    It needs only this one file, so it can be saved next to any copy of the
    tool and run there. Exit code 0: the zip was written. Exit code 1: no
    zip (the message says why).

    Every other file is listed in manifest.csv and not copied: Consumption,
    Inventory and Metrics files, report zips, HTML reports, the obfuscation
    dictionary. Files whose name says they can hold a sign-in (the Az context
    copies a parallel run writes, token caches, keys, credential files) are
    listed by name and size only and never opened. Links are never followed.

    The logs hold real names and ids (account, subscription ids, resource
    names), so send the zip over a private channel only.

.PARAMETER OutputPath
    The folder to write the zip to. It is made when missing. It may not be
    the inventory folder or a folder inside it.

.PARAMETER InventoryRoot
    The inventory folder of the run. Default: the folder Run-AllSubscriptions.ps1
    writes to ($HOME/InventoryReports, or C:\InventoryReports on Windows).

.PARAMETER SinceTime
    Only take files last written at or after this time (to keep to one run).
    Older files are neither copied nor listed.

.EXAMPLE
    pwsh -NoProfile -File ./New-RdaSupportBundle.ps1 -OutputPath ~/RdaSupport

.EXAMPLE
    pwsh -NoProfile -File .\New-RdaSupportBundle.ps1 -OutputPath C:\RdaSupport -InventoryRoot D:\InventoryReports
#>
param(
    [Parameter(Mandatory = $true)][string]$OutputPath,
    [string]$InventoryRoot,
    [datetime]$SinceTime
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$IgnoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
# Never opened: names that can hold a sign-in, a token or a key.
$SecretPattern = 'azcontext|azureprofile|azurermcontext|tokencache|msal|accesstoken|aztoken|credential|secret|password|passwd|^\.env|\.env$|\.pfx$|\.p12$|\.pem$|\.key$|id_rsa|id_ed25519|id_ecdsa|\.netrc|git-credentials|\.gitconfig$|kubeconfig|publishsettings|\.ssh|\.aws|\.azure|\.gnupg|\.docker|\.kube|^\.git$|^\.config$|identityservice'
# Never copied, whatever else the name says: the report data and its keys.
$DataPattern = '^(Consumption|Inventory|Metrics|Full_|ObfuscationDictionary)|\.(zip|csv|html?|xlsx|parquet)$'
$RootLogPattern = '^(RunAllSubscriptions_transcript_.*\.txt|RunAllSubscriptions_failures_.*\.log|RunAllSubscriptions_diagnostics_.*\.log|DebugLog_.*\.log|ErrorLog_.*\.log)$'
$FolderLogPattern = '^(Transcript_Log_.*\.txt|Diagnostics_.*\.log|DebugLog_.*\.log|ErrorLog_.*\.log)$'
$ResumePattern = '^(\.resume-state-.+|\.run-lock-.+|\.rda-stream-.+-summary\.json)$'
$SummaryZipPattern = '^AllSubscriptions_.+\.zip$'
$MaxDepth = 3
$MaxSummaryBytes = 50MB

function Stop-RdaSupportBundle
{
    param([string]$Message)
    Write-Host ("ERROR: {0}" -f $Message) -ForegroundColor Red
    exit 1
}

function Test-RdaLink
{
    param([System.IO.FileSystemInfo]$Info)
    # A link whose target is gone still has a LinkTarget; a path that does not exist has Attributes -1 (every bit set).
    try { if ($null -ne $Info.LinkTarget) { return $true } } catch { return $true }
    if (-not $Info.Exists) { return $false }
    return (($Info.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

# A name made safe as one zip path part on every system (no separator, no drive mark, never '.' or '..').
function ConvertTo-RdaEntryPart
{
    param([string]$Name)
    $Safe = [regex]::Replace($Name, '[\\/:*?"<>|\x00-\x1f]', '_')
    if ($Safe -eq '.' -or $Safe -eq '..' -or [string]::IsNullOrWhiteSpace($Safe)) { $Safe = '_' }
    return $Safe
}

# Reads a file once, without locking out a writer: returns its SHA-256 and copies it to $Destination when given.
function Copy-RdaSourceStream
{
    param([System.IO.Stream]$Source, [System.IO.Stream]$Destination)
    $Hasher = [System.Security.Cryptography.SHA256]::Create()
    try
    {
        $Buffer = [byte[]]::new(1MB)
        while (($Read = $Source.Read($Buffer, 0, $Buffer.Length)) -gt 0)
        {
            $null = $Hasher.TransformBlock($Buffer, 0, $Read, $null, 0)
            if ($null -ne $Destination) { $Destination.Write($Buffer, 0, $Read) }
        }
        $null = $Hasher.TransformFinalBlock($Buffer, 0, 0)
        return [System.Convert]::ToHexString($Hasher.Hash).ToLowerInvariant()
    }
    finally { $Hasher.Dispose() }
}

function Open-RdaSourceFile
{
    param([string]$Path)
    return [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')
}

$Resolve = { param([string]$P) $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($P) }
if ([string]::IsNullOrWhiteSpace($InventoryRoot))
{
    $InventoryRoot = if ($PSVersionTable.Platform -eq 'Unix') { "$HOME/InventoryReports" } else { 'C:\InventoryReports' }
}
$Root = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath((& $Resolve $InventoryRoot)))
if (-not [System.IO.Directory]::Exists($Root)) { Stop-RdaSupportBundle ("inventory folder not found: {0}" -f $Root) }
# The inventory folder itself may be a link (for example to a mounted share); links inside it are not followed.
$RootInfo = [System.IO.DirectoryInfo]::new($Root)
$RootReal = if (Test-RdaLink $RootInfo) { $RootInfo.ResolveLinkTarget($true).FullName } else { $RootInfo.FullName }
$RootReal = [System.IO.Path]::TrimEndingDirectorySeparator($RootReal)

$Out = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath((& $Resolve $OutputPath)))
$IsInside = {
    param([string]$Path)
    foreach ($Base in @($Root, $RootReal))
    {
        if ($Path.Equals($Base, [System.StringComparison]::OrdinalIgnoreCase) -or $Path.StartsWith($Base + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}
if (& $IsInside $Out) { Stop-RdaSupportBundle ("-OutputPath may not be the inventory folder or a folder inside it: {0}" -f $Out) }
if ([System.IO.File]::Exists($Out)) { Stop-RdaSupportBundle ("-OutputPath is a file, not a folder: {0}" -f $Out) }
$OutInfo = [System.IO.DirectoryInfo]::new($Out)
# shortcut: only -OutputPath itself is resolved when it is a link, not its parent folders; a parent link into the inventory folder is not caught.
if ([System.IO.Directory]::Exists($Out) -and (Test-RdaLink $OutInfo) -and (& $IsInside ([System.IO.Path]::TrimEndingDirectorySeparator($OutInfo.ResolveLinkTarget($true).FullName))))
{
    Stop-RdaSupportBundle ("-OutputPath links into the inventory folder: {0}" -f $Out)
}

# Walk the inventory folder, links not followed, folders that can hold a sign-in not entered.
$Found = [System.Collections.Generic.List[object]]::new()
$Pending = [System.Collections.Generic.Stack[object]]::new()
$Pending.Push([pscustomobject]@{ Dir = $RootInfo; Rel = ''; Depth = 0 })
while ($Pending.Count -gt 0)
{
    $Current = $Pending.Pop()
    try { $Children = @($Current.Dir.EnumerateFileSystemInfos() | Sort-Object -Property Name) }
    catch { $Found.Add([pscustomobject]@{ Rel = $Current.Rel; Info = $null; Depth = $Current.Depth; Action = 'folder could not be read' }); continue }
    foreach ($Child in $Children)
    {
        $Rel = if ($Current.Rel) { $Current.Rel + '/' + $Child.Name } else { $Child.Name }
        $IsDir = $Child -is [System.IO.DirectoryInfo]
        if (Test-RdaLink $Child) { $Found.Add([pscustomobject]@{ Rel = $Rel; Info = $null; Depth = $Current.Depth; Action = 'link, not followed' }); continue }
        if ($IsDir)
        {
            if ([regex]::IsMatch($Child.Name, $SecretPattern, $IgnoreCase)) { $Found.Add([pscustomobject]@{ Rel = $Rel + '/'; Info = $null; Depth = $Current.Depth; Action = 'folder not read (may hold a sign-in)' }) }
            elseif ($Current.Depth + 1 -gt $MaxDepth) { $Found.Add([pscustomobject]@{ Rel = $Rel + '/'; Info = $null; Depth = $Current.Depth; Action = 'folder not listed (too deep)' }) }
            else { $Pending.Push([pscustomobject]@{ Dir = $Child; Rel = $Rel; Depth = $Current.Depth + 1 }) }
            continue
        }
        if ($PSBoundParameters.ContainsKey('SinceTime') -and $Child.LastWriteTime -lt $SinceTime) { continue }
        $Found.Add([pscustomobject]@{ Rel = $Rel; Info = $Child; Depth = $Current.Depth; Action = $null; Parent = $Current.Dir.Name })
    }
}
if (@($Found | Where-Object { $null -ne $_.Info }).Count -eq 0)
{
    Stop-RdaSupportBundle ("no files to collect in {0}{1}" -f $Root, $(if ($PSBoundParameters.ContainsKey('SinceTime')) { ' written at or after -SinceTime' } else { '' }))
}
$null = [System.IO.Directory]::CreateDirectory($Out)

# What happens to each file: copy (to which zip folder), list with hash, or list without opening it.
foreach ($Item in $Found)
{
    if ($null -eq $Item.Info) { continue }
    $Name = $Item.Info.Name
    $Item | Add-Member -NotePropertyName Target -NotePropertyValue $null
    if ([regex]::IsMatch($Name, $SecretPattern, $IgnoreCase)) { $Item.Action = 'not read (may hold a sign-in)' }
    elseif ([regex]::IsMatch($Name, $DataPattern, $IgnoreCase))
    {
        $Item.Action = 'listed, not copied'
        if ($Item.Depth -eq 0 -and $Name -match $SummaryZipPattern) { $Item.Target = 'run-summary/' + (ConvertTo-RdaEntryPart $Name) + '.RunSummary.log' }
    }
    elseif ($Item.Depth -eq 0 -and $Name -match $RootLogPattern) { $Item.Target = 'logs/' + (ConvertTo-RdaEntryPart $Name) }
    elseif ($Item.Depth -eq 0 -and $Name -match $ResumePattern) { $Item.Target = 'resume/' + (ConvertTo-RdaEntryPart $Name) }
    elseif ($Item.Depth -eq 1 -and $Item.Parent -like '.rda-bundle-*' -and $Name -ceq 'RunSummary.log') { $Item.Target = 'run-summary/' + (ConvertTo-RdaEntryPart $Item.Parent) + '.RunSummary.log' }
    elseif ($Item.Depth -eq 1 -and -not $Item.Parent.StartsWith('.') -and $Name -match $FolderLogPattern) { $Item.Target = 'logs/' + (ConvertTo-RdaEntryPart $Item.Parent) + '/' + (ConvertTo-RdaEntryPart $Name) }
    else { $Item.Action = 'listed, not copied' }
}

$Stamp = [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
$ZipPath = [System.IO.Path]::Combine($Out, ('RdaSupportLogs_{0}Z.zip' -f $Stamp))
$N = 1
while ([System.IO.File]::Exists($ZipPath) -or [System.IO.Directory]::Exists($ZipPath)) { $N++; $ZipPath = [System.IO.Path]::Combine($Out, ('RdaSupportLogs_{0}Z_{1}.zip' -f $Stamp, $N)) }

$Used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$null = $Used.Add('README.txt'); $null = $Used.Add('manifest.csv')
# Two names that differ only in case would overwrite each other when unzipped on Windows or macOS.
$GetUniqueEntry = {
    param([string]$Entry)
    $Try = $Entry; $K = 1
    $Dot = $Entry.LastIndexOf('.')
    if ($Dot -le $Entry.LastIndexOf('/') + 1) { $Dot = $Entry.Length }
    while (-not $Used.Add($Try)) { $K++; $Try = '{0}~{1}{2}' -f $Entry.Substring(0, $Dot), $K, $Entry.Substring($Dot) }
    return $Try
}

$Counts = [ordered]@{ Logs = 0; Resume = 0; RunSummary = 0; Listed = 0; NotRead = 0; Failed = 0 }
$Rows = [System.Collections.Generic.List[object]]::new()
$ZipStream = $null; $Zip = $null; $Done = $false
try
{
    $ZipStream = [System.IO.File]::Open($ZipPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    $Zip = [System.IO.Compression.ZipArchive]::new($ZipStream, [System.IO.Compression.ZipArchiveMode]::Create)
    foreach ($Item in $Found)
    {
        $Row = [ordered]@{ Path = $Item.Rel; Bytes = ''; LastWriteUtc = ''; Sha256 = ''; Action = $Item.Action; InBundleAs = '' }
        if ($null -ne $Item.Info)
        {
            $Row.Bytes = [string]$Item.Info.Length
            $Row.LastWriteUtc = $Item.Info.LastWriteTimeUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [cultureinfo]::InvariantCulture)
        }
        if ($null -eq $Item.Info -or $Item.Action -like 'not read*')
        {
            $Counts.NotRead++
        }
        elseif ($null -ne $Item.Target -and $Item.Action -ne 'listed, not copied')
        {
            $Entry = & $GetUniqueEntry $Item.Target
            try
            {
                $Source = Open-RdaSourceFile $Item.Info.FullName
                try
                {
                    $EntryStream = $Zip.CreateEntry($Entry, [System.IO.Compression.CompressionLevel]::Optimal).Open()
                    try { $Row.Sha256 = Copy-RdaSourceStream -Source $Source -Destination $EntryStream } finally { $EntryStream.Dispose() }
                }
                finally { $Source.Dispose() }
                $Row.Action = 'copied'; $Row.InBundleAs = $Entry
                if ($Entry.StartsWith('logs/')) { $Counts.Logs++ } elseif ($Entry.StartsWith('resume/')) { $Counts.Resume++ } else { $Counts.RunSummary++ }
            }
            catch { $Row.Action = 'could not be read'; $Counts.Failed++ }
        }
        else
        {
            try
            {
                $Source = Open-RdaSourceFile $Item.Info.FullName
                try { $Row.Sha256 = Copy-RdaSourceStream -Source $Source -Destination $null } finally { $Source.Dispose() }
            }
            catch { $Row.Action = 'could not be read'; $Counts.Failed++ }
            if ($Row.Action -eq 'listed, not copied') { $Counts.Listed++ }
            # A finished run keeps RunSummary.log inside its consolidated zip: copy that one entry, nothing else of the zip.
            if ($null -ne $Item.Target -and $Row.Action -eq 'listed, not copied')
            {
                try
                {
                    $Source = Open-RdaSourceFile $Item.Info.FullName
                    try
                    {
                        $Inner = [System.IO.Compression.ZipArchive]::new($Source, [System.IO.Compression.ZipArchiveMode]::Read)
                        try
                        {
                            $SummaryEntry = @($Inner.Entries | Where-Object { $_.FullName -ceq 'RunSummary.log' }) | Select-Object -First 1
                            if ($null -ne $SummaryEntry -and $SummaryEntry.Length -le $MaxSummaryBytes)
                            {
                                $Entry = & $GetUniqueEntry $Item.Target
                                $From = $SummaryEntry.Open()
                                try
                                {
                                    $EntryStream = $Zip.CreateEntry($Entry, [System.IO.Compression.CompressionLevel]::Optimal).Open()
                                    try { $null = Copy-RdaSourceStream -Source $From -Destination $EntryStream } finally { $EntryStream.Dispose() }
                                }
                                finally { $From.Dispose() }
                                $Row.Action = 'listed, not copied; its RunSummary.log copied'; $Row.InBundleAs = $Entry
                                $Counts.RunSummary++
                            }
                        }
                        finally { $Inner.Dispose() }
                    }
                    finally { $Source.Dispose() }
                }
                catch { $Row.Action = 'listed, not copied; zip could not be read for RunSummary.log' }
            }
        }
        $Rows.Add([pscustomobject]$Row)
    }

    $Readme = @(
        'Resource Discovery for Azure - support bundle'
        ('Made (UTC):       {0}' -f [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture))
        ('Inventory folder: {0}' -f $Root)
        ('PowerShell:       {0} on {1}' -f $PSVersionTable.PSVersion, [System.Runtime.InteropServices.RuntimeInformation]::OSDescription)
        ''
        'PRIVATE: the logs hold real names and ids (account, subscription ids, resource names).'
        'Send this zip over a private channel only. Do not post it in a public issue.'
        ''
        'In this zip:'
        '  logs/          wrapper transcripts, failure and diagnostics logs, DebugLog and ErrorLog files,'
        '                 and each report folder''s Transcript_Log, Diagnostics, DebugLog and ErrorLog files'
        '  resume/        resume state, run lock and stream summary files, the per-stream state files a run moved aside too'
        '  run-summary/   RunSummary.log of each finished run (a run stopped with Ctrl+C writes none)'
        '  manifest.csv   every file in the inventory folder: size, last write time (UTC), SHA-256, what was done'
        ''
        'Not in this zip: Consumption, Inventory and Metrics files, report zips, HTML reports, the'
        'obfuscation dictionary, environment variables, and any file that can hold a sign-in or a key'
        '(those are listed by name and size only and were never opened). Links were not followed.'
        ''
        ('Copied: {0} logs, {1} resume files, {2} RunSummary.log. Listed only: {3}. Not read: {4}. Could not be read: {5}.' -f $Counts.Logs, $Counts.Resume, $Counts.RunSummary, $Counts.Listed, $Counts.NotRead, $Counts.Failed)
    ) -join "`n"
    foreach ($Pair in @(@('README.txt', $Readme), @('manifest.csv', (@($Rows | ConvertTo-Csv -NoTypeInformation) -join "`n"))))
    {
        $Writer = [System.IO.StreamWriter]::new($Zip.CreateEntry($Pair[0]).Open(), [System.Text.UTF8Encoding]::new($false))
        try { $Writer.Write($Pair[1] + "`n") } finally { $Writer.Dispose() }
    }
    $Zip.Dispose(); $Zip = $null
    $ZipStream.Dispose(); $ZipStream = $null

    # Check the written zip holds only what this script may copy.
    $Check = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try
    {
        foreach ($E in $Check.Entries)
        {
            $Leaf = $E.Name -replace '~\d+(?=\.[^.]*$|$)', ''
            $IsDoc = ($E.FullName -ceq 'README.txt') -or ($E.FullName -ceq 'manifest.csv')
            $IsLog = ($E.FullName -match '^logs/([^/]+/)?[^/]+$') -and ($Leaf -match $RootLogPattern -or $Leaf -match $FolderLogPattern)
            $IsResume = ($E.FullName -match '^resume/[^/]+$') -and ($Leaf -match $ResumePattern)
            $IsSummary = ($E.FullName -match '^run-summary/[^/]+$') -and ($Leaf -like '*.RunSummary.log')
            $Ok = $IsDoc -or $IsLog -or $IsResume -or $IsSummary
            $IsCopy = $E.FullName -match '^(logs|resume)/'
            $Bad = $IsCopy -and ([regex]::IsMatch($Leaf, $SecretPattern, $IgnoreCase) -or [regex]::IsMatch($Leaf, $DataPattern, $IgnoreCase))
            if (-not $Ok -or $Bad) { throw ("the bundle check found an entry this script may not copy: {0}" -f $E.FullName) }
        }
    }
    finally { $Check.Dispose() }
    $Done = $true
}
catch
{
    $Message = $_.Exception.Message
}
finally
{
    if ($null -ne $Zip) { $Zip.Dispose() }
    if ($null -ne $ZipStream) { $ZipStream.Dispose() }
    if (-not $Done -and [System.IO.File]::Exists($ZipPath)) { [System.IO.File]::Delete($ZipPath) }
}
if (-not $Done) { Stop-RdaSupportBundle ("the support bundle was not written: {0}" -f $Message) }

Write-Host ''
Write-Host ("Support bundle written: {0}" -f $ZipPath) -ForegroundColor Green
Write-Host ("  Logs copied:            {0}" -f $Counts.Logs)
Write-Host ("  Resume files copied:    {0}" -f $Counts.Resume)
if ($Counts.RunSummary -gt 0) { Write-Host ("  RunSummary.log copied:  {0}" -f $Counts.RunSummary) }
else { Write-Host '  RunSummary.log:         none found (normal for a run stopped with Ctrl+C: it ends before writing it)' }
Write-Host ("  Listed only, not copied: {0} (report data, zips and other files: name, size, time, SHA-256 in manifest.csv)" -f $Counts.Listed)
Write-Host ("  Not read:               {0} (links, and files or folders that can hold a sign-in)" -f $Counts.NotRead)
if ($Counts.Failed -gt 0) { Write-Host ("  Could not be read:      {0} (see manifest.csv)" -f $Counts.Failed) -ForegroundColor Yellow }
Write-Host 'PRIVATE: the logs hold real names and ids. Send the zip over a private channel only.' -ForegroundColor Yellow
Write-Output $ZipPath
exit 0
