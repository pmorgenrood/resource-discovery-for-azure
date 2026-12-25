#Requires -Version 7.2
# =============================================================================
# MetricsProgress.Functions.ps1
#
# Keeps the metric answers of a subscription on disk while they are collected,
# so that a run that was stopped goes on with what it had. Dot-sourced by
# ResourceInventory.ps1 (which saves and reads them) and by
# Run-AllSubscriptions.ps1 and Run-AllSubscriptions.Stream.ps1 (which name the
# folder and remove it). Definitions only.
#
# The folder, in the inventory folder and never in a report zip:
#   .metrics-progress-<run key>-<run id>/
#     metrics-progress.json               says that the folder is this tool's
#     <hash of the subscription id>/
#       start-<resources>-<hash>.json.gz  the time window of a start, and the
#                                         hashes of the resources it was the
#                                         first to list
#       part-<requests>-<hash>.json.gz    answers: for each a key (a hash) and
#                                         the numbers of its metric record
# No file holds an id, a name or a token of the masking: only hashes and
# numbers. Someone who already knows a resource id can work out its hash.
#
# The rules that keep a report right:
#   - A file is written under a temporary name, flushed to the disk and then
#     renamed. Its name holds the hash of its bytes. .NET reads a gzip that was
#     cut short without an error, so a file whose hash differs is dropped.
#   - A resource keeps the time window of the start that was the first to list
#     it, so the metrics of one resource never cover two windows. A resource
#     that is new gets the window of the start that finds it.
#   - The key of an answer holds the window it was asked for, so an answer can
#     only be used for the same question.
#   - Only good answers are saved. A request that failed is sent again.
#   - Anything that goes wrong here costs time, never data: what cannot be
#     saved or read is asked again.
# =============================================================================

# The first 32 hex digits of the SHA-256 of a text or of bytes.
function Get-RdaMetricsProgressHash
{
    param([string]$Text, [byte[]]$Bytes)
    if ($null -eq $Bytes) { $Bytes = [System.Text.Encoding]::UTF8.GetBytes($Text) }
    return [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).Substring(0, 32).ToLowerInvariant()
}

# The folder of one run: $Key is the key of its resume state (Get-TenantFileKey).
# Empty when the run has no run id of the usual form: nothing is saved then, as
# a later run could not tell whose answers they are.
function Get-RdaMetricsProgressPath
{
    param([string]$InventoryRoot, [string]$Key, [string]$RunId)
    $Name = '.metrics-progress-{0}-{1}' -f $Key, ([string]$RunId).ToLowerInvariant()
    if ($Name -cnotmatch (Get-RdaMetricsProgressPattern).Folder) { return '' }
    return (Join-Path $InventoryRoot $Name)
}

# The exact names this file writes; nothing else is ever read or removed.
function Get-RdaMetricsProgressPattern
{
    return @{
        Folder = '^\.metrics-progress-(?<Key>[0-9a-f]{12})-(?<Run>[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\z'
        Marker = 'metrics-progress.json'
        Sub    = '^[0-9a-f]{32}\z'
        File   = '^(?<Kind>start|part)-(?<Count>[0-9]{1,9})-(?<Hash>[0-9a-f]{32})\.json\.gz\z'
        Temp   = '^write-[0-9a-f]{32}\.tmp\z'
    }
}

function Test-RdaMetricsProgressLink
{
    param([System.IO.FileSystemInfo]$Info)
    try { if ($null -ne $Info.LinkTarget) { return $true } } catch { return $true }
    return $Info.Exists -and ($Info.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
}

# Whether a folder is one this file made: a real folder (not a link) of the
# exact name form, with the marker file that repeats the name.
function Test-RdaMetricsProgressFolder
{
    param([string]$Folder)
    try
    {
        $Info = [System.IO.DirectoryInfo]::new($Folder)
        $Pattern = Get-RdaMetricsProgressPattern
        if (-not $Info.Exists -or $Info.Name -cnotmatch $Pattern.Folder -or (Test-RdaMetricsProgressLink $Info)) { return $false }
        $Marker = [System.IO.FileInfo]::new((Join-Path $Info.FullName $Pattern.Marker))
        if (-not $Marker.Exists -or $Marker.Length -gt 4096 -or (Test-RdaMetricsProgressLink $Marker)) { return $false }
        return [string]([System.IO.File]::ReadAllText($Marker.FullName) | ConvertFrom-Json -ErrorAction Stop).Folder -ceq $Info.Name
    }
    catch { return $false }
}

# Removes this tool's files from the folder of one subscription, and the folder
# when nothing else is in it. A link is never followed or removed, and a file of
# another name stays, and with it the folder.
function Clear-RdaMetricsProgressSubFolder
{
    param([string]$SubFolder)
    try
    {
        $Pattern = Get-RdaMetricsProgressPattern
        $Info = [System.IO.DirectoryInfo]::new($SubFolder)
        if (-not $Info.Exists -or $Info.Name -cnotmatch $Pattern.Sub -or (Test-RdaMetricsProgressLink $Info)) { return }
        foreach ($File in $Info.GetFiles())
        {
            if (($File.Name -cmatch $Pattern.File -or $File.Name -cmatch $Pattern.Temp) -and -not (Test-RdaMetricsProgressLink $File)) { $File.Delete() }
        }
        # Not recursive: it fails on a folder that still holds something.
        if ($Info.GetFileSystemInfos().Count -eq 0) { $Info.Delete() }
    }
    catch { Write-Verbose ('Saved metrics were not all removed: {0}' -f (Get-RdaMetricsProgressErrorCode $_.Exception)) }
}

# Removes a folder of a run that was killed before its marker was written: a real
# folder of the exact name form that is empty, or holds only temporary files of
# this tool. With anything else in it, all of it stays.
function Clear-RdaMetricsProgressUnmarked
{
    param([string]$Folder)
    try
    {
        $Pattern = Get-RdaMetricsProgressPattern
        $Info = [System.IO.DirectoryInfo]::new($Folder)
        if (-not $Info.Exists -or $Info.Name -cnotmatch $Pattern.Folder -or (Test-RdaMetricsProgressLink $Info)) { return }
        $Items = $Info.GetFileSystemInfos()
        foreach ($Item in $Items) { if ($Item -isnot [System.IO.FileInfo] -or $Item.Name -cnotmatch $Pattern.Temp -or (Test-RdaMetricsProgressLink $Item)) { return } }
        foreach ($Item in $Items) { $Item.Delete() }
        $Info.Delete()
    }
    catch { Write-Verbose ('An empty folder of saved metrics was not removed: {0}' -f (Get-RdaMetricsProgressErrorCode $_.Exception)) }
}

# Removes what was saved for one subscription, once the resume state says that
# it is completed, or all of a run when no subscription is named.
function Remove-RdaMetricsProgress
{
    param([string]$Folder, [string]$SubscriptionId)
    if ([string]::IsNullOrEmpty($Folder)) { return }
    if (-not (Test-RdaMetricsProgressFolder $Folder))
    {
        if ([string]::IsNullOrEmpty($SubscriptionId)) { Clear-RdaMetricsProgressUnmarked $Folder }
        return
    }
    if (-not [string]::IsNullOrEmpty($SubscriptionId))
    {
        Clear-RdaMetricsProgressSubFolder (Join-Path $Folder (Get-RdaMetricsProgressHash $SubscriptionId.ToLowerInvariant()))
        return
    }
    try
    {
        $Pattern = Get-RdaMetricsProgressPattern
        $Info = [System.IO.DirectoryInfo]::new($Folder)
        foreach ($Sub in $Info.GetDirectories()) { Clear-RdaMetricsProgressSubFolder $Sub.FullName }
        foreach ($File in $Info.GetFiles()) { if ($File.Name -cmatch $Pattern.Temp -and -not (Test-RdaMetricsProgressLink $File)) { $File.Delete() } }
        # The marker last, and only when nothing else is left, so that a folder
        # that could not be emptied is still known as this tool's.
        if ($Info.GetFileSystemInfos().Count -eq 1)
        {
            [System.IO.File]::Delete((Join-Path $Folder $Pattern.Marker))
            $Info.Delete()
        }
    }
    catch { Write-Verbose ('Saved metrics were not all removed: {0}' -f (Get-RdaMetricsProgressErrorCode $_.Exception)) }
}

# Removes the folders no run goes on with: those of an earlier run of the same
# run key (the caller holds the lock of that tenant), and any with nothing
# written for 90 days, whatever its key.
function Remove-RdaMetricsProgressLeftover
{
    param([string]$Folder)
    try
    {
        $Pattern = (Get-RdaMetricsProgressPattern).Folder
        $Own = [System.IO.DirectoryInfo]::new($Folder)
        if ($Own.Name -cnotmatch $Pattern -or -not $Own.Parent.Exists) { return }
        $OwnKey = $Matches['Key']
        foreach ($Other in $Own.Parent.GetDirectories('.metrics-progress-*'))
        {
            if ($Other.Name -ceq $Own.Name -or $Other.Name -cnotmatch $Pattern) { continue }
            $SameKey = $Matches['Key'] -ceq $OwnKey
            if (Test-RdaMetricsProgressLink $Other) { continue }
            if (-not $SameKey)
            {
                $Newest = $Other.LastWriteTimeUtc
                foreach ($Sub in $Other.GetDirectories())
                {
                    if (Test-RdaMetricsProgressLink $Sub) { continue }
                    foreach ($Item in @($Sub) + @($Sub.GetFiles())) { if ($Item.LastWriteTimeUtc -gt $Newest) { $Newest = $Item.LastWriteTimeUtc } }
                }
                if ($Newest -gt [datetime]::UtcNow.AddDays(-90)) { continue }
            }
            Remove-RdaMetricsProgress -Folder $Other.FullName
        }
    }
    catch { Write-Verbose ('Earlier saved metrics were not all removed: {0}' -f (Get-RdaMetricsProgressErrorCode $_.Exception)) }
}

# The version of the tool that a saved file belongs to: the hash of Version.json
# and Extension/Metrics.ps1, which holds the metric lists and works out the values.
function Get-RdaMetricsProgressTool
{
    param([string]$ToolRoot = (Split-Path $PSScriptRoot -Parent))
    $Hashes = foreach ($Name in 'Version.json', 'Extension/Metrics.ps1') { Get-RdaMetricsProgressHash -Bytes ([System.IO.File]::ReadAllBytes((Join-Path $ToolRoot $Name))) }
    return Get-RdaMetricsProgressHash ('1|' + ($Hashes -join '|'))
}

# What the metrics step of one subscription works with, or $null when nothing is
# saved (a run with no folder). Answered takes one item for each good answer,
# { Def; Record }, from the requests that run at the same time: an item goes in
# only once its record is whole, and each is taken out once, so saving while
# requests are still answered never sees half of one.
function New-RdaMetricsProgress
{
    param([string]$Folder, [string]$SubscriptionId, [int]$LookbackDays, [int]$EverySeconds = 300, [Nullable[datetime]]$TimeLimitEnd)
    if ([string]::IsNullOrEmpty($Folder) -or [string]::IsNullOrEmpty($SubscriptionId)) { return $null }
    Remove-RdaMetricsProgressLeftover -Folder $Folder
    $Hash = Get-RdaMetricsProgressHash $SubscriptionId.ToLowerInvariant()
    return [pscustomobject]@{
        Folder        = $Folder
        SubFolder     = Join-Path $Folder $Hash
        Identity      = [ordered]@{ Tool = Get-RdaMetricsProgressTool; Subscription = $Hash; LookbackDays = [math]::Abs($LookbackDays) }
        Answered      = [System.Collections.Concurrent.ConcurrentBag[object]]::new()
        EverySeconds  = $EverySeconds
        Clock         = [System.Diagnostics.Stopwatch]::StartNew()
        # Off once a file could not be written that the later ones need.
        Saving        = $true
        Warned        = $false
        # The parts this start wrote, and when the time limit of the run is over
        # (UTC, $null without one): Stop-RdaMetricsAtTimeLimit.
        Parts         = 0
        TimeLimitEnd  = $TimeLimitEnd
        # Key of a definition -> its place in the list; Same links the places
        # of definitions with one key (a resource listed twice).
        Index         = $null
        Same          = $null
        # The windows of earlier starts in use, and the resources new in this one.
        Windows       = @()
        NewResources  = 0
        Resources     = 0
    }
}

function Write-RdaMetricsProgressWarning
{
    param($Progress, [string]$Reason, [string]$Detail)
    if ($Progress.Warned) { return }
    $Progress.Warned = $true
    if ($Detail) { Write-Log -Message ('[Metrics] could not save the answers so far: {0}' -f $Detail) -NoConsole -ToDebugLog }
    Write-Log -Message ("WARNING: Metrics: could not save what was read so far ({0}). If this run stops, this subscription's metrics are asked again." -f $Reason) -Severity 'Warning' -ToDebugLog
}

# Writes one file under a temporary name, flushes it to the disk and renames it.
function Write-RdaMetricsProgressBytes
{
    param([string]$InFolder, [byte[]]$Bytes, [string]$Name)
    $ErrorActionPreference = 'Stop'
    $Temp = Join-Path $InFolder ('write-{0}.tmp' -f [guid]::NewGuid().ToString('N'))
    try
    {
        $Stream = [System.IO.FileStream]::new($Temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
        try { $Stream.Write($Bytes, 0, $Bytes.Length); $Stream.Flush($true) } finally { $Stream.Dispose() }
        [System.IO.File]::Move($Temp, (Join-Path $InFolder $Name), $true)
    }
    catch
    {
        try { [System.IO.File]::Delete($Temp) } catch { $null = $_ }
        throw
    }
}

# Writes the marker file of this run's own folder when it is missing or does not
# repeat the folder's name (a damaged one), so that what is saved there is read
# and removed. Only in a folder of the exact name form, and never through a
# link. The folder of another run is never given a marker. Throws when the
# folder has no right marker after it.
function Set-RdaMetricsProgressMarker
{
    param([string]$Folder)
    $ErrorActionPreference = 'Stop'
    if (Test-RdaMetricsProgressFolder $Folder) { return }
    $Pattern = Get-RdaMetricsProgressPattern
    $Info = [System.IO.DirectoryInfo]::new($Folder)
    if ($Info.Name -cnotmatch $Pattern.Folder) { throw [System.IO.IOException]::new('not a folder for the saved metrics') }
    if (Test-RdaMetricsProgressLink $Info) { throw [System.IO.IOException]::new('a folder for the saved metrics is a link') }
    if (Test-RdaMetricsProgressLink ([System.IO.FileInfo]::new((Join-Path $Folder $Pattern.Marker)))) { throw [System.IO.IOException]::new('a file for the saved metrics is a link') }
    $Marker = ConvertTo-Json -Compress -InputObject ([ordered]@{ Folder = $Info.Name })
    Write-RdaMetricsProgressBytes -InFolder $Folder -Bytes ([System.Text.Encoding]::UTF8.GetBytes($Marker)) -Name $Pattern.Marker
}

# Writes one file ($Kind start or part) of the subscription. Throws when it is
# not on the disk under its name.
function Write-RdaMetricsProgressFile
{
    param($Progress, [string]$Kind, [int]$Count, [System.Collections.IDictionary]$Data)
    # Under the caller's SilentlyContinue an error in a try with only a finally
    # would be passed over, and a file that is not whole renamed.
    $ErrorActionPreference = 'Stop'
    foreach ($Dir in $Progress.Folder, $Progress.SubFolder)
    {
        if (Test-RdaMetricsProgressLink ([System.IO.DirectoryInfo]::new($Dir))) { throw [System.IO.IOException]::new('a folder for the saved metrics is a link') }
    }
    # The report needs the room more. Every stream reads the same number at the
    # same time, but one file is a few MB, so all of them together stay far
    # inside this limit.
    # A path that names no drive (a network share on Windows) is not measured.
    $Free = try { [System.IO.DriveInfo]::new([System.IO.Path]::GetDirectoryName($Progress.Folder)).AvailableFreeSpace } catch { $null }
    if ($null -ne $Free -and $Free -lt 1GB) { throw [System.IO.IOException]::new('less than 1 GB is free on that disk') }
    # The marker before anything else, so that a kill leaves at most an empty
    # folder, or one temporary file, without it (Clear-RdaMetricsProgressUnmarked).
    $null = [System.IO.Directory]::CreateDirectory($Progress.Folder)
    Set-RdaMetricsProgressMarker -Folder $Progress.Folder
    $null = [System.IO.Directory]::CreateDirectory($Progress.SubFolder)
    $Json = ConvertTo-Json -Depth 5 -Compress -InputObject ([ordered]@{ Identity = $Progress.Identity; Data = $Data })
    $Memory = [System.IO.MemoryStream]::new()
    $Gzip = [System.IO.Compression.GZipStream]::new($Memory, [System.IO.Compression.CompressionLevel]::Fastest, $true)
    try
    {
        $Text = [System.Text.Encoding]::UTF8.GetBytes($Json)
        $Gzip.Write($Text, 0, $Text.Length)
    }
    finally { $Gzip.Dispose() }
    $Bytes = $Memory.ToArray()
    Write-RdaMetricsProgressBytes -InFolder $Progress.SubFolder -Bytes $Bytes -Name ('{0}-{1}-{2}.json.gz' -f $Kind, $Count, (Get-RdaMetricsProgressHash -Bytes $Bytes))
}

# One saved file: { Identity; Data }, or $null when its bytes are not those it
# was written with or it cannot be read.
function Read-RdaMetricsProgressFile
{
    param([System.IO.FileInfo]$File)
    $ErrorActionPreference = 'Stop'
    try
    {
        if ($File.Name -cnotmatch (Get-RdaMetricsProgressPattern).File) { return $null }
        $Hash = $Matches['Hash']
        $Bytes = [System.IO.File]::ReadAllBytes($File.FullName)
        if ((Get-RdaMetricsProgressHash -Bytes $Bytes) -cne $Hash) { return $null }
        $Reader = [System.IO.StreamReader]::new([System.IO.Compression.GZipStream]::new([System.IO.MemoryStream]::new($Bytes), [System.IO.Compression.CompressionMode]::Decompress), [System.Text.Encoding]::UTF8)
        try { return ($Reader.ReadToEnd() | ConvertFrom-Json -ErrorAction Stop) } finally { $Reader.Dispose() }
    }
    catch { return $null }
}

# The saved files of the subscription ($Kind start or part), never a link.
function Get-RdaMetricsProgressFile
{
    param($Progress, [string]$Kind)
    $Pattern = Get-RdaMetricsProgressPattern
    if (-not (Test-RdaMetricsProgressFolder $Progress.Folder)) { return }
    $Info = [System.IO.DirectoryInfo]::new($Progress.SubFolder)
    if (-not $Info.Exists -or (Test-RdaMetricsProgressLink $Info)) { return }
    $Info.GetFiles() | Where-Object { $_.Name -cmatch $Pattern.File -and $Matches['Kind'] -ceq $Kind -and -not (Test-RdaMetricsProgressLink $_) } | Sort-Object -Property Name
}

# Why a saved file is not of this question, or $null when it is.
function Get-RdaMetricsProgressMismatch
{
    param($Progress, $Identity)
    if ([string]$Identity.Tool -cne $Progress.Identity.Tool) { return 'another version of the tool saved it' }
    if ([int]$Identity.LookbackDays -ne $Progress.Identity.LookbackDays) { return 'it covers another number of days' }
    if ([string]$Identity.Subscription -cne $Progress.Identity.Subscription) { return 'it is of another subscription' }
    return $null
}

# The key of the answer to one definition: the resource (without regard to
# letter case) and everything the values depend on, the time window among it.
function Get-RdaMetricsProgressKey
{
    param($Def)
    return Get-RdaMetricsProgressHash ('{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f ([string]$Def.Id).ToLowerInvariant(), $Def.MetricName, $Def.Aggregation, $Def.Interval, $Def.Measure, ([datetime]$Def.StartTime).ToUniversalTime().Ticks, ([datetime]$Def.EndTime).ToUniversalTime().Ticks, $Def.Series)
}

# Gives each definition the time window of the start that was the first to list
# its resource, saves this start's window when it lists resources no earlier one
# did, and makes the index of the definitions. $LookbackStart and $OneDayStart
# are the two beginnings the definitions were made with, $End is their end.
function Initialize-RdaMetricsProgress
{
    param($Progress, $MetricDefs, [datetime]$LookbackStart, [datetime]$OneDayStart, [datetime]$End)
    # A damaged marker is written again before anything is read, so that nothing
    # it stands for is asked again. When it cannot be, nothing is read or saved.
    if ([System.IO.Directory]::Exists($Progress.Folder))
    {
        try { Set-RdaMetricsProgressMarker -Folder $Progress.Folder }
        catch
        {
            $Progress.Saving = $false
            Write-RdaMetricsProgressWarning -Progress $Progress -Reason (Get-RdaMetricsProgressCause $_.Exception) -Detail (Get-RdaMetricsProgressErrorCode $_.Exception)
        }
    }
    $WindowOf = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $Unused = $null
    $Files = @(Get-RdaMetricsProgressFile -Progress $Progress -Kind 'start')
    $Starts = foreach ($File in $Files)
    {
        $Saved = Read-RdaMetricsProgressFile -File $File
        if ($null -eq $Saved) { $Unused = 'a file of it is damaged'; continue }
        $Mismatch = Get-RdaMetricsProgressMismatch -Progress $Progress -Identity $Saved.Identity
        if ($null -eq $Mismatch -and [datetime]::new([long]$Saved.Data.LookbackStart, [System.DateTimeKind]::Utc) -lt [datetime]::UtcNow.AddDays(-90)) { $Mismatch = 'it begins more than 90 days ago, which Azure Monitor does not keep' }
        if ($null -ne $Mismatch) { $Unused = $Mismatch; continue }
        $Saved.Data
    }
    $Starts = @($Starts | Sort-Object -Property End)
    if ($null -ne $Unused)
    {
        # Nothing of a start that cannot be used is kept: its answers have no
        # window to belong to.
        if ($Starts.Count -eq 0)
        {
            Clear-RdaMetricsProgressSubFolder $Progress.SubFolder
            Write-Log -Message ('Metrics: what was read by an earlier run is not used ({0}); every metric is asked again.' -f $Unused) -Severity 'Warning' -ToDebugLog
        }
        else { Write-Log -Message ('[Metrics] part of what was read by an earlier run is not used: {0}' -f $Unused) -NoConsole -ToDebugLog }
    }
    $UsedWindows = [System.Collections.Generic.HashSet[object]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
    foreach ($Start in $Starts)
    {
        $Window = @{}
        foreach ($Name in 'LookbackStart', 'OneDayStart', 'End') { $Window[$Name] = [datetime]::new([long]$Start.$Name, [System.DateTimeKind]::Utc).ToLocalTime() }
        foreach ($ResourceHash in $Start.Resources) { [void]$WindowOf.TryAdd([string]$ResourceHash, $Window) }
    }

    $Fresh = @{}
    $New = [System.Collections.Generic.List[string]]::new()
    $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $Index = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $Same = [int[]]::new($MetricDefs.Count)
    $LastId = $null
    $Window = $null
    for ($i = 0; $i -lt $MetricDefs.Count; $i++)
    {
        $Def = $MetricDefs[$i]
        if ($null -eq $LastId -or -not [string]::Equals([string]$Def.Id, $LastId, [System.StringComparison]::Ordinal))
        {
            $LastId = [string]$Def.Id
            $ResourceHash = Get-RdaMetricsProgressHash $LastId.ToLowerInvariant()
            $Known = $WindowOf.TryGetValue($ResourceHash, [ref]$Window)
            if (-not $Known) { $Window = $Fresh; $WindowOf[$ResourceHash] = $Fresh }
            if ($Seen.Add($ResourceHash)) { if ($Known) { [void]$UsedWindows.Add($Window) } else { $New.Add($ResourceHash) } }
        }
        if (-not [object]::ReferenceEquals($Window, $Fresh))
        {
            $Def.StartTime = if (([datetime]$Def.StartTime).Ticks -eq $OneDayStart.Ticks) { $Window['OneDayStart'] } else { $Window['LookbackStart'] }
            $Def.EndTime = $Window['End']
        }
        $Key = Get-RdaMetricsProgressKey -Def $Def
        $First = 0
        if ($Index.TryGetValue($Key, [ref]$First)) { $Same[$i] = $Same[$First]; $Same[$First] = $i }
        else { $Index[$Key] = $i; $Same[$i] = -1 }
    }
    $Progress.Index = $Index
    $Progress.Same = $Same
    $Progress.Windows = @($UsedWindows | Sort-Object -Property { $_['End'] })
    $Progress.NewResources = $New.Count
    $Progress.Resources = $Seen.Count
    if ($New.Count -eq 0 -or -not $Progress.Saving) { return }
    try
    {
        Write-RdaMetricsProgressFile -Progress $Progress -Kind 'start' -Count $New.Count -Data ([ordered]@{ LookbackStart = $LookbackStart.ToUniversalTime().Ticks; OneDayStart = $OneDayStart.ToUniversalTime().Ticks; End = $End.ToUniversalTime().Ticks; Resources = $New })
    }
    catch
    {
        # Without its window no later answer could be used.
        $Progress.Saving = $false
        Write-RdaMetricsProgressWarning -Progress $Progress -Reason (Get-RdaMetricsProgressCause $_.Exception) -Detail (Get-RdaMetricsProgressErrorCode $_.Exception)
    }
}

# What a failed file operation was, for the debug log: the kind of error and its
# number, never the message of the system, which can hold a path.
function Get-RdaMetricsProgressErrorCode
{
    param([System.Exception]$Exception)
    $Base = $Exception.GetBaseException()
    return '{0} 0x{1:X8}' -f $Base.GetType().Name, $Base.HResult
}

# The reason of a failed write, in fixed words: the message of the system can
# hold a path.
function Get-RdaMetricsProgressCause
{
    param([System.Exception]$Exception)
    $Text = [string]$Exception.GetBaseException().Message
    if ($Text -in 'less than 1 GB is free on that disk', 'a folder for the saved metrics is a link', 'a file for the saved metrics is a link') { return $Text }
    if ($Text -match '(?i)no space left|not enough space|disk.*full|quota') { return 'the disk is full' }
    return 'the inventory folder could not be written'
}

# The answers one saved part holds for definitions that have none yet, as
# { Place; Values }: Values are the percentile, value, count, total count and
# series of the record. A key answers once, whatever other parts hold.
function Read-RdaMetricsProgressPart
{
    param($Progress, [System.IO.FileInfo]$File)
    $Saved = Read-RdaMetricsProgressFile -File $File
    if ($null -eq $Saved)
    {
        Write-Log -Message '[Metrics] a damaged file of saved answers is dropped; its metrics are asked again' -NoConsole -ToDebugLog
        try { $File.Delete() } catch { $null = $_ }
        return
    }
    if ($null -ne (Get-RdaMetricsProgressMismatch -Progress $Progress -Identity $Saved.Identity)) { return }
    foreach ($Answer in $Saved.Data.Answers)
    {
        $Place = 0
        if ($Answer.Count -ne 6 -or -not $Progress.Index.TryGetValue([string]$Answer[0], [ref]$Place)) { continue }
        [void]$Progress.Index.Remove([string]$Answer[0])
        for (; $Place -ge 0; $Place = $Progress.Same[$Place]) { [pscustomobject]@{ Place = $Place; Values = $Answer } }
    }
}

# Saves the answers that came in since the last save as one part. With -IfDue
# only once the time between two saves is over. Never throws.
function Save-RdaMetricsProgress
{
    param($Progress, [switch]$IfDue)
    if ($null -eq $Progress) { return }
    if ($IfDue -and $Progress.Clock.Elapsed.TotalSeconds -lt $Progress.EverySeconds) { return }
    $Progress.Clock.Restart()
    try
    {
        $Answers = [System.Collections.Generic.List[object]]::new()
        $Requests = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $Item = $null
        while ($Progress.Answered.TryTake([ref]$Item))
        {
            if (-not $Progress.Saving) { continue }
            $Record = $Item.Record
            $Answers.Add(@((Get-RdaMetricsProgressKey -Def $Item.Def), $Record.MetricPercentile, $Record.MetricValue, $Record.MetricCount, $Record.MetricTotalCount, $Record.MetricSeries))
            [void]$Requests.Add(('{0}|{1}|{2}|{3}' -f $Item.Def.Id, ([datetime]$Item.Def.StartTime).Ticks, $Item.Def.Interval, $Item.Def.Aggregation))
        }
        if ($Answers.Count -eq 0) { return }
        Write-RdaMetricsProgressFile -Progress $Progress -Kind 'part' -Count $Requests.Count -Data @{ Answers = $Answers }
        $Progress.Parts++
    }
    catch { Write-RdaMetricsProgressWarning -Progress $Progress -Reason (Get-RdaMetricsProgressCause $_.Exception) -Detail (Get-RdaMetricsProgressErrorCode $_.Exception) }
}

# Ends the metrics step between two batches, with an error that
# Test-RdaTimeLimitStop knows, once the time limit of the run is over. Only after
# this start wrote a part: so every run comes further than the one before, and a
# run that cannot save its answers goes on to the end of the subscription. Not
# when Azure could not be reached: the network stop has its own end.
function Stop-RdaMetricsAtTimeLimit
{
    param($Progress)
    if ($null -eq $Progress -or $null -eq $Progress.TimeLimitEnd -or $Progress.Parts -eq 0) { return }
    if ([datetime]::UtcNow -lt $Progress.TimeLimitEnd -or (Test-RdaNetworkDown)) { return }
    Write-RdaProgress -Activity 'Metrics collection' -Completed
    $Stop = [System.InvalidOperationException]::new('The time limit of the run is over; the metrics read so far are kept.')
    $Stop.Data['RdaTimeLimit'] = $true
    throw $Stop
}

# What a run that goes on says once: how many resources it has, and which time
# all the metrics cover. No line when the subscription starts for the first time.
function Write-RdaMetricsProgressLine
{
    param($Progress, [int]$Restored)
    if ($Progress.Windows.Count -eq 0) { return }
    $Invariant = [cultureinfo]::InvariantCulture
    $Number = { param([long]$Value) $Value.ToString('N0', $Invariant) }
    $Time = { param([datetime]$Value) $Value.ToUniversalTime().ToString('d MMM yyyy HH:mm', $Invariant) + ' UTC' }
    $First = $Progress.Windows[0]
    $End = & $Time $First['End']
    if (([datetime]::UtcNow - $First['End'].ToUniversalTime()).TotalDays -gt 1)
    {
        Write-Log -Message ("Metrics: this subscription's metrics end at {0}, when its collection first started, not at the time of this run." -f $End) -Severity 'Warning' -ToDebugLog
    }
    $Line = 'Metrics: {0} of {1} resources were already read by an earlier run' -f (& $Number $Restored), (& $Number $Progress.Resources)
    $Line += if ($Restored -lt $Progress.Resources) { '; this run asks Azure for the rest.' } else { '.' }
    if ($Progress.NewResources -eq 0 -and $Progress.Windows.Count -eq 1) { $Line += ' All of them cover {0} to {1}.' -f (& $Time $First['LookbackStart']), $End }
    else { $Line += ' They cover {0} to {1}; resources that are new since then are read up to the start that found them.' -f (& $Time $First['LookbackStart']), $End }
    Write-Log -Message $Line -Severity 'Info' -ToDebugLog
}

# About how many Azure Monitor requests the saved answers of a subscription
# stand for, for the estimate at the start of a run: 0 when they will not be used.
function Get-RdaMetricsProgressRequestCount
{
    param([string]$Folder, [string]$SubscriptionId)
    try
    {
        if ([string]::IsNullOrEmpty($Folder) -or -not (Test-RdaMetricsProgressFolder $Folder)) { return 0 }
        $Hash = Get-RdaMetricsProgressHash $SubscriptionId.ToLowerInvariant()
        $Progress = [pscustomobject]@{ Folder = $Folder; SubFolder = Join-Path $Folder $Hash }
        $Start = @(Get-RdaMetricsProgressFile -Progress $Progress -Kind 'start' | Select-Object -First 1)
        if ($Start.Count -eq 0) { return 0 }
        $Saved = Read-RdaMetricsProgressFile -File $Start[0]
        if ($null -eq $Saved -or [string]$Saved.Identity.Tool -cne (Get-RdaMetricsProgressTool)) { return 0 }
        $Count = 0
        foreach ($File in @(Get-RdaMetricsProgressFile -Progress $Progress -Kind 'part')) { $Count += [int]$File.Name.Split('-')[1] }
        return $Count
    }
    catch { return 0 }
}
