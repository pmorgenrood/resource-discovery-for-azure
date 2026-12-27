#Requires -Version 7.2
# =============================================================================
# Common.Functions.ps1
#
# Cross-cutting helper functions shared by the entry-point scripts
# (Run-AllSubscriptions.ps1, Run-AllSubscriptions.Stream.ps1,
# ResourceInventory.ps1, Reveal.ps1). Dot-sourced from the top
# of each so the functions load into that script's scope. Definitions only -
# no top-level code.
# =============================================================================

# The masked screen of this run, or $null in a run without -Obfuscate. Looked up
# from the caller outwards, so every script of the run finds the one of the script
# the person started.
function Global:Get-RdaMaskedScreen
{
    return (Get-Variable -Name 'RdaMaskedScreen' -ValueOnly -ErrorAction Ignore)
}

# The text with tokens for its real names and ids; in a run without -Obfuscate
# the text as it is. For text that goes to a file, not to the screen.
function Global:Protect-RdaText
{
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $Screen = Get-RdaMaskedScreen
    if ($null -eq $Screen) { return $Text }
    return $Screen.Protect($Text)
}

function Write-RdaProgress
{
    <#
    .SYNOPSIS
        Single, reusable progress reporter used across the tool.

    .DESCRIPTION
        Renders progress so it is visible in every host the tool runs in:
          1. Write-Progress - a live updating bar in an INTERACTIVE host.
          2. A throttled host line - because Write-Progress is a NO-OP in the
             non-interactive hosts the tool frequently uses (parallel `pwsh`
             stream processes, ForEach-Object -Parallel runspaces, transcripts,
             CI). In those hosts a single line per call is written so progress is
             still visible / captured by a parent process or transcript.
          3. An optional durable heartbeat line appended to -HeartbeatLogFile so
             a long run is observable live and after the fact.

        The function is intentionally generic: it knows nothing about
        subscriptions, collectors or staging folders. Every caller does its own
        trivial index/total math and calls this. Two display modes:
          - Determinate  (-Total > 0): "<item> (<index> of <total>)" + a percent.
          - Count-only    (-Total omitted or 0): "<item> (<index>)", no percent,
            for loops whose total is not known up front.

    .PARAMETER Activity
        Task label shown as the progress activity (e.g. 'Processing
        subscriptions', 'Revealing per-subscription reports').

    .PARAMETER CurrentItem
        Short description of the item being processed now (subscription/collector/
        folder name). Callers may enrich it, e.g. 'Sub-Prod-40 (already revealed)'.

    .PARAMETER Index
        1-based position of the current item.

    .PARAMETER Total
        Total number of items. 0 (or omitted) selects count-only mode.

    .PARAMETER Id
        Optional Write-Progress -Id to distinguish nested/parallel bars (default 0).

    .PARAMETER HeartbeatLogFile
        Optional path. When supplied, a timestamped progress line is appended so
        progress is durable even where Write-Progress is a no-op. A write failure
        never throws (best-effort).

    .PARAMETER NonInteractiveLine
        Force emitting the plain-text host line regardless of host detection.
        Useful for child stream processes whose stdout a parent captures.

    .PARAMETER BarOnly
        Suppress the non-interactive plain-text line entirely - emit only the
        Write-Progress bar (plus the optional heartbeat log). Use for
        high-frequency loops that run in non-interactive child processes (e.g.
        the per-collector Service Processing loop, which runs inside a parallel
        stream worker), where one line per item would flood the parent's
        captured stdout. Mirrors the pre-existing Write-Progress-only behavior of
        those loops while still routing through this single function.

    .PARAMETER Completed
        Clears the Write-Progress bar for this -Activity/-Id (and logs a
        completion line when -HeartbeatLogFile is set). Use once after the loop.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]   $Activity,

        [string]   $CurrentItem = '',
        [int]      $Index = 0,
        [int]      $Total = 0,
        [int]      $Id = 0,
        [string]   $HeartbeatLogFile,
        [switch]   $NonInteractiveLine,
        [switch]   $BarOnly,
        [switch]   $Completed
    )

    # Build the "(index of total)" or "(index)" suffix once.
    if ($Total -gt 0)
    {
        $Percent = [int](($Index / $Total) * 100)
        if ($Percent -lt 0) { $Percent = 0 }
        elseif ($Percent -gt 100) { $Percent = 100 }
        $Status = '{0} ({1} of {2})' -f $CurrentItem, $Index, $Total
    }
    else
    {
        $Percent = -1
        $Status = '{0} ({1})' -f $CurrentItem, $Index
    }

    if ($Completed)
    {
        Write-Progress -Activity $Activity -Id $Id -Completed
    }
    elseif ($Percent -ge 0)
    {
        Write-Progress -Activity $Activity -Id $Id -Status $Status -PercentComplete $Percent
    }
    else
    {
        Write-Progress -Activity $Activity -Id $Id -Status $Status
    }

    # Non-interactive fallback: Write-Progress renders nothing in redirected /
    # non-interactive hosts, so emit a plain line there (or when forced) so a
    # parent process or transcript still sees movement. Skip on -Completed.
    if (-not $Completed -and -not $BarOnly)
    {
        $HostIsInteractive = ([Environment]::UserInteractive -and -not [Console]::IsOutputRedirected)
        if ($NonInteractiveLine -or -not $HostIsInteractive)
        {
            Write-Host ('{0}: {1}' -f $Activity, $Status)
        }
    }

    # Durable heartbeat (best-effort; never throws).
    if (-not [string]::IsNullOrEmpty($HeartbeatLogFile))
    {
        try
        {
            if ($Completed)
            {
                $Line = '[{0}] {1}: complete ({2} item(s))' -f (Get-Date).ToString('dd-MM-yyyy HH:mm:ss', [cultureinfo]::InvariantCulture), $Activity, $Total
            }
            else
            {
                $Line = '[{0}] {1}: {2}' -f (Get-Date).ToString('dd-MM-yyyy HH:mm:ss', [cultureinfo]::InvariantCulture), $Activity, $Status
            }
            # A -Obfuscate run logs tokens, not real names (MaskedScreen.Functions.ps1).
            $MaskedScreen = Get-Variable -Name 'RdaMaskedScreen' -ValueOnly -ErrorAction Ignore
            if ($null -ne $MaskedScreen) { $Line = $MaskedScreen.Protect($Line) }
            Add-Content -LiteralPath $HeartbeatLogFile -Value $Line -ErrorAction Stop
        }
        catch
        {
            # Best-effort only - progress reporting must never break a run.
        }
    }
}

# =============================================================================
# The user and the password of a proxy address, kept out of what the tool writes
#
# The address of a proxy (HTTPS_PROXY and the like) can hold a user and a password:
# http://<user>:<password>@<host>:<port>. .NET writes the whole address into its
# error text when the proxy refuses a request, so any line that repeats the error
# of an Azure call can hold them. Hide-RdaProxySignIn puts *** in their place; the
# host and the port stay, since they say which proxy it was.
# =============================================================================

# The proxy addresses of this process that hold a user, with or without a password. The
# variables are those .NET reads, in both cases
# (https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httpclient.defaultproxy).
function Global:Get-RdaProxyAddressWithUser
{
    foreach ($Name in 'HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy')
    {
        $Value = [string][System.Environment]::GetEnvironmentVariable($Name)
        if ($Value.LastIndexOf('@') -gt 0) { $Value }
    }
}

# What to replace with ***, as one [regex] that any thread and compiled code can use:
#  - the part between :// and @ in any address, up to the first / of the address, so
#    an @ later in the address (a resource name) stays, and a *** put there is not found again;
#  - the user and the password of the proxy variables of this process, as typed and as
#    .NET writes them (percent-encoded), so a password that holds a / is found too. A
#    password alone is found where an @ follows it, and anywhere when it has 8 or more
#    characters that are not all letters (a word would be hidden in every line).
# The last @ ends the user and the password, as .NET reads such an address. The match
# has a time limit: a text it cannot read in that time throws.
function Global:Get-RdaProxySignInPattern
{
    $Parts = [System.Collections.Generic.List[string]]::new()
    foreach ($Value in @(Get-RdaProxyAddressWithUser))
    {
        $SignIn = $Value.Substring(0, $Value.LastIndexOf('@')) -replace '\A\s*[A-Za-z][A-Za-z0-9+.-]*://', ''
        if ($SignIn.Length -eq 0) { continue }
        $Plain = [System.Uri]::UnescapeDataString($SignIn)
        $Whole = @($SignIn, $Plain)
        $Secrets = @()
        foreach ($Text in @($SignIn, $Plain))
        {
            $Colon = $Text.IndexOf(':')
            if ($Colon -lt 0) { continue }
            $Secret = $Text.Substring($Colon + 1)
            $Coded = [System.Uri]::EscapeDataString($Secret)
            $Whole += [System.Uri]::EscapeDataString($Text.Substring(0, $Colon)) + ':' + $Coded
            $Secrets += @($Secret, $Coded)
        }
        foreach ($Text in $Whole)
        {
            $Parts.Add([regex]::Escape($Text) + $(if ($Text.Contains(':')) { '' } else { '(?=@)' }))
        }
        foreach ($Text in @($Secrets | Where-Object { $_.Length -gt 0 }))
        {
            $Parts.Add([regex]::Escape($Text) + $(if ($Text.Length -ge 8 -and $Text -notmatch '\A\p{L}+\z') { '' } else { '(?=@)' }))
        }
    }
    # The longest first: a shorter one can be the start of a longer one.
    $Known = @($Parts | Sort-Object -Property Length -Descending)
    $All = @($Known) + @('(?<=://)(?!\*{3}@)[^\s/?#''"<>]+(?=@)')
    [regex]::new(($All -join '|'), [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant', [timespan]::FromSeconds(2))
}

# $Text with the user and the password of a proxy address as ***. It never throws: a
# text it could not read is not given back, one fixed sentence is. Most lines hold no @
# and most runs no user of a proxy: they take the short way, since each line of a log
# comes through here.
function Global:Hide-RdaProxySignIn
{
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    try
    {
        if (-not $Text.Contains('@') -and @(Get-RdaProxyAddressWithUser).Count -eq 0) { return $Text }
        return (Get-RdaProxySignInPattern).Replace($Text, '***')
    }
    catch { return '(This line was left out: it could not be checked for the user and password of a proxy.)' }
}

# The same for an error object, in place: an error record, or an exception, with every
# exception inside it, or a warning, since an Az cmdlet repeats an error in one. PowerShell itself writes the text of an error that leaves a
# cmdlet or an advanced function into a running transcript ("PS>TerminatingError(): ..."),
# also when a caller catches it, so the text is made clean before the error is thrown
# on. Its type and the exceptions inside it stay, since the network checks read them. The
# text of an exception can be set only through its field; when that does not work, an
# exception with the clean text alone is given back. It never throws.
function Global:Hide-RdaProxySignInInError
{
    param([AllowNull()][object]$ErrorObject)
    if ($null -eq $ErrorObject) { return $null }
    if ($ErrorObject -is [System.Management.Automation.InformationalRecord])
    {
        $ErrorObject.Message = Hide-RdaProxySignIn -Text $ErrorObject.Message
        return $ErrorObject
    }
    $First = if ($ErrorObject -is [System.Management.Automation.ErrorRecord]) { $ErrorObject.Exception } else { $ErrorObject }
    if ($First -isnot [System.Exception]) { return $ErrorObject }
    try
    {
        $Pattern = Get-RdaProxySignInPattern
        $Field = $null
        $Waiting = [System.Collections.Generic.Queue[System.Exception]]::new()
        $Waiting.Enqueue($First)
        for ($Read = 0; $Waiting.Count -gt 0 -and $Read -lt 50; $Read++)
        {
            $One = $Waiting.Dequeue()
            if ($Pattern.IsMatch([string]$One.Message))
            {
                if ($null -eq $Field) { $Field = [System.Exception].GetField('_message', [System.Reflection.BindingFlags]'Instance, NonPublic') }
                $Field.SetValue($One, $Pattern.Replace([string]$One.Message, '***'))
            }
            if ($One -is [System.AggregateException]) { foreach ($Inner in $One.InnerExceptions) { $Waiting.Enqueue($Inner) } }
            elseif ($null -ne $One.InnerException) { $Waiting.Enqueue($One.InnerException) }
        }
        if ($ErrorObject -is [System.Management.Automation.ErrorRecord] -and $null -ne $ErrorObject.ErrorDetails -and $Pattern.IsMatch([string]$ErrorObject.ErrorDetails.Message))
        {
            $ErrorObject.ErrorDetails = [System.Management.Automation.ErrorDetails]::new($Pattern.Replace([string]$ErrorObject.ErrorDetails.Message, '***'))
        }
        if ($Waiting.Count -eq 0 -and -not $Pattern.IsMatch([string]$ErrorObject) -and -not $Pattern.IsMatch($First.ToString())) { return $ErrorObject }
    }
    catch { $null = $_ }
    return [System.InvalidOperationException]::new((Hide-RdaProxySignIn -Text ([string]$First.Message)))
}

# The same for a text file of this run that is closed: its transcript, which also holds
# what PowerShell and other modules wrote. Call it after Stop-Transcript. With no user in
# a proxy variable it does nothing and reads no file. A file with nothing to hide is only
# read. Else the clean text is written beside the file, part by part, with the same
# encoding, line ends and access rights, and then takes its place. It never throws: when
# it fails the file stays as it is, and one warning names it. $true when it is clean.
function Global:Hide-RdaProxySignInInFile
{
    param([AllowNull()][AllowEmptyString()][string]$Path)
    $Reader = $null
    $Writer = $null
    $Temporary = $null
    try
    {
        if (@(Get-RdaProxyAddressWithUser).Count -eq 0 -or [string]::IsNullOrEmpty($Path) -or -not [System.IO.File]::Exists($Path)) { return $true }
        $Pattern = Get-RdaProxySignInPattern
        # The first bytes of a file with a mark say its encoding; a file with none is
        # UTF-8, and one that is not stops here.
        $First = [byte[]]::new(3)
        $Stream = [System.IO.File]::OpenRead($Path)
        try { $null = $Stream.Read($First, 0, 3) } finally { $Stream.Dispose() }
        $Encoding = if ($First[0] -eq 0xFF -and $First[1] -eq 0xFE) { [System.Text.UnicodeEncoding]::new($false, $true, $true) }
        elseif ($First[0] -eq 0xFE -and $First[1] -eq 0xFF) { [System.Text.UnicodeEncoding]::new($true, $true, $true) }
        else { [System.Text.UTF8Encoding]::new(($First[0] -eq 0xEF -and $First[1] -eq 0xBB -and $First[2] -eq 0xBF), $true) }
        $Buffer = [char[]]::new(65536)
        # The first pass only looks; the second one, made when the first found something, writes.
        foreach ($Pass in 'Look', 'Write')
        {
            $Found = $false
            if ($Pass -eq 'Write')
            {
                # A copy first: it keeps the access rights of the file.
                $Temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
                [System.IO.File]::Copy($Path, $Temporary)
                $Writer = [System.IO.StreamWriter]::new($Temporary, $false, $Encoding)
            }
            $Reader = [System.IO.StreamReader]::new($Path, $Encoding)
            $Rest = ''
            do
            {
                $Count = $Reader.Read($Buffer, 0, $Buffer.Length)
                $Text = $Rest + [string]::new($Buffer, 0, $Count)
                # Up to the last line end; the start of the next line waits for its rest. A
                # line of more than a million characters is cut at a space.
                $End = $Text.Length
                if ($Count -gt 0)
                {
                    $End = $Text.LastIndexOf([char]10) + 1
                    if ($End -eq 0 -and $Text.Length -gt 1000000) { $End = $Text.LastIndexOf([char]32) + 1 }
                }
                $Rest = $Text.Substring($End)
                $Text = $Text.Substring(0, $End)
                if ($Pass -eq 'Look') { if ($Pattern.IsMatch($Text)) { $Found = $true; break } }
                else { $Writer.Write($Pattern.Replace($Text, '***')) }
            } while ($Count -gt 0)
            $Reader.Dispose()
            if ($Pass -eq 'Look' -and -not $Found) { return $true }
        }
        $Writer.Dispose()
        Move-Item -LiteralPath $Temporary -Destination $Path -Force -ErrorAction Stop
        return $true
    }
    catch
    {
        if ($null -ne $Reader) { $Reader.Dispose() }
        try { if ($null -ne $Writer) { $Writer.Dispose() } } catch { $null = $_ }
        try { if ($null -ne $Temporary) { [System.IO.File]::Delete($Temporary) } } catch { $null = $_ }
        Write-Log -Message ("The file {0} may hold the user and the password of your proxy: they could not be taken out. Look for the address of the proxy in it before you send it to anyone." -f $Path) -Severity 'Warning'
        return $false
    }
}

# =============================================================================
# Write-Log
#
# The single logging entry point for the whole tool. Moved here (from
# ResourceInventory.Functions.ps1) and defined Global: so EVERYTHING that logs
# routes through it - the orchestrator, the wrapper scripts, the metrics
# extension, and the Services/*/*.ps1 collectors (which run via '& $Module' and
# therefore only see Global functions, exactly like Protect-FreeTextValue).
#
# Default behavior is UNCHANGED from the original: with no switches it writes a
# severity-colored line to the console and, for Error severity, appends to the
# local error sink ($Global:ErrorLogFile). The two switches are purely additive
# so existing callers are byte-for-byte unaffected:
#   -NoConsole   suppress the console line (for high-volume diagnostics that
#                must NOT flood the terminal - metrics phase, per-collector
#                heartbeat). The line still goes to any file sink selected.
#   -ToDebugLog  also append the line to the consolidated LOCAL debug log
#                ($Global:DebugLogFile) - the one file the heartbeat and metrics
#                diagnostics share. Local-only, never zipped.
#
# NOTE on scope: the per-line '[<8-char sub>]' tag is read via Get-Variable so it
# resolves the caller's script-scope $SubscriptionID without throwing when none
# is set. From a collector invoked via '&' that lookup may not cross the scope
# boundary, in which case the tag is simply omitted (the debug/error log
# filenames are already SubscriptionID-tagged, so nothing is lost). Where the
# nearest variable of that name is a list (the -SubscriptionId of the Resource
# Graph query functions), the running script's own $SubscriptionID gives the tag.
#
# Deliberately NOT baked in (kept separate on purpose):
#   - Progress UI: that is Write-RdaProgress above (a bar, not a log line).
#   - The shareable Diagnostics_*.log: it is built once at packaging time from the aggregated
#     health globals - NOT line-by-line here - and holds no failure message text at all
#     (see Get-RdaDiagnosticMessage). The raw text stays in the local logs, so their
#     troubleshooting value is kept and nothing needs scrubbing in the hot path.
#   - Per-call logging from inside ForEach-Object -Parallel workers: concurrent
#     appends to one file are not safe. Those paths record into a thread-safe
#     bag and are logged as an aggregated summary on the main thread instead.
# =============================================================================
Function Global:Write-Log([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog)
{
    # The Gregorian date with ':' in the time, whatever the calendar of the computer.
    $DateTime = '[{0}]' -f (Get-Date).ToString('dd-MM-yyyy HH:mm:ss', [cultureinfo]::InvariantCulture)

    # Tag each line with the current subscription (first 8 chars of its GUID)
    # when one is in scope. Read via Get-Variable so it resolves the script-scope
    # $SubscriptionID up the call chain without throwing when no subscription is
    # in scope (e.g. a standalone full-tenant run) - in that case no tag is added
    # and the output is byte-for-byte unchanged.
    $SubId = Get-Variable -Name 'SubscriptionID' -ValueOnly -ErrorAction SilentlyContinue
    # A function's list parameter of that name hides the script's own value: a list is
    # the scope of a query, not the current subscription.
    if ($null -ne $SubId -and $SubId -isnot [string]) { $SubId = Get-Variable -Name 'SubscriptionID' -Scope Script -ValueOnly -ErrorAction Ignore }
    $SubTag = if ($SubId -is [string] -and $SubId.Length -gt 0) { '[{0}] ' -f $SubId.Substring(0, [Math]::Min(8, $SubId.Length)) } else { '' }
    # An error text can hold the address of a proxy with its user and password.
    $Message = $SubTag + (Hide-RdaProxySignIn -Text $Message)
    # A -Obfuscate run prints and logs tokens, not real names and ids
    # (MaskedScreen.Functions.ps1): once here, for the console and both files.
    $MaskedScreen = Get-Variable -Name 'RdaMaskedScreen' -ValueOnly -ErrorAction Ignore
    if ($null -ne $MaskedScreen) { $Message = $MaskedScreen.Protect($Message) }

    # The two file sinks' paths, read the same way: a call before setup (a start-up check)
    # under a caller's Set-StrictMode would otherwise stop on the unset global.
    $ErrorLogPath = Get-Variable -Name 'ErrorLogFile' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    $DebugLogPath = Get-Variable -Name 'DebugLogFile' -Scope Global -ValueOnly -ErrorAction SilentlyContinue

    # Errors-only local sink: when an error-log path has been established append
    # error-severity messages to a dedicated, timestamped file.
    #
    # IMPORTANT: this log is written LOCALLY ONLY and is deliberately NOT added
    # to the report zip, which can be shared. Error-severity messages can
    # interpolate raw $_.Exception.Message text and local paths (e.g. collector
    # failures, reconnect failures, HTML-gen failures) that carry real Azure
    # identifiers; in a -Obfuscate run a name that no list of the run holds can
    # still be in such a text. Shipping this file would
    # leak them. Do NOT add $Global:ErrorLogFile to the report zip's Path array
    # ($CompressionOutput in ResourceInventory.ps1, zipped by
    # Compress-RdaReportArchive) without first scrubbing/obfuscating its contents. It is kept on disk
    # for local troubleshooting only, at the same trust level as the transcript.
    if ($Severity -eq 'Error' -and -not [string]::IsNullOrEmpty($ErrorLogPath))
    {
        try
        {
            ('{0} {1}' -f $DateTime, $Message) | Out-File -LiteralPath $ErrorLogPath -Append -Encoding utf8
        }
        catch
        {
            # Never let an error-log write failure interrupt the run.
        }
    }

    # Consolidated LOCAL debug log sink (opt-in via -ToDebugLog): the single file
    # the per-collector heartbeat and the metrics-phase diagnostics share
    # ($Global:DebugLogFile). Local-only, never zipped - it carries real
    # service/resource names and, for FAIL lines, raw exception text. Silent
    # best-effort like the error sink; nothing is written until the global path
    # exists, so callers before setup (or a standalone extension run) are
    # unaffected.
    if ($ToDebugLog -and -not [string]::IsNullOrEmpty($DebugLogPath))
    {
        try
        {
            ('{0} {1}' -f $DateTime, $Message) | Out-File -LiteralPath $DebugLogPath -Append -Encoding utf8
        }
        catch
        {
            # Never let a debug-log write failure interrupt the run.
        }
    }

    # The console last, and best effort: an information action of Stop (a preference or a
    # default parameter value) makes Write-Host throw, which must neither skip the file
    # sinks above nor replace the caller's own error.
    if (-not $NoConsole)
    {
        try
        {
            switch ($Severity)
            {
                "Info" { Write-Host $Message -ForegroundColor Cyan }
                "Warning" { Write-Host $Message -ForegroundColor Yellow }
                "Error" { Write-Host $Message -ForegroundColor Red }
                "Success" { Write-Host $Message -ForegroundColor Green }
                default { Write-Host $Message }
            }
        }
        catch { $null = $_ }
    }
}

# Writes $Text, each string as a line of its own, to the file $Path in UTF-8 with no byte
# mark: the same bytes as 'Set-Content -Encoding utf8'. The file is whole on the disk when
# this returns, else it throws the reason. Set-Content, also with -ErrorAction Stop, says
# nothing when the disk is full and the text is short (to about 5000 characters): the
# error comes when the file is closed, where it is lost, and an empty or cut file is left.
# Call it inside a try, write a temporary file beside the real one, and move that over it
# after this returned: with no try, a caller whose $ErrorActionPreference is
# SilentlyContinue goes on after the error. $Path is taken as it is, with no wildcards, and
# a relative one starts at the PowerShell location.
function Write-RdaTextFile
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string[]]$Text
    )
    try
    {
        $FullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
        # No buffer of its own (1), so only the writer holds text back, until its Flush.
        $File = [System.IO.FileStream]::new($FullPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read, 1)
        try
        {
            $Writer = [System.IO.StreamWriter]::new($File, [System.Text.UTF8Encoding]::new($false))
            foreach ($Line in $Text) { $Writer.WriteLine($Line) }
            $Writer.Flush()
            $File.Flush($true)
        }
        finally { $File.Dispose() }
    }
    # The reason itself ("No space left on device"), without the name of the call round it.
    catch { throw $_.Exception.GetBaseException() }
}

# Write-RdaTextFile for a file that must be whole or not there under its name: the text goes
# to a temporary file beside $Path, which takes the name once it is whole on the disk. When
# it throws, $Path is as it was before and the temporary file is removed.
function Write-RdaDataFile
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string[]]$Text
    )
    $FullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $TempPath = '{0}.{1}.tmp' -f $FullPath, [guid]::NewGuid().ToString('N')
    try
    {
        Write-RdaTextFile -Path $TempPath -Text $Text
        [System.IO.File]::Move($TempPath, $FullPath, $true)
    }
    catch { throw ('{0} was not written: {1}' -f $FullPath, $_.Exception.GetBaseException().Message) }
    finally
    {
        try { [System.IO.File]::Delete($TempPath) } catch { $null = $_ }
    }
}

# Adds the rows from the pipeline to a CSV file: the same bytes as
# 'Export-Csv -LiteralPath $LiteralPath -Encoding utf8 -Append', with the header line when
# the file is new or empty. Export-Csv says nothing when the disk is full and its last rows
# are still in its buffer; this throws the reason, and the file then ends where it ended
# before the call, so it never holds a part of a row. With -ToDisk the whole file is on the
# disk when this returns: a wait for the disk, so for the last rows only, not for each page.
# Call it inside a try, as Write-RdaTextFile.
function Export-CsvRow
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$LiteralPath,
        [Parameter(ValueFromPipeline = $true)][object]$InputObject,
        [switch]$ToDisk
    )
    begin
    {
        # Each row is turned into its line as it comes, so a large page is held as text only.
        $Lines = [System.Collections.Generic.List[string]]::new()
        $ToCsv = { ConvertTo-Csv }.GetSteppablePipeline()
        $ToCsv.Begin($true)
    }
    process { if ($null -ne $InputObject) { foreach ($Line in $ToCsv.Process($InputObject)) { $Lines.Add($Line) } } }
    end
    {
        foreach ($Line in $ToCsv.End()) { $Lines.Add($Line) }
        $ToCsv.Dispose()
        try
        {
            $FullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LiteralPath)
            # No buffer of its own (1), so only the writer holds text back, until its Flush.
            $File = [System.IO.FileStream]::new($FullPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read, 1)
            try
            {
                $Start = $File.Seek(0, [System.IO.SeekOrigin]::End)
                try
                {
                    $Writer = [System.IO.StreamWriter]::new($File, [System.Text.UTF8Encoding]::new($false), 65536)
                    if ($Start -gt 0 -and $Lines.Count -gt 0) { $Lines.RemoveAt(0) }
                    foreach ($Line in $Lines) { $Writer.WriteLine($Line) }
                    $Writer.Flush()
                    if ($ToDisk) { $File.Flush($true) }
                }
                catch
                {
                    $Reason = $_
                    try { $File.SetLength($Start) } catch { $null = $_ }
                    throw $Reason
                }
            }
            finally { $File.Dispose() }
        }
        catch { throw $_.Exception.GetBaseException() }
    }
}

# ---- Role check -------------------------------------------------------------
# Resource Graph returns 0 rows rather than an error for a subscription the
# signed-in identity cannot read, and a list of the subscription's resource
# groups returns HTTP 200 with only the groups the identity can read (none for
# an identity that can read nothing). Neither proves read access, so both entry
# points decide it up front, per subscription, from two independent answers:
#
#   A. The identity's own role assignments: assignedTo(<object id>), which also
#      returns roles given through groups, and each role's definition.
#   B. Azure's answer for the caller's effective permissions at the target
#      scope (Microsoft.Authorization/permissions).
#
# Both are evaluated with the same rule (Get-RoleGrantsAllowing). The target is
# the subscription, or the resource group for a direct -ResourceGroup run.
# A subscription passes when A and B both find read access, or when A is not
# visible (an identity without Microsoft.Authorization read gets an empty list)
# and B finds read access. Any other combination stops the run. Read access
# means one role (one permission block) that reads every resource type: a
# role whose notActions remove reads of some resource types does not count,
# because Resource Graph would leave those resources out without an error.
#
# Usage permission (Microsoft.Commerce/UsageAggregates/read) is evaluated the
# same way, at the subscription only: the usage API is per subscription, so a
# role on a resource group never returns usage. It is information for the
# operator; the consumption data check below decides whether usage values
# come back.
#
# Used by Run-AllSubscriptions.ps1 (up-front check and the end-of-run
# 0-resource labels) and by direct runs of ResourceInventory.ps1.

# Pure: does an action pattern from a role definition match an action? '*'
# matches any run of characters, including '/'; the comparison ignores case.
function Test-RoleActionPatternMatch
{
    param([string]$Pattern, [string]$Action)
    if ([string]::IsNullOrEmpty($Pattern) -or [string]::IsNullOrEmpty($Action)) { return $false }
    $Regex = '^' + ([regex]::Escape($Pattern) -replace '\\\*', '.*') + '$'
    return [regex]::IsMatch($Action, $Regex, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

# Pure: one permission block (the actions and notActions of ONE role, or one
# entry of the caller-permissions answer) allows an action when one of its
# actions matches and none of its own notActions does. notActions never
# subtract from another role.
function Test-RoleActionAllowed
{
    param([object[]]$Actions, [object[]]$NotActions, [string]$Action)
    $Granted = @(@($Actions) | Where-Object { Test-RoleActionPatternMatch -Pattern ([string]$_) -Action $Action }).Count -gt 0
    if (-not $Granted) { return $false }
    return @(@($NotActions) | Where-Object { Test-RoleActionPatternMatch -Pattern ([string]$_) -Action $Action }).Count -eq 0
}

# The two actions the role check evaluates. Reading resources is tested with a
# read action of a provider that does not exist, so only a pattern that covers
# any read action (such as '*/read' or '*') grants it; Get-RoleGrantsAllowing
# also requires that no notAction of the same role removes reads of some
# resource type.
function Get-RoleCheckAction
{
    param([ValidateSet('Resources', 'Usage')][string]$Kind)
    if ($Kind -eq 'Usage') { return 'Microsoft.Commerce/UsageAggregates/read' }
    return 'Rda.AnyProvider/anyResourceType/read'
}

# Pure: the first notAction of one permission block that can remove read
# access to some resource type, or $null. With '*' read as any characters,
# '/' included (Test-RoleActionPatternMatch), a pattern counts when it can
# match an action that ends in '/read' (ignoring case): a pattern without '*'
# when it ends in '/read'; a pattern with '*' when the text after its last '*'
# is empty, is the end of '/read' ('read', 'ad', 'd', ...) or itself ends in
# '/read'. A pattern is allowed when its fixed start (the text before its
# first '*', or all of it) begins with one of the namespaces below and '/',
# because the inventory reads no resources there: Microsoft.Authorization (a
# role that cannot read role assignments is handled as 'not visible' by the
# role check) and the billing namespaces, which the consumption data check
# covers. So 'Microsoft.Authorization/*' is allowed, but 'Microsoft.Auth*',
# which can also match other namespaces, is not. Resource Graph silently
# leaves out resources the caller cannot read, so a role such as '*/read'
# minus 'Microsoft.Compute/*/read' would otherwise pass the check and produce
# an inventory without those resources.
function Get-RoleReadExclusion
{
    param([object[]]$NotActions)
    $Exempt = @('Microsoft.Authorization', 'Microsoft.Commerce', 'Microsoft.Consumption', 'Microsoft.Billing')
    $IgnoreCase = [System.StringComparison]::OrdinalIgnoreCase
    foreach ($Pattern in @($NotActions))
    {
        $Text = [string]$Pattern
        if ([string]::IsNullOrEmpty($Text)) { continue }
        $FirstStar = $Text.IndexOf([char]'*')
        if ($FirstStar -lt 0)
        {
            $CanMatchRead = $Text.EndsWith('/read', $IgnoreCase)
            $FixedStart = $Text
        }
        else
        {
            $Tail = $Text.Substring($Text.LastIndexOf([char]'*') + 1)
            $CanMatchRead = '/read'.EndsWith($Tail, $IgnoreCase) -or $Tail.EndsWith('/read', $IgnoreCase)
            $FixedStart = $Text.Substring(0, $FirstStar)
        }
        if (-not $CanMatchRead) { continue }
        if (@($Exempt | Where-Object { $FixedStart.StartsWith($_ + '/', $IgnoreCase) }).Count -gt 0) { continue }
        return $Text
    }
    return $null
}

# Pure: labels of the grants (objects with Label, Actions, NotActions) that
# allow $Action. For the resource read action (Get-RoleCheckAction -Kind
# Resources) a grant also needs no notAction that removes read access to some
# resource type (Get-RoleReadExclusion): each grant is one role, so Reader
# beside a narrower custom role still passes.
function Get-RoleGrantsAllowing
{
    param([object[]]$Grants, [string]$Action)
    $ReadCheck = $Action -eq (Get-RoleCheckAction -Kind Resources)
    return @(@($Grants) | Where-Object {
            $null -ne $_ -and (Test-RoleActionAllowed -Actions $_.Actions -NotActions $_.NotActions -Action $Action) -and
            (-not $ReadCheck -or $null -eq (Get-RoleReadExclusion -NotActions $_.NotActions))
        } | ForEach-Object { [string]$_.Label } | Select-Object -Unique)
}

# Pure: for grants that allow reading resources except for some resource
# types, one entry per grant: { Grant; Pattern } with the first excluding
# notAction. Used to say why the resource read check failed.
function Get-RoleReadExclusions
{
    param([object[]]$Grants)
    $Action = Get-RoleCheckAction -Kind Resources
    foreach ($Grant in @($Grants))
    {
        if ($null -eq $Grant -or -not (Test-RoleActionAllowed -Actions $Grant.Actions -NotActions $Grant.NotActions -Action $Action)) { continue }
        $Pattern = Get-RoleReadExclusion -NotActions $Grant.NotActions
        if ($null -ne $Pattern) { [pscustomobject]@{ Grant = $Grant; Pattern = $Pattern } }
    }
}

# Pure: where a role assignment's scope sits for a check on $SubscriptionId
# (and, for a -ResourceGroup run, $ResourceGroup). Returns 'tenant root',
# 'management group', 'subscription', 'target resource group' (the run's
# resource group), 'resource group' (any other resource group of the
# subscription), 'resource' (one resource) or 'other'.
function Get-RoleAssignmentScopeKind
{
    param([string]$Scope, [string]$SubscriptionId, [string]$ResourceGroup)
    $Trimmed = ([string]$Scope).TrimEnd('/')
    if ([string]::IsNullOrEmpty($Trimmed)) { return 'tenant root' }
    if ($Trimmed -match '^/providers/Microsoft\.Management/managementGroups/[^/]+$') { return 'management group' }
    $SubScope = '/subscriptions/' + $SubscriptionId
    if ($Trimmed -ieq $SubScope) { return 'subscription' }
    if (-not $Trimmed.StartsWith($SubScope + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return 'other' }
    if ($Trimmed -match '^/subscriptions/[^/]+/resourceGroups/([^/]+)$')
    {
        # By the characters, not -ieq: that takes some different letters for the same (the sharp s for 'ss').
        if (-not [string]::IsNullOrEmpty($ResourceGroup) -and [string]::Equals($Matches[1], $ResourceGroup, [System.StringComparison]::OrdinalIgnoreCase)) { return 'target resource group' }
        return 'resource group'
    }
    return 'resource'
}

# Pure: scope kinds that count. Usage is per subscription, so only grants at
# the subscription or above count for it; a -ResourceGroup run also counts its
# own resource group for reading resources.
function Get-RoleCheckCountedScopeKinds
{
    param([ValidateSet('Resources', 'Usage')][string]$Kind)
    $Above = @('tenant root', 'management group', 'subscription')
    if ($Kind -eq 'Usage') { return $Above }
    return $Above + @('target resource group')
}

# The signed-in identity's object id, from the 'oid' claim of its own Resource
# Manager token (no directory call). The token request has the role check's
# retry policy (Invoke-ConsumptionCallWithRetry), so a failed token cache check
# is retried; a sign-in that cannot be used is not. $null when it cannot be
# read.
function Get-RoleCheckCallerObjectId
{
    param([int]$MaxRetries = 3)
    try
    {
        $ResourceUrl = 'https://management.azure.com/'
        $Context = Get-AzContext -ErrorAction Stop
        if ($null -ne $Context -and -not [string]::IsNullOrEmpty([string]$Context.Environment.ResourceManagerUrl))
        {
            $ResourceUrl = [string]$Context.Environment.ResourceManagerUrl
        }
        $Call = Invoke-ConsumptionCallWithRetry -MaxRetries $MaxRetries -Argument $ResourceUrl -Operation {
            param($Url)
            Invoke-RdaBoundedCommand -CommandName 'Get-AzAccessToken' -Parameters @{ ResourceUrl = $Url; WarningAction = 'SilentlyContinue' } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph)
        }
        if ($null -ne $Call.Error) { throw $Call.Error }
        $Token = $Call.Value
        $Raw = if ($Token.Token -is [securestring]) { [System.Net.NetworkCredential]::new('', $Token.Token).Password } else { [string]$Token.Token }
        $Parts = $Raw.Split('.')
        if ($Parts.Count -lt 2) { return $null }
        $Payload = $Parts[1].Replace('-', '+').Replace('_', '/')
        while ($Payload.Length % 4) { $Payload += '=' }
        $Claims = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Payload)) | ConvertFrom-Json
        if ([string]::IsNullOrEmpty([string]$Claims.oid)) { return $null }
        return [string]$Claims.oid
    }
    catch
    {
        Write-Verbose ('Could not read the signed-in identity''s object id from its token: {0}' -f $_.Exception.Message)
        return $null
    }
}

# One ARM GET through Invoke-AzRestMethod with the consumption check's retry
# policy (Invoke-ConsumptionCallWithRetry): throttling (429), timeouts and 5xx
# are retried with backoff; any other status is returned at once, so a 400 is
# not retried. List answers are followed through the path and query of
# nextLink, for at most $MaxPages pages; past that the answer is an error
# ('more than N pages'), as is a nextLink that is not a valid URL; either
# leaves the check inconclusive, so the subscription is not readable.
# Returns
# { Status; Items; Body; Error }: Status is the last HTTP status ($null for a
# client-side failure), Items the 'value' entries of every page, Body the last
# page.
function Invoke-RoleCheckGet
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaxRetries = 3,
        [int]$MaxPages = 1000
    )
    $Items = @()
    $Body = $null
    $Target = @{ Path = $Path }
    $Pages = 0
    while ($null -ne $Target)
    {
        if ($Pages -ge $MaxPages)
        {
            return [pscustomobject]@{ Status = $null; Items = @(); Body = $null; Error = ('more than {0} pages' -f $MaxPages) }
        }
        $Call = Invoke-ConsumptionCallWithRetry -MaxRetries $MaxRetries -Argument $Target -Operation {
            param($Request)
            $Response = Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters (@{ Method = 'GET' } + $Request) -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph)
            $Status = [int]$Response.StatusCode
            if ($Status -eq 408 -or $Status -eq 429 -or $Status -ge 500)
            {
                throw (New-ConsumptionHttpException -Message ('HTTP {0}' -f $Status) -Status $Status)
            }
            $Response
        }
        if ($null -ne $Call.Error)
        {
            return [pscustomobject]@{ Status = (Get-ConsumptionErrorStatusCode -Exception $Call.Error); Items = @(); Body = $null; Error = [string]$Call.Error.Message }
        }
        $Status = [int]$Call.Value.StatusCode
        if ($Status -lt 200 -or $Status -ge 300)
        {
            return [pscustomobject]@{ Status = $Status; Items = @(); Body = $null; Error = ('HTTP {0}' -f $Status) }
        }
        try { $Body = [string]$Call.Value.Content | ConvertFrom-Json -ErrorAction Stop }
        catch { return [pscustomobject]@{ Status = $Status; Items = @(); Body = $null; Error = 'the answer was not valid JSON' } }
        $Pages++
        if ($null -ne $Body -and $Body.PSObject.Properties.Name -contains 'value')
        {
            $Items += @(@($Body.value) | Where-Object { $null -ne $_ })
        }
        # A last page has no nextLink at all; read it so Set-StrictMode allows that.
        $Next = if ($null -ne $Body -and $null -ne $Body.PSObject.Properties['nextLink']) { [string]$Body.nextLink } else { '' }
        $Target = $null
        if (-not [string]::IsNullOrEmpty($Next))
        {
            # Only the link's path and query are followed, on the context's
            # Resource Manager endpoint like every other call here, so the
            # token never goes to a host named in the answer. A link that is
            # not an absolute http(s) URL, or has no path (or one starting
            # with '//', which names a host when joined to a base URL),
            # counts as a missing answer. The link itself is not logged.
            $NextUri = $null
            if (-not [uri]::TryCreate($Next, [System.UriKind]::Absolute, [ref]$NextUri) -or $NextUri.Scheme -notin @('https', 'http') -or $NextUri.AbsolutePath -notmatch '^/[^/]')
            {
                return [pscustomobject]@{ Status = $null; Items = @(); Body = $null; Error = 'the answer''s next-page link is not a valid URL' }
            }
            $Target = @{ Path = $NextUri.PathAndQuery }
        }
    }
    return [pscustomobject]@{ Status = $Status; Items = $Items; Body = $Body; Error = $null }
}

# Answer A for one subscription: the identity's role assignments and their
# definitions. $DefinitionCache (shared across subscriptions, synchronized when
# they are checked in parallel) keeps every role definition read successfully,
# by its id, so each is read once per run. A
# definition whose read was refused (HTTP 401, 403 or 404) is kept as $null,
# so it is not read again for later subscriptions; after any other failure
# (throttling, a server error, a timeout) it is read again.
# Returns { Resources; Usage; ResourcesGrantedBy; UsageGrantedBy;
# ResourcesExcluded; VisibleRoles; Detail } with Resources and Usage each
# 'Yes', 'No', 'NotVisible' (the list is empty or refused) or 'Unknown' (the
# answer stayed inconclusive). ResourcesExcluded, filled when Resources is
# 'No', names each role that reads resources except for some resource types
# (Get-RoleReadExclusion).
function Get-RoleAssignmentAccess
{
    param(
        [Parameter(Mandatory = $true)][string]$SubscriptionId,
        [string]$ResourceGroup,
        [string]$CallerObjectId,
        [hashtable]$DefinitionCache = @{},
        [int]$MaxRetries = 3
    )
    $Result = [pscustomobject]@{
        Resources          = 'Unknown'
        Usage              = 'Unknown'
        ResourcesGrantedBy = @()
        UsageGrantedBy     = @()
        ResourcesExcluded  = @()
        VisibleRoles       = @()
        Detail             = $null
    }
    if ([string]::IsNullOrEmpty($CallerObjectId))
    {
        $Result.Detail = 'the signed-in identity''s object id could not be read from its token'
        return $Result
    }

    $List = Invoke-RoleCheckGet -MaxRetries $MaxRetries -Path ("/subscriptions/{0}/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=assignedTo('{1}')" -f $SubscriptionId, $CallerObjectId)
    if ($List.Status -in @(401, 403, 404))
    {
        $Result.Resources = 'NotVisible'
        $Result.Usage = 'NotVisible'
        $Result.Detail = ('role assignment list refused (HTTP {0})' -f $List.Status)
        return $Result
    }
    if ($null -ne $List.Error)
    {
        $Result.Detail = ('role assignment list: {0}' -f $List.Error)
        return $Result
    }
    if (@($List.Items).Count -eq 0)
    {
        $Result.Resources = 'NotVisible'
        $Result.Usage = 'NotVisible'
        $Result.Detail = 'role assignment list is empty'
        return $Result
    }

    $Grants = @()
    $Unreadable = @()
    $Visible = @()
    foreach ($Assignment in @($List.Items))
    {
        $Props = $Assignment.properties
        $Kind = Get-RoleAssignmentScopeKind -Scope ([string]$Props.scope) -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup
        $DefinitionId = [string]$Props.roleDefinitionId
        $Key = ($DefinitionId.TrimEnd('/') -split '/')[-1].ToLowerInvariant()
        if (-not $DefinitionCache.ContainsKey($Key))
        {
            # Subscriptions may be checked in parallel (Test-SubscriptionRoleAccessAll):
            # a definition not yet cached is read under the cache's lock and
            # looked up again first, so each is read once per run.
            [System.Threading.Monitor]::Enter($DefinitionCache.SyncRoot)
            try
            {
                if (-not $DefinitionCache.ContainsKey($Key))
                {
                    $Definition = Invoke-RoleCheckGet -MaxRetries $MaxRetries -Path ($DefinitionId + '?api-version=2022-04-01')
                    if ($null -eq $Definition.Error -and $null -ne $Definition.Body.properties)
                    {
                        $DefinitionCache[$Key] = $Definition.Body.properties
                    }
                    elseif ($Definition.Status -in @(401, 403, 404))
                    {
                        $DefinitionCache[$Key] = $null
                    }
                }
            }
            finally
            {
                [System.Threading.Monitor]::Exit($DefinitionCache.SyncRoot)
            }
        }
        $Role = $DefinitionCache[$Key]
        $ScopeText = switch ($Kind)
        {
            'target resource group' { "resource group '{0}'" -f $ResourceGroup }
            'resource group' { 'a resource group' }
            'resource' { 'a single resource' }
            'other' { 'another scope' }
            default { $Kind }
        }
        $Through = if ([string]$Props.principalId -ne $CallerObjectId) { ' through a group' } else { '' }
        $Where = '{0}{1}' -f $ScopeText, $Through
        if ($null -eq $Role)
        {
            $Visible += ('a role that could not be read at {0}{1}' -f $ScopeText, $Through)
            if ((Get-RoleCheckCountedScopeKinds -Kind Resources) -contains $Kind) { $Unreadable += $Kind }
            continue
        }
        $RoleText = if ([string]$Role.type -eq 'CustomRole') { '{0} (custom role)' -f $Role.roleName } else { [string]$Role.roleName }
        $Label = '{0} at {1}' -f $RoleText, $Where
        $Visible += $Label
        foreach ($Block in @($Role.permissions))
        {
            $Grants += [pscustomobject]@{ Label = $Label; RoleName = [string]$Role.roleName; Where = $Where; Kind = $Kind; Actions = @($Block.actions); NotActions = @($Block.notActions) }
        }
    }
    $Result.VisibleRoles = @($Visible | Select-Object -Unique)

    foreach ($Check in @('Resources', 'Usage'))
    {
        $Kinds = Get-RoleCheckCountedScopeKinds -Kind $Check
        $By = @(Get-RoleGrantsAllowing -Grants @($Grants | Where-Object { $Kinds -contains $_.Kind }) -Action (Get-RoleCheckAction -Kind $Check))
        $Verdict = if ($By.Count -gt 0) { 'Yes' } elseif (@($Unreadable | Where-Object { $Kinds -contains $_ }).Count -gt 0) { 'Unknown' } else { 'No' }
        if ($Check -eq 'Resources')
        {
            $Result.Resources = $Verdict
            $Result.ResourcesGrantedBy = $By
            if ($Verdict -eq 'No')
            {
                $Result.ResourcesExcluded = @(Get-RoleReadExclusions -Grants @($Grants | Where-Object { $Kinds -contains $_.Kind }) |
                        ForEach-Object { "role '{0}' at {1} excludes '{2}'" -f $_.Grant.RoleName, $_.Grant.Where, $_.Pattern } | Select-Object -Unique)
            }
        }
        else { $Result.Usage = $Verdict; $Result.UsageGrantedBy = $By }
    }
    if ($Result.Resources -eq 'Unknown' -or $Result.Usage -eq 'Unknown') { $Result.Detail = 'a role definition could not be read' }
    return $Result
}

# Answer B: Azure's effective permissions for the caller at $ScopePath.
# Returns { Resources; Usage; ResourcesExcluded; Detail } with values 'Yes',
# 'No', 'NotFound' (a -ResourceGroup target that answered 404) or 'Unknown'.
# ResourcesExcluded, filled when Resources is 'No', lists the notActions that
# keep an entry from reading every resource type (Get-RoleReadExclusion).
function Get-CallerPermissionsAccess
{
    param(
        [Parameter(Mandatory = $true)][string]$ScopePath,
        [switch]$ResourceGroupTarget,
        [int]$MaxRetries = 3
    )
    $Answer = Invoke-RoleCheckGet -MaxRetries $MaxRetries -Path ($ScopePath + '/providers/Microsoft.Authorization/permissions?api-version=2022-04-01')
    if ($Answer.Status -eq 404 -and $ResourceGroupTarget)
    {
        return [pscustomobject]@{ Resources = 'NotFound'; Usage = 'NotFound'; ResourcesExcluded = @(); Detail = 'HTTP 404' }
    }
    if ($Answer.Status -in @(401, 403, 404))
    {
        return [pscustomobject]@{ Resources = 'No'; Usage = 'No'; ResourcesExcluded = @(); Detail = ('HTTP {0}' -f $Answer.Status) }
    }
    if ($null -ne $Answer.Error)
    {
        return [pscustomobject]@{ Resources = 'Unknown'; Usage = 'Unknown'; ResourcesExcluded = @(); Detail = ('caller permissions: {0}' -f $Answer.Error) }
    }
    $Entry = 0
    $Grants = @(@($Answer.Items) | ForEach-Object { $Entry++; [pscustomobject]@{ Label = ('entry {0}' -f $Entry); Actions = @($_.actions); NotActions = @($_.notActions) } })
    $Has = { param($Kind) if (@(Get-RoleGrantsAllowing -Grants $Grants -Action (Get-RoleCheckAction -Kind $Kind)).Count -gt 0) { 'Yes' } else { 'No' } }
    $Resources = & $Has 'Resources'
    $Excluded = if ($Resources -eq 'No') { @(Get-RoleReadExclusions -Grants $Grants | ForEach-Object { $_.Pattern } | Select-Object -Unique) } else { @() }
    return [pscustomobject]@{ Resources = $Resources; Usage = (& $Has 'Usage'); ResourcesExcluded = $Excluded; Detail = $null }
}

# Pure: combine answer A (role assignments) and answer B (caller permissions)
# into one verdict:
#   Yes                A and B both find the permission
#   YesPermissionsOnly A is not visible to this identity, B finds it
#   No                 neither finds it
#   NoNotVisible       A is not visible, B does not find it
#   NotFound           B says the target resource group does not exist
#   Disagree           A and B give opposite answers
#   Unknown            either answer stayed inconclusive
# Only Yes and YesPermissionsOnly let a run read resources.
function Resolve-RoleCheckVerdict
{
    param([string]$Assignments, [string]$Permissions)
    if ($Assignments -eq 'Unknown' -or $Permissions -eq 'Unknown') { return 'Unknown' }
    if ($Permissions -eq 'NotFound') { return 'NotFound' }
    if ($Assignments -eq 'Yes' -and $Permissions -eq 'Yes') { return 'Yes' }
    if ($Assignments -eq 'NotVisible' -and $Permissions -eq 'Yes') { return 'YesPermissionsOnly' }
    if ($Assignments -eq 'No' -and $Permissions -eq 'No') { return 'No' }
    if ($Assignments -eq 'NotVisible' -and $Permissions -eq 'No') { return 'NoNotVisible' }
    return 'Disagree'
}

# Pure: the text printed for a resource verdict.
function Format-RoleCheckReason
{
    param([string]$Verdict, $Assignments, $Permissions, [string]$ResourceGroup)
    $Target = if ([string]::IsNullOrEmpty($ResourceGroup)) { '' } else { " to resource group '{0}'" -f $ResourceGroup }
    $Visible = @($Assignments.VisibleRoles)
    $RolesExcluding = @($Assignments.ResourcesExcluded | Where-Object { -not [string]::IsNullOrEmpty([string]$_) })
    $AzureExcludes = @($Permissions.ResourcesExcluded | Where-Object { -not [string]::IsNullOrEmpty([string]$_) } | ForEach-Object { "'{0}'" -f $_ })
    $Miss = 'the inventory would miss those resources'
    switch ($Verdict)
    {
        'Yes' { return ('Read access: {0}' -f (@($Assignments.ResourcesGrantedBy) -join '; ')) }
        'YesPermissionsOnly' { return 'role assignments are not visible to this identity; Azure reports read access' }
        'No'
        {
            if ($RolesExcluding.Count -gt 0) { return ('{0}; {1}' -f ($RolesExcluding -join '; '), $Miss) }
            if ($AzureExcludes.Count -gt 0) { return ('Azure reports read access{0} that excludes {1}; {2}' -f $Target, ($AzureExcludes -join ', '), $Miss) }
            $Seen = if ($Visible.Count -gt 0) { $Visible -join '; ' } else { 'none' }
            return ('no role grants read access{0} (roles visible: {1})' -f $Target, $Seen)
        }
        'NoNotVisible'
        {
            if ($AzureExcludes.Count -gt 0) { return ('Azure reports read access{0} that excludes {1} (role assignments not visible to this identity); {2}' -f $Target, ($AzureExcludes -join ', '), $Miss) }
            return ('no read access{0} (role assignments not visible to this identity)' -f $Target)
        }
        'NotFound' { return ("resource group '{0}' not found or not readable" -f $ResourceGroup) }
        'Disagree'
        {
            $AText = switch ($Assignments.Resources)
            {
                'Yes' { 'read access ({0})' -f (@($Assignments.ResourcesGrantedBy) -join '; ') }
                'NotVisible' { 'not visible' }
                default
                {
                    if ($RolesExcluding.Count -gt 0) { 'no read access to every resource type ({0})' -f ($RolesExcluding -join '; ') }
                    else { 'no read access (roles visible: {0})' -f $(if ($Visible.Count -gt 0) { $Visible -join '; ' } else { 'none' }) }
                }
            }
            $BText = if ($Permissions.Resources -eq 'Yes') { 'read access' } elseif ($AzureExcludes.Count -gt 0) { 'read access that excludes {0}' -f ($AzureExcludes -join ', ') } else { 'no read access' }
            return ('role assignments show {0}, but Azure reports {1}{2}; if roles changed in the last few minutes, wait 5 minutes and re-run' -f $AText, $BText, $Target)
        }
        default
        {
            $Details = @(@($Assignments.Detail, $Permissions.Detail) | Where-Object { -not [string]::IsNullOrEmpty($_) })
            return ('role check inconclusive after retries ({0})' -f $(if ($Details.Count -gt 0) { $Details -join '; ' } else { 'no answer' }))
        }
    }
}

# Pure: the text printed for the usage verdict (information only).
function Format-UsageRoleText
{
    param([string]$Verdict, $Assignments, $Permissions)
    switch ($Verdict)
    {
        'Yes' { return ('yes - {0}' -f (@($Assignments.UsageGrantedBy) -join '; ')) }
        'YesPermissionsOnly' { return 'yes - Azure reports it (role assignments are not visible to this identity)' }
        'No' { return 'no - the roles on this subscription do not include it' }
        'NoNotVisible' { return 'no - Azure does not report it (role assignments are not visible to this identity)' }
        'Disagree'
        {
            return ('unclear - role assignments say {0}, Azure says {1}' -f $(if ($Assignments.Usage -eq 'Yes') { 'yes' } else { 'no' }), $(if ($Permissions.Usage -eq 'Yes') { 'yes' } else { 'no' }))
        }
        default { return 'unknown - the role check was inconclusive' }
    }
}

# The line a run prints when the network wait gave up during an up-front check
# (Test-RdaNetworkDown): the run stops there, before it collects anything, and a
# check the network ended is no access or usage verdict. A direct run is told to
# run its own command again; a wrapper run to run its command again.
function Get-RdaUpFrontNetworkStopLine
{
    $Advice = if ([bool](Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { 'run the same ResourceInventory.ps1 command again' } else { 'run the same command again' }
    return ('Azure could not be reached for the whole network wait during the up-front checks, so the run stopped before it collected anything (exit 1). Once Azure can be reached, {0}.' -f $Advice)
}

# Runs '& $Command -Item <item> @Arguments' for every item of $Items, at most
# $ThrottleLimit at a time (ForEach-Object -Parallel), and passes each result
# to $OnResult in the order of $Items, as soon as it and every earlier result
# are in, so the output reads the same as a one-after-another run. $Command
# must be a function of this file: runspaces do not inherit the caller's
# functions, so each one dot-sources this file once. $Arguments is shared by
# all runspaces, so it may only hold values that are safe to share between
# threads. An exception in one item becomes that item's result,
# { Failed = $true; Item; Message }, so no item is ever left without one. With
# $ThrottleLimit 1, or one item, it runs in the caller's runspace.
# A runspace does not inherit the run's globals, so the ones the network wait
# reads are passed in: whether the run is direct (RdaDirectRun, for its advice)
# or a stream (RdaStreamProcess, for its pause line), and whether the network
# is marked down (RdaNetworkDown). That mark is shared by every runspace of the
# call: a wait that gives up in one makes the items after it fail at once, as in
# the caller's runspace, and marks the caller as each result comes in.
function Invoke-SubscriptionCheckInOrder
{
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Items,
        [Parameter(Mandatory = $true)][string]$Command,
        [hashtable]$Arguments = @{},
        [int]$ThrottleLimit = 8,
        [Parameter(Mandatory = $true)][scriptblock]$OnResult
    )
    if ($ThrottleLimit -le 1 -or $Items.Count -le 1)
    {
        foreach ($Item in $Items)
        {
            $Value = try { & $Command -Item $Item @Arguments }
            catch { [pscustomobject]@{ Failed = $true; Item = $Item; Message = $_.Exception.Message } }
            & $OnResult $Value
        }
        return
    }

    $FunctionsFile = $PSCommandPath
    $Marks = @{
        DirectRun     = [bool](Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
        StreamProcess = [bool](Get-Variable -Name 'RdaStreamProcess' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
    }
    $Network = [hashtable]::Synchronized(@{ Down = [bool](Test-RdaNetworkDown) })
    $Indexed = for ($Index = 0; $Index -lt $Items.Count; $Index++) { [pscustomobject]@{ Index = $Index; Item = $Items[$Index] } }
    $Pending = @{}
    $NextIndex = 0
    $Indexed | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        $Entry = $_
        $Name = $using:Command
        $RunMarks = $using:Marks
        $SharedNetwork = $using:Network
        $Global:RdaDirectRun = $RunMarks.DirectRun
        $Global:RdaStreamProcess = $RunMarks.StreamProcess
        $Global:RdaNetworkDown = [bool]$SharedNetwork.Down
        try
        {
            if (-not (Get-Command -Name $Name -CommandType Function -ErrorAction Ignore)) { . $using:FunctionsFile }
            $Splat = $using:Arguments
            $Value = & $Name -Item $Entry.Item @Splat
        }
        catch
        {
            $Value = [pscustomobject]@{ Failed = $true; Item = $Entry.Item; Message = $_.Exception.Message }
        }
        $Down = [bool](Get-Variable -Name 'RdaNetworkDown' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
        if ($Down) { $SharedNetwork.Down = $true }
        [pscustomobject]@{ Index = $Entry.Index; Value = $Value; NetworkDown = $Down }
    } | ForEach-Object {
        if ($_.NetworkDown) { $Global:RdaNetworkDown = $true }
        $Pending[$_.Index] = $_.Value
        while ($Pending.ContainsKey($NextIndex))
        {
            & $OnResult $Pending[$NextIndex]
            $Pending.Remove($NextIndex)
            $NextIndex++
        }
    }
}

# The role check for one subscription ($Item: an object with Id and Name).
# Every Azure call names the subscription in its path, so nothing here reads
# or changes the Azure context and several subscriptions can be checked at the
# same time. Returns the record described at Test-SubscriptionRoleAccessAll.
function Get-SubscriptionRoleAccess
{
    param(
        [Parameter(Mandatory = $true)]$Item,
        [string]$ResourceGroup,
        [switch]$IncludeUsage,
        [string]$CallerObjectId,
        [hashtable]$DefinitionCache = @{},
        [int]$MaxRetries = 3
    )
    $ForResourceGroup = -not [string]::IsNullOrEmpty($ResourceGroup)
    $Id = [string]$Item.Id
    $Name = if ([string]::IsNullOrWhiteSpace([string]$Item.Name)) { $Id } else { [string]$Item.Name }
    $Timer = [System.Diagnostics.Stopwatch]::StartNew()
    $SubPath = '/subscriptions/{0}' -f $Id
    $Assignments = Get-RoleAssignmentAccess -SubscriptionId $Id -ResourceGroup $ResourceGroup -CallerObjectId $CallerObjectId -DefinitionCache $DefinitionCache -MaxRetries $MaxRetries
    $TargetPath = if ($ForResourceGroup) { '{0}/resourceGroups/{1}' -f $SubPath, $ResourceGroup } else { $SubPath }
    $Permissions = Get-CallerPermissionsAccess -ScopePath $TargetPath -ResourceGroupTarget:$ForResourceGroup -MaxRetries $MaxRetries
    $Verdict = Resolve-RoleCheckVerdict -Assignments $Assignments.Resources -Permissions $Permissions.Resources

    $UsageVerdict = $null
    $UsageText = $null
    if ($IncludeUsage)
    {
        $UsagePermissions = if ($ForResourceGroup) { Get-CallerPermissionsAccess -ScopePath $SubPath -MaxRetries $MaxRetries } else { $Permissions }
        $UsageVerdict = Resolve-RoleCheckVerdict -Assignments $Assignments.Usage -Permissions $UsagePermissions.Usage
        $UsageText = Format-UsageRoleText -Verdict $UsageVerdict -Assignments $Assignments -Permissions $UsagePermissions
    }
    $Timer.Stop()

    $State = switch ($Verdict)
    {
        'Yes' { 'Readable' }
        'YesPermissionsOnly' { 'Readable' }
        'Disagree' { 'Disagree' }
        'Unknown' { 'Unknown' }
        default { 'NoAccess' }
    }
    return [pscustomobject]@{
        Id           = $Id
        Name         = $Name
        State        = $State
        Verdict      = $Verdict
        Reason       = (Format-RoleCheckReason -Verdict $Verdict -Assignments $Assignments -Permissions $Permissions -ResourceGroup $ResourceGroup)
        UsageVerdict = $UsageVerdict
        UsageText    = $UsageText
        Assignments  = $Assignments
        Permissions  = $Permissions
        Seconds      = [math]::Round($Timer.Elapsed.TotalSeconds, 1)
    }
}

# Runs the role check for every subscription in $Subscriptions (objects with Id
# and Name), at most $ThrottleLimit subscriptions at a time, and prints one
# line per subscription in the order given. With -ResourceGroup the resource
# verdict is for that resource group in each subscription. With -IncludeUsage
# (consumption requested) the usage verdict is added. The caller's object id
# is read once, and each role definition once (a shared cache), for the whole
# run. Returns one record per subscription, in the order given:
#   { Id; Name; State; Verdict; Reason; UsageVerdict; UsageText; Assignments;
#     Permissions; Seconds }
# State is 'Readable' (the run may read it), 'NoAccess', 'Disagree' or
# 'Unknown'; Resolve-AccessPreflight treats anything but 'Readable' as not
# readable. A subscription whose check failed unexpectedly is 'Unknown'.
function Test-SubscriptionRoleAccessAll
{
    param(
        [Parameter(Mandatory = $true)]$Subscriptions,
        [string]$ResourceGroup,
        [switch]$IncludeUsage,
        [int]$MaxRetries = 3,
        [int]$ThrottleLimit = 8
    )
    $CallerObjectId = Get-RoleCheckCallerObjectId -MaxRetries $MaxRetries
    $Subs = @($Subscriptions | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) })
    $Arguments = @{
        ResourceGroup   = $ResourceGroup
        IncludeUsage    = [bool]$IncludeUsage
        CallerObjectId  = $CallerObjectId
        DefinitionCache = [hashtable]::Synchronized(@{})
        MaxRetries      = $MaxRetries
    }
    $RoleRecords = [System.Collections.Generic.List[object]]::new()
    Invoke-SubscriptionCheckInOrder -Items $Subs -Command 'Get-SubscriptionRoleAccess' -Arguments $Arguments -ThrottleLimit $ThrottleLimit -OnResult {
        param($RoleRecord)
        # Only a check that threw carries Failed (Invoke-SubscriptionCheckInOrder);
        # read it so Set-StrictMode allows a result without it.
        if ($null -ne $RoleRecord.PSObject.Properties['Failed'] -and $RoleRecord.Failed)
        {
            $FailedId = [string]$RoleRecord.Item.Id
            $RoleRecord = [pscustomobject]@{
                Id           = $FailedId
                Name         = $(if ([string]::IsNullOrWhiteSpace([string]$RoleRecord.Item.Name)) { $FailedId } else { [string]$RoleRecord.Item.Name })
                State        = 'Unknown'
                Verdict      = 'Unknown'
                Reason       = ('role check inconclusive ({0})' -f $RoleRecord.Message)
                UsageVerdict = $(if ($IncludeUsage) { 'Unknown' } else { $null })
                UsageText    = $(if ($IncludeUsage) { Format-UsageRoleText -Verdict 'Unknown' } else { $null })
                Assignments  = $null
                Permissions  = $null
                Seconds      = 0
            }
        }
        $RoleRecords.Add($RoleRecord)
        $Tag = if ($RoleRecord.State -eq 'Readable') { 'Pass' } else { $RoleRecord.State }
        Write-Host ('  [{0}] {1} - {2} ({3:N1}s)' -f $Tag, $RoleRecord.Name, $RoleRecord.Reason, $RoleRecord.Seconds) -ForegroundColor $(if ($RoleRecord.State -eq 'Readable') { 'Green' } else { 'Red' })
        if ($IncludeUsage)
        {
            Write-Host ('      usage permission (Microsoft.Commerce/UsageAggregates/read): {0}' -f $RoleRecord.UsageText) -ForegroundColor DarkGray
        }
    }
    return $RoleRecords.ToArray()
}

# Decide, from the up-front role check records, which subscriptions the run
# skips and whether it may proceed. Pure (no Azure calls) so the policy is
# unit-testable. A subscription is not readable unless its State is
# 'Readable', so a record that is not understood is skipped too.
# -CompletedCount is the number of in-scope subscriptions that a -Resume run
# skips because the resume state records them as completed (they are not
# checked again; an earlier run wrote their reports). Returns:
#   Inaccessible    - the records the identity cannot (or may not) read; the
#                     run skips them
#   InaccessibleIds - their ids, to drop from scope
#   ReadableCount   - how many checked subscriptions are readable
#   CompletedCount  - -CompletedCount as passed
#   ShouldBlock     - $true when subscriptions were checked, none is readable
#                     and none was completed earlier: the caller must STOP
#                     with exit code 1. With completed subscriptions in scope
#                     the run skips the unreadable ones and finishes.
function Resolve-AccessPreflight
{
    param([object]$Probed, [int]$CompletedCount = 0)
    $Checked = @(@($Probed) | Where-Object { $_ })
    $Inaccessible = @($Checked | Where-Object { $_.State -ne 'Readable' })
    return [pscustomobject]@{
        Inaccessible    = $Inaccessible
        InaccessibleIds = @($Inaccessible | ForEach-Object { $_.Id })
        ReadableCount   = $Checked.Count - $Inaccessible.Count
        CompletedCount  = $CompletedCount
        ShouldBlock     = ($Inaccessible.Count -gt 0 -and $Inaccessible.Count -eq $Checked.Count -and $CompletedCount -le 0)
    }
}

# Print the fix for each reason the up-front role check found subscriptions
# not readable ($Inaccessible records, by State): a missing role (NoAccess,
# including NotFound for a resource group run, and any state not listed
# here), a check that could not finish (Unknown), or the two answers
# disagreeing (Disagree). Each fix ends in $ReRun. With one cause the fix
# follows $Lead on its line; with several, $Lead is a line of its own and each
# cause gets a line naming its subscriptions. Returns the causes found, in the
# order printed. Shared by Write-AccessPreflightReport and
# Write-PendingRetrySkippedSummary so the fixes read the same.
function Write-AccessRemedyLines
{
    param(
        [object[]]$Inaccessible,
        [Parameter(Mandatory = $true)][string]$Lead,
        [string]$ReRun = 're-run',
        [string]$Colour = 'Yellow',
        [switch]$ForResourceGroup
    )
    $NoAccessText = if ($ForResourceGroup) { 'Check the resource group name, or grant the identity Reader on the resource group or its subscription, then {0}.' -f $ReRun } else { 'Grant the identity Reader on these subscriptions, then {0}.' -f $ReRun }
    $Remedies = [ordered]@{
        NoAccess = $NoAccessText
        Unknown  = 'The role check could not finish (the reason above says why); {0}.' -f $ReRun
        Disagree = 'The role assignments and Azure disagree, which usually means roles changed in the last few minutes; wait 5 minutes, then {0}.' -f $ReRun
    }
    $ByCause = [ordered]@{}
    foreach ($NA in @($Inaccessible | Where-Object { $null -ne $_ }))
    {
        $Cause = if ($Remedies.Contains([string]$NA.State)) { [string]$NA.State } else { 'NoAccess' }
        if (-not $ByCause.Contains($Cause)) { $ByCause[$Cause] = @() }
        $ByCause[$Cause] += [string]$NA.Name
    }
    $Causes = @($Remedies.Keys | Where-Object { $ByCause.Contains($_) })
    if ($Causes.Count -eq 1)
    {
        Write-Host ('{0} {1}' -f $Lead, $Remedies[$Causes[0]]) -ForegroundColor $Colour
    }
    else
    {
        Write-Host $Lead -ForegroundColor $Colour
        foreach ($Cause in $Causes)
        {
            Write-Host ('    {0}: {1}' -f ($ByCause[$Cause] -join ', '), $Remedies[$Cause]) -ForegroundColor $Colour
        }
    }
    return $Causes
}

# Print the result of the up-front role check. Shared by Run-AllSubscriptions.ps1
# and direct runs of ResourceInventory.ps1 so the wording is the same in both.
# Lists every subscription that is not readable with its reason and the fix
# for each cause; then says they are skipped, or, when none is readable
# ($Decision.ShouldBlock), that the run stops. Prints only: the caller skips
# them or exits with code 1. -ResourceGroup words the lines for that resource
# group. -Resume words a stop of a -Resume run: the fix ends in running
# -Resume again, and a last line says a run without -Resume checks the same
# subscriptions (a -Resume run stops only when no subscription is recorded as
# completed) and, when every cause is a missing role, that it stops too.
function Write-AccessPreflightReport
{
    param(
        [Parameter(Mandatory = $true)]$Decision,
        [Parameter(Mandatory = $true)][int]$ScopeCount,
        [string]$ResourceGroup,
        [switch]$Resume,
        [switch]$ResumeFailedOnly
    )
    $ForResourceGroup = -not [string]::IsNullOrEmpty($ResourceGroup)
    $Inaccessible = @($Decision.Inaccessible)
    if ($Inaccessible.Count -eq 0)
    {
        if ($ForResourceGroup)
        {
            Write-Host ("  Access verified: resource group '{0}' is readable in {1} subscription(s)." -f $ResourceGroup, $ScopeCount) -ForegroundColor Green
        }
        else
        {
            Write-Host ("  Access verified: all {0} in-scope subscription(s) are readable." -f $ScopeCount) -ForegroundColor Green
        }
        return
    }

    if ($ForResourceGroup)
    {
        Write-Host ("  Resource group '{0}' is NOT readable by the signed-in identity in {1} subscription(s):" -f $ResourceGroup, $Inaccessible.Count) -ForegroundColor Red
    }
    else
    {
        Write-Host ("  {0} subscription(s) are NOT readable by the signed-in identity:" -f $Inaccessible.Count) -ForegroundColor Red
    }
    foreach ($NA in $Inaccessible)
    {
        $Label = if (-not [string]::IsNullOrEmpty([string]$NA.Reason)) { [string]$NA.Reason } else { 'not readable' }
        Write-Host ("    - {0} ({1}) - {2}" -f $NA.Name, $NA.Id, $Label) -ForegroundColor Red
    }

    # The fix depends on why each subscription failed (Write-AccessRemedyLines).
    $Stopping = [bool]$Decision.ShouldBlock
    $ReRun = if ($Resume -and $Stopping) { 'run -Resume again' } elseif ($ResumeFailedOnly -and -not $Stopping) { 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume' } else { 're-run' }
    if ($Stopping)
    {
        $Lead = '  No subscription is readable. Stopping before any work.'
        $Colour = 'Red'
    }
    elseif ($Decision.ReadableCount -eq 0 -and $Decision.CompletedCount -gt 0)
    {
        # -Resume with every subscription left to check unreadable: the
        # subscriptions an earlier run completed are skipped as done.
        $Lead = '  Skipping them and finishing the run: the other {0} subscription(s) were completed by an earlier run, so nothing is left to collect. To include them:' -f $Decision.CompletedCount
        $Colour = 'Yellow'
    }
    else
    {
        $Lead = '  Skipping them and continuing with the {0} readable subscription(s). To include them:' -f $Decision.ReadableCount
        $Colour = 'Yellow'
    }
    $Causes = @(Write-AccessRemedyLines -Inaccessible $Inaccessible -Lead $Lead -ReRun $ReRun -Colour $Colour -ForResourceGroup:$ForResourceGroup)
    if ($Resume -and $Stopping)
    {
        # With nothing recorded as completed a run without -Resume checks the
        # same subscriptions. Only a missing role is sure to stop it again: a
        # check that could not finish, or answers that disagree after a role
        # change, can pass on the next run.
        if ($Causes.Count -eq 1 -and $Causes[0] -eq 'NoAccess')
        {
            Write-Host '  A run without -Resume checks the same subscriptions, so it stops here too.' -ForegroundColor $Colour
        }
        else
        {
            Write-Host '  A run without -Resume checks the same subscriptions.' -ForegroundColor $Colour
        }
    }
}

# End-of-run list of the subscriptions the up-front role check skipped
# because the identity cannot read them, so a report without them is not
# taken for a complete one. Shared by Run-AllSubscriptions.ps1 and direct
# runs of ResourceInventory.ps1. Prints nothing when none was skipped.
# -FreshCommand: a run that continues this one is not safe (the wrapper's
# Get-ContinueUnsafe, with -Reason its reason), so the way named is that new run.
# Else -ReRun: the way on, which the wrapper picks so the end of a run names
# one command for a subscription (the one its other lines name for it).
function Write-SkippedSubscriptionSummary
{
    param($Decision, [string]$FreshCommand = '', [string]$Reason = '', [string]$ReRun = 're-run')
    $Skipped = @(if ($null -ne $Decision) { @($Decision.Inaccessible) | Where-Object { $null -ne $_ } })
    if ($Skipped.Count -eq 0) { return }
    Write-Host ''
    Write-Host ('Subscriptions skipped (not readable by the signed-in identity): {0} - they are not in this report:' -f $Skipped.Count) -ForegroundColor Yellow
    foreach ($Sub in $Skipped)
    {
        $Label = if (-not [string]::IsNullOrEmpty([string]$Sub.Reason)) { [string]$Sub.Reason } else { 'not readable' }
        Write-Host ('  - {0} ({1}) - {2}' -f $Sub.Name, $Sub.Id, $Label) -ForegroundColor Yellow
    }
    if ($FreshCommand) { Write-Host ('  To include them, fix the access as the start of the run says, then start a new run (not the run the start names): {0}. It collects every subscription: {1}.' -f $FreshCommand, $Reason) -ForegroundColor Yellow }
    else { Write-Host ('  To include them, fix the access as the start of the run says, then {0}.' -f $ReRun) -ForegroundColor Yellow }
}

# Under the end-of-run "Pending Retries" line: the subscriptions on the retry
# list that this run's role check skipped as not readable, each with its
# reason, and the fix for each cause (Write-AccessRemedyLines).
# -ResumeFailedOnly runs the same check before it retries, so it skips them
# until the cause is fixed. Prints nothing when none of them was skipped.
# -ReRun: the way on each fix ends in (a new run with -Fresh when a run that
# continues this one is not safe).
function Write-PendingRetrySkippedSummary
{
    param($FailedAttempts, $Decision, [string]$ReRun = 'run -ResumeFailedOnly')
    $RetryIds = @(@($FailedAttempts) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
    $Skipped = @(if ($null -ne $Decision) { @($Decision.Inaccessible) | Where-Object { $null -ne $_ -and $RetryIds -contains [string]$_.Id } })
    if ($Skipped.Count -eq 0) { return }
    Write-Host ('  {0} of them were skipped by this run''s role check:' -f $Skipped.Count) -ForegroundColor Yellow
    foreach ($Sub in $Skipped)
    {
        $Label = if (-not [string]::IsNullOrEmpty([string]$Sub.Reason)) { [string]$Sub.Reason } else { 'not readable' }
        Write-Host ('    - {0} ({1}) - {2}' -f $Sub.Name, $Sub.Id, $Label) -ForegroundColor Yellow
    }
    $null = Write-AccessRemedyLines -Inaccessible $Skipped -Lead '  To retry them:' -ReRun $ReRun -Colour Yellow
}

# After a consumption data check refusal, say per failing subscription what the
# role check found about the usage permission, with the fix when the roles do
# not include it. Prints nothing when the check passed or when no role check
# records are available.
function Write-UsageRoleReport
{
    param($ConsumptionResult, [object[]]$RoleCheck)
    $Records = @(@($RoleCheck) | Where-Object { $null -ne $_ -and -not [string]::IsNullOrEmpty([string]$_.UsageVerdict) })
    if ($null -eq $ConsumptionResult -or -not $ConsumptionResult.ShouldBlock -or $Records.Count -eq 0) { return }
    Write-Host 'Usage permission found by the role check:' -ForegroundColor Yellow
    foreach ($Fail in @($ConsumptionResult.Failed))
    {
        $Record = @($Records | Where-Object { [string]$_.Id -eq [string]$Fail.Id })[0]
        if ($null -eq $Record) { continue }
        $Advice = switch ($Record.UsageVerdict)
        {
            'Yes' { 'the roles include Microsoft.Commerce/UsageAggregates/read, so the missing values are not a role problem (see 2. above)' }
            'YesPermissionsOnly' { 'Azure reports Microsoft.Commerce/UsageAggregates/read for this identity, so the missing values are not a role problem (see 2. above)' }
            'No' { 'the roles on this subscription do not include Microsoft.Commerce/UsageAggregates/read: add Reader or Billing Reader at the subscription' }
            'NoNotVisible' { 'Azure does not report Microsoft.Commerce/UsageAggregates/read for this identity: add Reader or Billing Reader at the subscription' }
            default { 'the usage permission could not be confirmed ({0})' -f $Record.UsageText }
        }
        Write-Host ('  - {0}: {1}' -f $Record.Name, $Advice) -ForegroundColor Yellow
    }
}

# Pure: split the subscriptions that returned 0 resources by this run's role
# check. Those it found readable are genuinely empty; any it did not cover are
# undetermined.
function Split-EmptySubscriptionsByRoleCheck
{
    param([object[]]$EmptySubscriptions, [object[]]$RoleCheck)
    $ReadableIds = @(@($RoleCheck) | Where-Object { $null -ne $_ -and $_.State -eq 'Readable' } | ForEach-Object { [string]$_.Id })
    $All = @(@($EmptySubscriptions) | Where-Object { $null -ne $_ })
    return [pscustomobject]@{
        Empty        = @($All | Where-Object { $ReadableIds -contains [string]$_.Id })
        Undetermined = @($All | Where-Object { $ReadableIds -notcontains [string]$_.Id })
    }
}

# ---- Consumption data check -------------------------------------------------
# Consumption (usage) rows show whether a
# machine ran 4 hours or 400. A run without them is not useful, so when
# consumption is requested (no -SkipConsumption) both entry points refuse to
# start unless every in-scope subscription returns at least one usage row with
# a quantity above zero for the same window the billing phase collects.
#
# Get-UsageAggregates returns NO error and zero rows when the identity lacks
# Microsoft.Commerce/UsageAggregates/read, so "no error" and "some rows" are
# not proof of access; only a positive quantity is.

# The window the billing phase queries: midnight 31 days ago to midnight
# yesterday, by the date of $Now, which is the UTC clock by default so every
# host gets the same days for the same moment (usage days are UTC days). Both
# have Kind=Unspecified. Unspecified is what the phase's earlier '.DateTime'
# strings converted to, and it serialises without a
# UTC offset, which the Daily-granularity API accepts on any host time zone
# (a Kind=Local midnight carries the host offset and is rejected outside UTC).
# Returning DateTime values instead of culture-formatted strings keeps the
# conversion independent of the host culture.
function Get-ConsumptionWindow
{
    param([datetime]$Now = [datetime]::UtcNow)
    return [pscustomobject]@{
        Start = [datetime]::SpecifyKind($Now.AddDays(-31).Date, [System.DateTimeKind]::Unspecified)
        End   = [datetime]::SpecifyKind($Now.AddDays(-1).Date, [System.DateTimeKind]::Unspecified)
    }
}

function Format-ConsumptionWindow
{
    param([Parameter(Mandatory = $true)]$Window)
    $Invariant = [System.Globalization.CultureInfo]::InvariantCulture
    return ('{0} to {1}' -f $Window.Start.ToString('yyyy-MM-dd', $Invariant), $Window.End.ToString('yyyy-MM-dd', $Invariant))
}

# The window as the two 'yyyy-MM-dd' strings Run-AllSubscriptions.ps1 passes to
# each ResourceInventory.ps1 it runs (-ConsumptionWindowStart and
# -ConsumptionWindowEnd), so the check and every collection use one window
# even when a subscription is collected after midnight. Plain invariant
# strings survive a background job's serialisation and do not depend on the
# host culture.
function ConvertTo-ConsumptionWindowArgument
{
    param([Parameter(Mandatory = $true)]$Window)
    $Invariant = [System.Globalization.CultureInfo]::InvariantCulture
    return @{
        ConsumptionWindowStart = $Window.Start.ToString('yyyy-MM-dd', $Invariant)
        ConsumptionWindowEnd   = $Window.End.ToString('yyyy-MM-dd', $Invariant)
    }
}

# Pure: the window from those two strings, as Get-ConsumptionWindow returns it
# (midnights, Kind=Unspecified), or $null when either is missing, is not a
# 'yyyy-MM-dd' date, or the start is after the end.
function ConvertFrom-ConsumptionWindowArgument
{
    param([string]$Start, [string]$End)
    $Invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $Dates = @()
    foreach ($Text in @($Start, $End))
    {
        $Value = [datetime]::MinValue
        if ([string]::IsNullOrWhiteSpace($Text) -or -not [datetime]::TryParseExact($Text, 'yyyy-MM-dd', $Invariant, [System.Globalization.DateTimeStyles]::None, [ref]$Value)) { return $null }
        $Dates += [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Unspecified)
    }
    if ($Dates[0] -gt $Dates[1]) { return $null }
    return [pscustomobject]@{ Start = $Dates[0]; End = $Dates[1] }
}

# $Value as a [decimal] with the digits Azure sent, the same on every PowerShell version.
# A number with a fraction is read from JSON as a [double]. Up to .NET 10 the cast of a
# [double] to [decimal] kept 15 digits, so 342.012 stayed 342.012. From .NET 11
# (PowerShell 7.7) it keeps the exact binary value, 342.01200000000000045474735089
# (https://learn.microsoft.com/en-us/dotnet/core/compatibility/core-libraries/11/decimal-biginteger-floating-point-conversions).
# Such a value is rounded to 15 digits here, with the steps of .NET 8: multiplied to a whole
# number of 15 digits, rounded and divided. The format "G15" that page names gives another
# last digit for about 1 in 20 numbers with 16 or 17 digits.
# $Value can also be text, which PowerShell casts through a [double], or a [decimal] that a
# library made from a [double]. A whole number, and a [decimal] that did not come from a
# [double], are returned with every digit they have.
# shortcut: a number of 1E15 or more keeps more than 15 digits, and below 1E-12 the last
# digit can differ from .NET 8. Read the text of the JSON when such a number matters.
function ConvertTo-RdaDecimal
{
    param($Value)
    $Number = [decimal]$Value
    $Double = [double]$Number
    if ($Number -eq [decimal]::Truncate($Number) -or "$Number" -cne "$([decimal]$Double)") { return $Number }
    # 19728 / 65536 (16 bits) is log10(2); a [decimal] has at most 28 digits after the point.
    $Power = [math]::Min(28, [math]::Max(0, 14 - ((([math]::ILogB($Double) + 1) * 19728) -shr 16)))
    $Scaled = $Double * [double]"1E$Power"
    if ([math]::Abs($Scaled) -lt 1E14 -and $Power -lt 28) { $Scaled *= 10; $Power++ }
    # The power is written as digits: PowerShell reads "1E24" through a [double].
    return [decimal][math]::Round($Scaled) / [decimal]('1' + '0' * $Power)
}

# Pure: $true when at least one row carries a Quantity that is a number > 0.
# Strings are parsed with the invariant culture; anything non-numeric is ignored.
function Test-ConsumptionRowsHavePositiveQuantity
{
    param([object[]]$Rows)
    $NumericTypes = @([decimal], [double], [single], [int16], [int32], [int64], [uint16], [uint32], [uint64], [byte], [sbyte])
    foreach ($Row in @($Rows))
    {
        if ($null -eq $Row) { continue }
        $Quantity = $Row.Quantity
        if ($null -eq $Quantity) { continue }
        $Value = [double]0
        if ($Quantity -is [string])
        {
            if (-not [double]::TryParse($Quantity, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$Value)) { continue }
        }
        elseif ($NumericTypes -contains $Quantity.GetType())
        {
            $Value = [double]$Quantity
        }
        else
        {
            continue
        }
        if ($Value -gt 0) { return $true }
    }
    return $false
}

# An HttpRequestException that carries an HTTP status on every PowerShell the
# scripts accept (#Requires -Version 7.2). The constructor that takes a status
# exists on .NET 5 and later only
# (https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httprequestexception.-ctor),
# and so does the StatusCode property
# (https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httprequestexception.statuscode);
# PowerShell 7.0 runs on .NET Core 3.1
# (https://learn.microsoft.com/en-us/powershell/scripting/install/powershell-support-lifecycle).
# There the message-only constructor is used, and the status is added as a
# StatusCode note property of the same type (HttpStatusCode), so a reader of
# StatusCode (PSObject.Properties['StatusCode']) finds it as on later versions.
# Either way the status also goes into Data['RdaHttpStatus'], which
# Get-ConsumptionErrorStatusCode reads.
function New-ConsumptionHttpException
{
    param([string]$Message, [int]$Status)
    $WithStatus = [System.Net.Http.HttpRequestException].GetConstructor([type[]]@([string], [System.Exception], [System.Nullable[System.Net.HttpStatusCode]]))
    $Failure = if ($null -ne $WithStatus) { $WithStatus.Invoke(@($Message, $null, [System.Enum]::ToObject([System.Net.HttpStatusCode], $Status))) } else { [System.Net.Http.HttpRequestException]::new($Message) }
    if ($null -eq $WithStatus) { $Failure | Add-Member -NotePropertyName StatusCode -NotePropertyValue ([System.Enum]::ToObject([System.Net.HttpStatusCode], $Status)) }
    $Failure.Data['RdaHttpStatus'] = $Status
    return $Failure
}

# Pure: the HTTP status carried by an exception or any inner exception
# (Hyak/Rest exceptions expose .Response.StatusCode, HttpRequestException
# exposes .StatusCode on .NET 5 and later, and New-ConsumptionHttpException
# also puts it in Data['RdaHttpStatus']). Returns an [int] or $null when none is
# present.
function Global:Get-ConsumptionErrorStatusCode
{
    param([object]$Exception)
    $Current = $Exception
    $Depth = 0
    while ($null -ne $Current -and $Depth -lt 6)
    {
        # Only some exceptions carry Response or StatusCode; read them only when
        # present, so Set-StrictMode allows an exception without them.
        $Props = $Current.PSObject.Properties
        $Response = if ($null -ne $Props['Response']) { $Current.Response } else { $null }
        $Candidates = @(
            $(if ($null -ne $Response -and $null -ne $Response.PSObject.Properties['StatusCode']) { $Response.StatusCode })
            $(if ($null -ne $Props['StatusCode']) { $Current.StatusCode })
            $(if ($Current -is [System.Exception] -and $null -ne $Current.Data -and $Current.Data.Contains('RdaHttpStatus')) { $Current.Data['RdaHttpStatus'] })
        )
        foreach ($Candidate in $Candidates)
        {
            if ($null -eq $Candidate) { continue }
            try
            {
                if ($Candidate -is [string]) { return [int][System.Net.HttpStatusCode]$Candidate }
                return [int]$Candidate
            }
            catch
            {
                Write-Verbose ('Unrecognised status code value: {0}' -f $Candidate)
            }
        }
        $Current = if ($null -ne $Props['InnerException']) { $Current.InnerException } else { $null }
        $Depth++
    }
    return $null
}

# Best-effort extraction of a SERVER-DIRECTED retry delay (seconds) from a failed Azure cmdlet's error (consumption-retry-after header, else the standard Retry-After) so a throttled caller waits exactly as long as the service asks.
# Handles both RFC 7231 forms (delta-seconds and HTTP-date, parsed invariant/AssumeUniversal); returns >= 0, else 0 so the caller uses its own backoff. NEVER throws - a diagnostics aid must not break the retry loop.
function Global:Get-RdaRetryAfterSeconds
{
    param(
        [Parameter(Mandatory = $true)]$ErrorRecord
    )

    # Priority order: the consumption/billing-specific header first (that is what
    # the Cost Management throttle emits), then the standard HTTP Retry-After.
    $HeaderNames = @('x-ms-ratelimit-microsoft.consumption-retry-after', 'Retry-After')

    try
    {
        # PowerShell may surface the CloudException directly as .Exception or nested
        # under one or more .InnerException levels; walk the chain (bounded).
        $Ex = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
        $Depth = 0
        while ($null -ne $Ex -and $Depth -lt 5)
        {
            $Headers = $null
            $ResponseProp = $Ex.PSObject.Properties['Response']
            if ($ResponseProp -and $null -ne $ResponseProp.Value)
            {
                $HeadersProp = $ResponseProp.Value.PSObject.Properties['Headers']
                if ($HeadersProp) { $Headers = $HeadersProp.Value }
            }

            if ($null -ne $Headers -and $Headers.Keys)
            {
                foreach ($Name in $HeaderNames)
                {
                    # Case-insensitive lookup: HTTP header names are
                    # case-insensitive, but the underlying dictionary is ordinal.
                    $Raw = $null
                    foreach ($Key in $Headers.Keys)
                    {
                        if ($Key -and $Key.Equals($Name, [System.StringComparison]::OrdinalIgnoreCase))
                        {
                            $Raw = @($Headers[$Key])[0]
                            break
                        }
                    }
                    if ([string]::IsNullOrWhiteSpace($Raw)) { continue }

                    $Raw = ([string]$Raw).Trim()

                    # delta-seconds form (what the consumption header uses).
                    $Seconds = 0
                    if ([int]::TryParse($Raw, [ref]$Seconds))
                    {
                        if ($Seconds -lt 0) { $Seconds = 0 }
                        return $Seconds
                    }

                    # HTTP-date form: wait until that instant. Parse with the
                    # invariant culture and AssumeUniversal - RFC 7231 HTTP-dates are
                    # English/GMT, so a non-English-culture host must not fail to parse
                    # them (which would silently degrade to blind backoff).
                    $When = [datetimeoffset]::MinValue
                    if ([datetimeoffset]::TryParse($Raw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$When))
                    {
                        $Delta = [int][math]::Ceiling(($When - [datetimeoffset]::UtcNow).TotalSeconds)
                        if ($Delta -lt 0) { $Delta = 0 }
                        return $Delta
                    }
                }
            }

            $Ex = $Ex.InnerException
            $Depth++
        }
    }
    catch
    {
        # Best-effort only - fall through to 0 so the caller uses its own backoff.
    }

    return 0
}

# Pure: 'Permanent' for the failures a retry cannot change: 400 (malformed
# request), 401/403 (no permission) and 404 (not found). Otherwise the
# messages decide, of the exception and of each one in its chain (inner
# exceptions and an ErrorRecord's exception, at most 10, as
# Test-MetricBadRequest in Extension/Metrics.ps1 reads them), since a wrapper
# exception often carries the cause in an inner one: it is permanent when one
# names a status above (by name or number), says access was denied or that
# something could not be found, or says the sign-in cannot be used (the same
# as a 401: a retry signs in no better). A sign-in error code alone (AADSTS...)
# does not count: some of those are transient. Everything else is 'Transient'
# (worth a bounded retry): throttling, timeouts, server errors, a transfer cut
# off part-way, and any error not recognised here.
# A failed token cache check is 'Transient', although Az reports it as a
# sign-in to set up ('run Connect-AzAccount'); a status, permission or
# not-found text elsewhere in the chain still makes it 'Permanent'. On every
# token request the token cache library (MSAL, in Az.Accounts) writes a test
# file next to the cache, reads it back and deletes it, so two token requests
# at the same moment, in this process or in another one that uses the same
# token cache, can delete each other's test file ('Persistence check failed.
# Data was written but it could not be read'). A retry usually passes; if every
# attempt fails (a token cache that cannot be used at all, for example D-Bus
# not running over SSH, as the error text names), the call gives up after the
# same 3 retries.
# The refusal of a proxy that asks for a sign-in (HTTP 407) is 'Transient' too,
# and its text is not read: it names the proxy's address, and a host, a user or a
# port in it can read as one of the words.
function Get-ConsumptionErrorKind
{
    param([object]$Exception)
    $Status = Get-ConsumptionErrorStatusCode -Exception $Exception
    if ($null -ne $Status -and ($Status -eq 400 -or $Status -eq 401 -or $Status -eq 403 -or $Status -eq 404)) { return 'Permanent' }
    if (Test-RdaProxySignIn -Exception $Exception) { return 'Transient' }
    $Chain = [System.Collections.Generic.List[object]]::new()
    $Pending = [System.Collections.Generic.Queue[object]]::new()
    $Pending.Enqueue($Exception)
    while ($Pending.Count -gt 0 -and $Chain.Count -lt 10)
    {
        $Ex = $Pending.Dequeue()
        if ($null -eq $Ex) { continue }
        $Chain.Add($Ex)
        if ($null -ne $Ex.PSObject.Properties['InnerException']) { $Pending.Enqueue($Ex.InnerException) }
        if ($null -ne $Ex.PSObject.Properties['ErrorRecord'] -and $null -ne $Ex.ErrorRecord -and -not [object]::ReferenceEquals($Ex.ErrorRecord.Exception, $Ex))
        {
            $Pending.Enqueue($Ex.ErrorRecord.Exception)
        }
    }
    foreach ($Ex in $Chain)
    {
        if ([string]$Ex.Message -match '(?i)\b(bad ?request|unauthorized|forbidden|not ?found|40[0134]|access ?(is )?denied|authorizationfailed)\b|does not have authorization|could not be found')
        {
            return 'Permanent'
        }
    }
    foreach ($Ex in $Chain)
    {
        if ($Ex.GetType().Name -eq 'MsalCachePersistenceException' -or [string]$Ex.Message -match '(?i)persistence check failed') { return 'Transient' }
    }
    foreach ($Ex in $Chain)
    {
        # CultureInvariant: under a Turkish setting -match takes i and I for two letters.
        if ([regex]::IsMatch([string]$Ex.Message, 'connect-azaccount|invalidauthenticationtoken|expiredauthenticationtoken|token (has |is )?expired|interaction (is )?required', 'IgnoreCase, CultureInvariant'))
        {
            return 'Permanent'
        }
    }
    return 'Transient'
}

# Runs $Operation (a scriptblock taking one argument) and retries it with
# exponential backoff (2, 4, 8 s) unless the failure is one a retry cannot
# change (Get-ConsumptionErrorKind: 400, 401, 403, 404, access denied, not
# found, a sign-in that cannot be used; a failed token cache check is
# retried). Returns
# { Value; Error; Attempts }; Error is the last exception, or $null on success.
function Invoke-ConsumptionCallWithRetry
{
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Operation,
        $Argument,
        [int]$MaxRetries = 3
    )
    $Attempt = 0
    $NetworkWaits = 0
    $TimeoutWaits = 0
    # Once the network wait has given up (Test-RdaNetworkDown), nothing is sent:
    # each call would wait out its own time limit on the same lost network.
    if (Test-RdaNetworkDown) { return [pscustomobject]@{ Value = $null; Error = [System.InvalidOperationException]::new('Not sent: Azure could not be reached for the whole network wait earlier in this run.'); Attempts = 0 } }
    while ($true)
    {
        $Attempt++
        try
        {
            $Value = & $Operation $Argument
            return [pscustomobject]@{ Value = $Value; Error = $null; Attempts = $Attempt }
        }
        catch
        {
            $LastError = $_.Exception
            # A network failure (DNS, a dropped connection) waits for Azure
            # (Wait-RdaNetworkRecovery) and makes the same call again without
            # using an attempt, at most 5 times; once the wait has given up, it
            # fails at once. A call that only ran out of its time limit
            # (Test-RdaBoundedTimeout) waits so once: a slow answer does not prove
            # the network was down, and later ones use the call's own retries.
            if ((Test-RdaNetworkFailure -Exception $LastError))
            {
                $OwnTimeout = Test-RdaBoundedTimeout -Exception $LastError
                if ($NetworkWaits -lt 5 -and -not ($OwnTimeout -and $TimeoutWaits -ge 1) -and (Wait-RdaNetworkRecovery -Activity 'an Azure call before collection' -Exception $LastError))
                {
                    $NetworkWaits++
                    if ($OwnTimeout) { $TimeoutWaits++ }
                    $Attempt--
                    continue
                }
                if (Test-RdaNetworkDown) { return [pscustomobject]@{ Value = $null; Error = $LastError; Attempts = $Attempt } }
            }
            if ($Attempt -gt $MaxRetries -or (Get-ConsumptionErrorKind -Exception $LastError) -ne 'Transient')
            {
                return [pscustomobject]@{ Value = $null; Error = $LastError; Attempts = $Attempt }
            }
            Start-Sleep -Seconds ([int][math]::Pow(2, $Attempt))
        }
    }
}

# Resource counts per subscription from Resource Graph, used to exempt
# subscriptions that hold no resources (no usage to read). With
# -ResourceGroup only that resource group's resources are counted, matched the
# way the inventory's own query matches it (lower-cased name, '=='). Resource
# Graph returns no row for a subscription with zero resources, so every id in
# a batch that answered successfully gets a count (0 when absent). Ids in a
# batch that failed after retries are left out, so the caller checks their
# consumption instead of exempting them; so is every id when -ResourceGroup is
# not a valid resource group name.
function Get-SubscriptionResourceCounts
{
    param(
        [Parameter(Mandatory = $true)][string[]]$SubscriptionIds,
        [string]$ResourceGroup,
        [int]$BatchSize = 1000
    )
    $Counts = @{}
    $Query = 'resources | summarize ResourceCount = count() by subscriptionId'
    if (-not [string]::IsNullOrEmpty($ResourceGroup))
    {
        # Same pattern ResourceInventory.ps1 validates -ResourceGroup with; it
        # also keeps the name safe inside the query's quotes.
        if ($ResourceGroup -notmatch '^[\p{L}\p{Nd}_.()-]{1,90}(?<!\.)\z')
        {
            Write-Verbose 'Resource count query skipped: the resource group name is not valid.'
            return $Counts
        }
        $Query = "resources | where resourceGroup == '{0}' | summarize ResourceCount = count() by subscriptionId" -f $ResourceGroup.ToLowerInvariant()
    }
    $Ids = @($SubscriptionIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    for ($Offset = 0; $Offset -lt $Ids.Count; $Offset += $BatchSize)
    {
        $Batch = @($Ids[$Offset..([math]::Min($Offset + $BatchSize, $Ids.Count) - 1)])
        $Payload = @{
            subscriptions = $Batch
            query         = $Query
            options       = @{ resultFormat = 'objectArray'; '$top' = 1000 }
        } | ConvertTo-Json -Depth 4 -Compress -EscapeHandling EscapeNonAscii
        $Call = Invoke-ConsumptionCallWithRetry -Argument $Payload -Operation {
            param($Body)
            $Response = Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'POST'; Path = '/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01'; Payload = $Body } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph)
            $Status = [int]$Response.StatusCode
            if ($Status -lt 200 -or $Status -ge 300)
            {
                throw (New-ConsumptionHttpException -Message ('Resource Graph returned HTTP {0}' -f $Status) -Status $Status)
            }
            $Response.Content | ConvertFrom-Json
        }
        if ($null -ne $Call.Error)
        {
            Write-Verbose ('Resource count query failed for {0} subscription(s): {1}' -f $Batch.Count, $Call.Error.Message)
            continue
        }
        foreach ($Id in $Batch) { $Counts[$Id] = 0 }
        foreach ($Row in @($Call.Value.data))
        {
            if ($null -eq $Row -or [string]::IsNullOrEmpty([string]$Row.subscriptionId)) { continue }
            $Counts[[string]$Row.subscriptionId] = [int]$Row.ResourceCount
        }
    }
    return $Counts
}

# Pure: does a usage row's resource URI belong to resource group
# $ResourceGroup? The URI must start with
# '/subscriptions/<id>/resourceGroups/<name>' and <name> must equal
# $ResourceGroup, compared without case and by the characters (-ieq takes some
# different letters for the same). A resource or provider name equal to
# the resource group's name elsewhere in the URI does not count. The
# consumption phase (GetResorceConsumption in ResourceInventory.ps1) keeps a
# row for a -ResourceGroup run by this same test, and the consumption data
# check counts a row by it, so the check and the sheet agree.
function Test-ConsumptionResourceUriInResourceGroup
{
    param([string]$ResourceUri, [string]$ResourceGroup)
    if ([string]::IsNullOrEmpty($ResourceUri) -or [string]::IsNullOrEmpty($ResourceGroup)) { return $false }
    if ($ResourceUri -match '^/subscriptions/[^/]+/resourceGroups/([^/]+)(/|$)') { return [string]::Equals($Matches[1], $ResourceGroup, [System.StringComparison]::OrdinalIgnoreCase) }
    return $false
}

# Pure: the resource URI ('Microsoft.Resources'.resourceUri) in a usage row's
# InstanceData JSON, or $null when the InstanceData is missing, is not valid
# JSON or has no URI.
function Get-ConsumptionRowResourceUri
{
    param($InstanceData)
    if ([string]::IsNullOrWhiteSpace([string]$InstanceData)) { return $null }
    try { $Info = [string]$InstanceData | ConvertFrom-Json -ErrorAction Stop }
    catch { return $null }
    # Read each level only when it is there: under Set-StrictMode a missing property stops the caller.
    if ($null -eq $Info -or $null -eq $Info.PSObject.Properties['Microsoft.Resources']) { return $null }
    $Resources = $Info.'Microsoft.Resources'
    if ($null -eq $Resources -or $null -eq $Resources.PSObject.Properties['resourceUri']) { return $null }
    $Uri = $Resources.resourceUri
    if ($Uri -isnot [string]) { return $null }
    return $Uri
}

# One page of one subscription's usage from the API that Get-UsageAggregates
# wraps (GET /subscriptions/<id>/providers/Microsoft.Commerce/UsageAggregates,
# api-version 2015-06-01-preview), with the cmdlet's parameters. The
# subscription is named in the request path, so no Azure context is switched
# and several subscriptions can be read at the same time: the cmdlet reads the
# subscription of the current context, and Az has no supported way to make a
# context for another subscription without selecting it for the whole
# process. The window's midnights (Kind=Unspecified) are sent as UTC midnights,
# which is how the API reads the cmdlet's. Returns the page shaped like the
# cmdlet's answer: { UsageAggregations (each with Properties);
# ContinuationToken }, the token read from the answer's nextLink. Throws on an
# answer outside 2xx (an HttpRequestException carrying the HTTP status, so the
# retry policy and the Denied verdict treat it as they treat the cmdlet's
# errors), on an answer that is not JSON, and on a nextLink that has no
# continuationToken.
function Get-UsageAggregatesPage
{
    param(
        [Parameter(Mandatory = $true)][string]$SubscriptionId,
        [Parameter(Mandatory = $true)][datetime]$ReportedStartTime,
        [Parameter(Mandatory = $true)][datetime]$ReportedEndTime,
        [string]$AggregationGranularity = 'Daily',
        [switch]$ShowDetails,
        [string]$ContinuationToken
    )
    $Invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $Start = [uri]::EscapeDataString($ReportedStartTime.ToString("yyyy-MM-dd'T'HH:mm:ss", $Invariant) + 'Z')
    $End = [uri]::EscapeDataString($ReportedEndTime.ToString("yyyy-MM-dd'T'HH:mm:ss", $Invariant) + 'Z')
    $Path = '/subscriptions/{0}/providers/Microsoft.Commerce/UsageAggregates?api-version=2015-06-01-preview&reportedStartTime={1}&reportedEndTime={2}&aggregationGranularity={3}&showDetails={4}' -f $SubscriptionId, $Start, $End, $AggregationGranularity, $(if ($ShowDetails) { 'true' } else { 'false' })
    if (-not [string]::IsNullOrEmpty($ContinuationToken)) { $Path += '&continuationToken=' + [uri]::EscapeDataString($ContinuationToken) }

    $Response = Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'GET'; Path = $Path } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph)
    $Status = [int]$Response.StatusCode
    if ($Status -lt 200 -or $Status -ge 300)
    {
        $Reason = 'the usage API answered HTTP {0}' -f $Status
        try
        {
            $AzureError = ([string]$Response.Content | ConvertFrom-Json -ErrorAction Stop).error
            if ($null -ne $AzureError -and -not [string]::IsNullOrEmpty([string]$AzureError.message)) { $Reason = '{0}: {1}' -f $AzureError.code, $AzureError.message }
        }
        catch
        {
            Write-Verbose 'The usage API error answer was not JSON.'
        }
        throw (New-ConsumptionHttpException -Message $Reason -Status $Status)
    }
    $Body = [string]$Response.Content | ConvertFrom-Json -ErrorAction Stop

    # The next page is asked for with the token alone, as the cmdlet does, so
    # the request never goes to a host named in the answer.
    $Token = $null
    # A last page has no nextLink (and an empty one may have no value); read
    # both so Set-StrictMode allows that.
    $NextLink = if ($null -ne $Body -and $null -ne $Body.PSObject.Properties['nextLink']) { [string]$Body.nextLink } else { '' }
    if (-not [string]::IsNullOrEmpty($NextLink))
    {
        $NextUri = $null
        if ([uri]::TryCreate($NextLink, [System.UriKind]::Absolute, [ref]$NextUri)) { $Token = [System.Web.HttpUtility]::ParseQueryString($NextUri.Query)['continuationToken'] }
        if ([string]::IsNullOrEmpty($Token)) { throw 'The usage answer''s nextLink has no continuationToken, so the next page cannot be read.' }
    }
    return [pscustomobject]@{
        UsageAggregations = @(@(if ($null -ne $Body -and $null -ne $Body.PSObject.Properties['value']) { $Body.value }) | Where-Object { $null -ne $_ } | ForEach-Object { [pscustomobject]@{ Properties = $_.properties } })
        ContinuationToken = $Token
    }
}

# Queries one subscription's usage with the billing phase's window and options
# (Get-UsageAggregatesPage: the API the billing phase's cmdlet wraps),
# following ContinuationToken until a row with a positive quantity is found,
# the pages run out, or $MaxPages pages have been read (PageCapReached: more
# pages were offered but not read). With -ResourceGroup only rows whose
# resource URI belongs to that resource group count
# (Test-ConsumptionResourceUriInResourceGroup), as in the consumption phase;
# RowsSeen counts only those. The Azure context is neither read nor changed.
# Returns { PositiveFound; RowsSeen; PagesRead; PageCapReached; Attempts; Error }.
function Invoke-ConsumptionValueProbe
{
    param(
        [Parameter(Mandatory = $true)][string]$SubscriptionId,
        [Parameter(Mandatory = $true)]$Window,
        [string]$ResourceGroup,
        [int]$MaxRetries = 3,
        [int]$MaxPages = 50
    )
    $Probe = [pscustomobject]@{ PositiveFound = $false; RowsSeen = 0; PagesRead = 0; PageCapReached = $false; Attempts = 0; Error = $null }

    $Token = $null
    do
    {
        $Params = @{
            SubscriptionId         = $SubscriptionId
            ReportedStartTime      = $Window.Start
            ReportedEndTime        = $Window.End
            AggregationGranularity = 'Daily'
            ShowDetails            = $true
        }
        if (-not [string]::IsNullOrEmpty($Token)) { $Params.ContinuationToken = $Token }

        $Page = Invoke-ConsumptionCallWithRetry -MaxRetries $MaxRetries -Argument $Params -Operation {
            param($QueryParams)
            Get-UsageAggregatesPage @QueryParams -ErrorAction Stop
        }
        $Probe.Attempts += $Page.Attempts
        if ($null -ne $Page.Error)
        {
            $Probe.Error = $Page.Error
            return $Probe
        }

        $Probe.PagesRead++
        $Rows = @(@($Page.Value.UsageAggregations) | Where-Object { $null -ne $_ } | ForEach-Object { $_.Properties } | Where-Object { $null -ne $_ })
        if (-not [string]::IsNullOrEmpty($ResourceGroup))
        {
            $Rows = @($Rows | Where-Object { Test-ConsumptionResourceUriInResourceGroup -ResourceUri (Get-ConsumptionRowResourceUri -InstanceData $_.InstanceData) -ResourceGroup $ResourceGroup })
        }
        $Probe.RowsSeen += $Rows.Count
        if (Test-ConsumptionRowsHavePositiveQuantity -Rows $Rows)
        {
            $Probe.PositiveFound = $true
            return $Probe
        }
        $Token = [string]$Page.Value.ContinuationToken
        if (-not [string]::IsNullOrEmpty($Token) -and $Probe.PagesRead -ge $MaxPages)
        {
            $Probe.PageCapReached = $true
            return $Probe
        }
    } while (-not [string]::IsNullOrEmpty($Token))

    return $Probe
}

# Pure verdict for one subscription. Passed is $true for 'Pass' (a positive
# quantity came back), 'Exempt' (Resource Graph reports zero resources, so it
# was not queried) and 'NoUsage' (below). Every other outcome refuses the run:
#   'NoRows'             - the query succeeded but returned no rows
#   'NoPositiveQuantity' - rows came back but none had a quantity above zero,
#                          or the page cap was reached before one did
#   'Denied'             - the query was refused for lack of permission
#   'Error'              - any other failure that persisted after retries
# 'NoUsage' replaces NoRows and NoPositiveQuantity when $UsageRole (this
# subscription's record from Test-SubscriptionRoleAccessAll) has UsageVerdict
# 'Yes': its role assignments AND Azure's caller permissions both grant
# Microsoft.Commerce/UsageAggregates/read at the subscription or above. The
# empty answer then reflects no billed usage in the window (a new
# subscription, only free resources, paused resources) rather than a missing
# permission. Any other usage verdict, or no record, keeps the refusal.
# With -ResourceGroup the counts and rows are that resource group's, and the
# text says so.
function Get-ConsumptionCheckVerdict
{
    param(
        $Probe,
        $ResourceCount,
        $UsageRole,
        [string]$ResourceGroup
    )
    $ForRg = if ([string]::IsNullOrEmpty($ResourceGroup)) { '' } else { " for resource group '{0}'" -f $ResourceGroup }
    $InRg = if ([string]::IsNullOrEmpty($ResourceGroup)) { '' } else { " in resource group '{0}'" -f $ResourceGroup }
    if ($null -ne $ResourceCount -and [int]$ResourceCount -eq 0)
    {
        return [pscustomobject]@{ Outcome = 'Exempt'; Passed = $true; Detail = ('no resources{0} in Resource Graph; not checked (no usage to read)' -f $InRg) }
    }
    if ($null -eq $Probe)
    {
        return [pscustomobject]@{ Outcome = 'Error'; Passed = $false; Detail = 'consumption was not queried' }
    }
    if ($Probe.PositiveFound)
    {
        return [pscustomobject]@{ Outcome = 'Pass'; Passed = $true; Detail = ('usage values found{0} ({1} row(s) read over {2} page(s): the check stops at its first page with usage; the consumption phase reads every page)' -f $ForRg, $Probe.RowsSeen, $Probe.PagesRead) }
    }
    if ($null -ne $Probe.Error)
    {
        $Status = Get-ConsumptionErrorStatusCode -Exception $Probe.Error
        $Message = [string]$Probe.Error.Message
        # The text of a proxy that asks for a sign-in names the proxy's address, which can hold one of the words.
        $IsDenied = ($Status -eq 401 -or $Status -eq 403 -or (-not (Test-RdaProxySignIn -Exception $Probe.Error) -and $Message -match '(?i)authoriz|forbidden|\b403\b|does not have|not authorized|insufficient privileg|access is denied'))
        $Outcome = if ($IsDenied) { 'Denied' } else { 'Error' }
        $StatusText = if ($null -ne $Status) { ('HTTP {0}, ' -f $Status) } else { '' }
        return [pscustomobject]@{ Outcome = $Outcome; Passed = $false; Detail = ('query failed ({0}{1} attempt(s)): {2}' -f $StatusText, $Probe.Attempts, $Message) }
    }
    $Empty = if ($Probe.PageCapReached)
    {
        [pscustomobject]@{ Outcome = 'NoPositiveQuantity'; Passed = $false; Detail = ('{0} usage row(s){1} came back, none with a quantity above zero; only the first {2} page(s) were read' -f $Probe.RowsSeen, $ForRg, $Probe.PagesRead) }
    }
    elseif ([int]$Probe.RowsSeen -eq 0)
    {
        [pscustomobject]@{ Outcome = 'NoRows'; Passed = $false; Detail = ('the query succeeded but returned no usage rows{0}' -f $ForRg) }
    }
    else
    {
        [pscustomobject]@{ Outcome = 'NoPositiveQuantity'; Passed = $false; Detail = ('{0} usage row(s){1} came back, none with a quantity above zero' -f $Probe.RowsSeen, $ForRg) }
    }
    if ($null -ne $UsageRole -and [string]$UsageRole.UsageVerdict -eq 'Yes')
    {
        $GrantedBy = @(@($UsageRole.Assignments.UsageGrantedBy) | Where-Object { -not [string]::IsNullOrEmpty([string]$_) })
        $GrantedText = if ($GrantedBy.Count -gt 0) { $GrantedBy -join '; ' } else { 'role not named' }
        return [pscustomobject]@{ Outcome = 'NoUsage'; Passed = $true; Detail = ('{0}; the usage permission is confirmed by the role assignments and by Azure ({1})' -f $Empty.Detail, $GrantedText) }
    }
    return $Empty
}

# Pure: combine per-subscription results into the run decision.
function Resolve-ConsumptionDataCheck
{
    param(
        [object[]]$Results,
        $Window,
        [string]$ResourceGroup
    )
    $All = @(@($Results) | Where-Object { $null -ne $_ })
    $Failed = @($All | Where-Object { -not $_.Passed })
    return [pscustomobject]@{
        Window        = $Window
        ResourceGroup = $ResourceGroup
        Results       = $All
        Failed        = $Failed
        Exempt        = @($All | Where-Object { $_.Outcome -eq 'Exempt' })
        NoUsage       = @($All | Where-Object { $_.Outcome -eq 'NoUsage' })
        ShouldBlock   = ($Failed.Count -gt 0)
    }
}

# Pure: ' for resource group '<name>'' for a resource group check, else ''.
function Format-ConsumptionCheckTarget
{
    param([string]$ResourceGroup)
    if ([string]::IsNullOrEmpty($ResourceGroup)) { return '' }
    return (" for resource group '{0}'" -f $ResourceGroup)
}

# The consumption data check for one subscription. $Item carries Id, Name,
# ResourceCount (from Resource Graph, $null when unknown) and UsageRole (this
# subscription's role check record, or $null). A subscription with zero
# resources is not queried. Returns the per-subscription result described at
# Invoke-ConsumptionDataCheck. The Azure context is neither read nor changed,
# so several subscriptions can be checked at the same time.
function Get-SubscriptionConsumptionCheck
{
    param(
        [Parameter(Mandatory = $true)]$Item,
        [Parameter(Mandatory = $true)]$Window,
        [string]$ResourceGroup,
        [int]$MaxRetries = 3
    )
    $Timer = [System.Diagnostics.Stopwatch]::StartNew()
    $Probe = $null
    if ($null -eq $Item.ResourceCount -or [int]$Item.ResourceCount -gt 0)
    {
        $Probe = Invoke-ConsumptionValueProbe -SubscriptionId ([string]$Item.Id) -Window $Window -ResourceGroup $ResourceGroup -MaxRetries $MaxRetries
    }
    $Timer.Stop()
    $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe -ResourceCount $Item.ResourceCount -UsageRole $Item.UsageRole -ResourceGroup $ResourceGroup
    return [pscustomobject]@{
        Id             = [string]$Item.Id
        Name           = [string]$Item.Name
        ResourceCount  = $Item.ResourceCount
        Outcome        = $Verdict.Outcome
        Passed         = $Verdict.Passed
        Detail         = $Verdict.Detail
        PageCapReached = ($null -ne $Probe -and [bool]$Probe.PageCapReached)
        PagesRead      = $(if ($null -ne $Probe) { [int]$Probe.PagesRead } else { 0 })
        Seconds        = [math]::Round($Timer.Elapsed.TotalSeconds, 1)
    }
}

# Checks every subscription in $Subscriptions (objects with Id and Name), at
# most $ThrottleLimit subscriptions at a time, prints one line per
# subscription in the order given, and returns the Resolve-ConsumptionDataCheck
# decision. Every subscription is checked, so a refusal lists all failing ones
# at once. Resource counts come from one Resource Graph query per 1,000
# subscriptions. $RoleCheck is the record list from
# Test-SubscriptionRoleAccessAll for this run; a subscription's record
# decides whether an empty answer is 'NoUsage' (Get-ConsumptionCheckVerdict).
# $Window is the run's window: the caller computes it once and the
# consumption phase collects the same one. -ResourceGroup (a direct
# -ResourceGroup run) checks only that resource group's usage rows and
# resources, the rows the consumption phase keeps for such a run. A
# subscription whose check failed unexpectedly is an 'Error' (it stops the
# run). The Azure context is neither read nor changed.
function Invoke-ConsumptionDataCheck
{
    param(
        [Parameter(Mandatory = $true)][object[]]$Subscriptions,
        $Window = (Get-ConsumptionWindow),
        [object[]]$RoleCheck = @(),
        [string]$ResourceGroup,
        [int]$MaxRetries = 3,
        [int]$ThrottleLimit = 8
    )
    $Subs = @($Subscriptions | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) })
    $WindowText = Format-ConsumptionWindow -Window $Window
    $ForRg = Format-ConsumptionCheckTarget -ResourceGroup $ResourceGroup
    if ([string]::IsNullOrEmpty($ResourceGroup))
    {
        Write-Host ('Verifying consumption data (usage values for {0}) for {1} subscription(s)...' -f $WindowText, $Subs.Count) -ForegroundColor Cyan
    }
    else
    {
        Write-Host ("Verifying consumption data (usage values for {0}) for resource group '{1}' in {2} subscription(s)..." -f $WindowText, $ResourceGroup, $Subs.Count) -ForegroundColor Cyan
    }

    $Counts = Get-SubscriptionResourceCounts -SubscriptionIds @($Subs | ForEach-Object { [string]$_.Id }) -ResourceGroup $ResourceGroup
    # The first role check record per subscription id.
    $RoleById = @{}
    foreach ($Record in @($RoleCheck))
    {
        if ($null -ne $Record -and -not $RoleById.ContainsKey([string]$Record.Id)) { $RoleById[[string]$Record.Id] = $Record }
    }
    $Items = @(foreach ($Sub in $Subs)
        {
            $Id = [string]$Sub.Id
            [pscustomobject]@{
                Id            = $Id
                Name          = $(if ([string]::IsNullOrWhiteSpace([string]$Sub.Name)) { $Id } else { [string]$Sub.Name })
                ResourceCount = $(if ($Counts.ContainsKey($Id)) { [int]$Counts[$Id] } else { $null })
                UsageRole     = $RoleById[$Id]
            }
        })

    $CheckResults = [System.Collections.Generic.List[object]]::new()
    $Arguments = @{ Window = $Window; ResourceGroup = $ResourceGroup; MaxRetries = $MaxRetries }
    Invoke-SubscriptionCheckInOrder -Items $Items -Command 'Get-SubscriptionConsumptionCheck' -Arguments $Arguments -ThrottleLimit $ThrottleLimit -OnResult {
        param($CheckResult)
        # Only a check that threw carries Failed (Invoke-SubscriptionCheckInOrder);
        # read it so Set-StrictMode allows a result without it.
        if ($null -ne $CheckResult.PSObject.Properties['Failed'] -and $CheckResult.Failed)
        {
            $CheckResult = [pscustomobject]@{
                Id             = [string]$CheckResult.Item.Id
                Name           = [string]$CheckResult.Item.Name
                ResourceCount  = $CheckResult.Item.ResourceCount
                Outcome        = 'Error'
                Passed         = $false
                Detail         = ('the check failed: {0}' -f $CheckResult.Message)
                PageCapReached = $false
                PagesRead      = 0
                Seconds        = 0
            }
        }
        $CheckResults.Add($CheckResult)
        $Colour = switch ($CheckResult.Outcome) { 'Pass' { 'Green' } 'NoUsage' { 'Yellow' } default { if ($CheckResult.Passed) { 'DarkGray' } else { 'Red' } } }
        Write-Host ('  [{0}] {1} - {2} ({3:N1}s)' -f $CheckResult.Outcome, $CheckResult.Name, $CheckResult.Detail, $CheckResult.Seconds) -ForegroundColor $Colour
        if ($CheckResult.Outcome -eq 'NoUsage' -and $CheckResult.PageCapReached)
        {
            # Only the first pages were read, so nothing is known about the
            # rest; the consumption phase reads every page.
            Write-Host ('      WARNING: no usage above zero{0} in the first {1} page(s) read for {2}; later pages were not checked. The run continues and the consumption phase reads every page.' -f $ForRg, $CheckResult.PagesRead, $WindowText) -ForegroundColor Yellow
        }
        elseif ($CheckResult.Outcome -eq 'NoUsage' -and -not [string]::IsNullOrEmpty($ResourceGroup))
        {
            Write-Host ("      WARNING: no usage above zero in resource group '{0}' for {1}. Typical causes: new resources, only free resources, or paused resources. The run continues; the consumption sheet for resource group '{0}' will be empty." -f $ResourceGroup, $WindowText) -ForegroundColor Yellow
        }
        elseif ($CheckResult.Outcome -eq 'NoUsage')
        {
            Write-Host ('      WARNING: no usage above zero for {0}. Typical causes: a new subscription, only free resources, or paused resources. The run continues; this subscription''s consumption sheet will be empty.' -f $WindowText) -ForegroundColor Yellow
        }
    }
    return (Resolve-ConsumptionDataCheck -Results $CheckResults.ToArray() -Window $Window -ResourceGroup $ResourceGroup)
}

# How a person goes on with a changed or added setting ($Switches, for example
# '-SkipConsumption'), as the command to run next. While a resume state file is
# or may be left ($StateKept: a run that continues an unfinished run, a new run
# that has written its state, a run whose end is not known yet, or an early
# stop with a state file on disk), the next run would continue that run and stop
# on the changed setting, so it is a new run with -Fresh, which
# -ResumeFailedOnly and -Resume do not take. With no state file left, the setting alone.
# Every 'how to go on' line about a setting uses this, so each command it names
# runs as stated.
function Get-RunGoOnCommand
{
    param([string]$Switches = '', [bool]$StateKept = $true, [bool]$ResumeFailedOnly)
    $With = if ($StateKept) { ('-Fresh ' + $Switches).Trim() } else { $Switches.Trim() }
    if ($ResumeFailedOnly -and $StateKept) { return ('run the same command without -ResumeFailedOnly or -Resume, with {0}' -f $With) }
    if ($ResumeFailedOnly) { return ('run the same command without -ResumeFailedOnly, with {0}' -f $With) }
    if ($StateKept) { return ('start a new run with {0}' -f $With) }
    return ('re-run with {0}' -f $With)
}

# The settings a printed retry or new-run command carries, as command text:
# ' -Obfuscate -SkipMetrics' for the switches in $Settings that are on, in the
# order given, or '' when none is. Run-AllSubscriptions.ps1 passes its run
# settings (Get-RunDataSettings, the names of Get-RunDataSettingNames), so the
# command runs with the settings a continuing run must keep.
function Format-RunDataSwitches
{
    param([System.Collections.IDictionary]$Settings)
    if ($null -eq $Settings) { return '' }
    # SubscriptionID, Service, ObfuscationDictionary and TimeLimitMinutes are
    # values, not switches: the command that takes them names them itself
    # (Get-WrapperRunCommand, Get-DirectRunRetryCommand).
    return -join @(foreach ($Name in @($Settings.Keys)) { if ([string]$Name -notin @('SubscriptionID', 'Service', 'ObfuscationDictionary', 'TimeLimitMinutes') -and $Settings[$Name]) { ' -' + $Name } })
}

# The collectors a -Service list picks, from $Names (the base names of the
# Services/*/*.ps1 files): each one named in $Service, in any letter case, and
# AVDUsers whenever AVD is named, because the user counts belong to the host
# pools the AVD collector lists (-Service AVDUsers alone picks only the
# counts). A $Service entry may hold several names split by commas, as a
# command run with 'pwsh -File' passes them. Returns { Requested; Selected;
# Unmatched }: the names asked for, trimmed and each once; the picked
# collectors in the order of $Names; the names asked for that are no
# collector. ResourceInventory.ps1 (its pre-flight and its collector loop) and
# Run-AllSubscriptions.ps1 (its check before any work) all pick with this.
function Select-RdaServiceCollector
{
    param([string[]]$Names = @(), [string[]]$Service = @())
    $Requested = [System.Collections.Generic.List[string]]::new()
    $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($Entry in @($Service))
    {
        foreach ($Part in @(([string]$Entry).Split(',')))
        {
            $One = $Part.Trim()
            if ($One.Length -gt 0 -and $Seen.Add($One)) { $Requested.Add($One) }
        }
    }
    $Known = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Names), [System.StringComparer]::OrdinalIgnoreCase)
    $Pick = [System.Collections.Generic.HashSet[string]]::new([string[]]$Requested.ToArray(), [System.StringComparer]::OrdinalIgnoreCase)
    if ($Pick.Contains('AVD')) { [void]$Pick.Add('AVDUsers') }
    return [pscustomobject]@{
        Requested = [string[]]$Requested.ToArray()
        Selected  = [string[]]@($Names | Where-Object { $Pick.Contains([string]$_) })
        Unmatched = [string[]]@($Requested | Where-Object { -not $Known.Contains($_) })
    }
}

# A value as a printed command gives it: in single quotes, escaped by
# PowerShell's own CodeGeneration API (as the Remove-Item commands in
# Functions/RunAllSubscriptions.Functions.ps1 are), which also doubles the
# typographic single quotes PowerShell reads as quotes, so a path with spaces,
# quotes or parentheses is passed as one value.
function Format-CommandValue
{
    param([string]$Value)
    return ("'{0}'" -f [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Value))
}

# The command that collects one subscription again with a direct
# ResourceInventory.ps1 run: the tenant when known, the subscription, the
# resource group when the run had one, the client id (-Appid), the services
# (-Service), the output folder (-OutputDirectory) and the dictionary
# (-ObfuscationDictionary) when the run was given them, then the switches of
# $Settings that are on and that ResourceInventory.ps1 takes (it has no
# -IncludeDisabled). Values are quoted (Format-CommandValue). No secret is
# printed: there is no parameter for one. A service principal sign-in
# (-Appid) also needs -Secret and -TenantID, so the command asks for the
# secret when it runs (-Secret (Read-Host -AsSecureString)), and for the
# tenant too when it is not known here.
function Get-DirectRunRetryCommand
{
    param([string]$TenantID, [string]$SubscriptionID, [string]$ResourceGroup, [System.Collections.IDictionary]$Settings,
        [string]$Appid, [string[]]$Service, [string]$OutputDirectory, [string]$ObfuscationDictionary)
    # The wrapper keeps its -Service and -ObfuscationDictionary in $Settings
    # (Get-RetryCommandSettings), so its printed direct-run commands carry them.
    if (@(@($Service) | Where-Object { -not [string]::IsNullOrEmpty($_) }).Count -eq 0 -and $null -ne $Settings -and $Settings.Contains('Service')) { $Service = [string[]]@($Settings['Service']) }
    if ([string]::IsNullOrEmpty($ObfuscationDictionary) -and $null -ne $Settings -and $Settings.Contains('ObfuscationDictionary')) { $ObfuscationDictionary = [string]$Settings['ObfuscationDictionary'] }
    $TenantArg = if (-not [string]::IsNullOrEmpty($TenantID)) { ' -TenantID {0}' -f $TenantID }
    elseif (-not [string]::IsNullOrEmpty($Appid)) { " -TenantID (Read-Host -Prompt 'Tenant ID')" }
    else { '' }
    $ValueArgs = -join @(
        if (-not [string]::IsNullOrEmpty($ResourceGroup)) { ' -ResourceGroup ' + (Format-CommandValue $ResourceGroup) }
        if (-not [string]::IsNullOrEmpty($Appid)) { ' -Appid ' + (Format-CommandValue $Appid) + ' -Secret (Read-Host -AsSecureString)' }
        $Services = @(@($Service) | Where-Object { -not [string]::IsNullOrEmpty($_) })
        if ($Services.Count -gt 0) { ' -Service ' + (@($Services | ForEach-Object { Format-CommandValue $_ }) -join ',') }
        if (-not [string]::IsNullOrEmpty($OutputDirectory)) { ' -OutputDirectory ' + (Format-CommandValue $OutputDirectory) }
        if (-not [string]::IsNullOrEmpty($ObfuscationDictionary)) { ' -ObfuscationDictionary ' + (Format-CommandValue $ObfuscationDictionary) }
    )
    $Direct = [ordered]@{}
    if ($null -ne $Settings) { foreach ($Name in @($Settings.Keys)) { if ([string]$Name -ne 'IncludeDisabled') { $Direct[$Name] = $Settings[$Name] } } }
    return ('./ResourceInventory.ps1{0} -SubscriptionID {1}{2}{3}' -f $TenantArg, $SubscriptionID, $ValueArgs, (Format-RunDataSwitches -Settings $Direct))
}

# Prints the outcome of Invoke-ConsumptionDataCheck. On a refusal it lists
# every failing subscription with its outcome and the window queried, then the
# fix. The caller exits with code 1 when $Result.ShouldBlock is $true. A
# subscription whose check stopped at the page cap is described by the pages
# read only: its consumption sheet may still have values.
function Write-ConsumptionDataCheckReport
{
    param(
        [Parameter(Mandatory = $true)]$Result,
        # The third way to fix a refusal. Run-AllSubscriptions.ps1 passes its own
        # when the run continues an unfinished run, whose settings it must keep.
        [string]$SkipConsumptionLine = '  3. Or re-run with -SkipConsumption to inventory without consumption data.'
    )
    $WindowText = Format-ConsumptionWindow -Window $Result.Window
    $ForRg = Format-ConsumptionCheckTarget -ResourceGroup $Result.ResourceGroup
    $InRg = if ([string]::IsNullOrEmpty($Result.ResourceGroup)) { '' } else { " in resource group '{0}'" -f $Result.ResourceGroup }
    $Checked = @($Result.Results | Where-Object { $_.Outcome -ne 'Exempt' })
    $NoUsage = @($Result.NoUsage)
    $NoUsageCapped = @($NoUsage | Where-Object { $_.PageCapReached })
    $NoUsageEmpty = @($NoUsage | Where-Object { -not $_.PageCapReached })
    if ($Result.Exempt.Count -gt 0)
    {
        Write-Host ('  {0} subscription(s) have no resources{1} in Resource Graph and were not checked (no usage to read).' -f $Result.Exempt.Count, $InRg) -ForegroundColor DarkGray
    }
    if (-not $Result.ShouldBlock)
    {
        $WithValues = $Checked.Count - $NoUsage.Count
        if ($WithValues -gt 0 -or $NoUsage.Count -eq 0)
        {
            Write-Host ('Consumption data confirmed: {0} subscription(s) returned usage values{1} for {2}.' -f $WithValues, $ForRg, $WindowText) -ForegroundColor Green
        }
        if ($NoUsageEmpty.Count -gt 0)
        {
            Write-Host ('{0} subscription(s) returned no usage values{1} for {2} and continue with an empty consumption sheet, because the role check confirmed the usage permission (see the warnings above).' -f $NoUsageEmpty.Count, $ForRg, $WindowText) -ForegroundColor Yellow
        }
        if ($NoUsageCapped.Count -gt 0)
        {
            Write-Host ('{0} subscription(s) showed no usage above zero{1} in the first {2} page(s) read for {3} and continue, because the role check confirmed the usage permission; the consumption phase reads every page (see the warnings above).' -f $NoUsageCapped.Count, $ForRg, $NoUsageCapped[0].PagesRead, $WindowText) -ForegroundColor Yellow
        }
        return
    }
    $FailedCapped = @($Result.Failed | Where-Object { $_.PageCapReached })
    $CappedText = if ($FailedCapped.Count -gt 0) { ' ({0} of them: none above zero in the first {1} page(s) read; later pages were not checked)' -f $FailedCapped.Count, $FailedCapped[0].PagesRead } else { '' }
    Write-Host ''
    Write-Host ('ERROR: Consumption data was requested (no -SkipConsumption), but {0} of {1} checked subscription(s) returned no usage values{2} for {3}{4}.' -f $Result.Failed.Count, $Checked.Count, $ForRg, $WindowText, $CappedText) -ForegroundColor Red
    Write-Host 'Without consumption the report has no usage data, so the run stops before any inventory or metrics work.' -ForegroundColor Red
    foreach ($Fail in $Result.Failed)
    {
        Write-Host ('  - {0} ({1}): {2} - {3}; window {4}' -f $Fail.Name, $Fail.Id, $Fail.Outcome, $Fail.Detail, $WindowText) -ForegroundColor Red
    }
    if ($NoUsageEmpty.Count -gt 0)
    {
        Write-Host ('  ({0} other subscription(s) returned no usage values too, but passed because the role check confirmed the usage permission.)' -f $NoUsageEmpty.Count) -ForegroundColor Yellow
    }
    if ($NoUsageCapped.Count -gt 0)
    {
        Write-Host ('  ({0} other subscription(s) showed no usage above zero in the first {1} page(s) read, but passed because the role check confirmed the usage permission.)' -f $NoUsageCapped.Count, $NoUsageCapped[0].PagesRead) -ForegroundColor Yellow
    }
    Write-Host 'To fix:' -ForegroundColor Yellow
    Write-Host '  1. Give the signed-in identity Microsoft.Commerce/UsageAggregates/read on each subscription above. The built-in Reader and Billing Reader roles include it; Cost Management Reader does NOT.' -ForegroundColor Yellow
    Write-Host '  2. If the identity already has it: the subscription may be partner-managed (CSP) without cost visibility for this identity, or on an offer the legacy usage API (Get-UsageAggregates) does not serve.' -ForegroundColor Yellow
    Write-Host $SkipConsumptionLine -ForegroundColor Yellow
}

# The error codes Microsoft lists for an offer the Marketplace usage API does not
# serve (https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/cost-management-error-codes).
# An answer with one of them says nothing about the right to read.
function Get-MarketplaceUnsupportedOfferCode
{
    return @('SubscriptionTypeNotSupported', 'DisallowedOperation')
}

# Whether the answer to a Marketplace read, HTTP $Status with the error codes $Codes,
# leaves open that the subscription's plan has no such list, so the plan is asked for
# (Get-BillingAgreementPath): a refusal (4xx, but not 401, 408 or 429) that names a
# code, and not AuthorizationFailed, which names the missing right.
function Test-MarketplacePlanOpen
{
    param([int]$Status, [object[]]$Codes)
    $Named = @($Codes | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    return ($Status -ge 400 -and $Status -lt 500 -and $Status -notin 401, 408, 429 -and $Named.Count -gt 0 -and $Named -notcontains 'AuthorizationFailed')
}

# The path that gives the billing agreement of a subscription
# (https://learn.microsoft.com/en-us/rest/api/billing/billing-property/get).
function Get-BillingAgreementPath
{
    param([Parameter(Mandatory = $true)][string]$SubscriptionId)
    return ('/subscriptions/{0}/providers/Microsoft.Billing/billingProperty/default?api-version=2024-04-01' -f $SubscriptionId)
}

# The name of the billing agreement in $Response, an answer to
# Get-BillingAgreementPath, when Microsoft gives no Marketplace usage list for it, else
# ''. The list serves Enterprise Agreement, pay-as-you-go, MSDN and Visual Studio
# subscriptions only
# (https://learn.microsoft.com/en-us/azure/cost-management-billing/automate/migrate-consumption-marketplaces-api).
# Nothing else of the answer is read. Never throws.
function Get-MarketplaceUnlistedPlan
{
    param([object]$Response)
    try
    {
        $Status = [int]$Response.StatusCode
        if ($Status -lt 200 -or $Status -ge 300) { return '' }
        $Type = [string](ConvertFrom-Json -InputObject ([string]$Response.Content) -ErrorAction Stop).properties.billingAccountAgreementType
    }
    catch
    {
        return ''
    }
    switch ($Type)
    {
        'MicrosoftCustomerAgreement' { return 'Microsoft Customer Agreement' }
        'MicrosoftPartnerAgreement' { return 'Microsoft Partner Agreement' }
    }
    return ''
}

# Asks once whether the identity may read the Marketplace usage of the subscription
# $Item (Id, Name): the list the consumption phase reads, in the same window, at
# most one record of it. Refused is $true only for an HTTP 403 whose error codes
# name no offer the API does not serve, of a subscription that is on no plan without
# the list as far as Azure says (Test-MarketplacePlanOpen, one more question); Code is then AuthorizationFailed when the
# answer holds it, else its first error code. Checked is $true when the answer says
# whether Azure serves the list: a list, a refusal, or an offer without the API.
# Any other answer, or none within $TimeoutSeconds, says nothing about the right: it
# is not asked again, no network wait starts, and the network is not marked down. A
# subscription whose turn comes at $Deadline (UTC) or later is not asked. The Azure
# context is neither read nor changed.
# https://learn.microsoft.com/en-us/rest/api/consumption/marketplaces/list
function Get-MarketplaceReadRefusal
{
    param(
        [Parameter(Mandatory = $true)]$Item,
        [Parameter(Mandatory = $true)]$Window,
        [double]$TimeoutSeconds = 30,
        [datetime]$Deadline = [datetime]::MaxValue
    )
    $Id = [string]$Item.Id
    $Result = [pscustomobject]@{ Id = $Id; Name = $(if ([string]::IsNullOrWhiteSpace([string]$Item.Name)) { $Id } else { [string]$Item.Name }); Checked = $false; Refused = $false; Code = '' }
    if ([datetime]::UtcNow -ge $Deadline) { return $Result }
    $Filter = [uri]::EscapeDataString([string]::Format([cultureinfo]::InvariantCulture, "properties/usageStart ge '{0:yyyy-MM-ddTHH:mm:ssZ}' and properties/usageEnd le '{1:yyyy-MM-ddTHH:mm:ssZ}'", $Window.Start, $Window.End))
    $Path = "/subscriptions/{0}/providers/Microsoft.Consumption/marketplaces?api-version=2024-08-01&`$filter={1}&`$top=1" -f $Id, $Filter
    try
    {
        $Response = Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'GET'; Path = $Path } -TimeoutSeconds $TimeoutSeconds
        $Status = [int]$Response.StatusCode
        if ($Status -ge 200 -and $Status -lt 300) { $Result.Checked = $true; return $Result }
        if ($Status -notin 400, 403) { return $Result }
        $Content = [string]$Response.Content
    }
    catch
    {
        Write-Verbose ('Marketplace usage right of {0}: no answer ({1}).' -f $Id, $_.Exception.GetType().Name)
        return $Result
    }
    $Codes = @()
    try
    {
        $ErrorNode = (ConvertFrom-Json -InputObject $Content -ErrorAction Stop).PSObject.Properties['error'].Value
        $Details = if ($null -ne $ErrorNode.PSObject.Properties['details']) { @($ErrorNode.details) } else { @() }
        $Codes = @(foreach ($Node in @($ErrorNode) + $Details) { if ($null -ne $Node -and $null -ne $Node.PSObject.Properties['code'] -and $Node.code) { [string]$Node.code } })
    }
    catch
    {
        Write-Verbose ('The HTTP {0} answer of the Marketplace usage API holds no error code.' -f $Status)
    }
    foreach ($Code in $Codes) { if ($Code -in (Get-MarketplaceUnsupportedOfferCode)) { $Result.Checked = $true; return $Result } }
    if ($Status -ne 403) { return $Result }
    $Result.Checked = $true
    if ((Test-MarketplacePlanOpen -Status $Status -Codes $Codes) -and [datetime]::UtcNow -lt $Deadline)
    {
        try
        {
            if (Get-MarketplaceUnlistedPlan -Response (Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'GET'; Path = (Get-BillingAgreementPath -SubscriptionId $Id) } -TimeoutSeconds $TimeoutSeconds)) { return $Result }
        }
        catch
        {
            Write-Verbose ('Billing agreement of {0}: no answer ({1}).' -f $Id, $_.Exception.GetType().Name)
        }
    }
    $Result.Refused = $true
    if ($Codes -contains 'AuthorizationFailed') { $Result.Code = 'AuthorizationFailed' }
    elseif ($Codes.Count -gt 0) { $Result.Code = $Codes[0] }
    return $Result
}

# After the consumption data check has passed: asks for each subscription, at most
# $ThrottleLimit at a time, whether the identity may read its Marketplace usage
# (Get-MarketplaceReadRefusal), and prints one warning that names each one Azure
# refused and says how many could not be checked. The Reader role is the way out only
# for a refusal with no code or with AuthorizationFailed; another code names another
# reason. Prints nothing when it refused none. The run goes on either way: this
# only says at the start what the consumption phase would say at its read. One call
# per subscription, and one more after a refusal that leaves its plan open, each
# given up after $TimeoutSeconds; no call starts later than
# $BudgetSeconds after the first, so the start waits at most the two together.
function Write-MarketplaceRightReport
{
    param(
        [object[]]$Subscriptions,
        [Parameter(Mandatory = $true)]$Window,
        [double]$TimeoutSeconds = 30,
        [double]$BudgetSeconds = 60,
        [int]$ThrottleLimit = 8
    )
    $Items = @($Subscriptions | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) } | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name } })
    if ($Items.Count -eq 0) { return }
    $Checked = [System.Collections.Generic.List[string]]::new()
    $Refused = [System.Collections.Generic.List[object]]::new()
    try
    {
        $Arguments = @{ Window = $Window; TimeoutSeconds = $TimeoutSeconds; Deadline = [datetime]::UtcNow.AddSeconds($BudgetSeconds) }
        Invoke-SubscriptionCheckInOrder -Items $Items -Command 'Get-MarketplaceReadRefusal' -Arguments $Arguments -ThrottleLimit $ThrottleLimit -OnResult {
            param($Answer)
            if ($null -eq $Answer -or $null -eq $Answer.PSObject.Properties['Checked'] -or -not $Answer.Checked) { return }
            $Checked.Add([string]$Answer.Id)
            if ($Answer.Refused) { $Refused.Add($Answer) }
        }
    }
    catch
    {
        # Nothing here may stop a run.
        Write-Verbose ('The Marketplace usage right was not checked: {0}' -f $_.Exception.Message)
    }
    if ($Refused.Count -eq 0) { return }
    Write-Host ('WARNING: Azure refused the Marketplace usage of {0} of {1} subscription(s) to this identity (HTTP 403):' -f $Refused.Count, $Items.Count) -ForegroundColor Yellow
    foreach ($Sub in $Refused)
    {
        Write-Host ('  - {0} ({1}){2}' -f $Sub.Name, $Sub.Id, $(if ($Sub.Code) { ': {0}' -f $Sub.Code })) -ForegroundColor Yellow
    }
    $NotChecked = $Items.Count - $Checked.Count
    if ($NotChecked -gt 0) { Write-Host ('  {0} other subscription(s) were not checked: Azure gave no clear answer, or the time for this check ran out. The consumption phase reads each one.' -f $NotChecked) -ForegroundColor Yellow }
    $OtherCode = @($Refused | Where-Object { $_.Code -and $_.Code -ne 'AuthorizationFailed' })
    if ($OtherCode.Count -lt $Refused.Count)
    {
        Write-Host ('  The identity needs Microsoft.Consumption/marketplaces/read on each subscription above{0}. The built-in Reader role includes it: add that role to the identity at the subscription (Azure portal: Access control (IAM), Add role assignment).' -f $(if ($OtherCode.Count -gt 0) { ' that shows AuthorizationFailed or no code' })) -ForegroundColor Yellow
    }
    if ($OtherCode.Count -gt 0) { Write-Host '  A code other than AuthorizationFailed names another reason, which the Reader role may not settle: see https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/cost-management-error-codes' -ForegroundColor Yellow }
    Write-Host '  The run goes on. While Azure refuses this usage, the Marketplace rows of these subscriptions (for example Claude in Microsoft Foundry) are missing from the report, their consumption is marked incomplete, and the run ends with exit code 3 if nothing else fails.' -ForegroundColor Yellow
}

# The consumption failure entries of a run whose billing download failed or
# stopped part-way, unique by name and id. Leaves out the '(auth)' entry: a
# consumption phase skipped because the sign-in could not be refreshed is
# reported by the wrapper's FAILED (auth) banner instead.
function Get-ConsumptionIncompleteEntries
{
    param([object[]]$Entries)
    @(@($Entries) | Where-Object { $null -ne $_ -and [string]$_.Id -ne '(auth)' } | Sort-Object Name, Id -Unique)
}

# The subscriptions of a direct ResourceInventory.ps1 run whose consumption is
# missing or incomplete, unique by name and id: those whose billing download
# failed or stopped part-way, and, when the consumption phase was skipped for
# the sign-in (the '(auth)' entry), every subscription of the run
# (-RunSubscriptions), since the phase collected none of them.
function Get-ConsumptionMissingEntries
{
    param([object[]]$Entries, [object[]]$RunSubscriptions)
    $Missing = @(Get-ConsumptionIncompleteEntries -Entries $Entries)
    if (@(@($Entries) | Where-Object { $null -ne $_ -and [string]$_.Id -eq '(auth)' }).Count -gt 0)
    {
        $Missing += @(@($RunSubscriptions) | Where-Object { $null -ne $_ } | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Id = [string]$_.Id } })
    }
    @(Get-ConsumptionIncompleteEntries -Entries $Missing)
}

# Throws when the usage file $Path, to which a run wrote $Rows rows, cannot be read back at
# its end: it was deleted, emptied, hidden or closed to the run. The report would then have
# the header alone in place of its bill, and nothing would say so. The run reads the file
# without -Force, so a hidden one is lost to it, and it counts as lost here too.
function Assert-RdaUsageFile
{
    param([Parameter(Mandatory = $true)][string]$Path, [int]$Rows)
    $Lost = if (-not (Test-Path -LiteralPath $Path)) { 'the file is not there' }
    else
    {
        try
        {
            if ((Get-Item -LiteralPath $Path -ErrorAction Stop).Length -eq 0) { 'the file is empty' }
            else { [System.IO.File]::OpenRead($Path).Dispose() }
        }
        catch { $_.Exception.GetBaseException().Message }
    }
    if ($Lost) { throw ('The usage file {0} cannot be read back, so the {1} usage row(s) this run wrote would be missing from the report: {2}' -f $Path, $Rows, $Lost) }
}

# The failure entries of the subscriptions of a direct run that the consumption
# phase did not come to the end of: not in $Ended (their ids) and with no entry in
# $Entries yet. $StopError is the error that ended the phase, when one did. None
# when the phase was skipped for the sign-in (the '(auth)' entry stands for each).
function Get-ConsumptionNotEndedEntries
{
    param([object[]]$Subscriptions, [string[]]$Ended, [object[]]$Entries, $StopError, [string]$ReportFolder)
    $Known = @(@($Ended) + @(@($Entries) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id }))
    if ($Known -contains '(auth)') { return }
    $Reason = if ($null -ne $StopError) { (Protect-RdaText -Text (Hide-RdaProxySignIn -Text $StopError.Exception.Message)) -replace '\s*[\r\n]+\s*', ' ' } else { 'the consumption phase ended before it' }
    foreach ($Sub in @(@($Subscriptions) | Where-Object { $null -ne $_ -and $Known -notcontains [string]$_.Id }))
    {
        [pscustomobject]@{
            Name         = [string]$Sub.Name
            Id           = [string]$Sub.Id
            Message      = ("{0} (the consumption phase stopped before its end; this subscription's consumption is INCOMPLETE)" -f $Reason)
            Facts        = $(if ($null -ne $StopError) { Get-RdaErrorFacts $StopError } else { '' })
            Complete     = $false
            ReportFolder = $ReportFolder
        }
    }
}

# The last lines of a run in which the billing download of one or more
# subscriptions failed or stopped part-way: each subscription, then $Advice
# (the command that collects them again). Shared by Run-AllSubscriptions.ps1
# and direct runs of ResourceInventory.ps1, which then exit 3 (5 with a
# collector failure). Prints nothing when there are none.
function Write-ConsumptionFailedBanner
{
    param([object[]]$Entries, [string[]]$Advice)
    $List = @(Get-ConsumptionIncompleteEntries -Entries $Entries)
    if ($List.Count -eq 0) { return }
    Write-Host ''
    Write-Host '================= FAILED (consumption) =================' -ForegroundColor Red
    Write-Host ('Consumption (billing) data is missing or incomplete for {0} subscription(s):' -f $List.Count) -ForegroundColor Red
    foreach ($Entry in $List)
    {
        Write-Host ('  - {0} ({1})' -f $Entry.Name, $Entry.Id) -ForegroundColor Red
    }
    foreach ($Line in @($Advice)) { Write-Host $Line -ForegroundColor Red }
    Write-Host '========================================================' -ForegroundColor Red
}

# The metrics entries of the subscriptions whose Azure Monitor metric request
# (grouped or for one metric) still failed after its retries
# (Extension/Metrics.ps1 records them with Complete = $false), unique by name
# and id. Leaves out the entries for metrics
# skipped because the sign-in could not be refreshed, which the wrapper reports
# in its FAILED (auth) banner.
function Get-MetricsIncompleteEntries
{
    param([object[]]$Entries)
    @(@($Entries) | Where-Object { Test-MetricsIncompleteEntry -Entry $_ } | Sort-Object Name, Id -Unique)
}

# True for a metrics entry recorded as incomplete (Complete = $false), false for
# one recorded because the sign-in could not be refreshed (no Complete field).
function Test-MetricsIncompleteEntry
{
    param([object]$Entry)
    $null -ne $Entry -and $null -ne $Entry.PSObject.Properties['Complete'] -and $Entry.Complete -eq $false
}

# Why the Azure Monitor requests of $Entries still failed: the words in brackets
# after 'still failed after their retries' in each entry's Message (Extension/
# Metrics.ps1 writes them, for example '(timeout, server error)'), each once, in
# the order they first appear, joined with ', '. An entry whose resources were not
# found gives 'resources not found'. '' when no entry gives any. The Message is
# read because it is the field a stream's rows and the run summary keep.
function Get-MetricsIncompleteReasons
{
    param([object[]]$Entries)
    $Words = [System.Collections.Generic.List[string]]::new()
    foreach ($Entry in @($Entries))
    {
        if ($null -eq $Entry -or $null -eq $Entry.PSObject.Properties['Message']) { continue }
        $Found = [regex]::Match([string]$Entry.Message, 'still failed after their retries \(([^)]*)\)')
        $Given = if (Test-MetricsNotFoundEntry -Entry $Entry) { 'resources not found' } elseif ($Found.Success) { $Found.Groups[1].Value } else { continue }
        foreach ($Word in ($Given -split ', '))
        {
            if (-not [string]::IsNullOrWhiteSpace($Word) -and -not $Words.Contains($Word)) { $Words.Add($Word) }
        }
    }
    return ($Words -join ', ')
}

# True for the entry of a subscription of which Azure Monitor found none of the
# resources it was asked for (HTTP 404): Extension/Metrics.ps1 writes its Message.
# Such a request is not retried, so the banners do not say that it was.
function Test-MetricsNotFoundEntry
{
    param([object]$Entry)
    $null -ne $Entry -and $null -ne $Entry.PSObject.Properties['Message'] -and
    [string]$Entry.Message -cmatch '^Azure Monitor found none of the (?:[0-9]+ )?resources it was asked for \(HTTP 404\)'
}

# True for the entry of a subscription for which no Azure Monitor request was sent,
# because requests given up earlier in this PowerShell session hold every request
# slot: Extension/Metrics.ps1 writes its Message. Nothing failed and nothing was
# retried, so the banners do not say so.
function Test-MetricsNotSentEntry
{
    param([object]$Entry)
    $null -ne $Entry -and $null -ne $Entry.PSObject.Properties['Message'] -and
    [string]$Entry.Message -cmatch '^Metrics not collected: (?:[0-9]+ )?Azure Monitor request\(s\) given up earlier in this PowerShell session'
}

# $Entries in the groups the console banner and the main summary name apart, each
# with its Text (what happened, with the reasons in brackets) and its Entries: the
# requests that still failed after their retries, then the resources not found, then
# the subscriptions for which no request was sent. A group with no entry is left out.
function Get-MetricsIncompleteGroups
{
    param([object[]]$Entries)
    $NotFound = @(@($Entries) | Where-Object { Test-MetricsNotFoundEntry -Entry $_ })
    $NotSent = @(@($Entries) | Where-Object { Test-MetricsNotSentEntry -Entry $_ })
    $Failed = @(@($Entries) | Where-Object { $null -ne $_ -and -not (Test-MetricsNotFoundEntry -Entry $_) -and -not (Test-MetricsNotSentEntry -Entry $_) })
    if ($Failed.Count -gt 0)
    {
        $Reasons = Get-MetricsIncompleteReasons -Entries $Failed
        [pscustomobject]@{ Text = ('Azure Monitor requests still failed after their retries{0}' -f $(if ($Reasons) { ' ({0})' -f $Reasons })); Entries = $Failed }
    }
    if ($NotFound.Count -gt 0)
    {
        [pscustomobject]@{ Text = ('{0} by Azure Monitor (HTTP 404)' -f (Get-MetricsIncompleteReasons -Entries $NotFound)); Entries = $NotFound }
    }
    if ($NotSent.Count -gt 0)
    {
        [pscustomobject]@{ Text = 'no Azure Monitor request was sent (stuck requests from earlier in this PowerShell session hold every request slot; use a new PowerShell window)'; Entries = $NotSent }
    }
}

# True for an incomplete entry from a VM size lookup (Get-RdaVmSizeSkus,
# Source = 'VmSizes'), which the banners name apart from Azure Monitor. An entry
# without Source (older stream files, offline obfuscation) is a metrics one.
function Test-VmSizesIncompleteEntry
{
    param([object]$Entry)
    $null -ne $Entry -and $null -ne $Entry.PSObject.Properties['Source'] -and [string]$Entry.Source -eq 'VmSizes'
}

# 'metrics', 'VM sizes' or 'metrics and VM sizes': which kinds of incomplete
# entry $Entries holds, for the FAILED (...) banner and the exit-code line that
# points at it. 'metrics' when it holds neither.
function Get-MetricsIncompleteHeading
{
    param([object[]]$Entries)
    $Incomplete = @(@($Entries) | Where-Object { Test-MetricsIncompleteEntry -Entry $_ })
    $HasSizes = @($Incomplete | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }).Count -gt 0
    $HasMetrics = @($Incomplete | Where-Object { -not (Test-VmSizesIncompleteEntry -Entry $_) }).Count -gt 0
    if ($HasSizes -and $HasMetrics) { return 'metrics and VM sizes' }
    if ($HasSizes) { return 'VM sizes' }
    return 'metrics'
}

# The last lines of a run in which the metrics of one or more subscriptions are
# incomplete because Azure Monitor kept failing or found none of their resources, or
# because no request was sent: each subscription under its reason, then $Advice (the
# command that collects them again). Run-AllSubscriptions.ps1 and direct runs of
# ResourceInventory.ps1 then exit 3 (5 with a collector failure).
# Prints nothing when there are none.
function Write-MetricsIncompleteBanner
{
    param([object[]]$Entries, [string[]]$Advice)
    # VM size lookups (Source = 'VmSizes', Get-RdaVmSizeSkus) share this list so
    # -Resume collects them again, but are named apart: they are not Azure Monitor.
    # Split by Source before the dedupe by name and id, so a subscription that
    # failed both keeps both lines.
    $Incomplete = @(@($Entries) | Where-Object { Test-MetricsIncompleteEntry -Entry $_ })
    $Sizes = @(Get-MetricsIncompleteEntries -Entries @($Incomplete | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }))
    $Metrics = @(Get-MetricsIncompleteEntries -Entries @($Incomplete | Where-Object { -not (Test-VmSizesIncompleteEntry -Entry $_) }))
    if ($Sizes.Count -eq 0 -and $Metrics.Count -eq 0) { return }
    Write-Host ''
    Write-Host ('=================== FAILED ({0}) ===================' -f (Get-MetricsIncompleteHeading -Entries $Incomplete)) -ForegroundColor Red
    foreach ($Group in @(Get-MetricsIncompleteGroups -Entries $Metrics))
    {
        Write-Host ('Metrics are incomplete for {0} subscription(s): {1}:' -f $Group.Entries.Count, $Group.Text) -ForegroundColor Red
        foreach ($Entry in $Group.Entries)
        {
            Write-Host ('  - {0} ({1})' -f $Entry.Name, $Entry.Id) -ForegroundColor Red
        }
    }
    if ($Sizes.Count -gt 0)
    {
        Write-Host ('VM sizes incomplete: {0} subscription(s). Compute VM size lookups still failed after their retries for: {1}' -f $Sizes.Count, (($Sizes | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id }) -join ', ')) -ForegroundColor Red
    }
    foreach ($Line in @($Advice)) { Write-Host $Line -ForegroundColor Red }
    Write-Host '========================================================' -ForegroundColor Red
}

# End of a direct ResourceInventory.ps1 run (Run-AllSubscriptions.ps1 prints its
# own 'Consumption Failures' block): the subscriptions whose consumption could
# not be collected or is incomplete, by name and id, and each distinct reason.
# Without it the only sign is the warning printed when the billing call failed,
# long before the end of the run.
function Write-ConsumptionFailureSummary
{
    param([object[]]$Failures, [object[]]$RunSubscriptions)
    $Entries = @(@($Failures) | Where-Object { $null -ne $_ })
    if ($Entries.Count -eq 0) { return }
    # The subscriptions whose consumption is missing (Get-ConsumptionMissingEntries):
    # a sign-in skip ('(auth)') stands for every subscription of the run.
    $Missing = @(Get-ConsumptionMissingEntries -Entries $Entries -RunSubscriptions $RunSubscriptions)
    Write-Host ''
    Write-Host ('Consumption Failures:    {0} subscription(s)' -f $Missing.Count) -ForegroundColor Yellow
    foreach ($Entry in $Missing)
    {
        Write-Host ('  - {0} ({1})' -f $Entry.Name, $Entry.Id) -ForegroundColor Yellow
    }
    foreach ($Message in @($Entries | ForEach-Object { [string]$_.Message } | Where-Object { $_ } | Select-Object -Unique))
    {
        Write-Host ('  - {0}' -f $Message) -ForegroundColor Yellow
    }
    Write-Host '  Note: the consumption sheet in this report is empty or incomplete for these subscriptions.' -ForegroundColor Yellow
}

# At the end of a run: the subscriptions $Subscriptions ({ Name; Id }) whose plan has no
# Marketplace usage list. The run read all Azure gives for them, so the exit code stays.
# Prints nothing when there is none.
function Write-MarketplaceNotOfferedSummary
{
    param([object[]]$Subscriptions)
    $Rows = @($Subscriptions | Where-Object { $null -ne $_ })
    if ($Rows.Count -eq 0) { return }
    Write-Host ''
    Write-Host ('Marketplace Not Included: {0} subscription(s) - Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports:' -f $Rows.Count) -ForegroundColor Yellow
    foreach ($Sub in $Rows)
    {
        Write-Host ('  - {0} ({1})' -f $Sub.Name, $Sub.Id) -ForegroundColor Yellow
    }
}

# End-of-run list of the subscriptions the consumption data check passed with
# outcome 'NoUsage', so their empty consumption sheet is not read as a
# collection failure. Those whose check stopped at the page cap are listed
# apart: only the pages read are known to hold no usage above zero. Shared by
# Run-AllSubscriptions.ps1 and direct runs of ResourceInventory.ps1. Prints
# nothing when there are none.
function Write-NoUsageSummary
{
    param($ConsumptionResult)
    if ($null -eq $ConsumptionResult -or $null -eq $ConsumptionResult.Window) { return }
    $NoUsage = @(@($ConsumptionResult.Results) | Where-Object { $null -ne $_ -and $_.Outcome -eq 'NoUsage' })
    if ($NoUsage.Count -eq 0) { return }
    $WindowText = Format-ConsumptionWindow -Window $ConsumptionResult.Window
    $ForRg = Format-ConsumptionCheckTarget -ResourceGroup $ConsumptionResult.ResourceGroup
    $Empty = @($NoUsage | Where-Object { -not $_.PageCapReached })
    $Capped = @($NoUsage | Where-Object { $_.PageCapReached })
    Write-Host ''
    if ($Empty.Count -gt 0)
    {
        Write-Host ('Subscriptions with no usage values{0}: {1} - the usage permission was confirmed, but no usage above zero came back for {2}, so their consumption sheet is empty:' -f $ForRg, $Empty.Count, $WindowText) -ForegroundColor Yellow
        foreach ($Sub in $Empty)
        {
            Write-Host ('  - {0} ({1})' -f $Sub.Name, $Sub.Id) -ForegroundColor Yellow
        }
        $Causes = if ([string]::IsNullOrEmpty($ConsumptionResult.ResourceGroup)) { 'a new subscription, only free resources, or paused resources' } else { 'new resources, only free resources, or paused resources' }
        Write-Host ('  Typical causes: {0}. If usage was expected, the subscription may be partner-managed (CSP) without cost visibility for this identity.' -f $Causes) -ForegroundColor Yellow
    }
    if ($Capped.Count -gt 0)
    {
        Write-Host ('Subscriptions with no usage above zero{0} in the first {1} page(s) the check read: {2} - the usage permission was confirmed; later pages were not checked, and the consumption phase reads every page:' -f $ForRg, $Capped[0].PagesRead, $Capped.Count) -ForegroundColor Yellow
        foreach ($Sub in $Capped)
        {
            Write-Host ('  - {0} ({1})' -f $Sub.Name, $Sub.Id) -ForegroundColor Yellow
        }
    }
}

# Sign-in checks used by Run-AllSubscriptions.ps1 and by a direct run of
# ResourceInventory.ps1, so both decide the same way whether an existing Az
# PowerShell sign-in can be reused. The tool signs in with Az PowerShell only.

# $true when a person can answer a prompt in this console.
function Test-RdaInteractiveSession
{
    return ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected)
}

# The subscriptions of tenant $Tenant, as the run lists them: asked from Az
# PowerShell with -TenantId, so a subscription delegated to the tenant (Azure
# Lighthouse), whose HomeTenantId is another tenant, is kept. A subscription
# returned twice is listed once (first one kept, ids compared without case).
# Every state is kept; callers filter. A direct run without -SubscriptionID
# keeps the Enabled ones. A direct run with -SubscriptionID keeps every state,
# so the named one is found. Under -RunAllSubs every state is kept and the
# wrapper chooses. Each entry has the properties
# callers read: id, name, tenantId (the tenant asked when Az gives none),
# homeTenantId and state.
function Get-RdaTenantSubscriptions
{
    param([Parameter(Mandatory = $true)][string]$Tenant, [System.Collections.Generic.List[string]]$Problems)
    $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $List = [System.Collections.Generic.List[object]]::new()
    # A list that cannot be read (an error that ends the call, its time limit, or
    # the network wait given up) is an empty list. The errors the call went on past
    # (-Errors) keep the subscriptions it did list. Each error is logged and added,
    # as text, to -Problems, so the caller can tell a list that failed from one
    # that is empty.
    # A list that failed for the network only in a warning throws too (-Warnings). It
    # asks the sign-in address for a token of the tenant first (-HostUri).
    $ListErrors = [System.Collections.Generic.List[object]]::new()
    $Found = try { @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Parameters @{ TenantId = $Tenant; WarningAction = 'SilentlyContinue' } -Warnings ([System.Collections.Generic.List[object]]::new()) -Errors $ListErrors -Activity 'the subscription list' -HostUri (Get-RdaSignInUri)) }
    catch { $ListErrors.Add($_); @() }
    foreach ($ListError in $ListErrors)
    {
        $Text = if ($ListError -is [System.Management.Automation.ErrorRecord]) { [string]$ListError.Exception.Message } else { [string]$ListError }
        Write-Log -Message ('Could not list the subscriptions of tenant {0}: {1}' -f [string]($Tenant), [string]($Text)) -Severity 'Error'
        if ($null -ne $Problems) { $Problems.Add($Text) }
    }
    foreach ($Sub in $Found)
    {
        if ($null -eq $Sub -or [string]::IsNullOrWhiteSpace([string]$Sub.Id)) { continue }
        if (-not $Seen.Add([string]$Sub.Id)) { continue }
        $List.Add([pscustomobject][ordered]@{
                id           = [string]$Sub.Id
                name         = [string]$Sub.Name
                tenantId     = $(if ([string]::IsNullOrWhiteSpace([string]$Sub.TenantId)) { $Tenant } else { [string]$Sub.TenantId })
                homeTenantId = [string]$Sub.HomeTenantId
                state        = [string]$Sub.State
            })
    }
    return $List.ToArray()
}

function Get-AzPsSignedInTenant
{
    try
    {
        $Ctx = Get-AzContext -ErrorAction Stop
        if ($null -eq $Ctx -or $null -eq $Ctx.Account) { return $null }
        return $Ctx.Tenant.Id
    }
    catch
    {
        return $null
    }
}

# What a silent token check for tenant $Tenant (the context's tenant when
# $Tenant is empty) found. The check is Get-AzAccessToken, which needs no
# person and has no time limit of its own
# (https://learn.microsoft.com/en-us/powershell/module/az.accounts/get-azaccesstoken),
# run with a time limit and the network wait (Invoke-RdaBoundedAzCall). With
# -NoNetworkWait it is one try with the same time limit and no network wait
# (Invoke-RdaBoundedCommand): the check a failed subscription makes
# (Get-RdaSignInLoss), which must not cost minutes per subscription. Kind:
#  'Ok'         a token came back, with no warning but the known harmless ones;
#  'Unanswered' no answer came: the check ran out of its time limit, or the
#               network did not carry it, after the waits of the bounded call
#               when it makes them (Test-RdaBoundedTimeout, Test-RdaNetworkFailure),
#               also when the cmdlet said so only in a warning;
#  'Refused'    any other failure: an error, a warning, or no token.
# Text is the error or the warnings, for the caller to read. Failure is the
# exception of a check that threw ($null otherwise), for its error fields.
# ExpiresOn is when the token that came back expires, when the token says
# ($null otherwise).
# Get-AzAccessToken in this configuration emits a non-terminating warning
# instead of throwing on token-acquisition failure, so we capture warnings
# explicitly and treat any warning as a failure signal in addition to
# catching outright exceptions. We DO NOT treat the Az.Accounts 4.x
# deprecation banner as a failure - that warning fires on every successful
# call now that the SecureString-output cmdlet is the recommended path,
# and ignoring it lets users on the new module version skip re-auth.
function Get-AzPsTokenProbe
{
    param([string]$Tenant, [switch]$NoNetworkWait)
    $Warnings = [System.Collections.Generic.List[object]]::new()
    $Parameters = @{}
    if (-not [string]::IsNullOrWhiteSpace($Tenant)) { $Parameters['TenantId'] = $Tenant }
    try
    {
        $Token = if ($NoNetworkWait) { Invoke-RdaBoundedCommand -CommandName 'Get-AzAccessToken' -Parameters $Parameters -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph) -Warnings $Warnings }
        else
        {
            Invoke-RdaBoundedAzCall -CommandName 'Get-AzAccessToken' -Parameters $Parameters -Warnings $Warnings -Activity 'a token check' -HostUri (Get-RdaSignInUri)
        }
    }
    catch
    {
        $Failure = $_.Exception
        $Kind = if ((Test-RdaBoundedTimeout -Exception $Failure) -or (Test-RdaNetworkFailure -Exception $Failure)) { 'Unanswered' } else { 'Refused' }
        return [pscustomobject]@{ Kind = $Kind; Text = [string]$Failure.Message; Failure = $Failure; ExpiresOn = $null }
    }
    # Filter out known-benign warnings before deciding the call failed.
    # Az.Accounts >= 4.x emits a deprecation banner about the plain-string
    # output every time the cmdlet returns successfully; treating that as
    # failure forces users to re-authenticate every run.
    $RealWarnings = @($Warnings | Where-Object {
            $Msg = $_.Message
            -not (
                $Msg -match 'Get-AzAccessToken\s*:?\s*Upcoming breaking changes' -or
                $Msg -match 'AsSecureString' -or
                $Msg -match 'plain string token output is deprecated'
            )
        })
    $WarningText = [string](@($RealWarnings | ForEach-Object { [string]$_.Message }) -join ' ')
    # Without the network wait a network failure can still come back as a warning.
    if (Test-RdaNetworkWarningText -Text $WarningText) { return [pscustomobject]@{ Kind = 'Unanswered'; Text = $WarningText; Failure = $null; ExpiresOn = $null } }
    if ($RealWarnings.Count -gt 0) { return [pscustomobject]@{ Kind = 'Refused'; Text = $WarningText; Failure = $null; ExpiresOn = $null } }
    if ($null -eq $Token -or [string]::IsNullOrWhiteSpace($Token.Token)) { return [pscustomobject]@{ Kind = 'Refused'; Text = 'no token came back'; Failure = $null; ExpiresOn = $null } }
    $ExpiresOn = $null
    if ($null -ne $Token.PSObject.Properties['ExpiresOn'] -and $null -ne $Token.ExpiresOn)
    {
        try { $ExpiresOn = [System.DateTimeOffset]$Token.ExpiresOn } catch { $ExpiresOn = $null }
    }
    return [pscustomobject]@{ Kind = 'Ok'; Text = ''; Failure = $null; ExpiresOn = $ExpiresOn }
}

# Probe whether Az PowerShell can silently acquire a token for $TenantID
# (Get-AzPsTokenProbe gives a token).
function Test-AzPsTokenSilent
{
    param([Parameter(Mandatory = $true)][string]$Tenant)
    return ((Get-AzPsTokenProbe -Tenant $Tenant).Kind -eq 'Ok')
}

# The host of the Microsoft Entra sign-in address of the context's cloud: its
# ActiveDirectoryAuthority, login.microsoftonline.com in the public cloud and
# another host in Azure China or Azure Government
# (https://learn.microsoft.com/en-us/powershell/module/az.accounts/get-azenvironment).
# Get-AzContext reads this process's context and asks no service. With no
# context that names one, the public cloud's, said as such.
function Get-RdaSignInAddress
{
    $Context = try { Get-AzContext -ErrorAction Stop } catch { $null }
    $Authority = $null
    if ($null -ne $Context -and $null -ne $Context.PSObject.Properties['Environment'] -and $null -ne $Context.Environment -and $null -ne $Context.Environment.PSObject.Properties['ActiveDirectoryAuthority'])
    {
        $Authority = [string]$Context.Environment.ActiveDirectoryAuthority
    }
    $Uri = $null
    if (-not [string]::IsNullOrWhiteSpace($Authority) -and [System.Uri]::TryCreate($Authority, [System.UriKind]::Absolute, [ref]$Uri)) { return $Uri.Host }
    return 'login.microsoftonline.com in the public cloud'
}

# The root address of that host, for the network wait of a token check or of a
# switch of the context, which can need a new token (-HostUri of
# Invoke-RdaBoundedAzCall): a token is asked of the sign-in address, not of Azure
# Resource Manager. Empty when the context names no host: Get-RdaSignInAddress then
# gives a sentence. Empty too for a managed identity: its tokens come from an
# endpoint on the machine itself
# (https://learn.microsoft.com/en-us/entra/identity/managed-identities-azure-resources/how-to-use-vm-token).
function Get-RdaSignInUri
{
    $Context = try { Get-AzContext -ErrorAction Stop } catch { $null }
    if ($null -ne $Context -and $null -ne $Context.PSObject.Properties['Account'] -and $null -ne $Context.Account -and $null -ne $Context.Account.PSObject.Properties['Type'] -and [string]$Context.Account.Type -eq 'ManagedService') { return '' }
    $SignInHost = Get-RdaSignInAddress
    if ([System.Uri]::CheckHostName($SignInHost) -eq [System.UriHostNameType]::Unknown) { return '' }
    return ('https://{0}/' -f $SignInHost)
}

# The stop line for a silent token check that got no answer (Get-AzPsTokenProbe
# Kind 'Unanswered') while the network wait still found Azure: no sign-in is
# started, since a sign-in asks the same sign-in address for its token and
# Connect-AzAccount has no time limit
# (https://learn.microsoft.com/en-us/powershell/module/az.accounts/connect-azaccount).
# -AfterSignIn: the check after the run's one sign-in, which starts no second one.
# A direct run names its own command ($Global:RdaDirectRun).
function Get-RdaSignInUnansweredLine
{
    param([string]$Tenant, [switch]$AfterSignIn)
    $Again = if ([bool](Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { 'run the same ResourceInventory.ps1 command again' } else { 'run the same command again' }
    $What = if ($AfterSignIn) { 'after the sign-in got no answer in time, so the sign-in cannot be checked and no second sign-in is started' } else { 'got no answer in time, so no sign-in is started (it would wait on the same sign-in address with no time limit)' }
    return ("Az PowerShell: the token check for tenant {0} {1}; stopping. Check that this machine reaches the Microsoft Entra sign-in address ({2}) through its proxy and firewall, then {3}." -f [string]($Tenant), $What, (Get-RdaSignInAddress), $Again)
}

# The time limit of a sign-in that needs no person (Connect-AzAccount
# -ServicePrincipal or -Identity), and of its reconnect: 600 s, the length of the
# whole network wait (Wait-RdaNetworkRecovery). Such a sign-in asks for a token
# and lists the subscriptions the identity sees to fill its contexts (25 of them by
# default: -MaxContextPopulation,
# https://learn.microsoft.com/en-us/powershell/module/az.accounts/connect-azaccount),
# a few calls that each take seconds while the service answers. A slow one (a
# principal that sees very many subscriptions, a slow managed identity endpoint)
# stays far under the limit; one still running after 10 minutes waits on an answer
# that is not coming. The bounded call tries it at most twice
# (Invoke-RdaBoundedAzCall), so a sign-in that never answers stops the run after
# about 20 minutes, and after about 30 when the sign-in address does not answer the
# wait between the two tries either (docs/network-resilience.md).
function Get-RdaUnattendedSignInSeconds
{
    return 600
}

# A person's sign-in ($Parameters for Connect-AzAccount): a browser, the Windows
# sign-in window or a device code. It has no time limit. In a run with -Obfuscate the Az module asks for no
# subscription, since its list shows real names and ids next to each other; that
# setting is changed for this process only and put back after the sign-in. Of its
# other lines the run shows the warnings, with tokens, and the ones that hold a web
# address, which is where the device code stands. Each is shown as it comes: the
# person needs the code while the sign-in waits.
# Throws what the sign-in throws.
# https://learn.microsoft.com/en-us/powershell/azure/authenticate-interactive
# https://learn.microsoft.com/en-us/powershell/module/az.accounts/update-azconfig
function Invoke-RdaPersonSignIn
{
    param([Parameter(Mandatory = $true)][hashtable]$Parameters)
    if ($null -eq (Get-RdaMaskedScreen)) { Connect-AzAccount @Parameters -ErrorAction Stop | Out-Null; return }
    $ListOff = $false
    try
    {
        $Before = Get-AzConfig -LoginExperienceV2 -Scope Process -ErrorAction Stop | Select-Object -First 1
        $null = Update-AzConfig -LoginExperienceV2 Off -Scope Process -WarningAction SilentlyContinue -ErrorAction Stop
        $ListOff = $true
    }
    catch { Write-Verbose ('This version of Az.Accounts has no list to turn off: {0}' -f $_.Exception.Message) }
    try
    {
        Connect-AzAccount @Parameters -ErrorAction Stop 3>&1 6>&1 |
            Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] -or [string]$_.MessageData -match 'https?://' } |
            Write-RdaRelayed -PassThru | Out-Null
    }
    finally
    {
        if ($ListOff)
        {
            try
            {
                if ($null -ne $Before) { $null = Update-AzConfig -LoginExperienceV2 $Before.Value -Scope Process -WarningAction SilentlyContinue -ErrorAction Stop }
                else { $null = Clear-AzConfig -LoginExperienceV2 -Scope Process -WarningAction SilentlyContinue -ErrorAction Stop }
            }
            catch { Write-Verbose ('The sign-in setting of this session was not put back: {0}' -f $_.Exception.Message) }
        }
    }
}

# A sign-in or reconnect that needs no person ($Parameters for Connect-AzAccount
# with ServicePrincipal or Identity), with its time limit
# (Get-RdaUnattendedSignInSeconds) and the network wait. It sets this process's
# context, so it is not handed this runspace's context (-ChangesProcessContext).
# A service principal asks the sign-in address of the public cloud, whatever the
# context says: the sign-in names no -Environment, which is then AzureCloud
# (ConnectAzureRmAccount.BeginProcessing,
# https://github.com/Azure/azure-powershell/blob/main/src/Accounts/Accounts/Account/ConnectAzureRmAccount.cs).
# A managed identity asks an endpoint on the machine itself, so the wait asks Azure
# Resource Manager only.
# Throws what the sign-in throws, and the time limit.
function Invoke-RdaUnattendedSignIn
{
    param([Parameter(Mandatory = $true)][hashtable]$Parameters, [string]$Activity = 'the sign-in')
    $SignInUri = if ($Parameters.ContainsKey('ServicePrincipal')) { 'https://login.microsoftonline.com/' } else { '' }
    $null = Invoke-RdaBoundedAzCall -CommandName 'Connect-AzAccount' -Parameters $Parameters -ChangesProcessContext -Activity $Activity -TimeoutSeconds (Get-RdaUnattendedSignInSeconds) -HostUri $SignInUri
}

# A sign-in that runs out during a long run of Run-AllSubscriptions.ps1 (its
# refresh token expired or revoked, a sign-in frequency rule, MFA asked again, a
# client secret expired or removed): every later subscription would fail the same
# way, so the run collects no more of them (Get-RdaSignInLoss). Each of them gets
# one fixed reason, so the run can tell this stop from a failure of the
# subscription itself. The one whose collection met it is not counted either;
# when it already had a retry-list entry, that entry keeps its count, with its
# own error (-Failure) and the same words added.
function Get-RdaSignInLostReason
{
    param([string]$Failure)
    $Tail = 'the sign-in to Azure ran out and cannot be renewed without you, so no more subscriptions were started; sign in again, then run the command this run prints at its end'
    if ([string]::IsNullOrWhiteSpace($Failure)) { return ('not collected: ' + $Tail) }
    return ('{0} (when it failed, {1})' -f $Failure.Trim(), $Tail)
}

# $true when $Text reads as a sign-in that only a person can renew, for a
# refused token check whose exceptions name no error field (a check that failed
# as a warning, or with a message only; Get-RdaSignInLostKind reads the fields
# first): the OAuth error names (interaction_required, invalid_grant, and
# invalid_client for a client secret that expired or was removed), the sign-in
# library's exception for a person to act (MsalUiRequiredException:
# https://learn.microsoft.com/en-us/entra/msal/dotnet/advanced/exceptions/msal-error-handling),
# Az PowerShell's words "User interaction is required" and "credentials have not
# been set up or have expired" (the second is the text Az puts before a failed
# token request, whatever its cause, and it asks for Connect-AzAccount), and, as
# hints, the Microsoft Entra codes of an expired or revoked sign-in, MFA asked
# again, a sign-in frequency rule, an expired or wrong client secret, a disabled
# account, an expired password, a void session or a Conditional Access block
# (AADSTS50076, 50078, 50079, 50133, 50173, 70043, 700082, 7000222, 7000215, 50057,
# 50055, 50132, 53003:
# https://learn.microsoft.com/en-us/entra/identity-platform/reference-error-codes).
# That page says codes and texts can change and the `error` field is the one to
# react to, which is why the fields are read first.
function Test-RdaSignInLostText
{
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text -match 'interaction_required|interaction (is )?required|invalid_grant|invalid_client|MsalUiRequiredException|credentials have not been set up or have expired|AADSTS(50076|50078|50079|50133|50173|70043|700082|7000222|7000215|50057|50055|50132|53003)\b')
}

# Why the sign-in of this process cannot give a token without a person, read from
# a token check that was refused (Get-AzPsTokenProbe Kind 'Refused'), or $null
# when the refusal is not that. Microsoft Entra says to react to the OAuth `error`
# field of its answer and never to its text
# (https://learn.microsoft.com/en-us/entra/identity-platform/reference-error-codes),
# and the sign-in library keeps that field as ErrorCode, "the code you can rely on
# for exception handling"
# (https://learn.microsoft.com/en-us/dotnet/api/microsoft.identity.client.msalserviceexception).
# So the exceptions of the check are read first: it is a sign-in to renew when one
# of them is the library's MsalUiRequiredException, or names interaction_required,
# invalid_grant or invalid_client (Entra: "the client credentials aren't valid"),
# in ErrorCode or in the "error" of the answer's JSON (ResponseBody). An answer
# with HTTP 429 or a 5xx status is Entra busy, never a sign-in to renew. Only when
# no exception names such a field is the text read (Test-RdaSignInLostText). The
# Entra codes, in the text or in "error_codes", then only pick the advice:
#  'NewSecret'       invalid_client, AADSTS7000222 or 7000215: a new client secret;
#  'AccountDisabled' AADSTS50057: an administrator enables the account;
#  'PasswordExpired' AADSTS50055: a new password;
#  'AccessPolicy'    AADSTS53003: a Conditional Access policy blocks it;
#  'SignInAgain'     any other (an expired or revoked sign-in, MFA, AADSTS50132).
function Get-RdaSignInLostKind
{
    param([Parameter(Mandatory = $true)][object]$Probe)
    if ([string]$Probe.Kind -ne 'Refused') { return $null }
    $Chain = if ($null -ne $Probe.Failure) { @(Get-RdaExceptionChain -Exception $Probe.Failure) } else { @() }
    $Fields = [System.Collections.Generic.List[string]]::new()
    $Codes = [System.Collections.Generic.List[string]]::new()
    $UiRequired = $false
    $Texts = [System.Collections.Generic.List[string]]::new()
    $Texts.Add([string]$Probe.Text)
    foreach ($Ex in $Chain)
    {
        $Props = $Ex.PSObject.Properties
        $Texts.Add([string]$Ex.Message)
        if ($null -ne $Props['StatusCode'] -and $null -ne $Ex.StatusCode)
        {
            $Status = 0
            try { $Status = [int]$Ex.StatusCode } catch { $Status = 0 }
            if ($Status -eq 429 -or $Status -ge 500) { return $null }
        }
        if ($Ex.GetType().Name -eq 'MsalUiRequiredException') { $UiRequired = $true }
        if ($null -ne $Props['ErrorCode'] -and $Ex.ErrorCode -is [string] -and -not [string]::IsNullOrWhiteSpace($Ex.ErrorCode)) { $Fields.Add($Ex.ErrorCode.Trim().ToLowerInvariant()) }
        if ($null -ne $Props['ResponseBody'] -and $Ex.ResponseBody -is [string] -and -not [string]::IsNullOrWhiteSpace($Ex.ResponseBody))
        {
            $Body = try { $Ex.ResponseBody | ConvertFrom-Json -ErrorAction Stop } catch { $null }
            if ($null -ne $Body -and $null -ne $Body.PSObject.Properties['error'] -and $Body.error -is [string] -and -not [string]::IsNullOrWhiteSpace($Body.error)) { $Fields.Add($Body.error.Trim().ToLowerInvariant()) }
            if ($null -ne $Body -and $null -ne $Body.PSObject.Properties['error_codes']) { foreach ($Code in @($Body.error_codes)) { if ($null -ne $Code) { $Codes.Add([string]$Code) } } }
        }
    }
    if ($UiRequired -or $Fields.Count -gt 0)
    {
        if (-not $UiRequired -and @($Fields | Where-Object { @('interaction_required', 'invalid_grant', 'invalid_client') -contains $_ }).Count -eq 0) { return $null }
    }
    elseif (-not (Test-RdaSignInLostText -Text ($Texts -join ' '))) { return $null }
    foreach ($Match in [regex]::Matches(($Texts -join ' '), 'AADSTS([0-9]+)')) { $Codes.Add($Match.Groups[1].Value) }
    if ($Fields -contains 'invalid_client' -or $Codes -contains '7000222' -or $Codes -contains '7000215') { return 'NewSecret' }
    if ($Fields.Count -eq 0 -and -not $UiRequired -and ($Texts -join ' ') -match 'invalid_client') { return 'NewSecret' }
    if ($Codes -contains '50057') { return 'AccountDisabled' }
    if ($Codes -contains '50055') { return 'PasswordExpired' }
    if ($Codes -contains '53003') { return 'AccessPolicy' }
    return 'SignInAgain'
}

# What a failed subscription's token checks know, for one run or one stream
# (Get-RdaSignInLoss): OkUntil, until when a check would read the token the
# last one gave; Unanswered, set once a check got no answer.
function New-RdaSignInCheckState
{
    return [pscustomobject]@{ OkUntil = $null; Unanswered = $false; Checks = 0 }
}

# The loss of the sign-in of this process for $Tenant, { Kind } (Kind as
# Get-RdaSignInLostKind), when a token check made at this point is refused for a
# sign-in only a person can renew; $null otherwise. Never while the network wait
# has given up (Test-RdaNetworkDown): that stop is the network's. A check that got
# no answer is no lost sign-in either.
# What it costs a failed subscription is bounded by $State
# (New-RdaSignInCheckState), kept for the run:
#  - one try with the time limit and no network wait (Get-AzPsTokenProbe
#    -NoNetworkWait): at most 120 s, and a network failure is left to the
#    subscription's own calls, which wait for the network;
#  - once a check got no answer, no later failure in the run makes one, so a
#    sign-in address that does not answer costs that one wait;
#  - after a check that gave a token, no failure makes one until 10 minutes before
#    that token expires: until then a check reads that token from the sign-in
#    library's cache and gives it again, without asking Microsoft Entra
#    (https://learn.microsoft.com/en-us/entra/msal/dotnet/acquiring-tokens/acquire-token-silently),
#    so it could not tell anything new; a sign-in that runs out shows when that
#    token is renewed. Ordinary failures (no role, not found) cost no check then.
function Get-RdaSignInLoss
{
    param([Parameter(Mandatory = $true)][string]$Tenant, [object]$State)
    if (Test-RdaNetworkDown) { return $null }
    if ($null -ne $State)
    {
        if ($State.Unanswered) { return $null }
        if ($null -ne $State.OkUntil -and [System.DateTimeOffset]::UtcNow -lt $State.OkUntil) { return $null }
    }
    $Probe = Get-AzPsTokenProbe -Tenant $Tenant -NoNetworkWait
    if ($null -ne $State)
    {
        $State.Checks++
        $State.OkUntil = $null
        if ($Probe.Kind -eq 'Unanswered') { $State.Unanswered = $true }
        if ($Probe.Kind -eq 'Ok' -and $null -ne $Probe.ExpiresOn) { $State.OkUntil = ([System.DateTimeOffset]$Probe.ExpiresOn).AddMinutes(-10) }
    }
    $Kind = Get-RdaSignInLostKind -Probe $Probe
    if ($null -eq $Kind) { return $null }
    return [pscustomobject]@{ Kind = $Kind }
}

# What to do about a sign-in lost for $Kind (Get-RdaSignInLostKind), one clause
# that names the command: with -DeviceLogin the sign-in command with a device code.
function Get-RdaSignInLostAdvice
{
    param([string]$Kind, [Parameter(Mandatory = $true)][string]$Tenant, [bool]$DeviceLogin)
    $SignIn = if ($DeviceLogin) { "Connect-AzAccount -Tenant $Tenant -UseDeviceAuthentication" } else { "Connect-AzAccount -Tenant $Tenant" }
    switch ($Kind)
    {
        'NewSecret' { return ("The service principal's client secret was refused (it expired or was removed): create a new secret for the app and sign in with it (Connect-AzAccount -ServicePrincipal -Tenant {0})" -f $Tenant) }
        'AccountDisabled' { return ("The account is disabled: an administrator enables it, or sign in with another account ({0})" -f $SignIn) }
        'PasswordExpired' { return ("The account's password has expired: change it, then sign in again ({0})" -f $SignIn) }
        'AccessPolicy' { return ("A Conditional Access policy blocks the sign-in: an administrator allows it for this account and machine, then sign in again ({0})" -f $SignIn) }
        default { return ("Sign in again ({0})" -f $SignIn) }
    }
}

# The one line a run prints when its sign-in ran out (Get-RdaSignInLoss); a
# stream (-Stream) says that stream stops. It names the run that continues this
# one with -Resume, which continues it at any age: a run without -Resume starts
# a new run once this one started more than -ResumeMaxAgeDays ago. Whether a run
# that continues this one is safe is known only at its end (Get-ContinueUnsafe),
# so the line says to start the new run the end names when it names one.
function Get-RdaSignInLostLine
{
    param([Parameter(Mandatory = $true)][string]$Tenant, [string]$Kind = 'SignInAgain', [bool]$DeviceLogin, [switch]$Stream)
    $Who = if ($Stream) { 'this stream collects no more subscriptions' } else { 'this run collects no more subscriptions' }
    return ("ERROR: The sign-in to Azure for tenant {0} ran out and cannot be renewed without you, so {1}; what it collected is kept. {2}, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, unless the end of this run says to start a new run." -f $Tenant, $Who, (Get-RdaSignInLostAdvice -Kind $Kind -Tenant $Tenant -DeviceLogin $DeviceLogin))
}

# The line the wrapper prints when its sign-in gate (Connect-RdaWrapperSession)
# throws: the gate's own lines start with "Az PowerShell" and say what failed and
# what to do, so they get only "ERROR: "; any other error is named an
# authentication failure.
function Get-RdaWrapperSignInErrorLine
{
    param([string]$Message)
    $Text = (Hide-RdaProxySignIn -Text $Message).Trim()
    if ($Text.StartsWith('Az PowerShell', [System.StringComparison]::Ordinal)) { return ('ERROR: ' + $Text) }
    return ('ERROR: Authentication failed. ' + $Text)
}

# The sign-in gate of Run-AllSubscriptions.ps1, before it starts
# ResourceInventory.ps1 for each subscription. An Az PowerShell sign-in that
# is on $TenantID and can still acquire a token silently is reused with no
# prompt (Cloud Shell, a second run). Two things have to be true: the tenant
# alone is not enough, because a context can persist on disk with the right
# tenant but an expired or revoked refresh token (typically Conditional
# Access or MFA), and every data-plane call would then quietly return
# nothing. Otherwise it signs in once (device code with -DeviceLogin) and
# checks the token again; when the token still fails it throws, so the
# wrapper stops instead of prompting a second time or collecting an empty
# inventory. A usable sign-in is never disconnected.
# The token check waits for the network (Invoke-RdaBoundedAzCall). When that
# wait has given up (Test-RdaNetworkDown), no sign-in is started: Connect-AzAccount
# has no time limit and would wait on the same lost network. It throws the
# up-front network stop line (Get-RdaUpFrontNetworkStopLine) instead. A token
# check that got no answer while Azure itself still answered (Kind 'Unanswered')
# starts no sign-in either, before or after the one sign-in: it throws the
# no-answer stop line (Get-RdaSignInUnansweredLine). The sign-in itself, where a
# person signs in, has no time limit (docs/network-resilience.md, Limits).
function Connect-RdaWrapperSession
{
    param([Parameter(Mandatory = $true)][string]$TenantID, [switch]$DeviceLogin)

    $PsTenant = Get-AzPsSignedInTenant
    $Probe = if ($PsTenant -eq $TenantID) { Get-AzPsTokenProbe -Tenant $TenantID } else { $null }
    if ($null -ne $Probe -and $Probe.Kind -eq 'Ok')
    {
        Write-Host ("Existing session detected for tenant {0} (token probe ok); skipping interactive login." -f $TenantID) -ForegroundColor Green
        return
    }
    if (Test-RdaNetworkDown) { throw (Get-RdaUpFrontNetworkStopLine) }
    if ($null -ne $Probe -and $Probe.Kind -eq 'Unanswered') { throw (Get-RdaSignInUnansweredLine -Tenant $TenantID) }

    if ($null -eq $PsTenant)
    {
        Write-Host "Az PowerShell is not signed in; authenticating..." -ForegroundColor Cyan
    }
    elseif ($PsTenant -ne $TenantID)
    {
        Write-Host ("Az PowerShell is signed in to tenant {0}; switching to {1}..." -f $PsTenant, $TenantID) -ForegroundColor Cyan
    }
    else
    {
        Write-Host ("Az PowerShell session for tenant {0} cannot acquire a token silently (likely expired or CA/MFA-gated); re-authenticating..." -f $TenantID) -ForegroundColor Cyan
    }

    # As a direct run does: with no console to sign in from (a scheduled task,
    # CI, stdin redirected), stop instead of opening a browser.
    if (-not $DeviceLogin -and -not (Test-RdaInteractiveSession))
    {
        throw ("Az PowerShell: no usable sign-in for tenant {0}, and this session has no console to sign in from (non-interactive); stopping instead of opening a browser. Run 'Connect-AzAccount -Tenant {0}' before the run, or pass -DeviceLogin." -f $TenantID)
    }
    # A sign-in that fails (cancelled, MFA not completed, a Conditional Access
    # rule) is not tried again; the error says what to do next. One the network
    # did not carry (Test-RdaNetworkFailure) says to check the network instead.
    try
    {
        $SignInArgs = @{ Tenant = $TenantID }
        if ($DeviceLogin) { $SignInArgs.UseDeviceAuthentication = $true }
        Invoke-RdaPersonSignIn -Parameters $SignInArgs
    }
    catch
    {
        $Why = ([string]$_.Exception.Message).Trim()
        if (-not $Why.EndsWith('.')) { $Why += '.' }
        if (Test-RdaNetworkFailure -Exception $_.Exception)
        {
            throw ("Az PowerShell: the sign-in to tenant {0} did not reach Microsoft Entra: {1} Check that this machine reaches the Microsoft Entra sign-in address ({2}) through its proxy and firewall, then run the same command again." -f $TenantID, $Why, (Get-RdaSignInAddress))
        }
        throw ("Az PowerShell: sign-in to tenant {0} failed: {1} Sign in yourself with 'Connect-AzAccount -Tenant {0}' (complete any MFA or Conditional Access prompt), or pass -DeviceLogin to sign in with a device code, then run the same command again." -f $TenantID, $Why)
    }

    $After = Get-AzPsTokenProbe -Tenant $TenantID
    if ($After.Kind -eq 'Ok') { return }
    if (Test-RdaNetworkDown) { throw (Get-RdaUpFrontNetworkStopLine) }
    if ($After.Kind -eq 'Unanswered') { throw (Get-RdaSignInUnansweredLine -Tenant $TenantID -AfterSignIn) }
    throw ("Az PowerShell sign-in to tenant {0} did not give a usable token; stopping instead of prompting again. Run 'Connect-AzAccount -Tenant {0}' yourself, complete any MFA or Conditional Access prompt, then re-run (or pass -DeviceLogin)." -f $TenantID)
}

# The per-subscription count line, shared by the wrapper, the stream worker and
# a direct run. $Collected is the rows kept (@($Global:Resources).Count);
# $Skipped is the network rows left out of the pull ($null when the count
# query failed, 0 with -IncludeNetworkResources). Kind:
#   Empty       - nothing collected and nothing known to be skipped. The
#                 caller keeps its own empty-subscription warning (a
#                 permission gap or a really empty subscription).
#   NetworkOnly - nothing collected, but network rows were skipped. Not a
#                 warning: the subscription only holds skipped types.
#   Collected   - rows were collected.
function Get-RdaResourceCountMessage
{
    param(
        [Parameter(Mandatory = $true)][long]$Collected,
        [AllowNull()]$Skipped,
        [System.Collections.IDictionary]$SkippedByType
    )

    $SkippedCount = if ($null -eq $Skipped) { [long]0 } else { [long]$Skipped }
    $Noun = if ($SkippedCount -eq 1) { 'network resource' } else { 'network resources' }

    if ($Collected -le 0 -and $SkippedCount -le 0)
    {
        return [pscustomobject]@{ Kind = 'Empty'; Text = $null }
    }

    if ($Collected -le 0)
    {
        $Parts = @()
        if ($null -ne $SkippedByType -and $SkippedByType.Count -gt 0)
        {
            $Parts = @($SkippedByType.GetEnumerator() |
                    Sort-Object -Property @{ Expression = { [long]$_.Value }; Descending = $true }, @{ Expression = { [string]$_.Key }; Descending = $false } |
                    ForEach-Object { '{0:N0} {1}' -f [long]$_.Value, ([string]$_.Key -replace '^(?i)microsoft\.network/', '') })
        }
        $Split = if ($Parts.Count -gt 0) { ' (' + ($Parts -join ', ') + ')' } else { '' }
        $Text = '0 resources collected. {0:N0} {1} skipped{2}. Network costs still come from the consumption data.' -f $SkippedCount, $Noun, $Split
        return [pscustomobject]@{ Kind = 'NetworkOnly'; Text = $Text }
    }

    $Text = 'Resources collected: {0:N0}' -f $Collected
    if ($SkippedCount -gt 0) { $Text += ' ({0:N0} {1} skipped)' -f $SkippedCount, $Noun }
    return [pscustomobject]@{ Kind = 'Collected'; Text = $Text }
}

# ---------------------------------------------------------------------------
# Microsoft.Insights provider check for -UseBatchMetrics.
#
# The Azure Monitor batch API (metrics:getBatch) answers 403 on a subscription
# where the Microsoft.Insights resource provider is not registered. Only with
# -UseBatchMetrics, the preflight reads the provider's state on every
# subscription in scope (a read, which Reader allows). When some are not
# registered it lists them and asks once whether to register them. Only a "y"
# registers; registering needs the /register/action permission, which the
# Contributor and Owner roles include (Microsoft docs: Azure resource providers
# and types). A "n", no answer (no console) or a failed register leaves those
# subscriptions on the one-call-per-resource metrics path, with the command
# that registers it printed, so no metrics are lost. The wait for a started
# registration is bounded by one shared deadline; nothing loops past it.
# ---------------------------------------------------------------------------

# The ARM API version used to read and register a resource provider.
function Get-RdaInsightsProviderApiVersion
{
    return '2021-04-01'
}

# The command a person runs to register Microsoft.Insights on one subscription.
function Get-RdaInsightsRegisterCommand
{
    param([Parameter(Mandatory = $true)][string]$SubscriptionId)
    return ('Set-AzContext -Subscription {0}; Register-AzResourceProvider -ProviderNamespace Microsoft.Insights' -f $SubscriptionId)
}

# The registration state of Microsoft.Insights on one subscription:
# 'Registered', 'NotRegistered', 'Registering', 'Unregistering', or 'Unknown'
# when the state could not be read (the error is in Error).
function Get-RdaInsightsProviderState
{
    param([Parameter(Mandatory = $true)][string]$SubscriptionId, [int]$MaxRetries = 3)

    $Path = '/subscriptions/{0}/providers/Microsoft.Insights?api-version={1}' -f $SubscriptionId, (Get-RdaInsightsProviderApiVersion)
    try
    {
        $Read = Invoke-RoleCheckGet -Path $Path -MaxRetries $MaxRetries
    }
    catch
    {
        return [pscustomobject]@{ SubscriptionId = $SubscriptionId; State = 'Unknown'; Error = [string]$_.Exception.Message }
    }
    if ($null -ne $Read.Error -or $null -eq $Read.Body)
    {
        return [pscustomobject]@{ SubscriptionId = $SubscriptionId; State = 'Unknown'; Error = [string]$Read.Error }
    }
    $State = [string]$Read.Body.registrationState
    if ([string]::IsNullOrEmpty($State)) { $State = 'Unknown' }
    return [pscustomobject]@{ SubscriptionId = $SubscriptionId; State = $State; Error = $null }
}

# Starts the registration of Microsoft.Insights on one subscription. Returns
# $null when Azure took it, or the error text.
function Register-RdaInsightsProvider
{
    param([Parameter(Mandatory = $true)][string]$SubscriptionId)

    $Path = '/subscriptions/{0}/providers/Microsoft.Insights/register?api-version={1}' -f $SubscriptionId, (Get-RdaInsightsProviderApiVersion)
    try
    {
        $Response = Invoke-RdaBoundedAzCall -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'POST'; Path = $Path } -Activity 'the Microsoft.Insights registration'
        $Status = [int]$Response.StatusCode
        if ($Status -ge 200 -and $Status -lt 300) { return $null }
        $Code = ''
        try { $Code = [string](([string]$Response.Content | ConvertFrom-Json -ErrorAction Stop).error.code) } catch { $Code = '' }
        return ('HTTP {0}{1}' -f $Status, $(if ($Code) { ' ' + $Code } else { '' }))
    }
    catch
    {
        return [string]$_.Exception.Message
    }
}

# The preflight. Reads every subscription's state, asks once for those not
# registered, registers on "y" and waits for them on one deadline. Returns
# { Registered; NotRegistered; Asked; Answer }: Registered holds the ids that
# batch may use (registered, or whose state could not be read, so the batch
# call decides and falls back on its own), NotRegistered the ids that stay on
# the per-call path. $Interactive, $ReadAnswer, $DeadlineSeconds and
# $PollSeconds are there for tests.
function Invoke-RdaInsightsProviderPreflight
{
    param(
        [string[]]$SubscriptionIds,
        [Nullable[bool]]$Interactive = $null,
        [scriptblock]$ReadAnswer = { param($Prompt) Read-Host -Prompt $Prompt },
        [int]$DeadlineSeconds = 60,
        [int]$PollSeconds = 10
    )

    $Ids = @($SubscriptionIds | Where-Object { -not [string]::IsNullOrEmpty($_) } | Sort-Object -Unique)
    $Result = [pscustomobject]@{ Registered = [System.Collections.Generic.List[string]]::new(); NotRegistered = [System.Collections.Generic.List[string]]::new(); Asked = $false; Answer = $null }
    if ($Ids.Count -eq 0) { return $Result }
    if ($null -eq $Interactive) { $Interactive = Test-RdaInteractiveSession }

    Write-Host ('-UseBatchMetrics: checking the Microsoft.Insights resource provider on {0} subscription(s)...' -f $Ids.Count) -ForegroundColor Cyan
    $Missing = [System.Collections.Generic.List[object]]::new()
    # Already being registered (by someone else, or an earlier run): nothing to
    # ask; it joins the shared wait below.
    $AlreadyRegistering = [System.Collections.Generic.List[string]]::new()
    foreach ($Id in $Ids)
    {
        $Read = Get-RdaInsightsProviderState -SubscriptionId $Id
        if ($Read.State -eq 'Registered')
        {
            $Result.Registered.Add($Id)
        }
        elseif ($Read.State -eq 'Unknown')
        {
            # Not readable: the batch call is tried and falls back by itself.
            Write-Host ('  Could not read the Microsoft.Insights state of subscription {0} ({1}); its metrics batch is tried and falls back to one call per resource if Azure refuses it.' -f $Id, $Read.Error) -ForegroundColor Yellow
            $Result.Registered.Add($Id)
        }
        elseif ($Read.State -eq 'Registering')
        {
            $AlreadyRegistering.Add($Id)
        }
        else
        {
            $Missing.Add($Read)
        }
    }
    if ($Missing.Count -eq 0 -and $AlreadyRegistering.Count -eq 0)
    {
        Write-Host '  Microsoft.Insights is registered on every subscription in scope.' -ForegroundColor DarkGray
        return $Result
    }
    $Waiting = [System.Collections.Generic.List[string]]::new()
    foreach ($Id in $AlreadyRegistering)
    {
        Write-Host ('  Microsoft.Insights is being registered on subscription {0}; waiting for it.' -f $Id) -ForegroundColor DarkGray
        $Waiting.Add($Id)
    }

    $Answer = $null
    $Answered = $false
    if ($Missing.Count -gt 0)
    {
        Write-Host ('  Microsoft.Insights is not registered on {0} subscription(s); the metrics batch API needs it:' -f $Missing.Count) -ForegroundColor Yellow
        foreach ($Entry in $Missing) { Write-Host ('    {0} ({1})' -f $Entry.SubscriptionId, $Entry.State) -ForegroundColor Yellow }
        if ($Interactive)
        {
            $Result.Asked = $true
            # Under pwsh -NonInteractive with a terminal attached, Read-Host writes an
            # error instead of asking. With errors stopping here, that is caught and
            # read as "no one can answer".
            $SavedPreference = $ErrorActionPreference
            $ErrorActionPreference = 'Stop'
            try
            {
                $Answer = [string](& $ReadAnswer ('Register Microsoft.Insights on these {0} subscription(s) now? [Y/N]' -f $Missing.Count))
                $Answered = $true
            }
            catch
            {
                $Answer = $null
            }
            finally
            {
                $ErrorActionPreference = $SavedPreference
            }
            $Result.Answer = $Answer
        }
    }

    $ToRegister = @()
    if ($Missing.Count -gt 0 -and $Answer -notmatch '^\s*(y|yes)\s*$')
    {
        $Why = if ($Answered) { 'Not registering.' } else { 'No one can answer a prompt in this session, so nothing is registered.' }
        Write-Host ('  {0} Their metrics are collected with one call per resource, so none are lost. To register it later (needs Contributor or Owner), run per subscription:' -f $Why) -ForegroundColor Yellow
        foreach ($Entry in $Missing)
        {
            Write-Host ('    ' + (Get-RdaInsightsRegisterCommand -SubscriptionId $Entry.SubscriptionId)) -ForegroundColor Yellow
            $Result.NotRegistered.Add($Entry.SubscriptionId)
        }
    }
    else
    {
        $ToRegister = @($Missing)
    }

    # Start every registration first, then wait for all of them on one deadline.
    foreach ($Entry in $ToRegister)
    {
        $RegisterError = Register-RdaInsightsProvider -SubscriptionId $Entry.SubscriptionId
        if ($null -eq $RegisterError)
        {
            $Waiting.Add($Entry.SubscriptionId)
        }
        else
        {
            Write-Host ('  Could not register Microsoft.Insights on subscription {0} ({1}). Registering needs the /register/action permission, which the Contributor and Owner roles include. Its metrics are collected with one call per resource.' -f $Entry.SubscriptionId, $RegisterError) -ForegroundColor Yellow
            $Result.NotRegistered.Add($Entry.SubscriptionId)
        }
    }

    $Deadline = (Get-Date).AddSeconds([math]::Max(0, $DeadlineSeconds))
    # Every read checks the time first, so the wait ends at the deadline however many
    # subscriptions there are; a read while waiting is not retried (a failed one means
    # not registered yet).
    while ($Waiting.Count -gt 0 -and (Get-Date) -lt $Deadline)
    {
        for ($Idx = $Waiting.Count - 1; $Idx -ge 0 -and (Get-Date) -lt $Deadline; $Idx--)
        {
            if ((Get-RdaInsightsProviderState -SubscriptionId $Waiting[$Idx] -MaxRetries 0).State -eq 'Registered')
            {
                Write-Host ('  Microsoft.Insights is now registered on subscription {0}.' -f $Waiting[$Idx]) -ForegroundColor Green
                $Result.Registered.Add($Waiting[$Idx])
                $Waiting.RemoveAt($Idx)
            }
        }
        $Left = ($Deadline - (Get-Date)).TotalSeconds
        if ($Waiting.Count -eq 0 -or $Left -le 0) { break }
        # Never sleep past the deadline.
        Start-Sleep -Milliseconds ([int]([math]::Max(0, [math]::Min($PollSeconds, $Left)) * 1000))
    }
    foreach ($Id in $Waiting)
    {
        Write-Host ('  Microsoft.Insights is still not registered on subscription {0} after {1} s; its metrics are collected with one call per resource this run. A later run finds it registered and uses the batch API.' -f $Id, $DeadlineSeconds) -ForegroundColor Yellow
        $Result.NotRegistered.Add($Id)
    }
    return $Result
}

# =============================================================================
# The metrics request estimate: one line before a run collects.
#
# Run-AllSubscriptions.ps1 prints, beside its Parallelism line, about how many
# Azure Monitor requests the metrics step will send for the subscriptions the
# run collects, and for a big estate suggests -UseBatchMetrics. It only tells:
# it never turns the switch on, asks nothing of the person, registers nothing
# and changes nothing the run collects. A count that cannot be made leaves the
# line out and says why with one Write-Verbose line, which holds no text of
# Azure's (Get-RdaMetricsEstimateCause); the run goes on as without it.
#
# The numbers come from the metrics step itself: one Resource Graph query for
# each 1,000 subscriptions counts the resources of the metric types by the
# fields the type lists of Extension/Metrics.ps1 read; each count becomes one
# stand-in resource, and Metrics.ps1 -Task Estimate runs its own lists,
# grouping and batch plan on them. "About": what a run sends also depends on
# what the count cannot know (resources made or removed meanwhile, requests
# sent again one metric at a time); a batch request that Azure refuses, or
# that still fails after its retries, is sent again one resource at a time (a
# refused token is renewed and tried once first); and a function app on a Flex
# Consumption plan is counted as any other function app (one request either
# way; a batch of its own with -UseBatchMetrics).
# =============================================================================

# The largest subscription's request count above which the line suggests
# -UseBatchMetrics. A first value: no run has yet shown where the per-resource
# path starts to be slow.
function Get-RdaMetricsSuggestThreshold
{
    return 1000
}

# The resource types the metrics step builds definitions for: the type lists of
# Extension/Metrics.ps1 (Tests/MetricsRequestEstimate.Tests.ps1 holds the two
# together). The estimate's query counts only these.
function Get-RdaMetricsResourceTypes
{
    return @(
        'microsoft.compute/virtualmachines', 'microsoft.compute/disks', 'microsoft.sql/servers/databases', 'microsoft.web/sites',
        'microsoft.dbformariadb/servers', 'microsoft.dbforpostgresql/servers', 'microsoft.dbformysql/servers', 'microsoft.dbformysql/flexibleservers',
        'microsoft.dbforpostgresql/flexibleservers', 'microsoft.compute/virtualmachinescalesets', 'microsoft.documentdb/databaseaccounts', 'microsoft.containerregistry/registries'
    )
}

# The estimate's Resource Graph query: one row per subscription, whose Rows are
# 'count|region|type|owner|master|kind' for each group of like resources, and for a
# database '|tier;current tier;HS_' after it (HS_ when a name of its SKU or service
# objective starts so). The
# query decides nothing: it counts by the fields the type lists read (a disk's
# owner, a database named master, the kind of a database or a web app, the SKU of a
# database), and
# Metrics.ps1 decides what each gets. One row per subscription, because Resource
# Graph returns only the first page of a summarize (1000 rows).
function Get-RdaMetricsEstimateQuery
{
    $Types = (@(Get-RdaMetricsResourceTypes) | ForEach-Object { "'{0}'" -f $_ }) -join ','
    return ('resources | where type in~ ({0})' -f $Types) +
    " | extend k = iff(type in~ ('microsoft.sql/servers/databases','microsoft.web/sites'), tolower(tostring(kind)), '')" +
    " | extend o = iff(type =~ 'microsoft.compute/disks' and isnotempty(managedBy), '1', '0')" +
    " | extend m = iff(type =~ 'microsoft.sql/servers/databases' and name =~ 'master', '1', '0')" +
    " | extend h = iff(tostring(sku.name) startswith 'HS_' or tostring(properties.currentSku.name) startswith 'HS_' or tostring(properties.currentServiceObjectiveName) startswith 'HS_', 'HS_', '')" +
    " | extend s = iff(type =~ 'microsoft.sql/servers/databases', strcat('|', tolower(tostring(sku.tier)), ';', tolower(tostring(properties.currentSku.tier)), ';', h), '')" +
    ' | summarize c = count() by subscriptionId, location, type, k, o, m, s' +
    " | summarize Rows = make_list(strcat(tostring(c), '|', location, '|', type, '|', o, '|', m, '|', k, s)) by subscriptionId"
}

# The stand-in resources for the rows of the estimate's query ($Data: objects
# with subscriptionId and Rows): one per entry, with the fields the type lists
# of Extension/Metrics.ps1 read and the entry's count as EstimateWeight. Throws
# when a row is not as the query writes it.
function ConvertTo-RdaMetricsEstimateResource
{
    param([object[]]$Data)
    $StandIns = [System.Collections.Generic.List[object]]::new()
    foreach ($Row in @($Data))
    {
        if ($null -eq $Row) { continue }
        $SubId = if ($null -ne $Row.PSObject.Properties['subscriptionId']) { [string]$Row.subscriptionId } else { '' }
        if ([string]::IsNullOrEmpty($SubId) -or $null -eq $Row.PSObject.Properties['Rows']) { throw [System.IO.InvalidDataException]::new('the answer of Resource Graph is not as the query asks for it') }
        foreach ($Entry in @($Row.Rows))
        {
            $Parts = @(([string]$Entry) -split '\|', 7)
            $Sku = if ($Parts.Count -eq 7) { $Parts[6] } else { ';;' }
            $SkuParts = @($Sku -split ';')
            if ($Parts.Count -lt 6 -or $Sku -notmatch '^[^;|]*;[^;|]*;(HS_)?$' -or $Parts[0] -notmatch '^[1-9]\d{0,17}$' -or $Parts[2] -notmatch '^[^/|]+(/[^/|]+)+$') { throw [System.IO.InvalidDataException]::new('the answer of Resource Graph is not as the query asks for it') }
            $Name = if ($Parts[4] -eq '1') { 'master' } else { 'estimate{0}' -f $StandIns.Count }
            # An ARM id of the type: the provider, then each type part with a name.
            $TypeParts = @($Parts[2] -split '/')
            $Id = '/subscriptions/{0}/resourcegroups/estimate/providers/{1}' -f $SubId, $TypeParts[0]
            for ($At = 1; $At -lt $TypeParts.Count; $At++) { $Id += '/{0}/{1}' -f $TypeParts[$At], $(if ($At -eq $TypeParts.Count - 1) { 'estimate{0}' -f $StandIns.Count } else { 'estimate' }) }
            $StandIns.Add([pscustomobject]@{
                    id             = $Id
                    name           = $Name
                    type           = $Parts[2]
                    kind           = $Parts[5]
                    location       = $Parts[1]
                    resourceGroup  = 'estimate'
                    subscriptionId = $SubId
                    managedBy      = $(if ($Parts[3] -eq '1') { 'estimate' } else { '' })
                    sku            = [pscustomobject]@{ tier = $SkuParts[0]; name = $SkuParts[2] }
                    properties     = [pscustomobject]@{ serverFarmId = $null; currentSku = [pscustomobject]@{ tier = $SkuParts[1] } }
                    EstimateWeight = [long]$Parts[0]
                })
        }
    }
    Write-Output -NoEnumerate -InputObject $StandIns
}

# Why the request count could not be read, for the Write-Verbose line, from
# closed parts only: the error's .NET type name and, each only when the error
# has it, its HTTP status as a number (from Data, or the error's own property), the code of Azure's error answer (kept
# only when the whole code is a letter and then letters and digits) and an
# Entra code (AADSTS and digits) found in its message. Nothing else of the
# error is used: its message, target and details can hold ids and names, and
# no pattern finds every name. One line always: no part can hold a line break.
function Get-RdaMetricsEstimateCause
{
    param([Parameter(Mandatory = $true)][System.Exception]$Exception)
    $Parts = [System.Collections.Generic.List[string]]::new()
    $Parts.Add(($Exception.GetType().Name -replace '[^A-Za-z0-9_]', ''))
    $Status = try { [int]$Exception.Data['RdaStatusCode'] } catch { 0 }
    if ($Status -eq 0) { $Status = try { [int]$Exception.StatusCode } catch { 0 } }
    if ($Status -ge 100 -and $Status -le 599) { $Parts.Add('HTTP {0}' -f $Status) }
    $Code = try { [string]$Exception.Data['RdaErrorCode'] } catch { '' }
    if ($Code -cmatch '\A[A-Za-z][A-Za-z0-9]{2,63}\z') { $Parts.Add($Code) }
    if ([string]$Exception.Message -cmatch 'AADSTS[0-9]{4,7}') { $Parts.Add($Matches[0]) }
    return 'its request count could not be read ({0})' -f ($Parts -join ', ')
}

# The request counts of the metrics step for $SubscriptionIds, before a run
# collects them: { Subscriptions; Skipped }. Subscriptions holds one object per
# subscription that has requests (SubscriptionId, Requests, BatchRequests; see
# Extension/Metrics.ps1 -Task Estimate). Skipped is $null, or why there is no
# count, in this file's own words: Resource Graph lists nothing the metrics
# step asks about, or the count could not be read (Resource Graph could not be
# asked, refused, ran out of its time limit in Invoke-RdaBoundedCommand, or
# answered something else; Get-RdaMetricsEstimateCause). The query is sent once
# per 1000 subscriptions, as the resource count query above, and never again:
# nothing here throws.
function Get-RdaMetricsRequestEstimate
{
    param(
        [string[]]$SubscriptionIds,
        [Parameter(Mandatory = $true)][string]$MetricsScript,
        [int]$BatchSize = 1000
    )
    $Result = [pscustomobject]@{ Subscriptions = @(); Skipped = $null }
    try
    {
        $Ids = @($SubscriptionIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
        if ($Ids.Count -eq 0) { $Result.Skipped = 'no subscription to count'; return $Result }
        $Query = Get-RdaMetricsEstimateQuery
        $Data = [System.Collections.Generic.List[object]]::new()
        for ($Offset = 0; $Offset -lt $Ids.Count; $Offset += $BatchSize)
        {
            $Batch = @($Ids[$Offset..([math]::Min($Offset + $BatchSize, $Ids.Count) - 1)])
            $Payload = @{
                subscriptions = $Batch
                query         = $Query
                options       = @{ resultFormat = 'objectArray'; '$top' = 1000 }
            } | ConvertTo-Json -Depth 4 -Compress
            $Response = Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'POST'; Path = '/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01'; Payload = $Payload } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph)
            $Status = [int]$Response.StatusCode
            if ($Status -lt 200 -or $Status -ge 300)
            {
                # The status and the code of Azure's error answer go with the error; its message does not.
                $Refused = [System.Net.Http.HttpRequestException]::new('Resource Graph refused the query')
                $Refused.Data['RdaStatusCode'] = $Status
                $Refused.Data['RdaErrorCode'] = try { [string]($Response.Content | ConvertFrom-Json).error.code } catch { '' }
                throw $Refused
            }
            $Answer = $Response.Content | ConvertFrom-Json
            if ($null -eq $Answer -or $null -eq $Answer.PSObject.Properties['data']) { throw [System.IO.InvalidDataException]::new('the answer of Resource Graph is not as the query asks for it') }
            # A cut answer would count too little.
            if ($null -ne $Answer.PSObject.Properties['resultTruncated'] -and [string]$Answer.resultTruncated -eq 'true') { throw [System.IO.InvalidDataException]::new('Resource Graph cut its answer short') }
            foreach ($Row in @($Answer.data)) { if ($null -ne $Row) { $Data.Add($Row) } }
        }
        $StandIns = ConvertTo-RdaMetricsEstimateResource -Data $Data.ToArray()
        if ($StandIns.Count -eq 0) { $Result.Skipped = 'Resource Graph lists no resource of the metric types'; return $Result }
        # The type lists read each resource's subscription from -Subscriptions.
        $SubscriptionRows = @($Ids | ForEach-Object { [pscustomobject]@{ id = $_; Name = ''; tenantId = '' } })
        $Counted = @(& $MetricsScript -Task 'Estimate' -Subscriptions $SubscriptionRows -Resources $StandIns.ToArray() | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Requests'] -and [long]$_.Requests -gt 0 })
        if ($Counted.Count -eq 0) { $Result.Skipped = 'Resource Graph lists no resource the metrics step asks Azure Monitor about'; return $Result }
        $Result.Subscriptions = $Counted
    }
    catch
    {
        $Result.Subscriptions = @()
        $Result.Skipped = Get-RdaMetricsEstimateCause -Exception $_.Exception
    }
    return $Result
}

# The estimate line, or $null when no subscription has requests. $Subscriptions
# are the objects of Get-RdaMetricsRequestEstimate. Numbers only: no
# subscription id and no name. Without the switch the line counts the
# per-resource path and, when the largest subscription is over the threshold
# (Get-RdaMetricsSuggestThreshold), the cloud is AzureCloud (the only one the
# batch endpoint is known for) and the batch path sends fewer, it names the
# switch with the batch path's count. With the switch it counts what the run
# will send: the batch path's requests, or the per-resource path's for a
# subscription that cannot batch (another cloud, or left without
# Microsoft.Insights by the preflight: $PerCallSubscriptionIds). A check-only run
# (-PreflightOnly) runs no provider check, so with the switch its line says that
# its number holds if every subscription can send batch requests. Numbers are
# written the same under every culture (1,234).
function Get-RdaMetricsEstimateLine
{
    param(
        [object[]]$Subscriptions,
        [bool]$UseBatchMetrics,
        [string]$Cloud,
        [string[]]$PerCallSubscriptionIds = @(),
        [int]$SubscriptionCount = 0,
        [bool]$CheckOnly = $false
    )
    $Rows = @(@($Subscriptions) | Where-Object { $null -ne $_ -and [long]$_.Requests -gt 0 })
    if ($Rows.Count -eq 0) { return $null }
    $CanBatch = $Cloud -eq 'AzureCloud'
    $PerCall = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($PerCallId in @($PerCallSubscriptionIds)) { if (-not [string]::IsNullOrEmpty([string]$PerCallId)) { [void]$PerCall.Add([string]$PerCallId) } }
    $Counts = @(foreach ($Row in $Rows) { if ($UseBatchMetrics -and $CanBatch -and -not $PerCall.Contains([string]$Row.SubscriptionId)) { [long]$Row.BatchRequests } else { [long]$Row.Requests } })
    $Total = [long]0
    $Largest = [long]0
    foreach ($Count in $Counts) { $Total += $Count; if ($Count -gt $Largest) { $Largest = $Count } }
    $Number = { param([long]$Value) $Value.ToString('N0', [cultureinfo]::InvariantCulture) }
    $Of = if ($SubscriptionCount -gt $Rows.Count) { '{0} of {1} subscriptions' -f (& $Number $Rows.Count), (& $Number $SubscriptionCount) } else { '{0} subscription{1}' -f (& $Number $Rows.Count), $(if ($Rows.Count -eq 1) { '' } else { 's' }) }
    $Line = 'Metrics: about {0} Azure Monitor request{1} in {2} (largest: {3}).' -f (& $Number $Total), $(if ($Total -eq 1) { '' } else { 's' }), $Of, (& $Number $Largest)
    if (-not $UseBatchMetrics -and $CanBatch -and $Largest -gt (Get-RdaMetricsSuggestThreshold))
    {
        $Batch = [long]0
        foreach ($Row in $Rows) { $Batch += [long]$Row.BatchRequests }
        if ($Batch -lt $Total) { $Line += ' Add -UseBatchMetrics to send about {0}.' -f (& $Number $Batch) }
    }
    if ($UseBatchMetrics -and $CanBatch -and $CheckOnly) { $Line += ' This holds if every subscription can send batch requests.' }
    return $Line
}

# Prints the estimate line for the subscriptions a run collects, or says with
# Write-Verbose why there is none. It changes nothing and never throws: the
# run, its exit code and its files are the same with and without it.
function Write-RdaMetricsEstimate
{
    param(
        [string[]]$SubscriptionIds,
        [Parameter(Mandatory = $true)][string]$MetricsScript,
        [bool]$UseBatchMetrics,
        [string[]]$PerCallSubscriptionIds = @(),
        [bool]$CheckOnly = $false,
        # The answers a run that was stopped has kept: they are not asked again,
        # so they are taken off the count.
        [string]$MetricsProgressFolder
    )
    try
    {
        $Ids = @($SubscriptionIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
        if ($Ids.Count -eq 0) { return }
        $Estimate = Get-RdaMetricsRequestEstimate -SubscriptionIds $Ids -MetricsScript $MetricsScript
        if ($null -ne $Estimate.Skipped)
        {
            Write-Verbose ('The "Metrics:" line is left out for the {0} subscription(s) of this run: {1}.' -f $Ids.Count, $Estimate.Skipped)
            return
        }
        if (-not [string]::IsNullOrEmpty($MetricsProgressFolder))
        {
            foreach ($Row in $Estimate.Subscriptions)
            {
                if ($Row.Requests -le 0) { continue }
                $Left = [math]::Max([long]0, [long]$Row.Requests - [long](Get-RdaMetricsProgressRequestCount -Folder $MetricsProgressFolder -SubscriptionId ([string]$Row.SubscriptionId)))
                $Row.BatchRequests = [long][math]::Ceiling($Row.BatchRequests * ($Left / [double]$Row.Requests))
                $Row.Requests = $Left
            }
        }
        $Cloud = ''
        try { $Cloud = [string](Get-AzContext).Environment.Name } catch { $Cloud = '' }
        $Line = Get-RdaMetricsEstimateLine -Subscriptions $Estimate.Subscriptions -UseBatchMetrics $UseBatchMetrics -Cloud $Cloud -PerCallSubscriptionIds $PerCallSubscriptionIds -SubscriptionCount $Ids.Count -CheckOnly $CheckOnly
        if ($null -ne $Line) { Write-Host $Line -ForegroundColor DarkGray }
    }
    catch
    {
        Write-Verbose ('The "Metrics:" line is left out for the {0} subscription(s) of this run: {1}.' -f @($SubscriptionIds).Count, (Get-RdaMetricsEstimateCause -Exception $_.Exception))
    }
}

# =============================================================================
# Network resilience: time limits, network-failure detection and one wait for
# Azure to come back.
#
# A dropped connection (a laptop that sleeps, a VPN that reconnects, a DNS
# outage) fails a call in two ways. A call made while the network is gone fails
# in seconds, and short retries, spent within about 10 s, would fail every
# subscription a stream reaches during an outage of about a minute. A call in
# flight when the connection dies may never return and never throw, so no retry
# runs at all. The helpers below give a call a time limit, tell a network
# failure from an Azure answer, and wait for Azure to answer again before the
# same call is made once more, without using up any of its attempts.
#
# Every function here is Global:, as Write-Log above is. A function made in a
# scope lives only in that scope and the scopes it starts; Global: keeps it for
# every later caller in the runspace, the collectors run with '&' among them,
# whatever scope loaded this file. Another runspace sees none of them.
#
# What these helpers do not do, in short, so that a caller can plan for it (the
# comment above each helper says the rest):
# - A call given up at its time limit is told to stop and left running. A cmdlet
#   that does not react to the request goes on until it returns, and it keeps the
#   PowerShell process open until then. Only Exit-RdaProcess, which a top-level
#   run calls once every result is saved, ends the process.
# - The limit counts from the moment the call is handed over, so it also counts
#   the wait for a free runspace (16 per module). The load of a pool's first
#   runspace comes before that moment and has a limit of its own, of the same
#   number of seconds: the first call of a module opens its pool under a lock of
#   the process, and every other time-limited call of the process waits for that
#   lock, at most that long for each opening. It can count the load of a later
#   runspace: when callers come at once, the pool makes runspaces 2 to 16 after
#   the calls are handed over.
# - There is no cap for a whole run: each call may wait up to 5 times.
# - Only a cmdlet gets the time limit. Every other command (a function, a script
#   file, a program such as az) runs in the caller's runspace with no limit. With
#   RDA_BOUNDED_CALLS=0 every call runs there, with no limit.
# - A variable that the caller made with the option AllScope is one variable in
#   every scope, so an assignment in one of these functions to a variable of
#   that name writes the caller's; and a function called with the dot operator
#   runs in the caller's scope. Neither is supported, and neither is checked: no
#   caller in this tool does either.
# =============================================================================

# The seconds one call of each kind may take before it is given up. Each is
# chosen well above a healthy call (a consumption page takes a few seconds, a
# Resource Graph page well under a minute). They are fixed numbers: no setting
# changes them, and a call slower than its limit is given up where it would
# otherwise have been waited for.
function Global:Get-RdaCallTimeoutSeconds
{
    param([Parameter(Mandatory = $true)][ValidateSet('Graph', 'Consumption', 'Collector', 'Probe')][string]$Kind)
    switch ($Kind)
    {
        'Graph' { return 120 }
        'Consumption' { return 180 }
        'Collector' { return 300 }
        'Probe' { return 15 }
    }
}

# The virtual machine sizes Azure offers in $Location to $SubscriptionId
# (Get-AzComputeResourceSku, resource type virtualMachines), for the
# VirtualMachines and VMSS collectors, which call it once per subscription and
# region of their rows. Bounded; a network failure waits for Azure
# (Wait-RdaNetworkRecovery) and asks again. Kept per subscription and region for
# the run of ResourceInventory.ps1, so the second collector asks no second time.
# Throttling, server errors and failures with no HTTP status are retried,
# waiting the full Retry-After, within one wait budget per subscription of
# about 10 minutes. Each item keeps only what the collectors read: Name,
# ResourceType and the vCPUs and MemoryGB capabilities. $null when the sizes
# could not be read: the collector writes its rows with blank sizes,
# and the subscription is marked incomplete, once, so -Resume collects it
# again; with the network marked down no call is made and the subscription is
# marked the same way. Throws when there is no Azure context.
function Global:Get-RdaVmSizeSkus
{
    param(
        # '|' joins the parts of the cache keys; no Azure region name holds it.
        [Parameter(Mandatory = $true)][ValidateScript({ $_ -notmatch '\|' })][string]$Location,
        # The subscription the collector's rows belong to. Without it, the one
        # of the Azure context (as a caller that knows no subscription runs it).
        [ValidateScript({ $_ -notmatch '\|' })][string]$SubscriptionId
    )
    # No context throws: the collector then fails and its failure marks the
    # subscription for -Resume, which a blank answer here could not (no id to mark).
    $Context = Get-AzContext -ErrorAction Stop
    $ContextSub = if ($null -ne $Context -and $null -ne $Context.PSObject.Properties['Subscription'] -and $null -ne $Context.Subscription) { [string]$Context.Subscription.Id } else { '' }
    $SubKey = if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) { $SubscriptionId } else { $ContextSub }
    if ($null -eq $Context -or [string]::IsNullOrWhiteSpace($SubKey))
    {
        # Stop, so the production SilentlyContinue cannot swallow this throw.
        $ErrorActionPreference = [System.Management.Automation.ActionPreference]::Stop
        throw [System.InvalidOperationException]::new(('VM size lookup for {0} requires an Azure subscription context.' -f $Location))
    }
    # Subscription ids are GUIDs, so one subscription is one key whatever the case.
    $SubKey = $SubKey.ToLowerInvariant()
    # The list is asked for in the context of the subscription it is filed under
    # (it holds that subscription's restrictions): the current context when it is
    # that subscription, else a context the same sign-in holds for it
    # (Get-AzContext -ListAvailable). With neither, the current context is asked:
    # the vCPUs and memory of a size name are the same in every subscription,
    # and the answer is still filed under $SubKey.
    $QueryContext = $Context
    if (-not [string]::Equals($ContextSub, $SubKey, [System.StringComparison]::OrdinalIgnoreCase))
    {
        $AccountId = if ($null -ne $Context.PSObject.Properties['Account'] -and $null -ne $Context.Account) { [string]$Context.Account.Id } else { '' }
        $Listed = $null
        try
        {
            $Listed = @(Get-AzContext -ListAvailable -ErrorAction Stop | Where-Object {
                    $null -ne $_ -and $null -ne $_.PSObject.Properties['Subscription'] -and $null -ne $_.Subscription -and [string]$_.Subscription.Id -eq $SubKey -and
                    ($null -eq $_.PSObject.Properties['Account'] -or $null -eq $_.Account -or [string]$_.Account.Id -eq $AccountId)
                }) | Select-Object -First 1
        }
        catch
        {
            Write-Log -Message ('VM size lookup: no saved Azure context could be listed for subscription {0}; asking in the current context. {1}' -f $SubKey, $_.Exception.Message) -Severity 'Info' -NoConsole -ToDebugLog
        }
        if ($null -ne $Listed) { $QueryContext = $Listed }
    }
    $Cache = Get-Variable -Name 'RdaVmSizeSkuCache' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $Cache) { $Global:RdaVmSizeSkuCache = @{} }
    $Key = '{0}|{1}' -f $SubKey, $Location.ToLowerInvariant()
    # Failures are kept too ($null), so the second collector does not ask again.
    # Checked first, so a region already read keeps its sizes after a later refusal.
    if ($Global:RdaVmSizeSkuCache.ContainsKey($Key)) { return $Global:RdaVmSizeSkuCache[$Key] }
    # A subscription whose lookup was refused (401, 403, 404) asks for no further
    # region: each would fail the same way.
    if ($Global:RdaVmSizeSkuCache.ContainsKey($SubKey + '|unavailable')) { return $null }
    # A Retry-After not waited out, a network lost twice, or a spent wait budget
    # (for the rest of the run) holds every region of the subscription until the hold ends (Azure answers an earlier request with a
    # new throttle). The region asked meanwhile is not cached, so a later collector
    # asks it once the hold is over.
    $NotBeforeKey = $SubKey + '|retry-not-before'
    $Deferred = $Global:RdaVmSizeSkuCache.ContainsKey($NotBeforeKey) -and [datetime]::UtcNow -lt $Global:RdaVmSizeSkuCache[$NotBeforeKey]
    if (-not $Deferred) { $Global:RdaVmSizeSkuCache.Remove($NotBeforeKey) }
    $Skus = $null
    $Attempt = 1
    $NetworkRetried = $false
    while (-not $Deferred -and -not (Test-RdaNetworkDown))
    {
        try
        {
            # Only what the collectors read is kept, so the run does not hold every
            # region's full SKU list (zones, restrictions, every capability).
            $Skus = @(Invoke-RdaBoundedCommand -CommandName 'Get-AzComputeResourceSku' -Parameters @{ Location = $Location; DefaultProfile = $QueryContext } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Collector) |
                    Where-Object { $_.ResourceType -eq 'virtualMachines' } |
                    ForEach-Object {
                        $Capabilities = if ($null -ne $_.PSObject.Properties['Capabilities']) { @($_.Capabilities) } else { @() }
                        [pscustomobject]@{
                            Name         = $_.Name
                            ResourceType = $_.ResourceType
                            Capabilities = @($Capabilities | Where-Object { $null -ne $_ -and @('vCPUs', 'MemoryGB') -contains [string]$_.Name } | ForEach-Object { [pscustomobject]@{ Name = [string]$_.Name; Value = $_.Value } })
                        }
                    })
            # The collectors ask only for regions that hold VMs or scale sets, so no
            # size at all is an unusable answer: kept as a failure of this region.
            if ($Skus.Count -eq 0)
            {
                Write-Log -Message ('VM size lookup returned no virtual machine size for {0}.' -f $Location) -Severity 'Warning' -NoConsole -ToDebugLog
                $Skus = $null
            }
            break
        }
        catch
        {
            $Failure = $_
            Write-Log -Message ('VM size lookup failed for {0}: {1}' -f $Location, $Failure.Exception.Message) -Severity 'Warning' -NoConsole -ToDebugLog
            $Skus = $null
            # A network failure is retried once, after the network is back, without
            # using an attempt. A second one holds the other regions of the subscription
            # for a while (each would cost up to 300 s more for blank sizes), but only for
            # a while: the network is temporary, so a later collector asks them again.
            if (Test-RdaNetworkFailure -Exception $Failure.Exception)
            {
                if (-not $NetworkRetried -and (Wait-RdaNetworkRecovery -Activity ('the VM size lookup for {0}' -f $Location) -Exception $Failure.Exception))
                {
                    $NetworkRetried = $true
                    continue
                }
                # shortcut: a fixed 5-minute hold; change AddMinutes(5) if regions stay
                # blank after short outages (shorter) or keep timing out (longer).
                $Global:RdaVmSizeSkuCache[$NotBeforeKey] = [datetime]::UtcNow.AddMinutes(5)
                break
            }
            # 408, 429 and 5xx are temporary: retried with backoff, at most 4 attempts.
            # A Retry-After is waited out in full: Azure does not process a request sent
            # before it ends, and giving up sends the whole subscription to -Resume,
            # which costs far more than one pause in one stream.
            $Status = Get-ConsumptionErrorStatusCode -Exception $Failure.Exception
            # A failure with no HTTP status that is not network loss (a proxy that refused
            # the tunnel, as .NET 8 reports it, or another failure with no answer) gets
            # the same short retries, as Resource Graph and usage pages do.
            $Temporary = $null -eq $Status -or $Status -eq 408 -or $Status -eq 429 -or ($Status -ge 500 -and $Status -le 599)
            $RetryAfter = if ($Temporary) { [double](Get-RdaRetryAfterSeconds -ErrorRecord $Failure) } else { 0 }
            if ($Temporary -and $Attempt -lt 4)
            {
                $WaitSeconds = if ($RetryAfter -gt 0) { $RetryAfter } else { [math]::Pow(2, $Attempt) }
                # All lookups of the subscription share one wait budget, counted in
                # planned seconds (jitter left out), so a stream never waits more than
                # about that long for one subscription. Once spent, its remaining
                # regions are skipped until the next run.
                # shortcut: 600 s is Wait-RdaNetworkRecovery's 10-minute budget, written
                # again here; change both together if either moves.
                $WaitBudgetSeconds = 600
                $WaitKey = $SubKey + '|wait-seconds'
                $Waited = if ($Global:RdaVmSizeSkuCache.ContainsKey($WaitKey)) { [double]$Global:RdaVmSizeSkuCache[$WaitKey] } else { 0 }
                if ($Waited + $WaitSeconds -le $WaitBudgetSeconds)
                {
                    $Global:RdaVmSizeSkuCache[$WaitKey] = $Waited + $WaitSeconds
                    Start-Sleep -Seconds ($WaitSeconds + (Get-Random -Maximum 1000) / 1000.0)
                    $Attempt++
                    continue
                }
                $Global:RdaVmSizeSkuCache[$NotBeforeKey] = [datetime]::MaxValue
                break
            }
            if ($RetryAfter -gt 0) { $Global:RdaVmSizeSkuCache[$NotBeforeKey] = [datetime]::UtcNow.AddSeconds($RetryAfter) }
            # Only 401, 403 and 404 are of the subscription's whole SKU list, so no
            # further region is asked. Location is a server-side filter, so any other
            # failure (400, no status, a temporary one that lasted) stays with this region.
            if ($Status -in 401, 403, 404) { $Global:RdaVmSizeSkuCache[$SubKey + '|unavailable'] = $true }
            break
        }
    }
    # Sizes that could not be read leave those rows blank, so the subscription is
    # marked incomplete, once, the way a metrics gap is (Complete = $false): the
    # wrappers keep it on the retry list (Get-IncompleteDataReason) and -Resume
    # collects it again; a direct run exits 3. Source = 'VmSizes' makes the end
    # banners name VM sizes instead of Azure Monitor.
    if ($null -eq $Skus -and -not $Global:RdaVmSizeSkuCache.ContainsKey($SubKey + '|incomplete'))
    {
        $Global:RdaVmSizeSkuCache[$SubKey + '|incomplete'] = $true
        if ($null -eq $Global:MetricsFailedSubs) { $Global:MetricsFailedSubs = @() }
        # The name of the subscription filed: from the run's subscription list, or
        # from the context when the context is that subscription.
        $RunSubscriptions = Get-Variable -Name 'Subscriptions' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $RunSub = @(@($RunSubscriptions) | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Id'] -and [string]$_.Id -eq $SubKey }) | Select-Object -First 1
        $SubName = if ($null -ne $RunSub -and $null -ne $RunSub.PSObject.Properties['Name'] -and -not [string]::IsNullOrEmpty([string]$RunSub.Name)) { [string]$RunSub.Name }
        elseif ([string]::Equals($ContextSub, $SubKey, [System.StringComparison]::OrdinalIgnoreCase) -and -not [string]::IsNullOrEmpty([string]$Context.Subscription.Name)) { [string]$Context.Subscription.Name }
        else { '(subscription)' }
        $ReportFolder = if ($Global:DefaultPath) { Split-Path -Path ($Global:DefaultPath.TrimEnd([IO.Path]::DirectorySeparatorChar, '/', '\')) -Leaf } else { $null }
        $Global:MetricsFailedSubs += [pscustomobject]@{ Name = $SubName; Id = $SubKey; Message = 'VM sizes (CPU and memory) could not be read for one or more regions; those virtual machines and scale sets have blank sizes.'; ReportFolder = $ReportFolder; Complete = $false; Source = 'VmSizes' }
    }
    # A region is cached only when its answer is final: one that set a hold is
    # asked again once the hold ends.
    if (-not $Deferred -and -not $Global:RdaVmSizeSkuCache.ContainsKey($NotBeforeKey)) { $Global:RdaVmSizeSkuCache[$Key] = $Skus }
    # Not `return , $Skus`: the collectors wrap the answer in @(), which would make
    # the whole list one item.
    return $Skus
}

# The runspace pool a bounded call of $Command runs in, one per module, with the
# Az.Accounts and command module this session has loaded (not the newest ones
# installed: a second version of an Az assembly cannot load into this process,
# since PowerShell loads assemblies into one context:
# https://learn.microsoft.com/en-us/powershell/scripting/dev-cross-plat/resolving-dependency-conflicts).
# A module is imported by its manifest when the folder of the loaded module holds
# '<name>.psd1' whose ModuleVersion is the version the session loaded; a module
# with a script root file that is imported by that file alone has no manifest and
# reads as version 0.0, so a module that checks the version of Az.Accounts would
# fail to load. A manifest that cannot be read, or names no version, or another
# version, is not used: the module is imported by the file it was loaded from.
# A module whose import throws in the pool's runspace fails the opening of the
# pool (any failure to open is read so): the pool is then made with no module, and
# one line says so, with the module's name and the type of the error (no part of
# its message). A module whose import only writes an error leaves the pool open
# without that module: the version check of the Az modules does that (a
# Write-Error with -ErrorAction Stop: New-MinimumVersionEntry in
# https://github.com/Azure/azure-powershell/blob/main/tools/UpdateModules.psm1).
# One look in the pool once it is open (Get-Module there) names each module of
# the session that is not there, one line each, once a pool.
# In both cases its cmdlet still answers there, by its command
# object. The pool that failed to open is disposed. When the pool with no module
# does not open either, it is disposed too, the call fails, no pool is kept, and
# the next call tries again and writes the line again. That failure is thrown
# under the preference Stop (see the comment above Invoke-RdaBoundedCommand).
# The openings and that look share one time limit, the limit of the call that
# asks for the pool (-TimeoutSeconds). An opening that has not ended then is left
# running and counted as a given-up call, no pool is kept, and the call fails
# with a TimeoutException marked as this helper's own limit:
# Invoke-RdaBoundedAzCall reads it as a call that ran out of time (at most one
# network wait and one more try). The next call opens a pool again.
# The pools are kept in the AppDomain (Get-RdaBoundedCallState), so every runspace
# of this process, the ones of ForEach-Object -Parallel included, uses the same
# pool; a RunspacePool runs many PowerShell instances at once.
# shortcut: a given-up call keeps its runspace busy until its call ends; after 8
# of them the pools are replaced. An old pool is left as it is while a call still
# runs in it, since closing it waits for those calls, and is closed once the last
# one has ended (Clear-RdaEndedCall). Upgrade to a child process per call if long
# outages leave many calls that never end.
# Each call of this function counts one user of the pool it returns, until
# Exit-RdaBoundedCallPool gives it back; a pool with a user is never closed.
function Global:Get-RdaBoundedCallPool
{
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.CommandInfo]$Command,
        # How long the opening of a new pool may take: the time limit of the call
        # that asks for it.
        [ValidateRange(0.001, 86400)][double]$TimeoutSeconds = 120
    )
    $State = Get-RdaBoundedCallState
    # A failure is kept here and thrown once, at the end of the body of the lock,
    # under Stop: no other throw stands in that body.
    $Failure = $null
    [System.Threading.Monitor]::Enter($State)
    try
    {
        Clear-RdaEndedCall
        if ($State.Abandoned -ge 8)
        {
            foreach ($Old in @($State.Pools.Values)) { $State.Retired.Add($Old) }
            $State.Pools = @{}
            $State.Abandoned = 0
        }
        $Key = [string]$Command.ModuleName
        if (-not $State.Pools.ContainsKey($Key))
        {
            $Session = [initialsessionstate]::CreateDefault2()
            # Each path once, in order, compared as Ordinal text.
            $SeenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $ModulePaths = @(@(Get-Module -Name 'Az.Accounts') + @($Command.Module) | Where-Object { $null -ne $_ -and $_.Path } | ForEach-Object {
                    $Loaded = $_
                    $Manifest = if ($Loaded.ModuleBase) { Join-Path ([string]$Loaded.ModuleBase) ([string]$Loaded.Name + '.psd1') } else { '' }
                    $ManifestVersion = $null
                    if ($Manifest -and (Test-Path -LiteralPath $Manifest -PathType Leaf))
                    {
                        try { $ManifestVersion = [version][string](Import-PowerShellDataFile -LiteralPath $Manifest -ErrorAction Stop).ModuleVersion } catch { $ManifestVersion = $null }
                    }
                    if ($null -ne $ManifestVersion -and $ManifestVersion -eq $Loaded.Version) { $Manifest } else { [string]$Loaded.Path }
                } | Where-Object { $SeenPaths.Add($_) })
            if ($ModulePaths.Count -gt 0) { $Session.ImportPSModule([string[]]$ModulePaths) }
            # The openings and the look below share one limit, $TimeoutSeconds, counted
            # by $Clock. Each waits in slices of 0.2 s, as a call does, so a stop request
            # is read at the end of a slice.
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            $Pool = $null
            $WithModules = $false
            foreach ($Try in 1, 2)
            {
                # The second try, after an import that threw, makes the pool with no module.
                $Candidate = [runspacefactory]::CreateRunspacePool(1, 16, $(if ($Try -eq 1) { $Session } else { [initialsessionstate]::CreateDefault2() }), $Host)
                $Opening = $Candidate.BeginOpen($null, $null)
                $Opened = $false
                while (-not $Opened -and $Clock.Elapsed.TotalSeconds -lt $TimeoutSeconds)
                {
                    $Opened = $Opening.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds([math]::Max([math]::Min(0.2, $TimeoutSeconds - $Clock.Elapsed.TotalSeconds), 0.001)))
                }
                if (-not $Opened -and -not $Opening.IsCompleted)
                {
                    # Left running and counted as a given-up call; no pool is kept. Another
                    # try would wait as long.
                    $State.Abandoned++
                    $State.Opening.Add(@{ Pool = $Candidate; Handle = $Opening })
                    $Failure = [System.TimeoutException]::new(('The runspaces for the time-limited calls of {0} did not open within {1} s' -f $Key, $TimeoutSeconds.ToString([cultureinfo]::InvariantCulture)))
                    $Failure.Data['RdaBoundedTimeout'] = $true
                    $Failure.Data['RdaBoundedTimeoutSeconds'] = $TimeoutSeconds
                    break
                }
                try
                {
                    $Candidate.EndOpen($Opening)
                    $Pool = $Candidate
                    $WithModules = $Try -eq 1
                    break
                }
                catch
                {
                    try { $Candidate.Dispose() } catch { $null = $_ }
                    if ($Try -eq 2) { $Failure = $_; break }
                    # An import that throws fails the opening. The pool is then made with no
                    # module, said once a pool: a cmdlet still answers there, by its command
                    # object. The line names the type of the error only: a message can hold a path.
                    Write-Log -Message ('The modules of {0} did not load in the runspaces that run its time-limited calls ({1}); those calls run there without them.' -f $Key, $_.Exception.GetBaseException().GetType().Name) -Severity 'Warning'
                }
            }
            if ($null -ne $Pool -and $WithModules -and $ModulePaths.Count -gt 0)
            {
                # An import that only writes an error opens the pool without that module.
                # One look in the pool, in what is left of the same limit, names each module
                # of the session that is not there, once a pool. A look that does not end in
                # time is given up as a call is, names nothing, and the pool is kept.
                $Wanted = @(@(Get-Module -Name 'Az.Accounts') + @($Command.Module) | Where-Object { $null -ne $_ -and $_.Path } | ForEach-Object { [string]$_.Name } | Select-Object -Unique)
                $Look = [powershell]::Create()
                $Look.RunspacePool = $Pool
                $null = $Look.AddScript('param($Names) @(Get-Module -Name $Names | ForEach-Object { [string]$_.Name })').AddArgument([string[]]$Wanted)
                $Looking = $Look.BeginInvoke()
                $Answered = $false
                while (-not $Answered -and $Clock.Elapsed.TotalSeconds -lt $TimeoutSeconds)
                {
                    $Answered = $Looking.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds([math]::Max([math]::Min(0.2, $TimeoutSeconds - $Clock.Elapsed.TotalSeconds), 0.001)))
                }
                if ($Answered -or $Looking.IsCompleted)
                {
                    $Found = try { @($Look.EndInvoke($Looking) | ForEach-Object { [string]$_ }) } catch { $null }
                    $Look.Dispose()
                    if ($null -ne $Found)
                    {
                        foreach ($Name in @($Wanted | Where-Object { $Found -notcontains $_ }))
                        {
                            Write-Log -Message ('The module {0} did not load in the runspaces that run the time-limited calls of {1}; those calls run there without it.' -f $Name, $Key) -Severity 'Warning'
                        }
                    }
                }
                else
                {
                    $null = $Look.BeginStop($null, $null)
                    $State.Abandoned++
                    $State.Users[$Pool.InstanceId] = 1 + [int]$State.Users[$Pool.InstanceId]
                    $State.Left.Add(@{ Shell = $Look; Pool = $Pool })
                    (Get-RdaAbandonedCallQueue -Kind Runspace).Enqueue($Look)
                }
            }
            if ($null -ne $Pool) { $State.Pools[$Key] = $Pool }
        }
        if ($null -ne $Failure) { $ErrorActionPreference = 'Stop'; throw $Failure }
        $State.Users[$State.Pools[$Key].InstanceId] = 1 + [int]$State.Users[$State.Pools[$Key].InstanceId]
        return $State.Pools[$Key]
    }
    finally
    {
        [System.Threading.Monitor]::Exit($State)
    }
}

# Gives back a pool that Get-RdaBoundedCallPool returned, once the call that asked
# for it has ended or could not be started. A given-up call keeps it until it ends.
function Global:Exit-RdaBoundedCallPool
{
    param([AllowNull()][System.Management.Automation.Runspaces.RunspacePool]$Pool)
    if ($null -eq $Pool) { return }
    $State = Get-RdaBoundedCallState
    [System.Threading.Monitor]::Enter($State)
    try { $State.Users[$Pool.InstanceId] = [int]$State.Users[$Pool.InstanceId] - 1 } finally { [System.Threading.Monitor]::Exit($State) }
}

# Frees what the given-up calls that have ended since still hold: the output and
# the parameters of each, and each replaced pool in which no call runs, with its
# runspaces and the modules they loaded. It runs before each time-limited call.
# A call that still runs is left alone, and so is its pool: closing a pool, and
# Dispose() of a running call, wait for that call, which on a dead connection may
# be never. A pool is closed with BeginClose, which does not wait
# (https://learn.microsoft.com/en-us/dotnet/api/system.management.automation.runspaces.runspacepool.beginclose).
# An ended call stays in the list of given-up calls, with its state
# (Get-RdaStuckCallCount), and holds nothing else.
function Global:Clear-RdaEndedCall
{
    $State = Get-RdaBoundedCallState
    [System.Threading.Monitor]::Enter($State)
    try
    {
        for ($I = $State.Left.Count - 1; $I -ge 0; $I--)
        {
            $Entry = $State.Left[$I]
            if (@('Completed', 'Failed', 'Stopped') -notcontains [string]$Entry.Shell.InvocationStateInfo.State) { continue }
            $State.Left.RemoveAt($I)
            $State.Users[$Entry.Pool.InstanceId] = [int]$State.Users[$Entry.Pool.InstanceId] - 1
            try { $Entry.Shell.Commands.Clear() } catch { $null = $_ }
            try { $Entry.Shell.Dispose() } catch { $null = $_ }
        }
        # A pool whose opening was given up: closed once the opening has ended.
        for ($I = $State.Opening.Count - 1; $I -ge 0; $I--)
        {
            if (-not $State.Opening[$I].Handle.IsCompleted) { continue }
            $State.Retired.Add($State.Opening[$I].Pool)
            $State.Opening.RemoveAt($I)
        }
        for ($I = $State.Retired.Count - 1; $I -ge 0; $I--)
        {
            $Old = $State.Retired[$I]
            if ([int]$State.Users[$Old.InstanceId] -gt 0) { continue }
            $State.Retired.RemoveAt($I)
            $State.Users.Remove($Old.InstanceId)
            try { $null = $Old.BeginClose($null, $null) } catch { $null = $_ }
        }
    }
    finally
    {
        [System.Threading.Monitor]::Exit($State)
    }
}

# The pools of this process and how many bounded calls were given up since they
# were made: one hashtable { Pools; Abandoned; Users; Left; Opening; Retired }: the
# pools by module, the given-up calls since these pools were made, the calls each
# pool has (by its InstanceId), the given-up calls not yet seen to have ended,
# the pools whose opening was given up, and the replaced pools not yet closed
# (Clear-RdaEndedCall). It is kept in the AppDomain, made once
# under a lock that every runspace of the process shares (an interned string).
# The lock is a string on purpose: each runspace has its own variables, and an
# interned string is an object all of them can name before the hashtable
# exists. Other code of the process that locks the interned string of the same
# text would hold it too; inside the lock only the read and the write of the
# AppDomain's value run.
# Change it only while holding a lock on it (System.Threading.Monitor).
function Global:Get-RdaBoundedCallState
{
    $Key = [string]::Intern('Rda.BoundedCallPools')
    $State = [AppDomain]::CurrentDomain.GetData($Key)
    # A table without the later entries is that of an earlier version of the tool, run
    # in the same session: a new one takes its place.
    if ($null -ne $State -and $State.ContainsKey('Left')) { return $State }
    [System.Threading.Monitor]::Enter($Key)
    try
    {
        $State = [AppDomain]::CurrentDomain.GetData($Key)
        if ($null -eq $State -or -not $State.ContainsKey('Left'))
        {
            $State = @{
                Pools     = @{}
                Abandoned = 0
                Users     = @{}
                Left      = [System.Collections.Generic.List[object]]::new()
                Opening   = [System.Collections.Generic.List[object]]::new()
                Retired   = [System.Collections.Generic.List[object]]::new()
            }
            [AppDomain]::CurrentDomain.SetData($Key, $State)
        }
        return $State
    }
    finally
    {
        [System.Threading.Monitor]::Exit($Key)
    }
}

# Runs one cmdlet with a time limit. It returns what the cmdlet returns, object by
# object as the cmdlet wrote them: in every form the caller's variable holds what
# a direct call would give it (a collection written as one object comes back as
# that one object, and a null that the cmdlet wrote comes back as a null). It
# throws what it throws (as with -ErrorAction Stop), or throws a
# TimeoutException when it has not answered after $TimeoutSeconds. A call that
# runs out of time is told to stop and left behind: PowerShell.Stop() stops a
# command synchronously, so it waits for the stuck call to return, which on a
# dead connection may be never, and would hang the caller in its place. The told-to-stop
# call goes on unless its cmdlet reacts to the request, and until it returns it
# keeps this PowerShell process open: nothing here ends the process, so a caller
# that can leave a call behind must end it itself.
# Each throw that leaves this helper or Invoke-RdaBoundedAzCall is made under
# the preference Stop. This helper throws in that way too when it cannot copy
# -Parameters (two keys that differ only in case), cannot hand the table to the
# other runspace (a key that is no string) or cannot start the call there (its
# pool of runspaces was closed; it stays closed, so every later call of that
# module fails the same way): the command is not run. A plain throw is skipped
# when the caller's $ErrorActionPreference is SilentlyContinue or Ignore; one
# made under Stop is not. Where the call is a statement of the script, or of a
# function called from such a statement, and neither has a trap: with no try
# statement around the call the throw ends the caller's script, and in the body
# of a try with a catch that takes the error it goes to that catch. An
# -ErrorAction given to the helper itself does not quiet it. The caller's own
# preference is left as it is. Under SilentlyContinue or Ignore the throw does
# not end the script, and the caller goes on, in other places, among them:
# - the body of a try that has no catch for the error (a finally block and no
#   catch, or only catches typed for another type), and a catch block: the
#   caller goes on after that try (its finally block, when it has one, runs
#   first), unless a try further out has a catch that takes the error;
# - a script, or a function that makes the call, with a trap that does not
#   break;
# - a script block that a command runs: a ForEach-Object -Parallel block, a
#   thread job, a calculated property, a key block of Sort-Object or
#   Group-Object, a script property. A try around that command does not take the
#   error there; a try inside the block, around the call, does;
# - a class method, a script method, a delegate (but a table that cannot be
#   handed on, or a call that cannot be started, ends the script there), and a
#   script block run by its Invoke() or InvokeReturnAsIs() method or by
#   InvokeScript.
# Under Continue the caller goes on in the same places, but for those of the
# first item and a class method, and the error is shown (not in a calculated
# property, in a script property or after a trap that continues); under Stop it
# goes on only in those three.
# A call of this helper or of Invoke-RdaBoundedAzCall that fails before the
# helper's first line is not a throw of the helper: it is an error of the
# caller's own statement. That is: a parameter of the helper that does not bind
# (an empty -CommandName, a -Parameters that is not a table, for this helper a
# -TimeoutSeconds out of its range), a parameter name the helper does not have,
# or an error that PowerShell raises in the call's own expression (in an
# argument itself, or inside ( ) or @( ) that holds one expression). Under
# SilentlyContinue or Ignore, with no try around it, that statement is skipped
# and no error is shown: the command is not run and the caller goes on. Under
# those preferences an error in a statement that an argument runs (inside $( ),
# inside @( ) that holds a command or more than one statement, in a script block
# or a function that it runs, in an if used as the value) ends only that
# statement: the call is made with what is left of the value, and the command
# can run with an empty value, with no error shown. With no try around the call,
# a command with -ErrorAction Stop in an argument ends the caller's script under
# every preference. Unless the preference is Stop, an error that a command in an
# argument only writes is no error for a try: the call is made with what that
# command wrote. So a caller keeps every call of either helper in the body of a
# try that has a catch of every error, in the same script block as the call:
# that try takes the helper's throw in every place named here, under every
# preference.
# The caller waits in slices of 0.2 s, so a stop request (Ctrl+C) is read within a
# slice; the call is then given up as at the limit. The limit is kept to within one
# slice. It counts from the hand-over, so it includes the wait for a free runspace.
# The load of a pool's first runspace comes before the hand-over, with a limit of
# its own of the same number of seconds (Get-RdaBoundedCallPool): the first call
# of a module opens its pool under a lock of the process, and every other
# time-limited call waits for that lock, at most that long for each opening. It
# can include the load of a later runspace, when callers come at once.
# The cmdlet runs in another runspace of this process, so it sees the same Azure
# sign-in; its context is passed in as -DefaultProfile so it also reads the same
# subscription. A caller that passes a context of its own passes it under the
# name DefaultProfile: under an alias of it (AzContext) the parameter is given a
# second time, and the call fails. A command that is not a cmdlet runs here, in
# the caller's runspace, without a limit: a function (part of the Az modules'
# own commands are functions: the manifests of Az.Compute 11.10.0 and
# Az.Resources 10.2.2 list some; a test stand-in and a Pester mock are too), a
# script file, and a program such as az (see below).
# -ChangesProcessContext is for a cmdlet that sets the process's Azure context
# (Set-AzContext -Scope Process): it is not given -DefaultProfile, since it would
# then change that copy and not the context this runspace reads. The Az profile
# is one per process (with -Scope Process a change applies to the current process:
# https://learn.microsoft.com/en-us/powershell/module/az.accounts/set-azcontext),
# so the switch made in the other runspace is the one this
# runspace reads after it. A switch given up at its limit is told to stop but is
# not stopped (see above) and can still change the context when Azure answers
# late: a caller that goes on after such a timeout must read the context again
# and check it before it reads anything that depends on it.
# -Warnings (a list) receives the warnings the cmdlet wrote, as -WarningVariable
# would in the caller, and sets the call's -WarningAction to SilentlyContinue
# unless -Parameters holds one. With no -Warnings list a cmdlet's warning is
# shown only by the host of the caller that opened the pool. For a command that
# takes the common parameters, the helper reads a common parameter in
# -Parameters by its full name only: an -ErrorAction there is replaced by the
# helper's (Stop, or SilentlyContinue with -Errors), a -WarningAction is kept,
# and a -WarningVariable or -ErrorVariable does not reach the caller. The alias
# of a common parameter (EA, WA, WV, EV) is passed on to the command beside
# what the helper gives it: with EA the call fails, and with WA beside a
# -Warnings list too; with WV or EV beside a list it fails for a function or a
# script file.
# -Errors (a list) receives its
# non-terminating errors, as -ErrorVariable with -ErrorAction SilentlyContinue
# would: the call goes on past them and returns its output. When the call fails,
# only the non-terminating errors written before the failure are listed. When it
# succeeds, a terminating error that the cmdlet caught itself can also be listed,
# as an exception object. -Warnings and -Errors each take a List[object]: another
# kind of collection (an array, an ArrayList) is copied when it is bound, and the
# caller's own stays empty. A list is not safe to share between streams: each
# stream passes its own. A terminating error
# (ThrowTerminatingError, an exception, a parameter that does not bind), and the
# time limit, still throw, in every form. After a terminating error the lists
# hold what was written before it, and the error itself is not in -Errors, since
# it is thrown: what is thrown is the cmdlet's own error record. After the time
# limit the lists hold nothing of that call: they are filled when a call ends.
# With -Failed (a table) the error of a command that ran, and the time limit, are
# not thrown: the error record is put there as Error, and nothing is returned. It is for a
# caller that goes on without the answer: PowerShell writes each error that leaves a
# function into a running transcript, caught or not. A call that was not run throws.
# A call that hands back no answer at all throws, and says so. That is: a
# function or a script file (a command that runs in the caller's runspace) that
# leaves by a plain break or continue (outside a loop or switch of its own); and,
# with a list, a script block that the cmdlet runs and that leaves by break or
# continue (with a label or without) or by exit. Such a command ends no loop of
# the caller and is not called again; what it wrote before it left is not handed
# back, but for the warnings of a function or a script file, which a -Warnings
# list receives. With no list, a script block that leaves so ends only its own
# pipeline in the other runspace: nothing is thrown, and the call hands back
# what the block wrote before it left.
# Not stopped by the helper, and as from a direct call, for a function or a
# script file in the caller's runspace: a break or continue that names the label
# of a loop of the caller (break outer) acts on that loop. A break or continue
# whose label names no loop ends the running script, quietly: all of it, the
# script that ran a file too (pwsh -File then ends with exit code 0). What
# started that script goes on: a session with its next command, a runspace made
# by code with its next script, the script around a ForEach-Object -Parallel
# block. exit ends the innermost script file that is running: the file that
# called the function, when the function comes from another file; a script file
# sent as the command ends itself, and the call hands back what it wrote. The
# script that ran that file goes on, with $LASTEXITCODE set; pwsh -File ends
# with that exit code when the file was its own. When no script file runs, exit
# ends what the host runs: pwsh ends with that exit code; a runspace made by
# code, or a ForEach-Object -Parallel block, ends its script, and what started
# it goes on.
# After exit in a cmdlet's script block, the host of the pool decides (the pool
# is made with the $Host of the caller that opens it): pwsh's own host ends pwsh
# with that exit code once the running script (in a session, the running
# command) has ended, unless the script ends with an exit of its own; the host
# of a runspace made by code, or of a ForEach-Object -Parallel block, ends
# nothing.
# After a call with a list, the script that ran the cmdlet leaves nothing of its
# own in that runspace (its variables, the output, the parameters, error
# records), and that runspace's $Error is cleared. With no list no script runs
# there: the engine keeps the record of a failed call in that runspace's $Error,
# as it does in any session.
# A caller's catch on the cmdlet's own exception type, and $_, are the same in
# every form. A catch on CmdletInvocationException, the engine's wrapper, takes a
# terminating error only in the form with no list: with a list the cmdlet's own
# record is thrown without that wrapper.
# Only a cmdlet is handed to the other runspace. Every other command runs in the
# caller's runspace with no limit: a function, which exists only where it was
# defined; a script file, which reads the scope of its caller; and a program
# such as az, whose failure is its exit code, which this helper does not read
# ($LASTEXITCODE is the caller's to read). An alias of a cmdlet is bounded. A
# caller that sends another command must bound it another way, or accept that it
# has no limit. A -CommandName that holds a wildcard character is looked up as a
# pattern: when the first command found for it is a cmdlet, that cmdlet is run,
# where a direct call of such a name finds no command.
# The lists are filled only for a command that takes the common parameters: a
# cmdlet, or a function or script file with [CmdletBinding()] or a [Parameter()]
# attribute. Any other command lists nothing: what it writes as warnings and
# errors goes to the caller's own streams.
# A function of a script and a script file run inside this helper's scope, so
# they see the helper's variables: one that reads a variable by the name of one
# of the helper's (its parameters and its own) reads the helper's, and the
# $PSCmdlet of one with neither is the helper's. A function of a
# module reads its module's scope and the global one, and sees none of them.
# A caller's AllScope variable under a name of the helper's, and a call made
# with the dot operator, are not supported (see the top of this part of the
# file). Not supported either, and not checked: a caller's function or alias
# under the name of a command these functions call, and an entry of the
# caller's $PSDefaultParameterValues for such a command.
# The other runspace has its own current folder and its own preference variables
# ($WarningPreference and the like): a caller passes absolute paths, and
# -WarningAction and the like as parameters. Each runspace of a pool keeps the
# culture it started with: it does not follow a later caller.
function Global:Invoke-RdaBoundedCommand
{
    param(
        [Parameter(Mandatory = $true)][string]$CommandName,
        [hashtable]$Parameters = @{},
        [Parameter(Mandatory = $true)][ValidateRange(0.001, 86400)][double]$TimeoutSeconds,
        [switch]$ChangesProcessContext,
        [System.Collections.Generic.List[object]]$Warnings,
        [System.Collections.Generic.List[object]]$Errors,
        [hashtable]$Failed
    )
    # A null -Parameters is refused, not read as an empty table: the command is not run.
    if ($null -eq $Parameters) { & { $ErrorActionPreference = 'Stop'; throw [System.InvalidOperationException]::new('The command was not run: -Parameters is null.') } }
    # The first command found, taken without Select-Object: with module autoloading
    # off ($PSModuleAutoLoadingPreference = 'None') that command may not be loaded,
    # and a failed look would leave no command, so the call would run here, inline.
    $Found = @(Get-Command -Name $CommandName -ErrorAction SilentlyContinue)
    $Command = if ($Found.Count -gt 0) { $Found[0] } else { $null }
    if ($null -ne $Command -and $Command.CommandType -eq 'Alias') { $Command = $Command.ResolvedCommand }
    # RDA_BOUNDED_CALLS=0 runs every call here, without a limit, in the caller's
    # runspace: a way back if the other runspace misbehaves on some host. A call can
    # then wait without end, and the variable may be left from an earlier session or
    # set in a profile, so each run says once that it is set.
    $Inline = $env:RDA_BOUNDED_CALLS -eq '0'
    if ($Inline)
    {
        $State = Get-RdaBoundedCallState
        [System.Threading.Monitor]::Enter($State)
        try { $SaidBefore = $State.ContainsKey('LimitsOffSaid'); $State['LimitsOffSaid'] = $true } finally { [System.Threading.Monitor]::Exit($State) }
        if (-not $SaidBefore) { Write-Log -Message 'The environment variable RDA_BOUNDED_CALLS is 0, so the Azure calls have no time limit: a call on a dead connection can wait without end. To turn the time limits on, stop this run (Ctrl+C), remove the variable (Remove-Item Env:RDA_BOUNDED_CALLS) and start again.' -Severity 'Warning' }
    }
    if ($null -eq $Command -or $Command.CommandType -ne 'Cmdlet' -or $Inline)
    {
        # A table that cannot be copied is thrown under Stop: the command is not run.
        try { $InlineParameters = @{} + $Parameters } catch { $ErrorActionPreference = 'Stop'; throw }
        if ($null -ne $Command -and $Command.Parameters -and $Command.Parameters.ContainsKey('ErrorAction')) { $InlineParameters['ErrorAction'] = 'Stop' }
        if (($null -ne $Warnings -or $null -ne $Errors) -and $null -ne $Command -and $Command.Parameters -and $Command.Parameters.ContainsKey('WarningVariable'))
        {
            $InlineParameters['WarningVariable'] = 'RdaInlineWarnings'
            $InlineParameters['ErrorVariable'] = 'RdaInlineErrors'
            if ($null -ne $Warnings -and -not $InlineParameters.ContainsKey('WarningAction')) { $InlineParameters['WarningAction'] = 'SilentlyContinue' }
            if ($null -ne $Errors) { $InlineParameters['ErrorAction'] = 'SilentlyContinue' }
        }
        $RdaInlineWarnings = $null
        $RdaInlineErrors = $null
        $InlineOutput = $null
        $InlineFailure = $null
        # Taken with the array operator around the call: each object the command wrote
        # is one entry, so a collection written as one object comes back as that object.
        # The call runs in a loop of one pass. A plain break or continue that the command does
        # not take in a loop or switch of its own looks up the call stack for one, and
        # finds this loop, not a loop of the caller or of Invoke-RdaBoundedAzCall: the
        # call then has no answer, and that is thrown. It is a do loop, which sets no
        # automatic variable: a command that reads $foreach, $switch, $_, $PSItem,
        # $input or $args reads what it reads in a direct call. The helper's own named
        # variables are not its caller's (see above). The message holds no text of
        # the caller (no command name): Test-RdaNetworkFailure reads messages.
        $InlineAnswered = $false
        do
        {
            try { $InlineOutput = @(& $CommandName @InlineParameters) }
            catch { $InlineFailure = $_ }
            $InlineAnswered = $true
        } while ($false)
        $InlineFailure = Hide-RdaProxySignInInError -ErrorObject $InlineFailure
        if ($null -ne $Warnings) { foreach ($W in @($RdaInlineWarnings)) { if ($null -ne $W) { $Warnings.Add((Hide-RdaProxySignInInError -ErrorObject $W)) } } }
        if (-not $InlineAnswered) { & { $ErrorActionPreference = 'Stop'; throw [System.InvalidOperationException]::new('The command was run, but no answer came back from it.') } }
        if ($null -ne $Errors)
        {
            foreach ($E in @($RdaInlineErrors))
            {
                # A terminating error is thrown below, not listed. The engine lists it as an
                # exception object, not as an error record (a non-terminating error is a record).
                if ($null -eq $E -or ($null -ne $InlineFailure -and ($E -isnot [System.Management.Automation.ErrorRecord] -or [object]::ReferenceEquals($E, $InlineFailure) -or [object]::ReferenceEquals($E.Exception, $InlineFailure.Exception)))) { continue }
                $Errors.Add((Hide-RdaProxySignInInError -ErrorObject $E))
            }
        }
        if ($null -ne $InlineFailure -and $null -ne $Failed) { try { throw $InlineFailure } catch { $Failed['Error'] = $_ }; return }
        if ($null -ne $InlineFailure) { & { $ErrorActionPreference = 'Stop'; throw $InlineFailure } }
        return $InlineOutput
    }

    # A table that cannot be copied, or handed to the shell below, is thrown under Stop: the command is not run.
    try { $CallParameters = @{} + $Parameters } catch { $ErrorActionPreference = 'Stop'; throw }
    $CallParameters['ErrorAction'] = if ($null -ne $Errors) { 'SilentlyContinue' } else { 'Stop' }
    if (-not $ChangesProcessContext -and $Command.Parameters.ContainsKey('DefaultProfile') -and -not $CallParameters.ContainsKey('DefaultProfile'))
    {
        # Fails closed: without this session's context the other runspace could read
        # another subscription (its own saved default) and file its data under this one.
        $Context = try { Get-AzContext -ErrorAction Stop } catch { $null }
        if ($null -eq $Context) { & { $ErrorActionPreference = 'Stop'; throw [System.InvalidOperationException]::new(('{0} was not run: no Azure context to pass to it.' -f $Command.Name)) } }
        $CallParameters['DefaultProfile'] = $Context
    }

    $Shell = [powershell]::Create()
    $CallPool = $null
    # A pool that cannot be opened, or not within the call's limit, is thrown under Stop: the command is not run.
    try
    {
        $CallPool = Get-RdaBoundedCallPool -Command $Command -TimeoutSeconds $TimeoutSeconds
        $Shell.RunspacePool = $CallPool
    }
    catch { $Shell.Dispose(); Exit-RdaBoundedCallPool -Pool $CallPool; $ErrorActionPreference = 'Stop'; throw }
    $Packed = $null -ne $Warnings -or $null -ne $Errors
    if ($Packed)
    {
        # The warnings and errors are read with -WarningVariable and -ErrorVariable in
        # that runspace and handed back with the output.
        if ($null -ne $Warnings -and -not $CallParameters.ContainsKey('WarningAction')) { $CallParameters['WarningAction'] = 'SilentlyContinue' }
        foreach ($Key in @('WarningVariable', 'ErrorVariable')) { $null = $CallParameters.Remove($Key) }
        # The cmdlet is given as its command object, as in the form with no list: a
        # module that does not load in the pool still answers by its object. A
        # failure is caught in the script (a terminating error of a cmdlet ends only
        # its own statement) and is handed back with the lists. The output is taken
        # with the array operator around the call: each object the cmdlet wrote is one
        # entry, as it wrote it. An error of the script itself after the call is
        # caught by the last try and handed back as the failure, so it is thrown to
        # the caller: without that try the script would go on, or end with no object.
        # When the cmdlet had failed as well, its own failure is the one handed back,
        # as the form with no list throws it. The script throws nothing itself (the
        # engine would keep that record), runs in a scope of its own and clears the
        # runspace's error list at its end, so nothing of the call (its output, its
        # parameters, the two lists, an error record) stays in the pool's runspace.
        # Its four variables are set to null first all the same: a variable of one of
        # those names in the runspace's top scope would else be read.
        $null = $Shell.AddScript('param($RdaCommand, $RdaParameters) $RdaWarnings = $null; $RdaErrors = $null; $RdaOutput = $null; $RdaFailure = $null; try { try { $RdaOutput = @(& $RdaCommand @RdaParameters -WarningVariable RdaWarnings -ErrorVariable RdaErrors) } catch { $RdaFailure = $_ }; try { [pscustomobject]@{ RdaBoundedOutput = $RdaOutput; RdaBoundedWarnings = @($RdaWarnings); RdaBoundedErrors = @($RdaErrors); RdaBoundedFailure = $RdaFailure } } catch { if ($null -eq $RdaFailure) { $RdaFailure = $_ }; [pscustomobject]@{ RdaBoundedOutput = $null; RdaBoundedWarnings = $null; RdaBoundedErrors = $null; RdaBoundedFailure = $RdaFailure } } } finally { $Error.Clear() }', $true).AddArgument($Command).AddArgument($CallParameters)
    }
    else
    {
        try { $null = $Shell.AddCommand($Command).AddParameters($CallParameters) } catch { $Shell.Dispose(); Exit-RdaBoundedCallPool -Pool $CallPool; $ErrorActionPreference = 'Stop'; throw }
    }
    # The call is started in the body of the try that gives it up: a call that has
    # started and not ended when this function leaves is given up in the finally
    # block, whatever made it leave, also in the instant after the start. A call
    # that cannot be started does not run and is not given up: the catch throws its
    # error under Stop, so the caller gets the error of the start.
    # Waits in slices, so that a stop request is read at the end of a slice and the
    # call is then given up like one that ran out of time.
    $Handle = $null
    $Ended = $false
    try
    {
        try
        {
            $Handle = $Shell.BeginInvoke()
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not $Ended -and $Clock.Elapsed.TotalSeconds -lt $TimeoutSeconds)
            {
                $Slice = [math]::Min(0.2, $TimeoutSeconds - $Clock.Elapsed.TotalSeconds)
                $Ended = $Handle.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds([math]::Max($Slice, 0.001)))
            }
            # One look after the last slice: a call that has ended is an answer, also when
            # the caller was held past the limit before it could wait for a slice.
            if (-not $Ended) { $Ended = $Handle.IsCompleted }
        }
        finally
        {
            if (-not $Ended -and $null -ne $Handle)
            {
                $null = $Shell.BeginStop($null, $null)
                $State = Get-RdaBoundedCallState
                [System.Threading.Monitor]::Enter($State)
                # The call keeps its pool until it has ended (Clear-RdaEndedCall).
                try { $State.Abandoned++; $State.Left.Add(@{ Shell = $Shell; Pool = $CallPool }) } finally { [System.Threading.Monitor]::Exit($State) }
                (Get-RdaAbandonedCallQueue -Kind Runspace).Enqueue($Shell)
            }
            elseif (-not $Ended) { Exit-RdaBoundedCallPool -Pool $CallPool }
        }
    }
    catch { $ErrorActionPreference = 'Stop'; throw }
    if (-not $Ended)
    {
        $Timeout = [System.TimeoutException]::new(('{0} did not answer within {1} s' -f $Command.Name, $TimeoutSeconds.ToString([cultureinfo]::InvariantCulture)))
        # Marked as this helper's own limit (Test-RdaBoundedTimeout reads the mark): a slow
        # answer is not proof the network was down, so Invoke-RdaBoundedAzCall repeats such
        # a call only once, and counts that repeat as one of its 5 waits.
        $Timeout.Data['RdaBoundedTimeout'] = $true
        $Timeout.Data['RdaBoundedTimeoutSeconds'] = $TimeoutSeconds
        if ($null -ne $Failed) { try { throw $Timeout } catch { $Failed['Error'] = $_ }; return }
        & { $ErrorActionPreference = 'Stop'; throw $Timeout }
    }
    $Failure = $null
    $Output = $null
    try
    {
        $Output = $Shell.EndInvoke($Handle)
        if ($Packed)
        {
            # The script hands back one object. None comes back when a script block that the
            # command runs leaves by break or continue, which ends the script with no error:
            # that is thrown, never handed on as a null answer.
            if ($Output.Count -eq 0) { throw [System.InvalidOperationException]::new('The command was run, but no answer came back from it.') }
            $Result = @($Output)[0]
            $Failure = $Result.RdaBoundedFailure
            if ($null -ne $Warnings) { foreach ($W in @($Result.RdaBoundedWarnings)) { if ($null -ne $W) { $Warnings.Add((Hide-RdaProxySignInInError -ErrorObject $W)) } } }
            if ($null -ne $Errors)
            {
                foreach ($E in @($Result.RdaBoundedErrors))
                {
                    # A terminating error is thrown below, not listed. The engine lists it as an
                    # exception object, not as an error record (a non-terminating error is a record).
                    if ($null -eq $E -or ($null -ne $Failure -and ($E -isnot [System.Management.Automation.ErrorRecord] -or [object]::ReferenceEquals($E, $Failure) -or [object]::ReferenceEquals($E.Exception, $Failure.Exception)))) { continue }
                    $Errors.Add((Hide-RdaProxySignInInError -ErrorObject $E))
                }
            }
            $Output = $Result.RdaBoundedOutput
        }
    }
    catch
    {
        # EndInvoke wraps the cmdlet's own error; the caller reads that one, with its
        # error record when it has one.
        $Failure = $_.Exception
        for ($Depth = 0; $Depth -lt 4; $Depth++)
        {
            if ($Failure -is [System.Management.Automation.MethodInvocationException] -and $null -ne $Failure.InnerException) { $Failure = $Failure.InnerException; continue }
            if ($Failure -is [System.Management.Automation.ActionPreferenceStopException] -and $null -ne $Failure.ErrorRecord -and -not [object]::ReferenceEquals($Failure.ErrorRecord.Exception, $Failure)) { $Failure = $Failure.ErrorRecord }
            break
        }
    }
    finally
    {
        $Shell.Dispose()
        Exit-RdaBoundedCallPool -Pool $CallPool
    }
    # The error text can hold the user and the password of a proxy address, and a running
    # transcript gets the text of what is thrown here.
    if ($null -ne $Failure) { $Failure = Hide-RdaProxySignInInError -ErrorObject $Failure }
    if ($null -ne $Failure -and $null -ne $Failed) { try { throw $Failure } catch { $Failed['Error'] = $_ }; return }
    if ($null -ne $Failure) { & { $ErrorActionPreference = 'Stop'; throw $Failure } }
    return $Output
}

# One Az cmdlet call with a time limit (Invoke-RdaBoundedCommand, by default the
# Resource Graph limit) and the network wait, for a call that has no retry loop of
# its own. A network failure waits for Azure (Wait-RdaNetworkRecovery; -Activity
# names the call) and makes the same call again, at most 5 times for one call; a
# call that only ran out of its time limit is repeated once. There is no cap for
# a whole run. The check that Azure answers asks the Azure Resource Manager root
# of the signed-in cloud, and with -HostUri the host of that address too. A call to
# another host that passes no -HostUri can wait and fail while the root answers.
# Returns what the cmdlet returns and throws what it throws (as with
# -ErrorAction Stop). A caller keeps every call in the body of a try that has a
# catch of every error, in the same script block as the call. With no try
# statement around the call the throw ends the caller's script, also under the
# preference SilentlyContinue or Ignore, where the call is a statement of the
# script, or of a function called from such a statement, and neither has a
# trap; for every other place, see the comment above Invoke-RdaBoundedCommand. A
# caller that passes a list must catch a throw too: the list holds what was
# written before the
# failure, and the failure is thrown, not listed. What is thrown is the error
# record the call threw. When the call is made again after a wait, what the
# failed try wrote is taken out of the lists first: they hold what the caller
# gave and what the last try wrote. A function of a script, or a script file,
# sent through it also sees this helper's variables; once a try has thrown, it
# reads $_ as empty in every later try, since this helper's own catch has run.
# A try whose failure was only listed changes nothing: the next try reads the $_
# it read before. A function of a module sees none of this.
# An Az cmdlet catches the exception of its work and writes it as a non-terminating
# error (the base class of the cmdlets does that, AzurePSCmdlet.ProcessRecord:
# https://github.com/Azure/azure-powershell-common/blob/main/src/Common/AzurePSCmdlet.cs).
# With -Errors the call then returns, with that error in the list. So with
# -Errors a try that leaves a network failure in the list (read by
# Test-RdaNetworkFailure) is a failed try as well: its output and what it wrote
# are dropped, the wait is made, and the call is made again, up to the same 5
# waits. After the last try the first such error is thrown (the form with no
# list throws it too, when it is the first error the cmdlet writes; another
# error written before it is thrown at once there, with no wait), and no record
# of it is left in the list, also when the engine listed it more than once; the
# other errors of that try stay in the list, and so does an exception object
# that the engine listed beside such a record. A cmdlet that writes a network
# failure and then throws another error is read the same way: the network
# failure decides. Without -Errors (no list, or -Warnings only) the helper
# cannot read a written error. A network failure that a command writes and does
# not throw is then not waited for: a function that writes it with -ErrorAction
# Continue and goes on, or a block that a cmdlet runs: with no -Errors list that
# error is not thrown or listed. A command that takes no common parameters lists
# nothing (see above Invoke-RdaBoundedCommand), so its written failure is not
# waited for with -Errors either, under the preference Continue.
# A cmdlet can also write a network failure only as a warning, and end with no
# output and no error: Get-AzSubscription and Get-AzAccessToken write "Unable to
# acquire token for tenant '<tenant>' with error '<message>'" (RMProfileClient,
# https://github.com/Azure/azure-powershell/blob/main/src/Accounts/Accounts/Models/RMProfileClient.cs).
# So with -Warnings a try that hands back nothing and leaves such a warning (read
# by its text, Test-RdaNetworkWarningText: a warning carries no exception) is a
# failed try too. After the last try the text of the warning is thrown, and the
# warning is taken out of the list. A try with any output keeps it, and its warnings.
# The cost of never handing back a half answer: with -Errors a try that lists a
# network failure does not hand back its output, also when the rest of the answer
# was whole, and also when the command caught the failure itself and went past it
# (the engine lists it; seen by run for an advanced function, and for a block that
# ForEach-Object or Invoke-Command runs; a compiled cmdlet that catches a failure in
# its own code lists nothing and is not hit). Such a call takes up to six tries and
# five waits (a wait that ends well takes at least 15 s, the time of its first
# check), and then throws. A failure of one item that never heals, while Azure
# Resource Manager's root answers, ends every such call that way, in every run.
function Global:Invoke-RdaBoundedAzCall
{
    param(
        [Parameter(Mandatory = $true)][string]$CommandName,
        [hashtable]$Parameters = @{},
        [string]$Activity = 'an Azure call',
        [switch]$ChangesProcessContext,
        [System.Collections.Generic.List[object]]$Warnings,
        [System.Collections.Generic.List[object]]$Errors,
        [double]$TimeoutSeconds = (Get-RdaCallTimeoutSeconds -Kind Graph),
        # An address on the host the call asks, when that is not Azure Resource Manager
        # (Wait-RdaNetworkRecovery -HostUri).
        [string]$HostUri
    )
    $NetworkWaits = 0
    $TimeoutWaits = 0
    $WarningsGiven = if ($null -ne $Warnings) { $Warnings.Count } else { 0 }
    $ErrorsGiven = if ($null -ne $Errors) { $Errors.Count } else { 0 }
    while ($true)
    {
        $Failure = $null
        $Output = @()
        try { $Output = @(Invoke-RdaBoundedCommand -CommandName $CommandName -Parameters $Parameters -TimeoutSeconds $TimeoutSeconds -ChangesProcessContext:$ChangesProcessContext -Warnings $Warnings -Errors $Errors) }
        catch { $Failure = $_ }
        # A network failure that the cmdlet wrote as an error (see above): the first one this try added.
        $Listed = $null
        if ($null -ne $Errors)
        {
            for ($I = $ErrorsGiven; $I -lt $Errors.Count; $I++)
            {
                if ($Errors[$I] -is [System.Management.Automation.ErrorRecord] -and (Test-RdaNetworkFailure -Exception $Errors[$I])) { $Listed = $Errors[$I]; break }
            }
        }
        # A network failure that the cmdlet wrote only as a warning (see above).
        $Warned = $null
        if ($null -eq $Failure -and $null -eq $Listed -and $null -ne $Warnings -and @($Output | Where-Object { $null -ne $_ }).Count -eq 0)
        {
            for ($I = $WarningsGiven; $I -lt $Warnings.Count; $I++)
            {
                if (Test-RdaNetworkWarningText -Text ([string]$Warnings[$I])) { $Warned = $Warnings[$I]; break }
            }
            if ($null -ne $Warned)
            {
                $Failure = [System.InvalidOperationException]::new([string]$Warned)
                $Failure.Data['RdaNetworkWarning'] = $true
            }
        }
        if ($null -eq $Failure -and $null -eq $Listed) { return $Output }
        $Cause = if ($null -ne $Listed) { $Listed } else { $Failure }
        $OwnTimeout = Test-RdaBoundedTimeout -Exception $Cause
        if ($NetworkWaits -lt 5 -and -not ($OwnTimeout -and $TimeoutWaits -ge 1) -and (Test-RdaNetworkFailure -Exception $Cause) -and (Wait-RdaNetworkRecovery -Activity $Activity -Exception $Cause -HostUri $HostUri))
        {
            $NetworkWaits++
            if ($OwnTimeout) { $TimeoutWaits++ }
            if ($null -ne $Warnings -and $Warnings.Count -gt $WarningsGiven) { $Warnings.RemoveRange($WarningsGiven, $Warnings.Count - $WarningsGiven) }
            if ($null -ne $Errors -and $Errors.Count -gt $ErrorsGiven) { $Errors.RemoveRange($ErrorsGiven, $Errors.Count - $ErrorsGiven) }
            continue
        }
        if ($null -ne $Listed)
        {
            # Thrown, not listed: every record of that failure which this try listed is taken
            # out (the engine can list one caught failure more than once). What the caller
            # gave stays.
            for ($I = $Errors.Count - 1; $I -ge $ErrorsGiven; $I--)
            {
                if ($Errors[$I] -is [System.Management.Automation.ErrorRecord] -and [object]::ReferenceEquals($Errors[$I].Exception, $Listed.Exception)) { $Errors.RemoveAt($I) }
            }
            & { $ErrorActionPreference = 'Stop'; throw $Listed }
        }
        if ($null -ne $Warned) { $null = $Warnings.Remove($Warned) }
        & { $ErrorActionPreference = 'Stop'; throw $Failure }
    }
}

# Points this process's Azure context at $Tenant with the sign-in it holds (no
# new sign-in), bounded and with the network wait (Invoke-RdaBoundedAzCall). A
# switch that fails is logged as a warning and the run goes on. The callers in
# the sign-in steps of ResourceInventory.ps1 check the context afterwards; the
# one for a run under -RunAllSubs does not, and a switch that lands late there
# moves the process to the tenant that run asked for.
# A switch given up on its time limit is left running (Invoke-RdaBoundedCommand)
# and can still land later: it then moves this process to $Tenant after the
# caller has read the context. So once the switch has failed, this waits up to
# $SettleSeconds (by default the switch's own limit, 120 s) for every call given
# up since it began to end, in slices of 0.2 s, and the caller's check reads the
# context as it is once they have ended. One still running after that is
# logged: it can still move the context, and each usage page is read only after
# a check of the context (ResourceInventory.ps1). Calls given up in other
# runspaces in that time are waited for too; the wait ends at $SettleSeconds.
function Global:Switch-RdaProcessTenant
{
    param(
        [Parameter(Mandatory = $true)][string]$Tenant,
        [ValidateRange(0, 86400)][double]$SettleSeconds = 120
    )
    $Queue = Get-RdaAbandonedCallQueue -Kind Runspace
    $Before = $Queue.Count
    try { $null = Invoke-RdaBoundedAzCall -CommandName 'Set-AzContext' -Parameters @{ Tenant = $Tenant; Scope = 'Process' } -ChangesProcessContext -Activity 'a switch to the tenant' -HostUri (Get-RdaSignInUri) }
    catch
    {
        Write-Log -Message ('Could not switch this process to tenant {0}: {1}' -f $Tenant, $_.Exception.Message) -Severity 'Warning'
        $Left = @($Queue.ToArray() | Select-Object -Skip $Before | Where-Object { $_ -is [powershell] })
        if ($Left.Count -gt 0)
        {
            $Done = @('Completed', 'Failed', 'Stopped')
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            $Running = @($Left | Where-Object { $Done -notcontains [string]$_.InvocationStateInfo.State })
            while ($Running.Count -gt 0 -and $Clock.Elapsed.TotalSeconds -lt $SettleSeconds)
            {
                [System.Threading.Thread]::Sleep([int][math]::Max(1, [math]::Min(200, ($SettleSeconds - $Clock.Elapsed.TotalSeconds) * 1000)))
                $Running = @($Left | Where-Object { $Done -notcontains [string]$_.InvocationStateInfo.State })
            }
            if ($Running.Count -gt 0)
            {
                Write-Log -Message ('A switch to tenant {0} that was given up was still running {1} s later; it can still move this process to that tenant, so each usage page is read only after a check of the context.' -f $Tenant, $SettleSeconds.ToString([cultureinfo]::InvariantCulture)) -Severity 'Warning'
            }
        }
    }
}

# The calls of this process given up while still running, kept in the
# AppDomain so the runspaces of ForEach-Object -Parallel and thread jobs add to
# the same lists. 'Runspace' holds the PowerShell instances
# Invoke-RdaBoundedCommand left; 'ThreadJob' holds the metrics requests left,
# which keep their Start-ThreadJob slot until they return. A call that returns
# later ends by itself (its State is then Completed, Failed or Stopped), and
# only those still running count (Get-RdaStuckCallCount); nothing removes it
# from its list, which grows by one for each call given up (the count of 8 that
# replaces the pools counts those too, even after they returned). Once it has
# ended, what it held is freed: a call by Clear-RdaEndedCall, a thread job here,
# when its list is asked for (each metrics phase does, and Dispose() of a job that
# has ended waits for nothing). Its state can still be read. Each list is
# made once, under a lock that every runspace of the process shares (an
# interned string, for the reason given above Get-RdaBoundedCallState), so two
# first calls given up at once do not make a list each.
function Global:Get-RdaAbandonedCallQueue
{
    param([ValidateSet('Runspace', 'ThreadJob')][string]$Kind = 'Runspace')
    $Key = [string]::Intern('Rda.Abandoned.' + $Kind)
    $Queue = [AppDomain]::CurrentDomain.GetData($Key)
    if ($null -ne $Queue)
    {
        if ($Kind -eq 'ThreadJob')
        {
            foreach ($Job in $Queue)
            {
                if ($Job -is [System.Management.Automation.Job] -and @('Completed', 'Failed', 'Stopped') -contains [string]$Job.State) { try { $Job.Dispose() } catch { $null = $_ } }
            }
        }
        return , $Queue
    }
    [System.Threading.Monitor]::Enter($Key)
    try
    {
        $Queue = [AppDomain]::CurrentDomain.GetData($Key)
        if ($null -eq $Queue)
        {
            $Queue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
            [AppDomain]::CurrentDomain.SetData($Key, $Queue)
        }
        return , $Queue
    }
    finally
    {
        [System.Threading.Monitor]::Exit($Key)
    }
}

# How many left calls of $Kind are still running (a thread job's State, or a
# PowerShell instance's invocation state, not yet Completed, Failed or Stopped).
# -EarlierRuns counts only the calls left before this top-level run started
# (Reset-RdaNetworkState notes how many each list held then; the lists only
# grow, in order), so a run can tell its own given-up calls from those of an
# earlier run in the same PowerShell session.
function Global:Get-RdaStuckCallCount
{
    param([ValidateSet('Runspace', 'ThreadJob')][string]$Kind = 'Runspace', [switch]$EarlierRuns)
    $Done = @('Completed', 'Failed', 'Stopped')
    $Limit = [int]::MaxValue
    if ($EarlierRuns)
    {
        $Baseline = Get-Variable -Name 'RdaAbandonedBaseline' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $Limit = if ($Baseline -is [hashtable] -and $Baseline.ContainsKey($Kind)) { [int]$Baseline[$Kind] } else { 0 }
    }
    $Count = 0
    $Index = 0
    foreach ($Call in (Get-RdaAbandonedCallQueue -Kind $Kind))
    {
        if ($Index -ge $Limit) { break }
        $Index++
        $State = if ($Call -is [powershell]) { [string]$Call.InvocationStateInfo.State } else { [string]$Call.State }
        if ($Done -notcontains $State) { $Count++ }
    }
    return $Count
}

# ---- A run stopped by Ctrl+C ----
# Ctrl+C stops a script between two of its lines, and PowerShell then ends a
# `pwsh -File` process with exit code 0 and no line of its own, so a scheduler
# reads the stop as a clean run. A finally block around the whole script would
# change how the script goes on after an error that ends one statement, so the
# stop is seen from outside instead: PowerShell reports it on the command that
# runs the script (Pipeline.StateChanged) before anything is stopped. The
# handler is compiled, because it runs on a thread with no PowerShell runspace.
# It prints the run's line (Set-RdaStopNotice) and sets exit code 130; once the
# run has come to its own exit code (Code) it prints nothing and keeps that
# code. It does nothing when the script is not running, so a Ctrl+C in the
# session that started the run, after the run, is left alone. In a run with
# -Obfuscate the line passes the filter of the screen first (Screen); when that
# fails or takes over a second, the line is printed without the folder it names.
# A call to Azure that never answers keeps a thread PowerShell waits for, so a
# stopped process, or a session the person leaves later, would never end. So a
# stop gives the process 5 seconds from the moment its runspace is closed, which
# is after every finally block, and then ends it with the exit code it came to
# (EndWithRunspace). An open session closes its runspace only when it is left.
function Global:Get-RdaStopNoticeSource
{
    return @'
using System;
using System.Collections;
using System.Globalization;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;

namespace RdaStopNotice
{
    public static class WatchV1
    {
        private static int ends;

        // Once the runspace of the session closes, the process has that many milliseconds to end by itself; then
        // it is ended with the exit code the console host came to. Set up once in a process. False when
        // that code cannot be read.
        public static bool EndWithRunspace(Runspace runspace, PSHost host, int milliseconds)
        {
            PropertyInfo external = host.GetType().GetProperty("ExternalHost", BindingFlags.NonPublic | BindingFlags.Instance);
            object console = external == null ? null : external.GetValue(host);
            FieldInfo code = console == null ? null : console.GetType().GetField("ExitCode", BindingFlags.NonPublic | BindingFlags.Public | BindingFlags.Instance);
            if (code == null) { return false; }
            if (Interlocked.Exchange(ref ends, 1) == 1) { return true; }
            runspace.StateChanged += (sender, e) =>
            {
                if (e.RunspaceStateInfo.State != RunspaceState.Closed) { return; }
                Thread wait = new Thread(() => { Thread.Sleep(milliseconds); Environment.Exit(unchecked((int)Convert.ToInt64(code.GetValue(console), CultureInfo.InvariantCulture))); });
                wait.IsBackground = true;
                wait.Start();
            };
            return true;
        }

        // False when the command that runs the script cannot be read.
        public static bool Start(Runspace runspace, PSHost host, PSVariable exitCode, Hashtable state)
        {
            MethodInfo current = typeof(Runspace).GetMethod("GetCurrentlyRunningPipeline", BindingFlags.NonPublic | BindingFlags.Instance);
            Pipeline pipeline = current == null ? null : current.Invoke(runspace, null) as Pipeline;
            if (pipeline == null) { return false; }
            pipeline.StateChanged += (sender, e) =>
            {
                PipelineState now = e.PipelineStateInfo.State;
                if (now != PipelineState.Stopping && now != PipelineState.Stopped) { return; }
                try { Stopped(runspace, host, exitCode, state); } catch (Exception) { }
            };
            return true;
        }

        private static void Stopped(Runspace runspace, PSHost host, PSVariable exitCode, Hashtable state)
        {
            // Held to the end: the script goes on with its finally blocks at once, and Finish waits there.
            lock (state)
            {
                if (true.Equals(state["Seen"]) || !IsRunning(runspace, state["ScriptPath"] as string)) { return; }
                state["Seen"] = true;
                object ended = state["Code"];
                int code = ended == null ? 130 : Convert.ToInt32(ended, CultureInfo.InvariantCulture);
                if (true.Equals(state["OwnsProcess"])) { host.SetShouldExit(code); }
                exitCode.Value = code;
                try { EndWithRunspace(runspace, host, 5000); } catch (Exception) { }
                if (ended == null) { Print(runspace, host, state); }
            }
        }

        // For a finally block of the script: comes back once the line is printed and in the transcript.
        public static void Finish(Runspace runspace, PSHost host, Hashtable state)
        {
            lock (state)
            {
                if (true.Equals(state["Seen"])) { return; }
                state["Seen"] = true;
                Print(runspace, host, state);
            }
        }

        private static void Print(Runspace runspace, PSHost host, Hashtable state)
        {
            string line = Masked(state["Line"] as string, state["Folder"] as string, state["Screen"] as Func<string, string>);
            // Not waited for without end: the run may hold the screen, for a question it asks.
            Task.Run(() => host.UI.WriteLine(ConsoleColor.Yellow, host.UI.RawUI.BackgroundColor, line)).Wait(2000);
            // The host does not add the line to an open transcript, as Write-Host does.
            MethodInfo log = typeof(PSHostUserInterface).GetMethod("TranscribeResult", BindingFlags.NonPublic | BindingFlags.Instance, null, new Type[] { typeof(Runspace), typeof(string) }, null);
            if (log == null) { return; }
            Task.Run(() =>
            {
                // The transcript is found by the runspace of the thread, and a pool thread can still have another.
                Runspace own = Runspace.DefaultRunspace;
                Runspace.DefaultRunspace = runspace;
                try { log.Invoke(host.UI, new object[] { runspace, line }); } finally { Runspace.DefaultRunspace = own; }
            }).Wait(2000);
        }

        private static string Masked(string line, string folder, Func<string, string> screen)
        {
            if (screen == null) { return line; }
            try
            {
                Task<string> masked = Task.Run(() => screen(line));
                if (masked.Wait(1000) && !string.IsNullOrEmpty(masked.Result)) { return masked.Result; }
            }
            catch (AggregateException) { }
            return string.IsNullOrEmpty(folder) ? line : line.Replace(folder, "the inventory folder");
        }

        // Whether the script is on the call stack of the runspace.
        private static bool IsRunning(Runspace runspace, string scriptPath)
        {
            for (int i = 0; i < 5; i++)
            {
                try
                {
                    foreach (CallStackFrame frame in runspace.Debugger.GetCallStack())
                    {
                        if (string.Equals(frame.ScriptName, scriptPath, StringComparison.OrdinalIgnoreCase)) { return true; }
                    }
                    return false;
                }
                // The script went on while its call stack was read.
                catch (InvalidOperationException) { }
                catch (ArgumentException) { }
            }
            return true;
        }
    }
}
'@
}

# The filter a stop's line passes in a -Obfuscate run, which also adds the line to
# the run's transcript; $null in any other run.
function Global:Get-RdaStopNoticeScreen
{
    $Screen = if (Get-Command -Name 'Get-RdaMaskedScreen' -ErrorAction SilentlyContinue) { Get-RdaMaskedScreen } else { $null }
    if ($null -eq $Screen) { return $null }
    return [System.Delegate]::CreateDelegate([System.Func[string, string]], $Screen, 'Line')
}

# Starts the above for the script $ScriptPath, with the line a stop prints until
# the first Set-RdaStopNotice. $OwnsProcess: the exit code of this pwsh process
# is the run's (Test-RdaOwnsProcessExit). When it cannot be set up, one line
# says so and the run goes on.
function Global:Start-RdaStopNotice
{
    param([Parameter(Mandatory = $true)][string]$ScriptPath, [bool]$OwnsProcess, [Parameter(Mandatory = $true)][string]$Line, [string]$Source = (Get-RdaStopNoticeSource))
    $Global:RdaStopNotice = $null
    try
    {
        if (-not ('RdaStopNotice.WatchV1' -as [type])) { Add-Type -TypeDefinition $Source -ErrorAction Stop }
        $ExitCode = Get-Variable -Name 'LASTEXITCODE' -Scope Global -ErrorAction SilentlyContinue
        if ($null -eq $ExitCode) { $ExitCode = Set-Variable -Name 'LASTEXITCODE' -Value 0 -Scope Global -PassThru }
        $State = [hashtable]::Synchronized(@{ ScriptPath = $ScriptPath; OwnsProcess = $OwnsProcess; Line = $Line; Folder = ''; Screen = (Get-RdaStopNoticeScreen); Code = $null; Seen = $false })
        if (-not ('RdaStopNotice.WatchV1' -as [type])::Start([System.Management.Automation.Runspaces.Runspace]::DefaultRunspace, $Host, $ExitCode, $State)) { throw 'PowerShell does not say which command it runs' }
        $Global:RdaStopNotice = $State
    }
    catch
    {
        Write-Host ('WARNING: Could not set up the line this run prints when it is stopped by Ctrl+C: {0}. The run goes on. A Ctrl+C can then end it with no line and with exit code 0.' -f $_.Exception.Message) -ForegroundColor Yellow
    }
}

# The line a Ctrl+C prints from here on (-Line, with the folder it names in
# -Folder), or the exit code the run has come to by itself (-Code), which a
# Ctrl+C then keeps. With -ScriptPath only when the notice is that script's.
function Global:Set-RdaStopNotice
{
    param([string]$Line, [string]$Folder, [object]$Code, [string]$ScriptPath)
    $Notice = Get-Variable -Name 'RdaStopNotice' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $Notice -or ($PSBoundParameters.ContainsKey('ScriptPath') -and $ScriptPath -ne $Notice['ScriptPath'])) { return }
    if ($PSBoundParameters.ContainsKey('Line'))
    {
        $Notice['Screen'] = Get-RdaStopNoticeScreen
        $Notice['Folder'] = $Folder
        $Notice['Line'] = $Line
    }
    if ($PSBoundParameters.ContainsKey('Code')) { $Notice['Code'] = $Code }
}

# Whether a top-level run (the wrapper, or a direct ResourceInventory.ps1 run)
# owns its pwsh process: it may set the process's exit code after a Ctrl+C
# (a plain `exit 130` is not enough under `pwsh -File`, which exits 0 after a
# Ctrl+C for an advanced script) and may end the process at once when a
# given-up Azure call would keep it open (Exit-RdaProcess). Either would close
# a session, so this is true only when the script is the process's startup
# script (-File, or the script path as pwsh's first value, which pwsh takes as
# -File) and pwsh was not given -NoExit. -NoExit counts in every form pwsh
# might take, so anything that could be it keeps the run as in a session: any
# argument before the script path that starts with 'noe' once leading '-', '/'
# and dash characters are removed, in any case (pwsh documents -NoExit and
# -noe). On Linux and macOS pwsh turns '\' in a -File path into '/' before it
# runs the script (CommandLineParameterParser.NormalizeFilePath), so the same
# is done here before the comparison; otherwise `pwsh -File '.\script.ps1'`
# would not be recognised. The arguments are read here only; they are never
# printed or logged. Returns $false for anything it cannot read, and when the
# script path is not among the arguments (for example under Start-Job
# -FilePath, whose job process is started without it).
function Global:Test-RdaOwnsProcessExit
{
    param([bool]$IsStartupScript, [string]$ScriptPath, [object]$ProcessArguments)
    if (-not $IsStartupScript -or [string]::IsNullOrWhiteSpace($ScriptPath)) { return $false }
    try
    {
        $Arguments = @($ProcessArguments)
        foreach ($Argument in @($Arguments | Select-Object -Skip 1))
        {
            $Text = [string]$Argument
            if (-not [string]::IsNullOrWhiteSpace($Text))
            {
                $Candidate = if ($IsWindows) { $Text } else { $Text.Replace([char]'\', [char]'/') }
                $IsScript = $false
                try { $IsScript = [string]::Equals([System.IO.Path]::GetFullPath($Candidate), $ScriptPath, [System.StringComparison]::OrdinalIgnoreCase) }
                catch { $IsScript = $false }
                # Everything after the script path is the script's own.
                if ($IsScript) { return $true }
            }
            $Key = $Text.Trim().TrimStart([char]'-', [char]'/', [char]0x2013, [char]0x2014, [char]0x2015)
            if ($Key.StartsWith('noe', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
        return $false
    }
    catch
    {
        return $false
    }
}

# Ends this process with $Code. A call given up while it still waits on a dead
# connection keeps a thread that `exit` waits for, so the process would never
# end and the wrapper would wait on it for good. With any such call left, the
# process is ended at once instead; call this only after every result is saved.
# -OwnsProcess $false (a run started inside a PowerShell session): the process
# is the operator's session, so it is not ended; the script ends and the
# session goes back to its prompt. When the operator leaves the session, or the
# command that ran the script is done, the process gets 5 seconds to end by
# itself and is then ended with the exit code it came to.
# shortcut: a stream job ended this way shows as Failed in the wrapper about 60
# s later (its summary file is still read); upgrade to closing the stuck
# connections if that line confuses runs.
function Global:Exit-RdaProcess
{
    param([int]$Code, [bool]$OwnsProcess = $true)
    # The run that calls this has come to its end by itself (Set-RdaStopNotice). A
    # subscription's run under the wrapper is not that run: the wrapper goes on.
    Set-RdaStopNotice -Code $Code -ScriptPath ([string]$MyInvocation.ScriptName)
    # Every call still stuck keeps the process open, whichever run gave it up;
    # the line names those of an earlier run in this session apart.
    $Abandoned = (Get-RdaStuckCallCount -Kind Runspace) + (Get-RdaStuckCallCount -Kind ThreadJob)
    $Earlier = (Get-RdaStuckCallCount -Kind Runspace -EarlierRuns) + (Get-RdaStuckCallCount -Kind ThreadJob -EarlierRuns)
    $Count = if ($Earlier -gt 0) { '{0} Azure call(s) ({1} of them given up by an earlier run in this PowerShell session)' -f $Abandoned, $Earlier } else { '{0} Azure call(s)' -f $Abandoned }
    if ($Abandoned -gt 0 -and $OwnsProcess)
    {
        Write-Host ('{0} were given up while still waiting; ending this process directly so they cannot keep it open.' -f $Count) -ForegroundColor DarkYellow
        [Console]::Out.Flush()
        [Environment]::Exit($Code)
    }
    if ($Abandoned -gt 0)
    {
        # A session at a prompt goes back to it; a pwsh started with a command that
        # does more after this script ends only when that command is done. The second
        # texts are for a process where this could not be set up.
        $Session = (Get-RdaCommandLineKind -ProcessArguments ([Environment]::GetCommandLineArgs())) -eq 'Session'
        $Watch = 'RdaStopNotice.WatchV1' -as [type]
        $Closes = $Watch -and $Watch::EndWithRunspace([System.Management.Automation.Runspaces.Runspace]::DefaultRunspace, $Host, 5000)
        $Advice = if ($Closes -and $Session) { 'this PowerShell session closes within about 5 seconds when you leave it.' }
        elseif ($Closes) { 'this pwsh process ends within about 5 seconds once its command is done.' }
        elseif ($Session) { 'this PowerShell session may not close on its own, so close its window once you are done with it.' }
        else { 'this pwsh process may not end on its own once its command is done; for unattended runs, start the tool with pwsh -File.' }
        Write-Host ('{0} were given up while still waiting; {1}' -f $Count, $Advice) -ForegroundColor DarkYellow
    }
    exit $Code
}

# How this pwsh process was started, read from its arguments ($ProcessArguments,
# [Environment]::GetCommandLineArgs()) only; they are never printed or logged.
#   'ScriptOnly'  -Command (or -c, -EncodedCommand, -CommandWithArgs) whose text
#                 runs $ScriptPath and nothing else, optionally followed by
#                 `exit` or `exit $LASTEXITCODE`, and no -NoExit: the process ends
#                 when the script does, so a run may end it at once (Exit-RdaProcess)
#                 without cutting anything short. pwsh documents that -Command runs
#                 its text and exits unless -NoExit is given.
#   'Command'     any other -Command, -File or startup argument: the process ends
#                 once its own command is done, not at a prompt.
#   'Session'     no command: an interactive session, which stays at its prompt.
# Anything that cannot be read is 'Command', so a run never ends a process it
# cannot be sure is its own.
function Global:Get-RdaCommandLineKind
{
    param([string]$ScriptPath, [object]$ProcessArguments)
    try
    {
        $Arguments = @(@($ProcessArguments) | Select-Object -Skip 1 | ForEach-Object { [string]$_ })
        $CommandText = $null
        $Started = $false
        for ($I = 0; $I -lt $Arguments.Count; $I++)
        {
            $Key = $Arguments[$I].Trim().TrimStart([char]'-', [char]'/', [char]0x2013, [char]0x2014, [char]0x2015).ToLowerInvariant()
            if ($Key.StartsWith('noe', [System.StringComparison]::Ordinal)) { return 'Command' }
            $IsCommand = $Key -eq 'c' -or $Key -eq 'cwa' -or ($Key.Length -ge 2 -and ('command'.StartsWith($Key, [System.StringComparison]::Ordinal) -or 'commandwithargs'.StartsWith($Key, [System.StringComparison]::Ordinal)))
            $IsEncoded = $Key -eq 'e' -or $Key -eq 'ec' -or ($Key.Length -ge 2 -and 'encodedcommand'.StartsWith($Key, [System.StringComparison]::Ordinal))
            if ($IsCommand)
            {
                $CommandText = (@($Arguments | Select-Object -Skip ($I + 1)) -join ' ')
                $Started = $true
                break
            }
            if ($IsEncoded)
            {
                if ($I + 1 -lt $Arguments.Count) { $CommandText = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Arguments[$I + 1])) }
                $Started = $true
                break
            }
            # -File, or a script path as pwsh's first value: started with a command.
            if ($Key -eq 'f' -or ($Key.Length -ge 2 -and 'file'.StartsWith($Key, [System.StringComparison]::Ordinal)) -or -not $Arguments[$I].StartsWith('-', [System.StringComparison]::Ordinal)) { return 'Command' }
            # The pwsh options that take a value (about_Pwsh): the value is skipped.
            if (@('ex', 'ep', 'executionpolicy', 'if', 'inp', 'inputformat', 'o', 'of', 'outputformat', 'config', 'configurationname', 'configurationfile', 'settings', 'settingsfile', 'wd', 'wo', 'workingdirectory', 'w', 'windowstyle', 'custompipename') -contains $Key) { $I++ }
        }
        if (-not $Started) { return 'Session' }
        if ([string]::IsNullOrWhiteSpace($CommandText) -or [string]::IsNullOrWhiteSpace($ScriptPath)) { return 'Command' }
        $Errors = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($CommandText, [ref]$null, [ref]$Errors)
        if (@($Errors).Count -gt 0 -or $null -ne $Ast.BeginBlock -or $null -ne $Ast.ProcessBlock) { return 'Command' }
        $Statements = @($Ast.EndBlock.Statements)
        if ($Statements.Count -lt 1 -or $Statements.Count -gt 2) { return 'Command' }
        # The first statement: one command, the script itself (by path, with & or .).
        $Pipe = $Statements[0]
        if ($Pipe -isnot [System.Management.Automation.Language.PipelineAst] -or $Pipe.PipelineElements.Count -ne 1) { return 'Command' }
        $Call = $Pipe.PipelineElements[0]
        if ($Call -isnot [System.Management.Automation.Language.CommandAst]) { return 'Command' }
        $Name = $Call.CommandElements[0]
        $Path = if ($Name -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $Name.Value } else { $null }
        if ([string]::IsNullOrWhiteSpace($Path)) { return 'Command' }
        if (-not $IsWindows) { $Path = $Path.Replace([char]'\', [char]'/') }
        if (-not [string]::Equals([System.IO.Path]::GetFullPath($Path), $ScriptPath, [System.StringComparison]::OrdinalIgnoreCase)) { return 'Command' }
        # Its arguments are plain values (no subexpression that could run more).
        foreach ($Element in @($Call.CommandElements | Select-Object -Skip 1))
        {
            if ($Element -isnot [System.Management.Automation.Language.CommandParameterAst] -and $Element -isnot [System.Management.Automation.Language.ConstantExpressionAst] -and $Element -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { return 'Command' }
        }
        if ($Statements.Count -eq 2)
        {
            $Last = $Statements[1]
            if ($Last -isnot [System.Management.Automation.Language.ExitStatementAst]) { return 'Command' }
            # A variable name is read without regard to case, as PowerShell reads it.
            if ($null -ne $Last.Pipeline -and -not [string]::Equals($Last.Pipeline.Extent.Text, '$LASTEXITCODE', [System.StringComparison]::OrdinalIgnoreCase)) { return 'Command' }
        }
        return 'ScriptOnly'
    }
    catch
    {
        return 'Command'
    }
}

# Starts a top-level run (the wrapper, or a direct ResourceInventory.ps1 run)
# with no network state of an earlier run in the same session: a network
# marked down would stop every call of this run at once, and the VM size lists
# cached (or marked unavailable) for a subscription would be reused. It also
# clears the stream marker, so a strict-mode caller can read it and the log
# says "this run"; a stream process sets it again after this reset.
function Global:Reset-RdaNetworkState
{
    $Global:RdaNetworkDown = $false
    # Whether that mark was set because a proxy asked for a sign-in: the end lines
    # of a run then name no time.
    $Global:RdaNetworkProxySignIn = $false
    # The hosts that stayed silent for a whole wait while Azure Resource Manager
    # answered (Wait-RdaNetworkRecovery -HostUri).
    $Global:RdaSilentHosts = @{}
    # The seconds this process has waited for such hosts, all of them together.
    $Global:RdaOtherHostWaitSeconds = 0.0
    $Global:RdaVmSizeSkuCache = @{}
    $Global:RdaStreamProcess = $false
    # A direct ResourceInventory.ps1 run sets it again after this reset.
    $Global:RdaDirectRun = $false
    # The line that says the time limits are off is due once a run.
    $State = Get-RdaBoundedCallState
    [System.Threading.Monitor]::Enter($State)
    try { $State.Remove('LimitsOffSaid') } finally { [System.Threading.Monitor]::Exit($State) }
    # How many given-up calls each list holds as this run starts: the ones before
    # are an earlier run's (Get-RdaStuckCallCount -EarlierRuns).
    $Global:RdaAbandonedBaseline = @{
        Runspace  = (Get-RdaAbandonedCallQueue -Kind Runspace).Count
        ThreadJob = (Get-RdaAbandonedCallQueue -Kind ThreadJob).Count
    }
}

# True once Wait-RdaNetworkRecovery has given up in this runspace
# ($Global:RdaNetworkDown, a global of the runspace that set it: another
# runspace of the process, as a ForEach-Object -Parallel block, reads its own
# unless its caller hands the mark over, as Invoke-SubscriptionCheckInOrder
# does). Read with Get-Variable, so a caller under Set-StrictMode that never ran
# Reset-RdaNetworkState reads $false.
function Global:Test-RdaNetworkDown
{
    [bool](Get-Variable -Name 'RdaNetworkDown' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
}

# Every exception in $Exception's chain: inner exceptions, each inner exception
# of an AggregateException, and an ErrorRecord's exception (at most 20). Given an
# error record (what a catch block holds in $_), the chain is that of the
# exception it holds.
# Extension/Metrics.ps1 copies this function and Test-RdaNetworkFailure by their
# text into its ForEach-Object -Parallel runspaces, so neither calls any other
# function of this file.
function Global:Get-RdaExceptionChain
{
    param([object]$Exception)
    if ($Exception -is [System.Management.Automation.ErrorRecord]) { $Exception = $Exception.Exception }
    $Chain = [System.Collections.Generic.List[object]]::new()
    $Pending = [System.Collections.Generic.Queue[object]]::new()
    $Pending.Enqueue($Exception)
    while ($Pending.Count -gt 0 -and $Chain.Count -lt 20)
    {
        $Ex = $Pending.Dequeue()
        if ($null -eq $Ex -or $Chain.Contains($Ex)) { continue }
        $Chain.Add($Ex)
        if ($Ex -is [System.AggregateException]) { foreach ($Inner in $Ex.InnerExceptions) { $Pending.Enqueue($Inner) } }
        if ($null -ne $Ex.PSObject.Properties['InnerException']) { $Pending.Enqueue($Ex.InnerException) }
        if ($null -ne $Ex.PSObject.Properties['ErrorRecord'] -and $null -ne $Ex.ErrorRecord) { $Pending.Enqueue($Ex.ErrorRecord.Exception) }
    }
    return , $Chain
}

# True when $Exception is (or wraps) the time limit of Invoke-RdaBoundedCommand,
# also when it is given as the error record a catch block holds.
function Global:Test-RdaBoundedTimeout
{
    param([object]$Exception)
    foreach ($Ex in (Get-RdaExceptionChain -Exception $Exception))
    {
        if ($Ex -is [System.Exception] -and $Ex.Data.Contains('RdaBoundedTimeout')) { return $true }
    }
    return $false
}

# True when the call failed because the network did not carry it (DNS,
# connection refused, reset or unreachable, a TLS handshake cut off, an answer
# cut off before its end, or no answer in time). A TLS handshake that failed on
# a certificate, trust or protocol rule is not one.
# False when the exception carries an HTTP status (401, 403, 429, 5xx: the API
# retry code handles those) or for any other failure. A status that is 0, or a
# number below 0, is no HTTP answer, so the rest of the chain is still read (a
# status that is no number reads as an answer). The
# sign-in library's MsalServiceException has an int StatusCode
# (https://learn.microsoft.com/en-us/dotnet/api/microsoft.identity.client.msalserviceexception.statuscode)
# that no HTTP answer sets when its token request timed out: the library throws
# that error with the timeout inside it
# (https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/Http/HttpManager.cs).
# Read from the exception types and their
# codes, which are the same on every OS; the message, which is not (Linux:
# "Name or service not known", Windows: "No such host is known"), is read only
# when no exception in the
# chain carries a code, and only as the English words listed below: on another
# language a failure with no code reads as an ordinary error.
# An HTTP status is read from StatusCode, Response.StatusCode, an int Status
# from 100 to 599 (Azure.RequestFailedException.Status: "Gets the HTTP status code of
# the response. Returns 0 if response was not received",
# https://learn.microsoft.com/en-us/dotnet/api/azure.requestfailedexception.status),
# and Data['RdaHttpStatus'], where New-ConsumptionHttpException keeps the status
# of an answer on every PowerShell (on PowerShell 7.0 HttpRequestException has
# no StatusCode);
# a TimeoutException or an OperationCanceledException (a TaskCanceledException is
# one) anywhere in the chain counts as a lost network, whatever raised it: the
# HTTP client cancels a request that got no answer in time with one, on .NET Core
# 3.1 (PowerShell 7.0) a bare OperationCanceledException with no inner error, as
# when a TLS handshake stalls
# (https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httpclient.getasync),
# and the sign-in library's timeout carries one (above). So a local timeout or a
# cancelled task of another origin reads as a lost network too. A stop of the
# pipeline (Ctrl+C or Stop(): a PipelineStoppedException anywhere in the chain,
# https://learn.microsoft.com/en-us/dotnet/api/system.management.automation.pipelinestoppedexception)
# is no network failure, whatever else the chain holds.
# An exception with the mark RdaNetworkWarning is one that Invoke-RdaBoundedAzCall
# made from a warning that reads as a network failure (Test-RdaNetworkWarningText).
# Given an error record (what a catch block holds in $_), it reads the exception
# the record holds; given anything that is no exception, it returns false.
# It calls Get-RdaExceptionChain only (see the comment above that function).
function Global:Test-RdaNetworkFailure
{
    param([object]$Exception)
    if ($Exception -is [System.Management.Automation.ErrorRecord]) { $Exception = $Exception.Exception }
    if ($Exception -isnot [System.Exception]) { return $false }
    $Chain = Get-RdaExceptionChain -Exception $Exception
    if (@($Chain | Where-Object { $_ -is [System.Management.Automation.PipelineStoppedException] }).Count -gt 0) { return $false }
    if (@($Chain | Where-Object { $_ -is [System.Exception] -and $null -ne $_.Data -and $_.Data.Contains('RdaNetworkWarning') }).Count -gt 0) { return $true }
    # A proxy that asks for a sign-in (HTTP 407) in place of the tunnel: no request
    # reaches Azure until it has one, whatever the call, so it reads as a lost
    # network. The same rule as Test-RdaProxySignIn, written out here since
    # Extension/Metrics.ps1 copies this function by its text.
    foreach ($Ex in $Chain)
    {
        if ($Ex -isnot [System.Net.Http.HttpRequestException]) { continue }
        if ($null -ne $Ex.PSObject.Properties['HttpRequestError'] -and [string]$Ex.HttpRequestError -eq 'ProxyTunnelError' -and $null -ne $Ex.PSObject.Properties['StatusCode'] -and [string]$Ex.StatusCode -eq 'ProxyAuthenticationRequired') { return $true }
        if ([string]$Ex.Message -match "proxy tunnel request to proxy .*failed with status code '407'") { return $true }
    }
    foreach ($Ex in $Chain)
    {
        $Props = $Ex.PSObject.Properties
        $Statuses = @()
        if ($null -ne $Props['StatusCode']) { $Statuses += , $Ex.StatusCode }
        # An int only: WebException.Status, for one, is an enum with another meaning.
        if ($null -ne $Props['Status'] -and $Ex.Status -is [int] -and $Ex.Status -ge 100 -and $Ex.Status -le 599) { $Statuses += , $Ex.Status }
        if ($null -ne $Props['Response'] -and $null -ne $Ex.Response -and $null -ne $Ex.Response.PSObject.Properties['StatusCode']) { $Statuses += , $Ex.Response.StatusCode }
        if ($Ex -is [System.Exception] -and $null -ne $Ex.Data -and $Ex.Data.Contains('RdaHttpStatus')) { $Statuses += , $Ex.Data['RdaHttpStatus'] }
        foreach ($Status in $Statuses)
        {
            if ($null -eq $Status) { continue }
            # A value that is no number is read as a status.
            try { $Number = [int]$Status } catch { $Number = 1 }
            if ($Number -gt 0) { return $false }
        }
    }
    $SocketCodes = @('HostNotFound', 'TryAgain', 'NoData', 'NetworkDown', 'NetworkUnreachable', 'NetworkReset', 'HostDown', 'HostUnreachable', 'ConnectionAborted', 'ConnectionReset', 'ConnectionRefused', 'TimedOut', 'NotConnected', 'Shutdown')
    $HasCode = $false
    $TlsFailed = $false
    foreach ($Ex in $Chain)
    {
        if ($Ex -is [System.Net.Sockets.SocketException])
        {
            $HasCode = $true
            if ($SocketCodes -contains [string]$Ex.SocketErrorCode) { return $true }
        }
        if ($null -ne $Ex.PSObject.Properties['HttpRequestError'] -and [string]$Ex.HttpRequestError -ne 'Unknown')
        {
            $HasCode = $true
            # ProxyTunnelError is left out: from an HTTP proxy it is a refusal (an HTTP
            # answer; the one that asks for a sign-in is read above); a lost link inside a SOCKS failure is still found further down the chain.
            if (@('NameResolutionError', 'ConnectionError', 'ResponseEnded') -contains [string]$Ex.HttpRequestError) { return $true }
            # Decided after the whole chain is read (below).
            if ([string]$Ex.HttpRequestError -eq 'SecureConnectionError') { $TlsFailed = $true }
        }
        # A timeout or a cancelled operation of any origin (see above).
        if ($Ex -is [System.TimeoutException] -or $Ex -is [System.OperationCanceledException]) { return $true }
    }
    # A TLS handshake that failed. SecureConnectionError says only that the
    # handshake failed, not why. SslStream reports a certificate, trust or protocol
    # failure as an AuthenticationException, which waiting cannot cure. A handshake
    # cut off by a lost link carries an I/O error (IOException) or a socket error
    # (found above), and only that reads as a network failure. With neither, it fails
    # as any other error.
    if ($TlsFailed)
    {
        $Auth = @($Chain | Where-Object { $_ -is [System.Security.Authentication.AuthenticationException] }).Count -gt 0
        $Io = @($Chain | Where-Object { $_ -is [System.IO.IOException] }).Count -gt 0
        return ($Io -and -not $Auth)
    }
    if ($HasCode) { return $false }
    $FromHttpClient = @($Chain | Where-Object { $_ -is [System.Net.Http.HttpRequestException] }).Count -gt 0
    $Auth = @($Chain | Where-Object { $_ -is [System.Security.Authentication.AuthenticationException] }).Count -gt 0
    foreach ($Ex in $Chain)
    {
        # A TLS handshake cut off on .NET Core 3.1 to .NET 7 (PowerShell 7.0 to 7.3),
        # which have no HttpRequestError code: the HTTP client's HttpRequestException
        # holds a plain IOException that SslStream threw (its Source is the
        # System.Net.Security assembly), with no inner error. SslStream reports a
        # failed authentication (a certificate, trust or protocol rule) as an
        # AuthenticationException
        # (https://learn.microsoft.com/en-us/dotnet/api/system.net.security.sslstream.authenticateasclientasync),
        # and a chain that holds one is no network failure. Read from the types and the
        # source, not from the message. Seen on PowerShell 7.0.13 when the other end
        # closed or reset the connection during the handshake; there an answer that is
        # no TLS at all (plain HTTP on the TLS port) has the same shape, so it reads as
        # a lost network too (on .NET 8 it is an AuthenticationException).
        if ($Ex.GetType() -eq [System.IO.IOException] -and [string]$Ex.Source -eq 'System.Net.Security' -and $null -eq $Ex.InnerException -and $FromHttpClient -and -not $Auth) { return $true }
        # An answer cut off before its end on .NET Core 3.1 to .NET 7 (PowerShell
        # 7.0 to 7.3), which have no HttpRequestError code: a plain IOException
        # that the HTTP client itself threw (its Source is the System.Net.Http
        # assembly), with no inner error. Read from the type and the source, not
        # from the message, which can be translated. .NET 8 throws HttpIOException,
        # with the code ResponseEnded (above).
        # A message can hold text that a caller chose (a command name or a path that is
        # not found, an argument that an error quotes, a function's own text): such text
        # that holds one of these phrases reads as a network failure too.
        if ($Ex.GetType() -eq [System.IO.IOException] -and [string]$Ex.Source -eq 'System.Net.Http' -and $null -eq $Ex.InnerException) { return $true }
        if ([regex]::IsMatch([string]$Ex.Message, 'nodename nor servname|name or service not known|no such host is known|remote name could not be resolved|temporary failure in name resolution|network is unreachable|no route to host|connection (was )?reset|connection refused', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')) { return $true }
    }
    return $false
}

# $true when a proxy answered with HTTP 407 (it asks for a sign-in) in place of the
# tunnel to the host. .NET says so in the exception of the HTTP client: from .NET 9
# on with the code ProxyTunnelError and the status 407, before that in its text
# only ("The proxy tunnel request to proxy '<proxy>' failed with status code
# '407'."), which .NET has in English only. The text holds the address of the proxy,
# so it is read here and never handed on.
function Global:Test-RdaProxySignIn
{
    param([object]$Exception)
    if ($Exception -is [System.Management.Automation.ErrorRecord]) { $Exception = $Exception.Exception }
    if ($Exception -isnot [System.Exception]) { return $false }
    foreach ($Ex in (Get-RdaExceptionChain -Exception $Exception))
    {
        if ($Ex -isnot [System.Net.Http.HttpRequestException]) { continue }
        if ($null -ne $Ex.PSObject.Properties['HttpRequestError'] -and [string]$Ex.HttpRequestError -eq 'ProxyTunnelError' -and $null -ne $Ex.PSObject.Properties['StatusCode'] -and [string]$Ex.StatusCode -eq 'ProxyAuthenticationRequired') { return $true }
        if ([string]$Ex.Message -match "proxy tunnel request to proxy .*failed with status code '407'") { return $true }
    }
    return $false
}

# $true when the text of a warning says that the network did not carry a request:
# the message of the exception a cmdlet caught, which is all a warning keeps of it.
# The words are those of Linux, macOS and Windows for a failed name lookup or
# connection (Test-RdaNetworkFailure reads the same ones), and .NET's for a request
# that ran out of time or was cut off, or that a proxy refused since it asks for a
# sign-in (HTTP 407). A text with a Microsoft Entra code (AADSTS)
# is an answer, so it never is one. On a system in another language the words of the
# system are not found, and the warning is read as any other.
function Global:Test-RdaNetworkWarningText
{
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text) -or $Text.Contains('AADSTS')) { return $false }
    if (Test-RdaNetworkFailure -Exception ([System.Exception]::new($Text))) { return $true }
    return [regex]::IsMatch($Text, 'resource temporarily unavailable|(connection|operation) timed out|connection attempt failed|HttpClient\.Timeout|(task|operation) was canceled|error occurred while sending the request|proxy tunnel request to proxy .*failed with status code ''407''', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')
}

# Asks Azure Resource Manager for its root page, without signing in, through
# .NET only (no OS tool).
# Returns Ok, Status and, on failure, which step failed (the rule for Ok is in
# the body). With no -Uri it asks the Resource Manager of the signed-in cloud,
# and management.azure.com when there is none. With -AnyAnswer, for a host that is
# not Azure Resource Manager, an answer of any HTTP status but 407 is Ok: with
# certificate checks on it comes from that host or from a proxy that the machine
# trusts, so the host counts as reached. A 407 is a proxy's. A failed check says in
# NameNotFound whether the name lookup answered that the host has no address (a
# lookup that got no answer is not that), and in ProxySignIn whether a proxy asked
# for a sign-in in place of the tunnel to the host (Test-RdaProxySignIn).
function Global:Test-RdaAzureEndpoint
{
    param(
        [string]$Uri,
        [ValidateRange(0.001, 86400)][double]$TimeoutSeconds = (Get-RdaCallTimeoutSeconds -Kind Probe),
        [switch]$AnyAnswer,
        # For tests only: talk to a local listener even where HTTP_PROXY is set. A run
        # never passes it.
        [switch]$NoProxy
    )
    if ([string]::IsNullOrEmpty($Uri))
    {
        $Uri = 'https://management.azure.com/'
        $Context = if (Get-Command -Name 'Get-AzContext' -ErrorAction SilentlyContinue) { try { Get-AzContext -ErrorAction Stop } catch { $null } }
        if ($null -ne $Context -and $null -ne $Context.PSObject.Properties['Environment'] -and $null -ne $Context.Environment -and -not [string]::IsNullOrEmpty([string]$Context.Environment.ResourceManagerUrl))
        {
            $Uri = [string]$Context.Environment.ResourceManagerUrl
        }
    }
    # No redirects: a captive portal answers with one, and the page it leads to is not Azure.
    $Handler = [System.Net.Http.HttpClientHandler]::new()
    $Handler.AllowAutoRedirect = $false
    if ($NoProxy) { $Handler.UseProxy = $false }
    $Client = [System.Net.Http.HttpClient]::new($Handler)
    $Client.Timeout = [TimeSpan]::FromSeconds($TimeoutSeconds)
    try
    {
        $Response = $Client.GetAsync($Uri).GetAwaiter().GetResult()
        $Status = [int]$Response.StatusCode
        if ($AnyAnswer)
        {
            $Response.Dispose()
            if ($Status -eq 407) { return [pscustomobject]@{ Ok = $false; Status = $Status; Failure = 'HTTP 407 (from a proxy, not from the host)' } }
            return [pscustomobject]@{ Ok = $true; Status = $Status; Failure = $null }
        }
        $FromArm = $Response.Headers.Contains('x-ms-request-id') -or $Response.Headers.Contains('x-ms-routing-request-id')
        # Without those headers (a cloud or proxy that does not send or keep them),
        # the body is read: Azure Resource Manager answers a failed request with its
        # error response, a JSON object whose "error" holds a "code" string (seen on
        # 2026-12-15 at management.azure.com: HTTP 400 with both headers and the code
        # MissingApiVersionParameter). A proxy, gateway or captive portal page is not
        # that.
        if (-not $FromArm)
        {
            $Body = try { $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult() } catch { '' }
            $Parsed = try { $Body | ConvertFrom-Json -ErrorAction Stop } catch { $null }
            $FromArm = $null -ne $Parsed -and $null -ne $Parsed.PSObject.Properties['error'] -and $null -ne $Parsed.error -and $null -ne $Parsed.error.PSObject.Properties['code'] -and $Parsed.error.code -is [string] -and -not [string]::IsNullOrWhiteSpace($Parsed.error.code)
        }
        $Response.Dispose()
        # The rule: Ok only when the answer is ARM's (its request id, or its error
        # response) and is not a redirect (3xx), 407 or 408. With certificate checks on,
        # an answer at all proves DNS, TCP 443 and TLS to the Resource Manager host work;
        # it says nothing about access. An ARM 5xx counts as Ok: the network is back and
        # the API retry code handles the 5xx. Any other answer is never Ok, whatever its
        # status.
        if (-not $FromArm -or $Status -eq 407 -or $Status -eq 408 -or ($Status -ge 300 -and $Status -lt 400))
        {
            $Reason = if ($FromArm) { 'Azure answered, but a redirect, 407 or 408 does not prove the network is back' } else { 'no ARM request id or error response, so this response does not prove Azure answered' }
            return [pscustomobject]@{ Ok = $false; Status = $Status; Failure = ('HTTP {0} ({1})' -f $Status, $Reason) }
        }
        return [pscustomobject]@{ Ok = $true; Status = $Status; Failure = $null }
    }
    catch
    {
        $Step = 'HTTPS failed'
        $Chain = Get-RdaExceptionChain -Exception $_.Exception
        $NoAddress = @($Chain | Where-Object { $_ -is [System.Net.Sockets.SocketException] -and [string]$_.SocketErrorCode -in 'HostNotFound', 'NoData' }).Count -gt 0
        if (Test-RdaProxySignIn -Exception $_.Exception)
        {
            return [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'the proxy asks for a sign-in (HTTP 407)'; NameNotFound = $false; ProxySignIn = $true }
        }
        foreach ($Ex in $Chain)
        {
            if ($Ex -is [System.Threading.Tasks.TaskCanceledException] -or $Ex -is [System.TimeoutException]) { $Step = ('no answer within {0} s' -f $TimeoutSeconds.ToString([cultureinfo]::InvariantCulture)); break }
            if ($null -ne $Ex.PSObject.Properties['HttpRequestError'])
            {
                $Code = [string]$Ex.HttpRequestError
                if ($Code -eq 'NameResolutionError') { $Step = 'DNS failed'; break }
                if ($Code -eq 'ConnectionError') { $Step = 'TCP 443 failed'; break }
                if ($Code -eq 'SecureConnectionError') { $Step = 'TLS failed'; break }
            }
            if ($Ex -is [System.Net.Sockets.SocketException] -and [string]$Ex.SocketErrorCode -in 'HostNotFound', 'TryAgain', 'NoData') { $Step = 'DNS failed'; break }
        }
        return [pscustomobject]@{ Ok = $false; Status = $null; Failure = $Step; NameNotFound = $NoAddress }
    }
    finally
    {
        $Client.Dispose()
    }
}

# The seconds a stopwatch has run. The wait reads its clock through this function
# only so that a test can set the time and need not run for real seconds.
function Global:Get-RdaElapsedSeconds
{
    param([Parameter(Mandatory = $true)][System.Diagnostics.Stopwatch]$Clock)
    return $Clock.Elapsed.TotalSeconds
}

# After a network failure: checks Azure on a growing schedule (15, 30, 60,
# then every 120 s), so an outage of a few minutes costs a pause and not a failed
# subscription. No check of the schedule starts at or after $BudgetSeconds
# (600 s): the last one is due at 585 s, and the wait gives up when it fails,
# at 585 s when it fails at once and by 600 s when it takes its limit. True when Azure
# answers again: the caller makes the same call once more, counting no attempt.
# False when it does not: $Global:RdaNetworkDown is set, so every later call in
# this runspace returns false at once, without waiting, and a caller reads
# Test-RdaNetworkDown to stop starting new work: the run (a stream, or the
# sequential loop of Run-AllSubscriptions.ps1) stops after the current
# subscription, which is not counted toward its retry limit, leaving the rest
# for -Resume.
# The wait never gives up without having asked Azure after its last pause. When
# its clock has passed the deadline during a pause (the machine slept, which the
# clock counts on Windows, or the process was held: the clock counts that on every
# system), or the first check is due at or after the deadline, it makes one last
# check, which lasts up to the check's own limit (15 s): a try that fails before
# that, as a name lookup does at once while a link is not back yet, is made again
# after a pause of 3 s, while at least 1 s of the limit is left after the pause.
# Tries that fail at once are made at 0, 3, 6, 9 and 12 s, and the wait ends right
# after the last, at 12 s. So the wait takes at most $BudgetSeconds plus one
# check's limit, 615 s by default, not counting time the machine slept or the
# process was held. A try whose limit was cut can run past it, when a name lookup
# takes longer than that limit (Microsoft: "A Domain Name System (DNS) query may
# take up to 15 seconds to return or time out", HttpClient.Timeout): then the wait
# takes longer than 615 s, by up to that lookup. A stop request (Ctrl+C) ends the
# wait with no further check: at once during a pause, and when the running check
# returns during a check.
# With -HostUri a check asks two hosts: Azure Resource Manager and, once that
# answers, the host of that address, which the failed call asked. Both must answer
# before the call is made again. When a check of the wait found Azure Resource
# Manager and none found that host, the network is not down, also when Azure Resource
# Manager missed the last check: the host is kept in
# $Global:RdaSilentHosts, the wait returns true and the call is made again, so it ends
# as it does when its host fails and Azure answers. A later wait for a call to a host
# on that list asks Azure Resource Manager only. So a host that stays silent costs a
# process one whole wait, and never stops the run as a lost network does. Two bounds
# end such a wait earlier, in the same way:
# - All waits of a process in which such a host was silent share 1,200 s (20 minutes).
#   A wait asks the host no later than what is left of that, and once less is left than
#   the time of the first check, every wait asks Azure Resource Manager only.
# - A host name with no address (a wrong address in the settings) is given up after
#   three checks in a row that find none while Azure Resource Manager answers: at
#   105 s. A name that is back within that time costs nothing more.
# A proxy that asks for a sign-in (HTTP 407) when a check asks Azure Resource Manager
# ends the wait after three such checks in a row, at 105 s: a proxy that renews its
# sign-in is back by then, and one that needs a user and a password does not get
# them by waiting. It ends as a lost network does, and the last line names the
# proxy. When only the other host gets it, that host is silent, as above.
# Each stream waits and checks on its own, and that costs no time: streams that lost
# the network wait at the same time, each at most 600 s with at most 7 small checks.
# One wait for all would save only checks, would end the share of a stream that
# failed late with that of the first one, and one wrong or stuck check would hold for
# all.
function Global:Wait-RdaNetworkRecovery
{
    param(
        [string]$Activity = 'an Azure call',
        [int[]]$ScheduleSeconds = @(15, 30, 60, 120),
        [ValidateRange(1, 86400)][int]$BudgetSeconds = 600,
        # The failure that started the wait. When it is this tool's own time limit
        # (Test-RdaBoundedTimeout), the first line says so: a call that did not answer
        # in time does not prove Azure could not be reached.
        [object]$Exception,
        # An address on the host the failed call asked, when that is not Azure Resource
        # Manager. Only its root page is asked for, with no token.
        [string]$HostUri
    )
    if (Test-RdaNetworkDown) { return $false }
    # A schedule with no wait, or a wait under 1 s, would let the loop run without end.
    $ScheduleSeconds = @($ScheduleSeconds | Where-Object { $_ -ge 1 })
    if ($ScheduleSeconds.Count -eq 0) { $ScheduleSeconds = @(15, 30, 60, 120) }
    $OtherUri = $null
    $OtherRoot = $null
    $OtherLeft = 1200 - [double](Get-Variable -Name 'RdaOtherHostWaitSeconds' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
    if ($OtherLeft -ge $ScheduleSeconds[0] -and -not [string]::IsNullOrWhiteSpace($HostUri) -and [System.Uri]::TryCreate($HostUri, [System.UriKind]::Absolute, [ref]$OtherUri) -and $OtherUri.Scheme -in 'https', 'http')
    {
        $SilentHosts = Get-Variable -Name 'RdaSilentHosts' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        if ($null -eq $SilentHosts -or -not $SilentHosts.ContainsKey($OtherUri.Authority)) { $OtherRoot = $OtherUri.GetLeftPart([System.UriPartial]::Authority) + '/' }
    }
    # One check of at most $Seconds: Azure Resource Manager and then, with what is left of
    # the time (1 s at least), the other host. HostOnly marks an answer from Azure
    # Resource Manager alone.
    $AskHosts = {
        param([double]$Seconds)
        $AskedAt = Get-RdaElapsedSeconds -Clock $Clock
        $Arm = Test-RdaAzureEndpoint -TimeoutSeconds $Seconds
        if (-not $Arm.Ok -or $null -eq $OtherRoot) { return $Arm }
        $Other = Test-RdaAzureEndpoint -Uri $OtherRoot -AnyAnswer -TimeoutSeconds ([math]::Max($Seconds - ((Get-RdaElapsedSeconds -Clock $Clock) - $AskedAt), 1))
        if ($Other.Ok) { return $Arm }
        $NoAddress = $null -ne $Other.PSObject.Properties['NameNotFound'] -and [bool]$Other.NameNotFound
        [pscustomobject]@{ Ok = $false; Status = $Arm.Status; Failure = ('Azure Resource Manager answered (HTTP {0}), but {1} did not: {2}' -f $Arm.Status, $OtherUri.Host, $Other.Failure); HostOnly = $true; NoAddress = $NoAddress }
    }
    # Adds the time of a wait in which the other host was silent to the process's sum: at
    # most the longest a wait takes by itself, so not the time a machine slept.
    $HostHeld = $false
    $AddHostWait = {
        if (-not $HostHeld) { return }
        $Before = [double](Get-Variable -Name 'RdaOtherHostWaitSeconds' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)
        $Global:RdaOtherHostWaitSeconds = $Before + [math]::Min((Get-RdaElapsedSeconds -Clock $Clock), $BudgetSeconds + [double](Get-RdaCallTimeoutSeconds -Kind Probe))
    }
    $NoAddressChecks = 0
    $ProxyChecks = 0
    $Planned = 0
    $Clock = [System.Diagnostics.Stopwatch]::StartNew()
    # In a parallel run only this stream pauses and the others go on; a
    # sequential or direct run pauses as a whole.
    $Paused = if ([bool](Get-Variable -Name 'RdaStreamProcess' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { 'this stream' } else { 'this run' }
    if ($null -ne $Exception -and (Test-RdaBoundedTimeout -Exception $Exception))
    {
        $Limit = foreach ($Ex in (Get-RdaExceptionChain -Exception $Exception)) { if ($Ex -is [System.Exception] -and $Ex.Data.Contains('RdaBoundedTimeoutSeconds')) { $Ex.Data['RdaBoundedTimeoutSeconds']; break } }
        $Within = if ($null -ne $Limit) { ' within {0} s' -f ([double]$Limit).ToString([cultureinfo]::InvariantCulture) } else { ' in time' }
        Write-Log -Message ('[network] {0} did not answer{1} (this tool''s time limit for the call); checking whether Azure answers, pausing {2}. No subscription attempt is counted.' -f $Activity, $Within, $Paused) -Severity 'Warning'
    }
    else
    {
        Write-Log -Message ('[network] Azure could not be reached during {0}; pausing {1}. No subscription attempt is counted.' -f $Activity, $Paused) -Severity 'Warning'
    }
    # Each check has a fixed time after the wait began, the sum of the schedule so
    # far: with the default schedule 15 s, 45 s, 105 s, then every 120 s up to
    # 585 s, all before the 600 s deadline. A slow failed check does not move the
    # ones after it: the sleep before a check is only what is left until its time.
    # No check of the schedule starts at or after the deadline, and its time limit
    # ends at the deadline; the last check after the loop is the exception. The clock
    # read here is the wall clock, or the sum of the sleeps asked for when that is
    # later (a test mocks Start-Sleep, so its clock does not move).
    $At = 0
    # True once Azure has been asked after the last pause.
    $Asked = $false
    # The time the wait has taken, as minutes and seconds. The minutes are not cut
    # at 59: the clock can jump by hours while the machine sleeps.
    $Taken = {
        $Span = [timespan]::FromSeconds((Get-RdaElapsedSeconds -Clock $Clock))
        '{0}:{1}' -f ([long][math]::Floor($Span.TotalMinutes)).ToString('00', [cultureinfo]::InvariantCulture), $Span.Seconds.ToString('00', [cultureinfo]::InvariantCulture)
    }
    for ($Check = 1; $true; $Check++)
    {
        $At += $ScheduleSeconds[[math]::Min($Check, $ScheduleSeconds.Count) - 1]
        if ($At -ge $BudgetSeconds) { break }
        # Whole seconds, so the sleeps are the schedule's own numbers when nothing
        # else took time; a check starts at most 1 s after its time.
        $Now = [math]::Max([math]::Floor((Get-RdaElapsedSeconds -Clock $Clock)), $Planned)
        $Wait = $At - $Now
        Write-Log -Message ('[network] health check {0} at {1} s' -f $Check, $At) -Severity 'Info'
        if ($Wait -gt 0)
        {
            Start-Sleep -Seconds $Wait
            $Planned = $Now + $Wait
            $Asked = $false
        }
        $Left = $BudgetSeconds - [math]::Max((Get-RdaElapsedSeconds -Clock $Clock), $Planned)
        # Under 0.001 s is no time for a check: the check takes no smaller limit.
        if ($Left -lt 0.001) { break }
        $Probe = & $AskHosts ([math]::Min([double](Get-RdaCallTimeoutSeconds -Kind Probe), [double]$Left))
        $Asked = $true
        if ($Probe.Ok)
        {
            & $AddHostWait
            Write-Log -Message ('[network] Azure answered again (HTTP {0}) after {1}; repeating the same call' -f $Probe.Status, (& $Taken)) -Severity 'Info'
            return $true
        }
        Write-Log -Message ('[network] health check {0}: {1}' -f $Check, $Probe.Failure) -Severity 'Warning'
        $ProxyChecks = if ($null -ne $Probe.PSObject.Properties['ProxySignIn'] -and $Probe.ProxySignIn) { $ProxyChecks + 1 } else { 0 }
        if ($ProxyChecks -ge 3) { break }
        if ($null -eq $Probe.PSObject.Properties['HostOnly']) { $NoAddressChecks = 0; continue }
        $HostHeld = $true
        $NoAddressChecks = if ($Probe.NoAddress) { $NoAddressChecks + 1 } else { 0 }
        # The wait is over for this host: no such name, or its next check is past the time left.
        if ($NoAddressChecks -ge 3 -or $At + $ScheduleSeconds[[math]::Min($Check + 1, $ScheduleSeconds.Count) - 1] -gt $OtherLeft) { break }
    }
    if (-not $Asked)
    {
        # No check since the last pause (the clock passed the deadline during it), or
        # none at all (the first one is due at or after the deadline): one last check
        # before giving up. It lasts up to the check's own limit. A try that fails
        # before that is made again after a pause of 3 s, with what is left of the
        # limit, rounded down to a tenth of a second (the sum is in floating point,
        # so the figure can be a tenth under the one by hand, as 3.1 for 15 - 11.8,
        # and never over it), while at least 1 s of it is left after the pause. Each
        # try uses up what it took and each pause its 3 s, so the tries end also on a
        # clock that does not move, and a try that hangs is the last. No pause comes
        # after the last try. The wait gives up only right after a failed try.
        $Limit = [double](Get-RdaCallTimeoutSeconds -Kind Probe)
        $Used = 0.0
        Write-Log -Message ('[network] the time for the wait is over; one last check before giving up (health check {0})' -f $Check) -Severity 'Info'
        for ($Try = 1; $true; $Try++)
        {
            $Began = Get-RdaElapsedSeconds -Clock $Clock
            $Probe = & $AskHosts ([math]::Floor(($Limit - $Used) * 10) / 10)
            if ($Probe.Ok)
            {
                & $AddHostWait
                Write-Log -Message ('[network] Azure answered again (HTTP {0}) after {1}; repeating the same call' -f $Probe.Status, (& $Taken)) -Severity 'Info'
                return $true
            }
            Write-Log -Message ('[network] health check {0}, try {1}: {2}' -f $Check, $Try, $Probe.Failure) -Severity 'Warning'
            if ($null -ne $Probe.PSObject.Properties['HostOnly']) { $HostHeld = $true }
            $Used += (Get-RdaElapsedSeconds -Clock $Clock) - $Began
            if ($Limit - $Used - 3 -lt 1) { break }
            Start-Sleep -Seconds 3
            $Used += 3
        }
    }
    if ($HostHeld)
    {
        # Azure Resource Manager answered in this wait, so a failure of the other host alone
        # does not stop the run. When Azure is lost too, the next call to it waits and says so.
        if ($null -eq (Get-Variable -Name 'RdaSilentHosts' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { $Global:RdaSilentHosts = @{} }
        $Global:RdaSilentHosts[$OtherUri.Authority] = $true
        & $AddHostWait
        $Azure = if ($null -ne $Probe.PSObject.Properties['HostOnly']) { ', while Azure Resource Manager did' } else { '. Azure Resource Manager answered during this wait, but not its last check' }
        Write-Log -Message ('[network] {0} did not answer for {1}{2}; repeating the same call and going on. {3} does not wait for {0} again.' -f $OtherUri.Host, (& $Taken), $Azure, ($Paused.Substring(0, 1).ToUpperInvariant() + $Paused.Substring(1))) -Severity 'Warning'
        return $true
    }
    $Global:RdaNetworkDown = $true
    $Global:RdaNetworkProxySignIn = $ProxyChecks -ge 3
    # A wrapper or stream run names no switch: the command to go on depends on
    # where the run stopped (none is saved before collection) and on its own
    # switches (-Fresh with -Resume is refused), and the run prints it at its end.
    # ResourceInventory.ps1 has no -Resume, so a direct run is told to run its own
    # command again.
    $Advice = if ([bool](Get-Variable -Name 'RdaDirectRun' -Scope Global -ValueOnly -ErrorAction SilentlyContinue)) { 'Once Azure can be reached, run the same ResourceInventory.ps1 command again.' } else { 'Once Azure can be reached, run the command this run prints at its end to go on.' }
    if ($ProxyChecks -ge 3) { $Advice += ' The proxy between this machine and Azure asks for a sign-in (HTTP 407): see "Behind a proxy" in the README.' }
    Write-Log -Message ('[network] Azure could not be reached for {0}; stopping safely. {1}' -f (& $Taken), $Advice) -Severity 'Error'
    return $false
}
