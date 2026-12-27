#Requires -Version 7.2
# =============================================================================
# RunAllSubscriptions.Functions.ps1
#
# Shared helper functions for the multi-subscription wrappers. Dot-sourced by
# BOTH Run-AllSubscriptions.ps1 (parent) and Run-AllSubscriptions.Stream.ps1
# (per-stream worker), which is safe because each dot-sources this file from
# its OWN $PSScriptRoot - the stream worker runs in a fresh Start-Job process
# and cannot inherit the parent's function table, so it loads its own copy.
#
# Definitions only - no top-level code. Functions that reference caller-scope
# variables ($WrapperTranscriptStarted, $Tag, $TenantID, $StreamId) resolve
# them at CALL time from whichever script dot-sourced this file; a script only
# ever calls the functions relevant to it.
#
# The single Add-FailedAttempt / Remove-FailedAttempt pair replaces what used
# to be duplicated as Add-StreamFailedAttempt / Remove-StreamFailedAttempt in
# the worker - identical logic, now defined once.
# =============================================================================

# ---- Wrapper / shared -------------------------------------------------------
# Single exit path that ensures the wrapper transcript is stopped before
# returning to the host. Used by every error path that previously called
# `exit <code>` directly.
function Exit-Wrapper
{
    param([int]$Code = 0)
    # An exit runs the finally blocks it leaves; one of them may call
    # Exit-WrapperInterrupted, which then lets this exit keep its code.
    $script:WrapperExiting = $true
    # A Ctrl+C from here on keeps this exit's code (Common.Functions.ps1, which a
    # test may not load).
    if (Get-Command -Name 'Set-RdaStopNotice' -ErrorAction SilentlyContinue) { Set-RdaStopNotice -Code $Code }
    # The key of this run's resume state files: the tenant, or the tenant with
    # the subscription of a -SubscriptionID run and the names of a -Service run
    # (Get-ResumeStateScope). Before the wrapper sets it, no state file is read
    # or written, so the tenant.
    $StateKey = Get-Variable -Name 'ResumeScope' -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ([string]::IsNullOrEmpty([string]$StateKey)) { $StateKey = $TenantID }
    # Every early exit of the wrapper passes here, and the resume state is kept
    # at each of them. The per-stream state files the run folded in at startup
    # are deleted first, once the resume state holds their records
    # (Invoke-FoldedStreamStateCleanup), so a run that stops early leaves none
    # behind and no exit needs code of its own. There are none before the fold,
    # and none after the end-of-run merge of a parallel run or the end-of-run
    # clean-up, which deal with them.
    if (@($FoldedStreamFiles | Where-Object { $null -ne $_ }).Count -gt 0)
    {
        $null = Invoke-FoldedStreamStateCleanup -Files $FoldedStreamFiles -ResumeStateFile $ResumeStateFile -Tenant $StateKey -Ids $FoldedRecordIds -CompletedIds $CompletedIds -FailedAttempts $FailedAttempts
    }
    # An early exit is not a clean run, so it names the per-stream state files
    # of another run left on disk, as the end of such a run does. Only once the
    # run id has been read ($OtherRunLineReady); before that no run id is known.
    # The inventory folder is the script's: a caller's parameter of the same
    # name (Stop-StreamResumeStateUnopened's, '' when not given) hides it here,
    # and an empty one would fail the call and lose this exit.
    $OtherRunRoot = Get-Variable -Name 'InventoryRoot' -ValueOnly -ErrorAction SilentlyContinue
    if ([string]::IsNullOrEmpty([string]$OtherRunRoot)) { $OtherRunRoot = Get-Variable -Name 'InventoryRoot' -Scope Script -ValueOnly -ErrorAction SilentlyContinue }
    if ($OtherRunLineReady -and -not [string]::IsNullOrEmpty([string]$OtherRunRoot))
    {
        # Against the run the state file holds now: a new run that has written
        # its state makes the earlier run's files another run's.
        $IdOnDisk = Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $StateKey
        Write-OtherRunStreamStateLine -InventoryRoot $OtherRunRoot -Tenant $StateKey -RunId $(if ($null -ne $IdOnDisk) { $IdOnDisk } else { $RunId })
    }
    # A run that moved a per-stream state file aside is not a clean run: a run
    # that ends before its end-of-run summary says so here, with whether the
    # resume state was kept (Write-UnreadableStreamStateSummary, once). Read
    # with Get-Variable: on an exit before the start-up fold the unreadable-file
    # variables are not set yet. In parentheses, so the list is read item by
    # item: Get-Variable -ValueOnly passes the list as one object, and an empty
    # list is not $null.
    $Unreadable = @((Get-Variable -Name UnreadableStreamFiles -ValueOnly -ErrorAction SilentlyContinue) | Where-Object { $null -ne $_ })
    if ($Unreadable.Count -gt 0 -and -not (Get-Variable -Name UnreadableSummaryShown -Scope Script -ValueOnly -ErrorAction SilentlyContinue))
    {
        $StatePath = [string](Get-Variable -Name ResumeStateFile -ValueOnly -ErrorAction SilentlyContinue)
        Write-UnreadableStreamStateSummary -Unreadable $Unreadable -StateKept (-not [string]::IsNullOrEmpty($StatePath) -and (Test-Path -LiteralPath $StatePath -PathType Leaf))
    }
    # Then the run lock, after the per-stream files (their clean-up writes the
    # resume state, so the lock must still be held) and before the transcript
    # stops. Before the lock is taken there is none to release.
    # The run's own lock only: -Scope Script, so a $RunLock of the session that
    # started the wrapper (an earlier run's, a dot-sourced copy) is never released.
    $HeldRunLock = Get-Variable -Name 'RunLock' -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $HeldRunLock) { Remove-RunLock -Lock $HeldRunLock }
    if ($WrapperTranscriptStarted)
    {
        try { Stop-Transcript | Out-Null }
        catch { Write-Verbose ("Stop-Transcript on Exit-Wrapper failed: {0}" -f $_.Exception.Message) }
        # PowerShell itself writes the text of an error into the transcript.
        if (Get-Command -Name 'Hide-RdaProxySignInInFile' -ErrorAction SilentlyContinue) { $null = Hide-RdaProxySignInInFile -Path $WrapperTranscriptFile }
    }
    # Not a plain exit: a given-up Azure call can keep this process open (see
    # Exit-RdaProcess, in Common.Functions.ps1, which a test may not load).
    if (Get-Command -Name 'Exit-RdaProcess' -ErrorAction SilentlyContinue)
    {
        Exit-RdaProcess -Code $Code -OwnsProcess ([bool](Get-Variable -Name 'WrapperEndsProcess' -Scope Script -ValueOnly -ErrorAction SilentlyContinue))
    }
    exit $Code
}

# The line of a wrapper run stopped by Ctrl+C, by how far the run is: Start
# (nothing collected yet), Collecting, Collected (every subscription processed,
# the consolidated zip not finished) or Finished (only the last lines were left).
function Get-WrapperStoppedLine
{
    param([ValidateSet('Start', 'Collecting', 'Collected', 'Finished')][string]$Stage, [string]$InventoryRoot, [int]$MaxAgeDays = 7)
    switch ($Stage)
    {
        'Start' { 'Interrupted (Ctrl+C) before anything was collected. To go on, run the same command again.' }
        'Collecting' { 'Interrupted (Ctrl+C) before all subscriptions were processed. The resume state is kept in {0}; to continue, run the same command without -Fresh or -ResumeFailedOnly, with -Resume. A run with none of -Resume, -ResumeFailedOnly or -Fresh continues it only within {1} day(s) of when the unfinished run first started (-ResumeMaxAgeDays); after that it starts a new run, which collects everything this run covers again.' -f $InventoryRoot, $MaxAgeDays }
        'Collected' { 'Interrupted (Ctrl+C) after all subscriptions were processed, before the report was finished. The resume state is kept in {0}; to finish, run the same command without -Fresh or -ResumeFailedOnly, with -Resume. It collects no finished subscription again.' -f $InventoryRoot }
        'Finished' { 'Interrupted (Ctrl+C) after the report was finished. The lines above say what is left to do, if anything.' }
    }
}

# Ends a run stopped by Ctrl+C before every subscription was processed: one line,
# printed when the stop was seen (Start-RdaStopNotice) or here when that could
# not be set up, then exit 130 (128 + SIGINT, the code a shell reports for a
# command stopped by Ctrl+C), so a scheduler or a script does not read the stop
# as a clean run. A run started with `pwsh -File` (without -NoExit) gets 130 as
# the process's exit code (Test-RdaOwnsProcessExit). A run started inside a
# PowerShell session, or by `pwsh -NoExit -File`, goes back to the prompt with
# $LASTEXITCODE 130 and the session stays open. A `pwsh -Command` run ends
# with PowerShell's own code for a stopped command, 1. The caller runs this
# last in a finally block, after its own cleanup; the resume state written so
# far is left as it is. The line names -Resume, which continues the run at any
# age, and the days (-ResumeMaxAgeDays, $MaxAgeDays) from the first start of
# the unfinished run after which a run with none of -Resume, -ResumeFailedOnly
# or -Fresh starts a new run instead (Resolve-RunStart).
function Exit-WrapperInterrupted
{
    param([string]$InventoryRoot, [bool]$OwnsProcessExit, [int]$MaxAgeDays = 7)
    if (Get-Variable -Name 'WrapperExiting' -Scope Script -ValueOnly -ErrorAction SilentlyContinue) { return }
    # Printed once: when the stop was seen, or here (Start-RdaStopNotice).
    $Notice = Get-Variable -Name 'RdaStopNotice' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -ne $Notice) { ('RdaStopNotice.WatchV1' -as [type])::Finish([System.Management.Automation.Runspaces.Runspace]::DefaultRunspace, $Host, $Notice) }
    else { Write-Host (Get-WrapperStoppedLine -Stage Collecting -InventoryRoot $InventoryRoot -MaxAgeDays $MaxAgeDays) -ForegroundColor Yellow }
    # Only marks the code: the process ends once the script has returned, so
    # Exit-Wrapper's clean-up still runs.
    if ($OwnsProcessExit) { $Host.SetShouldExit(130) }
    Exit-Wrapper -Code 130
}

# The line a run prints when it starts no new subscription for its time limit
# (-TimeLimitMinutes), on the screen of a sequential run and of each stream.
function Get-TimeLimitLine
{
    param([int]$Minutes)
    return ('Time limit: {0} minute(s) (-TimeLimitMinutes) are over; no new subscription is started.' -f [string]$Minutes)
}

# Whether an error is the one Stop-RdaMetricsAtTimeLimit ends a subscription with.
function Test-RdaTimeLimitStop
{
    param($ErrorRecord)
    for ($At = $ErrorRecord.Exception; $null -ne $At; $At = $At.InnerException) { if ($At.Data['RdaTimeLimit'] -eq $true) { return $true } }
    return $false
}

# The same for the subscription whose metrics the time limit ended between two
# batches (Stop-RdaMetricsAtTimeLimit).
function Get-TimeLimitSubscriptionLine
{
    param([int]$Minutes, [string]$Name)
    return ("Time limit: {0} minute(s) (-TimeLimitMinutes) are over while '{1}' is collected: the metrics read so far are kept, the run that goes on asks for the rest, and no new subscription is started." -f [string]$Minutes, $Name)
}

# How many streams a host with this many logical CPUs and this much memory (GB,
# 0 when unknown) runs: one per 2 CPUs, at most 6, and no more than the memory
# holds. 2 GB is left to the operating system. A stream needs up to about
# 2.3 GB: that is what a subscription with 48,000 resources takes at its peak
# when memory is short. A stream takes more while memory is free: a run of one
# with 629 resources took up to 3.7 GB, and up to 1.9 GB when it was limited to
# 2.3 GB. The README's stream table shows these counts.
function Get-RdaPlannedStreamCount
{
    param(
        [Parameter(Mandatory = $true)][int]$VCpu,
        [Parameter(Mandatory = $true)][double]$RamGB
    )

    $StreamGB = 2.3
    $Streams = [math]::Min([int][math]::Floor($VCpu / 2), 6)
    if ($RamGB -gt 0) { $Streams = [math]::Min($Streams, [int][math]::Floor(($RamGB - 2) / $StreamGB)) }
    return [int][math]::Max($Streams, 1)
}

# The memory limit of the Linux control group this process runs in, in GB: the
# limit of a container (Docker, Kubernetes) or of a service. 0 when there is none
# or none can be read; the memory of the machine is then the only number.
# /proc/meminfo in a container gives the memory of the whole machine.
#  - Version 2: memory.max holds bytes, or "max" for no limit. The own group is the
#    path of the line "0::<path>" of /proc/self/cgroup, and a limit on a group
#    above it holds for it too, so each group up to the root is read and the
#    smallest limit counts
#    (https://docs.kernel.org/admin-guide/cgroup-v2.html).
#  - Version 1: memory/memory.limit_in_bytes holds bytes, and with no limit a
#    number near the largest whole number, read here as none
#    (https://docs.kernel.org/admin-guide/cgroup-v1/memory.html).
# A container can see the path of its machine there, with no such folder under its
# own root: a file that is not there is passed over, and the root is always read.
function Get-RdaContainerMemoryGB
{
    param([string]$Root = '/sys/fs/cgroup', [string]$OwnGroupFile = '/proc/self/cgroup')

    $Groups = @{ 'memory.max' = '/'; 'memory/memory.limit_in_bytes' = '/' }
    foreach ($Line in @(Get-Content -LiteralPath $OwnGroupFile -ErrorAction SilentlyContinue))
    {
        # <number>:<controllers>:<path>; the path can hold a colon.
        $Parts = ([string]$Line).Split(':', 3)
        if ($Parts.Count -ne 3) { continue }
        if ($Parts[0] -eq '0' -and $Parts[1] -eq '') { $Groups['memory.max'] = $Parts[2] }
        elseif ($Parts[1].Split(',') -contains 'memory') { $Groups['memory/memory.limit_in_bytes'] = $Parts[2] }
    }
    # A petabyte: no machine has it, and "no limit" of version 1 is far above it.
    $Smallest = [long]1PB
    foreach ($Name in $Groups.Keys)
    {
        $Base = Join-Path $Root (Split-Path -Path $Name -Parent)
        $Names = @(([string]$Groups[$Name]).Split('/', [System.StringSplitOptions]::RemoveEmptyEntries))
        if ($Names -contains '..') { $Names = @() }
        for ($Depth = $Names.Count; $Depth -ge 0; $Depth--)
        {
            $Folder = $Base
            for ($I = 0; $I -lt $Depth; $I++) { $Folder = Join-Path $Folder $Names[$I] }
            $Text = "$(Get-Content -LiteralPath (Join-Path $Folder (Split-Path -Path $Name -Leaf)) -TotalCount 1 -ErrorAction SilentlyContinue)"
            $Bytes = [long]0
            if ([long]::TryParse($Text.Trim(), [System.Globalization.NumberStyles]::None, [cultureinfo]::InvariantCulture, [ref]$Bytes) -and $Bytes -gt 0 -and $Bytes -lt $Smallest) { $Smallest = $Bytes }
        }
    }
    if ($Smallest -ge [long]1PB) { return 0.0 }
    # Never 0, which means not known.
    return [math]::Max([math]::Round([double]$Smallest / 1GB, 1), 0.1)
}

# Auto-tune parallelism to the current host. Detects logical CPU count and total
# physical RAM (in a container on Linux: its memory limit when that is lower), then
# recommends a ParallelStreams / ConcurrencyLimit pair using
# the same guidance documented on Run-AllSubscriptions.ps1's parameters:
#   - Each stream is a separate pwsh process that needs up to about 2.3 GB, so
#     RAM caps the stream count (Get-RdaPlannedStreamCount above).
#   - One stream per ~2 vCPUs, so each stream still has a core for its own
#     metrics threads. On a 2-vCPU box this yields 1 (sequential), which is
#     faster there than two streams fighting over the cores.
#   - Tenant-scoped Resource Graph limits make more than ~6 streams pointless.
#   - Metric calls are network-I/O bound, so the per-stream metrics throttle can
#     oversubscribe the CPU a little: 2x vCPU, bounded to [6,16] (Azure Monitor's
#     ~12k reads/hour/subscription makes higher concurrency pointless).
# Returns a PSCustomObject { VCpu, RamGB (0 when undetectable), Streams,
# Concurrency }. The caller applies these ONLY for parameters the operator did
# not pass explicitly; the existing clamp to the eligible subscription count
# still applies on top.
function Get-RecommendedParallelism
{
    $VCpu = [int][Environment]::ProcessorCount
    if ($VCpu -lt 1) { $VCpu = 1 }

    # Total physical RAM in GB, best-effort and cross-platform. 0 = undetectable.
    $RamGB = 0.0
    try
    {
        if ($IsWindows)
        {
            $Bytes = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory
            if ($Bytes) { $RamGB = [math]::Round([double]$Bytes / 1GB, 1) }
        }
        elseif ($IsLinux)
        {
            $MemLine = Select-String -Path '/proc/meminfo' -Pattern '^MemTotal:\s+(\d+)\s+kB' -ErrorAction Stop | Select-Object -First 1
            if ($MemLine) { $RamGB = [math]::Round([double]$MemLine.Matches[0].Groups[1].Value / 1MB, 1) }
        }
        elseif ($IsMacOS)
        {
            $Bytes = [double](& sysctl -n hw.memsize 2>$null)
            if ($Bytes) { $RamGB = [math]::Round($Bytes / 1GB, 1) }
        }
    }
    catch
    {
        $RamGB = 0.0
    }

    # In a container the limit counts when it is the smaller number. A limit that
    # cannot be read changes nothing.
    if ($IsLinux)
    {
        try
        {
            $LimitGB = [double](Get-RdaContainerMemoryGB)
            if ($LimitGB -gt 0 -and ($RamGB -le 0 -or $LimitGB -lt $RamGB)) { $RamGB = $LimitGB }
        }
        catch { $null = $_ }
    }

    $Streams = Get-RdaPlannedStreamCount -VCpu $VCpu -RamGB $RamGB

    # Metrics throttle: I/O bound, so 2x vCPU, bounded to [6,16].
    $Concurrency = $VCpu * 2
    if ($Concurrency -lt 6) { $Concurrency = 6 }
    if ($Concurrency -gt 16) { $Concurrency = 16 }

    [pscustomobject]@{
        VCpu        = $VCpu
        RamGB       = $RamGB
        Streams     = [int]$Streams
        Concurrency = [int]$Concurrency
    }
}

# Disable the Windows console "QuickEdit Mode" for this session (best-effort).
#
# QuickEdit is on by default in conhost. If the user clicks in the window - or it
# otherwise enters mark/select mode - Windows SUSPENDS the process the instant it
# next writes to the console, until a key is pressed (Enter/Esc). During a long
# run (especially -ParallelStreams, where the wrapper continuously writes collated
# child output) this looks like a random hang that only clears when you press
# Enter. Clearing ENABLE_QUICK_EDIT_INPUT stops that.
#
# Windows-only and interactive-only: on Linux/macOS, or when input/output is
# redirected (CI, SSM run-command, piped to a file), there is no interactive
# console mode to change, so this no-ops. Best-effort: any failure is swallowed -
# tweaking the console must never break a run. The mode is not restored
# afterwards (it resets when the console window closes); selecting text to copy
# still works via the terminal's own selection, just not the legacy click-drag
# mark that caused the freeze.
function Disable-ConsoleQuickEdit
{
    if (-not $IsWindows) { return }
    if (-not [Environment]::UserInteractive) { return }
    try { if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { return } } catch { return }

    try
    {
        if (-not ('Rda.ConsoleMode' -as [type]))
        {
            Add-Type -Namespace 'Rda' -Name 'ConsoleMode' -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError=true)]
public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll")]
public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll")]
public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
'@ -ErrorAction Stop
        }

        $STD_INPUT_HANDLE = -10
        $ENABLE_QUICK_EDIT = [uint32]0x0040
        $ENABLE_EXTENDED_FLAGS = [uint32]0x0080

        $Handle = [Rda.ConsoleMode]::GetStdHandle($STD_INPUT_HANDLE)
        $Mode = [uint32]0
        if ([Rda.ConsoleMode]::GetConsoleMode($Handle, [ref]$Mode))
        {
            $NewMode = ($Mode -band (-bnot $ENABLE_QUICK_EDIT)) -bor $ENABLE_EXTENDED_FLAGS
            [void][Rda.ConsoleMode]::SetConsoleMode($Handle, $NewMode)
        }
    }
    catch
    {
        # Never let console-mode tweaking break a run.
    }
}

# === Pre-flight checks ===
#
# Detect the most common environment problems that make a long run pointless,
# before authentication, tenant resolution, or any per-subscription work.
# Each check is one of:
#   - Hard fail: print a clear message + remediation, call Exit-Wrapper.
#   - Warn:      print a clear message and continue (the run will still
#                produce useful output, just with a known caveat).
#
# NOTE: Run-AllSubscriptions.ps1 dot-sources this function from the shared
# Functions folder. ResourceInventory.ps1 keeps its OWN inline variant of the
# same checks (it deliberately differs: it honors -OutputDirectory, throws
# instead of calling Exit-Wrapper, and is gated on -not $RunAllSubs). Keep the
# two behaviorally in sync - if you change a check here, mirror it there.
function Invoke-PreFlightChecks
{
    param(
        [Parameter(Mandatory = $true)] [string] $InventoryRoot
    )

    Write-Host "Running pre-flight checks..." -ForegroundColor Cyan

    # 1. Cloud Shell mount detection.
    #
    # Get-CloudDrive ships with the Az.CloudShell module which is preloaded
    # in Cloud Shell and not present in regular PowerShell installs. So the
    # cmdlet's existence is our "are we in Cloud Shell" probe; its return
    # value is our "is the drive mounted" probe.
    #   - Cmdlet absent       -> not in Cloud Shell, skip the check entirely.
    #   - Cmdlet present, $null returned -> Cloud Shell, ephemeral mode
    #                            (verified live: emits "Clouddrive is not
    #                            mounted" warning on stream 3 and returns null).
    #   - Cmdlet present, object returned -> Cloud Shell, drive mounted.
    # The 3>$null suppresses the noisy WARNING so our message is the first
    # thing the user sees.
    if (Get-Command Get-CloudDrive -ErrorAction SilentlyContinue)
    {
        $CheckCloudDrive = Get-CloudDrive 3>$null 2>$null
        if ($null -eq $CheckCloudDrive)
        {
            Write-Host ""
            Write-Host "WARNING: Cloud Shell detected, but no storage account is mounted." -ForegroundColor Yellow
            Write-Host "  Outputs in $InventoryRoot will be lost when this Cloud Shell session ends." -ForegroundColor Yellow
            Write-Host "  This includes the resume-state file, so -Resume on a future session won't help recover." -ForegroundColor Yellow
            Write-Host "  To persist outputs across sessions, attach a storage account via the Cloud Shell" -ForegroundColor Yellow
            Write-Host "  settings menu (gear icon) > Reset User Settings > Mount storage account." -ForegroundColor Yellow
            Write-Host "  Continuing in ephemeral mode - download the report ZIP from $InventoryRoot before closing the shell." -ForegroundColor Yellow
            Write-Host ""
        }
        else
        {
            Write-Host ("Cloud Shell drive mounted: {0}" -f $CheckCloudDrive.Name) -ForegroundColor Green
        }
    }

    # 2. Disk space probe at the inventory root.
    #
    # Cloud Shell's overlay filesystem provides ~50 GB (verified with `df -h`
    # in 2026); the legacy 5 GB number some older docs cite is outdated.
    # A 100+ subscription run can produce 200-500 MB of zips and intermediate
    # files; if free space is already low (typically because something else
    # is filling the home directory) the run will fail late with a confusing
    # "There is not enough space" during report generation or zip packaging.
    # Catch it now.
    try
    {
        $RootItem = Get-Item -LiteralPath $InventoryRoot -ErrorAction Stop
        $Drive = $RootItem.PSDrive
        if ($null -ne $Drive -and $null -ne $Drive.Free)
        {
            $FreeMB = [math]::Round($Drive.Free / 1MB, 0)
            if ($FreeMB -lt 100)
            {
                Write-Host ("ERROR: Free disk space at {0} is {1} MB. The script needs at least 100 MB to start. Free space and re-run." -f $InventoryRoot, $FreeMB) -ForegroundColor Red
                Exit-Wrapper -Code 1
            }
            elseif ($FreeMB -lt 500)
            {
                Write-Host ("WARNING: Free disk space at {0} is {1} MB. A large multi-subscription run can exceed this. Consider freeing space before running." -f $InventoryRoot, $FreeMB) -ForegroundColor Yellow
            }
            else
            {
                Write-Host ("Free disk space: {0:N0} MB at {1}" -f $FreeMB, $InventoryRoot) -ForegroundColor Green
            }
        }
    }
    catch
    {
        # If we cannot read free space (uncommon - usually means the inventory
        # root is on an exotic filesystem), warn but do not fail. The write
        # probe below is the real correctness gate.
        Write-Host ("WARNING: Could not determine free disk space at {0}: {1}" -f $InventoryRoot, $_.Exception.Message) -ForegroundColor Yellow
    }

    # 3. Write probe.
    #
    # Catches any reason the script cannot create files in $InventoryRoot:
    # readonly mount, permissions, antivirus quarantine, DLP product, etc.
    # Cheap (~1 ms) and definitive.
    $ProbePath = Join-Path $InventoryRoot (".write-probe-{0}.tmp" -f ([guid]::NewGuid()))
    try
    {
        Set-Content -LiteralPath $ProbePath -Value 'preflight write probe' -Encoding utf8 -ErrorAction Stop
        $ProbeRead = Get-Content -LiteralPath $ProbePath -Raw -ErrorAction Stop
        if ($ProbeRead -notmatch 'preflight write probe')
        {
            throw "Write probe content mismatch (read back '$ProbeRead')"
        }
        Remove-Item -LiteralPath $ProbePath -Force -ErrorAction Stop
        Write-Host ("Write probe: OK ({0})" -f $InventoryRoot) -ForegroundColor Green
    }
    catch
    {
        Write-Host ("ERROR: Cannot write to {0}: {1}" -f $InventoryRoot, $_.Exception.Message) -ForegroundColor Red
        Write-Host "  This usually means: readonly directory, denied permissions, antivirus or DLP product blocking writes, or a stale handle." -ForegroundColor Red
        Write-Host "  Verify the directory is writable and re-run." -ForegroundColor Red
        # Best-effort cleanup in case Set-Content partially succeeded.
        try { if (Test-Path -LiteralPath $ProbePath) { Remove-Item -LiteralPath $ProbePath -Force -ErrorAction SilentlyContinue } }
        catch { Write-Verbose ("Probe cleanup failed at {0}: {1}" -f $ProbePath, $_.Exception.Message) }
        Exit-Wrapper -Code 1
    }

    # 4. (removed) ImportExcel / EPPlus health probe.
    #
    # The report format changed from Excel (.xlsx) to a self-contained HTML
    # report (Extension/Summary.ps1), which has no external module dependency.
    # There is nothing to preflight here any more. This is the dependency that
    # previously failed in Cloud Shell when ImportExcel was partially installed.

    Write-Host "Pre-flight checks passed." -ForegroundColor Green
    Write-Host ""
}

# Resolve a tenant identifier to a tenant GUID.
#
# -TenantID may be passed as either a GUID (the canonical form) or as a verified
# domain (e.g. "contoso.onmicrosoft.com" or "contoso.com"). When given a domain,
# resolve it to the GUID via Microsoft's public OIDC discovery endpoint:
#
#   https://login.microsoftonline.com/<domain>/v2.0/.well-known/openid-configuration
#
# That endpoint is anonymous (no sign-in required) and returns a JSON document
# whose "issuer" field embeds the tenant GUID. Resolving up front means every
# later call (Connect-AzAccount, Get-AzSubscription, the resume state filename, the
# auth gate) operates on a stable identifier even if Azure later renames the
# domain.
# The request has the time limit of a Resource Graph page and the network wait
# (Invoke-RdaBoundedAzCall); -TimeoutSec also ends the request itself, since
# Invoke-RestMethod waits without end by default. Once the wait has given up
# (Test-RdaNetworkDown) it fails at once, and the caller stops the run.
function Resolve-TenantId
{
    param([Parameter(Mandatory = $true)][string]$Value)

    $GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    if ($Value -match $GuidPattern) { return $Value }

    $Url = "https://login.microsoftonline.com/$Value/v2.0/.well-known/openid-configuration"
    Write-Host ("Resolving tenant '{0}' via OIDC discovery..." -f $Value) -ForegroundColor Cyan
    try
    {
        $Limit = Get-RdaCallTimeoutSeconds -Kind Graph
        $Config = Invoke-RdaBoundedAzCall -CommandName 'Invoke-RestMethod' -Parameters @{ Uri = $Url; Method = 'Get'; TimeoutSec = [int]$Limit } -TimeoutSeconds $Limit -Activity 'the tenant lookup' -HostUri 'https://login.microsoftonline.com/'
    }
    catch
    {
        throw "Could not resolve tenant '$Value' to a GUID. Check that it is a valid Azure AD domain or pass the tenant GUID directly. Underlying error: $($_.Exception.Message)"
    }

    if ($null -eq $Config -or [string]::IsNullOrWhiteSpace($Config.issuer))
    {
        throw "OIDC discovery for tenant '$Value' returned an unexpected response (no issuer)."
    }

    # issuer looks like https://login.microsoftonline.com/<guid>/v2.0
    $Segments = $Config.issuer -split '/'
    $Resolved = $Segments | Where-Object { $_ -match $GuidPattern } | Select-Object -First 1
    if (-not $Resolved)
    {
        throw "OIDC discovery for tenant '$Value' did not contain a recognizable tenant GUID. issuer='$($Config.issuer)'"
    }

    Write-Host ("Resolved tenant '{0}' -> {1}" -f $Value, $Resolved) -ForegroundColor Green
    return $Resolved
}

# The text of a resume state file that is there. A read that fails (locked,
# no access) is not a bad file: the file may hold done subscriptions and
# failures still to retry, and this run's first save would write over them.
# So the run stops here, with the real reason and the way out, before any
# write. Once the file can be read (or is moved away), the next run goes on,
# so this stop never repeats by itself. Without -ErrorAction Stop the failed
# read is a non-terminating error, the file reads as empty, and the run
# starts fresh over the saved state.
function Read-ResumeStateText
{
    param([string]$Path)

    try { return Get-Content -LiteralPath $Path -Raw -ErrorAction Stop }
    catch
    {
        Write-Host ('ERROR: The resume state file {0} exists but could not be read: {1}' -f $Path, $_.Exception.Message) -ForegroundColor Red
        Write-Host '  It holds the subscriptions already done and the failures still to retry, so this run stops rather than write over them.' -ForegroundColor Red
        Write-Host '  Close the program that holds it open, or fix its permissions, then run again. To start fresh instead, move the file away first.' -ForegroundColor Yellow
        Exit-Wrapper -Code 1
    }
}

# The text of a stream resume state file that is there. As for the resume
# state (Read-ResumeStateText), a file that cannot be opened (locked, no
# access) may hold failures still to retry that are kept nowhere else: a run
# that went on without them would end clean and clear the resume state, so
# they would never be retried and nothing would say so. So the run stops
# here with exit 1, before it writes the resume state, naming the file and
# the way out. Once the file can be read, or is moved away (which drops its
# records), the next run goes on, so this stop never repeats by itself.
# A file that opens but is not valid JSON is not stopped on here; the
# caller warns about it. After the streams ran, the wrapper opens the files
# itself and stops with Stop-StreamResumeStateUnopened, once it has saved
# what only the stream summaries hold.
function Read-StreamResumeStateText
{
    param([string]$Path)

    try { return Get-Content -LiteralPath $Path -Raw -ErrorAction Stop }
    catch { Stop-StreamResumeStateUnopened -Unopened @([pscustomobject]@{ Path = $Path; Reason = $_.Exception.Message }) }
}

# The stop for stream resume state files that cannot be opened (see
# Read-StreamResumeStateText): names each file and its reason, then exits 1.
# -InventoryRoot: the stop comes after the streams ran, so it says where
# their reports are and where their records were kept. -SummarySaved: the
# rows only the stream summaries held were written to the resume state
# first (Select-StreamSummaryOnlyRows), so the stop loses none of them; the
# file that could not be opened is kept, and the next run's start stops on
# it again until it can be read, then reads it in.
# -Unsaved: those rows could not be written to the resume state ({ Name;
# Id; Outcome }), so the stop names each one: -ResumeFailedOnly does not
# retry them, and no run reads the stream summaries kept at -KeptSummaries
# (their names hold this run's id), so the way to run them again is a new run
# with -Fresh, which collects every subscription: a run that continues this
# one can skip one that a resume state file still lists as completed.
function Stop-StreamResumeStateUnopened
{
    param([object[]]$Unopened, [string]$InventoryRoot = '', [switch]$SummarySaved, [object[]]$Unsaved = @(), [string[]]$KeptSummaries = @(), [string]$SummaryStateFile = '')

    foreach ($U in @($Unopened | Where-Object { $_ }))
    {
        Write-Host ('ERROR: The stream resume state file {0} exists but could not be read: {1}' -f $U.Path, $U.Reason) -ForegroundColor Red
    }
    Write-Host '  It may hold failures still to retry that are kept nowhere else, so this run stops before it merges the stream resume state files.' -ForegroundColor Red
    if ($InventoryRoot)
    {
        $Kept = if ($SummarySaved) { 'their records in their stream resume state files and in the resume state' } else { 'their records in their stream resume state files' }
        Write-Host ('  The streams'' reports are kept in their folders under {0} and {1}, but no consolidated zip was made.' -f $InventoryRoot, $Kept) -ForegroundColor Red
    }
    # -SummaryStateFile: the resume state could not be written, so the rows
    # only the stream summaries held went to this stream resume state file
    # (Save-StreamSummaryOnlyState), which the next run's start reads.
    if ($SummaryStateFile)
    {
        Write-Host ('  The resume state could not be written, so the records held only in the stream summaries were written to the stream resume state file {0}; the next run reads it at its start.' -f $SummaryStateFile) -ForegroundColor Red
    }
    $Unsaved = @($Unsaved | Where-Object { $_ })
    if ($Unsaved.Count -gt 0)
    {
        Write-Host '  The resume state could not be written either, so the records of these subscriptions are in no stream resume state file and not in the resume state:' -ForegroundColor Red
        Write-StreamSummaryUnsaved -Unsaved $Unsaved -KeptSummaries $KeptSummaries -Then 'so once the file can be opened, run again'
    }
    $Again = if ($Unsaved.Count -gt 0) { 'then run again with -Fresh (see above)' } else { 'then run again' }
    Write-Host ('  Fix its permissions (or close the program that holds it open), {0}. To drop its records instead, move the file away first.' -f $Again) -ForegroundColor Yellow
    Exit-Wrapper -Code 1
}

# Names each subscription whose record only the kept stream summaries hold
# ({ Name; Id; Outcome }), the kept summaries, and the way to run them again:
# -ResumeFailedOnly does not retry them and no run reads the summaries (their
# names hold this run's id). A run that continues this one, with or without
# -Resume, can skip one that a resume state file still lists as completed (a
# file this run could not write can still hold an earlier run's record) and
# carry its earlier report, so the way is a new run with -Fresh, which
# collects every one.
# With no -Then, the warning at the end of a parallel run, whose resume state
# and summary-only stream resume state file could not be written: its lead
# line says so. -Then: the stop's words for when to run again.
function Write-StreamSummaryUnsaved
{
    param([object[]]$Unsaved, [string[]]$KeptSummaries = @(), [string]$Then = '')

    $Colour = if ($Then) { 'Red' } else { 'Yellow' }
    if (-not $Then)
    {
        Write-Host 'WARNING: The resume state and the stream resume state file for the records held only in the stream summaries could not be written, so the records of these subscriptions are in no stream resume state file and not in the resume state:' -ForegroundColor Yellow
        $Then = 'so run again'
    }
    foreach ($R in @($Unsaved | Where-Object { $_ }))
    {
        Write-Host ('    {0} ({1}): {2} in this run' -f $R.Name, $R.Id, $R.Outcome) -ForegroundColor $Colour
    }
    foreach ($P in @($KeptSummaries | Where-Object { $_ }))
    {
        # Every summary is kept, also one that holds none of these rows, so
        # none is said to hold them.
        Write-Host ('  The stream summary {0} is kept; no run reads it.' -f $P) -ForegroundColor $Colour
    }
    Write-Host ('  -ResumeFailedOnly does not retry them, and a run that continues this one, with or without -Resume, can skip one that a resume state file still lists as completed and carry its earlier report, {0} with -Fresh: a new run collects every subscription, these too. Then remove the kept stream summaries.' -f $Then) -ForegroundColor Yellow
}

# When the resume state cannot be written, the rows only the stream
# summaries hold (Select-StreamSummaryOnlyRows: a stream that failed to
# start, or whose state write failed) are in no file. They are written here
# to a stream resume state file of their own, in the shape a stream writes
# (RunId, the run's record, Completed, FailedAttempts), named for this run:
# .resume-state-<key>-stream-summary-<RunId>.json. No stream writes that
# name (a stream's number is a whole number), and Get-StreamResumeStateFiles
# finds it, so the start of a later run that continues this run reads it and
# folds it in, a run that continues another run moves it aside where it
# begins to collect, and a new run's start takes its retry entries and removes it. A run that has read and
# settled it removes it, as any kept stream resume state file (a clean run, or
# a parallel run whose resume state is written).
# The write goes through a temp file, as Save-CompletedSubscriptionIds does.
# Returns the file's path when it was written, else $null with a warning.
function Save-StreamSummaryOnlyState
{
    param([string]$InventoryRoot, [string]$Tenant, [string]$RunId, [string[]]$CompletedIds = @(), $FailedAttempts = @(), $RunRecord = $null)

    # Named with the key of the run's resume state files (-Tenant, from
    # Get-ResumeStateScope), as every per-stream file (Get-ResumeStatePath), so
    # Get-StreamResumeStateFiles finds it.
    $Path = Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $Tenant -Stream ('summary-{0}' -f $RunId)
    $TmpPath = "$Path.tmp"
    try
    {
        $State = [ordered]@{
            Tenant   = $Tenant
            StreamId = ('summary-{0}' -f $RunId)
            # The run this file belongs to (Test-StreamStateRunId), and its record
            # as a stream's file holds it: the run's record passed through JSON, as
            # a stream receives it, so both files give one text to Read-StreamRunInfo.
            RunId    = $RunId
        }
        if ($null -ne $RunRecord -and $RunRecord.Info -is [System.Collections.IDictionary])
        {
            $Record = ConvertTo-Json -InputObject $RunRecord.Info -Depth 4 -Compress | ConvertFrom-Json
            foreach ($Key in @(Get-ResumeRunInfoKeys)) { $P = $Record.PSObject.Properties[$Key]; if ($null -ne $P) { $State[$Key] = $P.Value } }
        }
        $State.Completed = @($CompletedIds | Where-Object { $_ })
        $State.FailedAttempts = @($FailedAttempts | Where-Object { $_ })
        Write-RdaTextFile -Path $TmpPath -Text ($State | ConvertTo-Json -Depth 6)
        [System.IO.File]::Move($TmpPath, $Path, $true)
        return $Path
    }
    catch
    {
        $WriteError = $_.Exception.Message
        try { Write-Host ('WARNING: Failed to write the stream resume state file {0}: {1}' -f $Path, $WriteError) -ForegroundColor Yellow }
        catch { $null = $_ }
        if (Test-Path -LiteralPath $TmpPath -PathType Leaf)
        {
            try { Remove-Item -LiteralPath $TmpPath -Force -ErrorAction Stop }
            catch { $null = $_ }
        }
        return $null
    }
}

# Removes this run's stream summary files once their rows are held
# elsewhere (the wrapper's totals, the stream resume state files or the
# resume state). A summary that cannot be removed is left, with a verbose
# note: its name holds this run's id, so no other run reads it.
function Remove-StreamSummaryFiles
{
    param([object[]]$StreamSummaries)

    foreach ($S in @($StreamSummaries | Where-Object { $_ }))
    {
        if (Test-Path -LiteralPath $S.SummaryPath)
        {
            try { Remove-Item -LiteralPath $S.SummaryPath -Force -ErrorAction Stop } catch { Write-Verbose ("Could not remove stream summary {0}: {1}" -f $S.SummaryPath, $_.Exception.Message) }
        }
    }
}

# The rows of the stream summaries that no stream resume state file the run
# could read holds: a success row whose id no read file lists as completed,
# and a Failed row whose id no read file lists as failed. A stream that
# failed to start, or whose state write failed, has its rows only there.
# -StreamTexts: the text of each stream resume state file that opened; one
# that is not valid JSON holds nothing here. Returns { CompletedIds; Failed }.
function Select-StreamSummaryOnlyRows
{
    param([object]$StreamTexts, [object]$SummaryCompletedIds, [object]$SummaryFailed)

    $HeldCompleted = @()
    $HeldFailed = @()
    foreach ($Text in @($StreamTexts | Where-Object { $_ }))
    {
        try { $Obj = $Text | ConvertFrom-Json -ErrorAction Stop }
        catch { continue }
        # An older file has no FailedAttempts list (read under strict mode too).
        if ($Obj.PSObject.Properties['Completed'] -and $null -ne $Obj.Completed) { $HeldCompleted += @($Obj.Completed | ForEach-Object { [string]$_ }) }
        if ($Obj.PSObject.Properties['FailedAttempts'] -and $null -ne $Obj.FailedAttempts) { $HeldFailed += @($Obj.FailedAttempts | Where-Object { $_ } | ForEach-Object { [string]$_.Id }) }
    }
    [pscustomobject]@{
        CompletedIds = @(@($SummaryCompletedIds) | Where-Object { $_ -and $HeldCompleted -notcontains [string]$_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        Failed       = @(@($SummaryFailed) | Where-Object { $_ -and $HeldFailed -notcontains [string]$_.Id })
    }
}

# The right shape of a resume state record, parsed from JSON: the resume state
# file (-Kind Main, written by Save-CompletedSubscriptionIds) or a per-stream
# state file (-Kind Stream, written by Write-StreamState). The wrapper checks the
# resume state file here once, at startup, before Get-CompletedSubscriptionIds
# and Get-FailedAttempts read it (Move-WrongShapeResumeStateFile); those two do
# not check it again. A per-stream record is checked by the wrapper's startup
# fold and end-of-run merge, and by the stream worker's Read-StreamState.
# Returns $null when the record has the right shape, otherwise a short text
# naming the first field that does not (never a value from the file).
#   - The record is a JSON object.
#   - Main: TenantID is text, and CompletedSubscriptionIds is a list of text
#     ids. Stream: Completed is a list of text ids.
#   - RunId, when the record has one, is text: it is compared as text with the
#     run's id (Test-StreamStateRunId), so a number 5 must not match the text
#     '5'. A null RunId reads as none, like a record without the key.
#   - FailedAttempts (the retry list) is a list. Each entry is an object with a
#     non-empty text Id and LastFailedAt a date, the values Add-FailedAttempt
#     and Merge-FailedAttempts convert (a missing or unreadable Attempts counts
#     as one failed run, Get-FailedAttemptCount). A
#     file written before the retry list existed has no FailedAttempts key,
#     which reads as an empty list.
# The tool itself writes a null entry when a list becomes empty, and an empty
# completed id where Save-CompletedSubscriptionIds converts a null entry to text,
# so both are accepted and skipped here. Neither matches a subscription; of the
# readers, Get-FailedAttempts drops null retry entries.
# A $null record also returns $null: ConvertFrom-Json turns an empty or
# whitespace-only file (a write cut short) into $null without an error. That
# file is not valid JSON, so it is left to the readers, which treat it as they
# did before this check.
function Get-ResumeStateShapeProblem
{
    param(
        [object]$Record,
        [Parameter(Mandatory = $true)][ValidateSet('Main', 'Stream')][string]$Kind
    )
    if ($null -eq $Record) { return $null }
    if ($Record -isnot [System.Management.Automation.PSCustomObject]) { return 'it is not a JSON object' }
    if ($Kind -eq 'Main' -and $Record.TenantID -isnot [string]) { return 'TenantID is not text' }
    $RunIdProp = $Record.PSObject.Properties['RunId']
    if ($null -ne $RunIdProp -and $null -ne $RunIdProp.Value -and $RunIdProp.Value -isnot [string]) { return 'RunId is not text' }
    $IdsKey = if ($Kind -eq 'Main') { 'CompletedSubscriptionIds' } else { 'Completed' }
    if ($null -eq $Record.PSObject.Properties[$IdsKey]) { return ('{0} is missing' -f $IdsKey) }
    if ($null -ne $Record.$IdsKey -and $Record.$IdsKey -isnot [array]) { return ('{0} is not a list' -f $IdsKey) }
    # foreach, not a pipeline: a large tenant has thousands of ids here.
    foreach ($Id in @($Record.$IdsKey))
    {
        if ($null -eq $Id) { continue }
        if ($Id -isnot [string]) { return ('{0} holds an entry that is not a text id' -f $IdsKey) }
    }

    $List = $Record.FailedAttempts
    if ($null -ne $List -and $List -isnot [array]) { return 'FailedAttempts is not a list' }
    $N = 0
    foreach ($Entry in @($List))
    {
        $N++
        if ($null -eq $Entry) { continue }
        if ($Entry -isnot [System.Management.Automation.PSCustomObject]) { return ('FailedAttempts entry {0} is not an object' -f $N) }
        if ($Entry.Id -isnot [string] -or [string]::IsNullOrWhiteSpace($Entry.Id)) { return ('FailedAttempts entry {0} has no text Id' -f $N) }
        # Attempts is not checked: an entry whose Attempts is missing or is not a
        # whole number of at least 0 counts as one failed run (Get-FailedAttemptCount),
        # so its file is used, not moved aside.
        # ConvertFrom-Json turns an ISO 8601 date text into a [datetime]; any
        # other text must parse as one the way the [datetime] cast does.
        $When = [datetime]::MinValue
        if ($Entry.LastFailedAt -isnot [datetime] -and -not ($Entry.LastFailedAt -is [string] -and [datetime]::TryParse($Entry.LastFailedAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$When)))
        {
            return ('FailedAttempts entry {0}: LastFailedAt is not a date' -f $N)
        }
    }
    return $null
}

# Check one resume state file (-Kind Main) or per-stream state file (-Kind
# Stream) for the right shape (Get-ResumeStateShapeProblem). -Record is the
# parsed content when the caller has already read it; otherwise the file is
# read here, and a file that is absent or cannot be parsed is left to the
# reader's own handling. Returns nothing when the record has the right shape.
# Otherwise its records are not used: the file is renamed in place to
# <name>.unreadable-<UTC yyyyMMdd-HHmmss>, with -2, -3 and so on added when that
# name is taken, and kept for inspection. The name neither ends in '.json' nor
# matches a state file name, so no later run reads it, and it stays a dot-file
# in the inventory root, which no zip step of the wrapper takes. Prints a
# warning naming the file and the field, never its content; with -Resume and a
# per-stream file, also what this run does instead. Returns { Kind; Name;
# MovedTo; Path; Problem; Reason; NotMoved }.
# When the file cannot be renamed, the run must not use its records or write
# over it, and must not carry on as if the file were not there: later runs read
# it again. At startup the run stops here with exit 1
# (Stop-WrongShapeStateNotMoved). With -AfterCollection (the end-of-run merge of
# a parallel run) the run is finished first: this prints a notice and returns
# the file with NotMoved set; the wrapper leaves the file alone and, at the end
# of the run, stops with exit 1 the same way. -ResumeFailedOnly only changes
# what the stop advises.
function Move-WrongShapeResumeStateFile
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet('Main', 'Stream')][string]$Kind,
        [object]$Record,
        [switch]$Resume,
        # The end-of-run merge of a parallel run, after this run's collection.
        [switch]$AfterCollection,
        [switch]$ResumeFailedOnly,
        [datetime]$Now = [datetime]::UtcNow
    )
    if (-not $PSBoundParameters.ContainsKey('Record'))
    {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
        try { $Record = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
        catch { return }
    }
    $Problem = Get-ResumeStateShapeProblem -Record $Record -Kind $Kind
    if ($null -eq $Problem) { return }

    $Name = Split-Path -Path $Path -Leaf
    $What = if ($Kind -eq 'Main') { 'resume state file' } else { 'per-stream state file' }
    # The time in the invariant culture: the Gregorian date on every host (th-TH
    # would write the Buddhist year, ar-SA a Hijri date).
    $Base = '{0}.unreadable-{1}' -f $Name, $Now.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
    # A second move in the same second, or a name an earlier run left, must not
    # make the rename fail. Up to 100 names are tried.
    $Folder = Split-Path -Path $Path -Parent
    $MovedTo = $Base
    $N = 1
    while ($null -ne $MovedTo -and (Test-Path -LiteralPath (Join-Path $Folder $MovedTo)))
    {
        $N++
        $MovedTo = if ($N -le 100) { '{0}-{1}' -f $Base, $N } else { $null }
    }
    try
    {
        if ($null -eq $MovedTo) { throw ('every name from {0} to {0}-100 is taken' -f $Base) }
        Rename-Item -LiteralPath $Path -NewName $MovedTo -ErrorAction Stop
    }
    catch
    {
        $NotMoved = [pscustomobject]@{ Kind = $Kind; Name = $Name; MovedTo = $null; Path = $Path; Problem = $Problem; Reason = $_.Exception.Message; NotMoved = $true }
        if (-not $AfterCollection) { Stop-WrongShapeStateNotMoved -Files @($NotMoved) -ResumeFailedOnly:$ResumeFailedOnly }
        Write-WrongShapeNotMovedLine -File $NotMoved
        Write-Host "  This run does not use the file's records and does not write over it. It goes on as usual and ends with exit 1 (exit 2 when a report is missing or a subscription failed), with what to do next at its end." -ForegroundColor Red
        return $NotMoved
    }
    Write-Host ('WARNING: The {0} {1} is not the right shape ({2}), so its records are not used. It was moved aside to {3}, kept for inspection; no run reads it again.' -f $What, $Name, $Problem, $MovedTo) -ForegroundColor Yellow
    if ($Resume -and $Kind -eq 'Stream')
    {
        Write-Host '  This run does not count the subscriptions it lists as completed.' -ForegroundColor Yellow
    }
    return [pscustomobject]@{ Kind = $Kind; Name = $Name; MovedTo = $MovedTo; Path = $Path; Problem = $Problem; Reason = $null; NotMoved = $false }
}

# The first line about a state file that is not the right shape and could not
# be moved aside (Move-WrongShapeResumeStateFile): the file, the field and the
# reason the rename failed.
function Write-WrongShapeNotMovedLine
{
    param([Parameter(Mandatory = $true)][object]$File)
    $What = if ($File.Kind -eq 'Main') { 'resume state file' } else { 'per-stream state file' }
    if ($File.PSObject.Properties['Unreadable'] -and $File.Unreadable)
    {
        Write-Host ('ERROR: The {0} {1} could not be read, and it could not be moved aside: {2}' -f $What, $File.Name, $File.Reason) -ForegroundColor Red
        return
    }
    Write-Host ('ERROR: The {0} {1} is not the right shape ({2}), and it could not be moved aside: {3}' -f $What, $File.Name, $File.Problem, $File.Reason) -ForegroundColor Red
}

# Stop the run with exit 1 for state files that are not the right shape, or
# per-stream files that cannot be read, and could not be moved aside (-Files,
# from Move-WrongShapeResumeStateFile or Move-UnreadableStreamStateFile): name
# each one with the reason; say what this run did and did not do, and what
# later runs do while the file stays; print the command that removes each file
# and the command to run next. The remove command is a Remove-Item -LiteralPath
# of the full path, quoted for PowerShell, with -Force: on Linux and macOS
# PowerShell treats a file whose name starts with a dot as hidden and does not
# remove it without -Force; on Windows a leading dot does not hide a file, so
# -Force is not needed there and changes nothing for this file.
# -AfterCollection: the files were found by the end-of-run merge of a parallel
# run, which left them alone. When the per-subscription output check passes,
# the run first finishes (its consolidated zip, main summary and end-of-run
# summary) and calls this at its end. When that check fails, it calls this right
# after the check's lines, before the consolidated zip and the summaries, and
# ends with exit 2. In both cases -NoExit is given and the wrapper sets the exit
# code (exit 1 in place of 0 and 3-5; exit 2 keeps its code). Without
# -AfterCollection the run stops at its start, before it collects any
# subscription.
function Stop-WrongShapeStateNotMoved
{
    param(
        [Parameter(Mandatory = $true)][object[]]$Files,
        [switch]$AfterCollection,
        [switch]$ResumeFailedOnly,
        # Print the stop and return: the caller ends the run with its exit code
        # (after collection, exit 2 keeps its code over this stop).
        [switch]$NoExit,
        # The -Fresh command and its reason (Get-FreshOnlyReason), given when a run
        # that continues this one is not safe (Get-ContinueUnsafe): the next
        # run named is then the new run, in place of the same command again.
        [string]$FreshCommand = '',
        [string]$Reason = ''
    )
    $Files = @($Files | Where-Object { $null -ne $_ })
    foreach ($File in $Files) { Write-WrongShapeNotMovedLine -File $File }
    if ($AfterCollection)
    {
        Write-Host "  This run ends with exit 1 in place of 0 and 3-5; a run that ends with exit 2 (a report is missing) keeps exit 2. It did not use the file's records and did not write over it; the rest of the run above went as usual." -ForegroundColor Red
    }
    else
    {
        Write-Host "  This run stops here (exit 1), before it collects any subscription or writes any resume state. It does not use the file's records and does not write over it." -ForegroundColor Red
    }
    $IsUnreadable = { param($F) $null -ne $F.PSObject.Properties['Unreadable'] -and [bool]$F.Unreadable }
    if (@($Files | Where-Object { $_.Kind -eq 'Main' }).Count -gt 0)
    {
        Write-Host '  While the file cannot be moved aside, every later run reads it at its start and stops the same way.' -ForegroundColor Yellow
    }
    elseif (@($Files | Where-Object { -not (& $IsUnreadable $_) }).Count -eq 0)
    {
        # Only per-stream files that cannot be read: the startup fold of
        # -Resume and -ResumeFailedOnly reads them, and the end-of-run merge of
        # a run with more than one stream.
        Write-Host '  While the file cannot be moved aside, every later run that continues the unfinished run (with or without -Resume, and -ResumeFailedOnly) reads it at its start and stops the same way. A later run that starts a new run (-Fresh) does not read it at its start; one that runs more than one stream reads it at its end and stops the same way there, unless one of its streams writes that file first.' -ForegroundColor Yellow
    }
    else
    {
        Write-Host "  While the file cannot be moved aside, every later run that continues the unfinished run (with or without -Resume, and -ResumeFailedOnly) reads it at its start and stops the same way. A later run that starts a new run (-Fresh) and runs one stream does not use it and leaves it as it is. One that runs more streams (set by -ParallelStreams, or chosen for this host when it is not given) stops the same way, at its start when one of its streams has this file's number and otherwise at its end." -ForegroundColor Yellow
    }
    $Lead = if ($Files.Count -gt 1) { '  Once the cause shown above is fixed, remove the files with these commands:' } else { '  Once the cause shown above is fixed, remove the file with this command:' }
    Write-Host $Lead -ForegroundColor Yellow
    foreach ($File in $Files)
    {
        Write-Host ("  Remove-Item -LiteralPath '{0}' -Force" -f [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($File.Path)) -ForegroundColor Yellow
    }
    if ($FreshCommand)
    {
        Write-Host ("  Then start a new run: {0}. It collects every subscription: {1}." -f $FreshCommand, $Reason) -ForegroundColor Yellow
    }
    elseif ($ResumeFailedOnly)
    {
        Write-Host "  Then run the same command without -ResumeFailedOnly, with -Resume: the retry list then holds none of this file's entries, so -ResumeFailedOnly would not retry them." -ForegroundColor Yellow
    }
    else
    {
        Write-Host '  Then run the same command again.' -ForegroundColor Yellow
    }
    if ($NoExit) { return }
    Exit-Wrapper -Code 1
}

# The end-of-run line for each state file this run moved aside for its shape
# (Move-WrongShapeResumeStateFile): whether the resume state was cleared or
# kept, and where the file went. Such a run is not a clean run, whatever else
# happened, so it never prints "Resume state cleared (clean run).".
function Write-WrongShapeStateSummary
{
    param([object[]]$Files, [bool]$StateKept)
    $Word = if ($StateKept) { 'kept' } else { 'cleared' }
    foreach ($File in @($Files | Where-Object { $null -ne $_ }))
    {
        $What = if ($File.Kind -eq 'Main') { 'resume state file' } else { 'per-stream state file' }
        Write-Host ('Resume state {0}, but not a clean run: the {1} {2} was not the right shape and was moved aside to {3}; its records were not used.' -f $Word, $What, $File.Name, $File.MovedTo) -ForegroundColor Yellow
    }
}

# What a -Resume run that moved the resume state file aside uses instead, once
# the per-stream state of an interrupted parallel run has been folded in: none
# (it starts fresh) or only that per-stream state.
function Write-WrongShapeResumeLine
{
    param([bool]$UsesStreamState)
    if ($UsesStreamState)
    {
        Write-Host '  This run does not use the completed list or retry list of the resume state file moved aside above; it uses only the per-stream state recovered above.' -ForegroundColor Yellow
    }
    else
    {
        Write-Host '  Starting fresh: this run does not use the completed list or retry list of the resume state file moved aside above.' -ForegroundColor Yellow
    }
}

function Get-CompletedSubscriptionIds
{
    param([string]$Path, [string]$Tenant)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $Text = Read-ResumeStateText -Path $Path
    try
    {
        $State = $Text | ConvertFrom-Json
        if ($State.TenantID -ne $Tenant)
        {
            Write-Host ("Resume state file is for a different tenant ({0}); ignoring." -f $State.TenantID) -ForegroundColor Yellow
            return @()
        }
        if ($null -eq $State.CompletedSubscriptionIds) { return @() }
        return @($State.CompletedSubscriptionIds)
    }
    catch
    {
        Write-Host ('Could not read resume state file ({0}); starting fresh. {1}' -f $Path, $_) -ForegroundColor Yellow
        return @()
    }
}

# Read the FailedAttempts list out of the same resume-state file. Returns an
# array of objects shaped { Id, Name, LastFailedAt, Reason, Attempts }, or an
# empty array if the file is absent, malformed, or for a different tenant.
# A file that is there but cannot be read stops the run (Read-ResumeStateText).
# Backward-compatible: a state file written by an older version of this
# script (which has CompletedSubscriptionIds but no FailedAttempts key) reads
# back as empty here, so existing on-disk state never blocks an upgrade.
function Get-FailedAttempts
{
    param([string]$Path, [string]$Tenant)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $Text = Read-ResumeStateText -Path $Path
    try
    {
        $State = $Text | ConvertFrom-Json
        if ($State.TenantID -ne $Tenant) { return @() }
        if ($null -eq $State.FailedAttempts) { return @() }
        # A save after the last failure was cleared writes [null]: that is no
        # failure, and a null counted as one kept the state from ever being
        # cleared on a -Resume run that skipped every subscription.
        return @($State.FailedAttempts | Where-Object { $null -ne $_ })
    }
    catch
    {
        return @()
    }
}

# Read the CompletedReports list out of the same resume-state file, the same way
# as Get-FailedAttempts: an empty array if the file is absent, malformed, for a
# different tenant, or written by an older version without the key. Entries are
# returned as stored; Get-ResumeCarriedReports validates each one before use.
function Get-CompletedReports
{
    param([string]$Path, [string]$Tenant)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try
    {
        $State = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        if ($State.TenantID -ne $Tenant) { return @() }
        if ($null -eq $State.CompletedReports) { return @() }
        return @($State.CompletedReports)
    }
    catch
    {
        return @()
    }
}

# Read the NotReadableSubscriptionIds list (the subscriptions the up-front access
# check skipped as not readable) out of the same resume-state file, the same way
# as Get-FailedAttempts: an empty array if the file is absent, malformed, for a
# different tenant, or written by a version without the key.
function Get-NotReadableSubscriptionIds
{
    param([string]$Path, [string]$Tenant)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try
    {
        $State = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        if ($State.TenantID -ne $Tenant) { return @() }
        if ($null -eq $State.NotReadableSubscriptionIds) { return @() }
        return @($State.NotReadableSubscriptionIds)
    }
    catch
    {
        return @()
    }
}

# Read the CollectLastSubscriptionIds list out of the same resume-state file, the
# same way: the subscriptions the sign-in ran out on (Get-RdaSignInLoss), which the
# run that continues this one collects after all others, the one it ran out on last
# at the end. A subscription that takes longer than the sign-in lasts would else
# stop each run at the same place, and those behind it would never be collected.
# Empty for a file without the key: the run keeps the order of the listing.
function Get-CollectLastSubscriptionIds
{
    param([string]$Path, [string]$Tenant)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try
    {
        $State = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        if ($State.TenantID -ne $Tenant -or $null -eq $State.CollectLastSubscriptionIds) { return @() }
        return @($State.CollectLastSubscriptionIds | Where-Object { $_ } | ForEach-Object { [string]$_ })
    }
    catch
    {
        return @()
    }
}

# The subscriptions of a run in the order it collects them: those of $LastIds at the
# end, in the order of that list, all others before them in the order they have. An id
# the run does not collect is passed over; none is added, dropped or named twice.
function Get-CollectOrder
{
    param([object[]]$Subscriptions = @(), [string[]]$LastIds = @())

    $Listed = @($Subscriptions | Where-Object { $null -ne $_ })
    $Listed | Where-Object { $LastIds -notcontains [string]$_.Id }
    foreach ($Id in @($LastIds | Where-Object { $_ })) { $Listed | Where-Object { [string]$_.Id -eq $Id } }
}

# True when the resume-state file for this tenant has no CompletedReports key at
# all: it was written by a version that did not record report zips, so a -Resume
# run has no report to carry for any subscription it lists as completed. A key
# holding an empty list does not count. A file that is absent, malformed or for a
# different tenant reads as false, as it reads as no state in Get-CompletedReports.
function Test-ResumeStateWithoutReports
{
    param([string]$Path, [string]$Tenant)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    try
    {
        $State = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        if ($State.TenantID -ne $Tenant) { return $false }
        return ($null -eq $State.PSObject.Properties['CompletedReports'])
    }
    catch
    {
        return $false
    }
}

# After a failed write of the resume state: remove its temporary path ($Path)
# when it is a file (what the write left) or an empty folder, never anything
# inside a folder. A folder with content there makes every write of the resume
# state fail, so the warning names it and the command that removes it. Removing
# a folder with content without -Recurse would ask for confirmation, which a
# non-interactive run cannot answer; [System.IO.Directory]::Delete with
# recursive $false throws on one instead.
function Remove-ResumeStateTempPath
{
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf)
    {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        return
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    try
    {
        [System.IO.Directory]::Delete($Path, $false)
    }
    catch
    {
        # The same PowerShell command on every OS, as the stop's remove command
        # (Stop-WrongShapeStateNotMoved): it is pasted into the PowerShell
        # session the tool runs in. A quote in the path is doubled. -Force
        # because on Linux and macOS PowerShell treats a name that starts with a
        # dot as hidden and does not remove it without -Force.
        $Command = "Remove-Item -LiteralPath '{0}' -Recurse -Force" -f [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($Path)
        Write-Host ("WARNING: {0} is a folder with content, so no write of the resume state can succeed while it is there. Check what it holds, then remove it: {1}" -f $Path, $Command) -ForegroundColor Yellow
    }
}

# -PassThru returns $true when the file was written and $false when it was
# not (the warning is printed either way), for a caller that must keep other
# state until this file holds it.
function Save-CompletedSubscriptionIds
{
    param([string]$Path, [string]$Tenant, [string[]]$Ids, $FailedAttempts = @(), $Reports = @(), $NotReadable = @(), [string[]]$SignInStopped = @(), [string]$RunId, [switch]$PassThru, [switch]$KeepStoredRun)

    # One report record per completed id (the last one given wins), none for an
    # id that is not completed. See New-CompletedReportRecord for the shape.
    $LatestReports = Get-LatestCompletedReports -Reports $Reports
    # The access check, and the drop of an entry the listing does not show, pass
    # -NotReadable; every other save keeps the list this run gave for the same
    # file (so a later save puts it right when such a save did not reach the
    # disk), else the list the file already holds.
    $Given = Get-Variable -Name RdaNotReadableForState -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    if ($PSBoundParameters.ContainsKey('NotReadable')) { $script:RdaNotReadableForState = @{ Path = $Path; Ids = @($NotReadable) } }
    elseif ($null -ne $Given -and $Given.Path -eq $Path) { $NotReadable = @($Given.Ids) }
    else { $NotReadable = Get-NotReadableSubscriptionIds -Path $Path -Tenant $Tenant }
    # The subscriptions the next run collects last (Get-CollectLastSubscriptionIds):
    # -SignInStopped names those the sign-in ran out on, which go to the end of the
    # list; every other save keeps the list, without the completed ones.
    $LastGiven = Get-Variable -Name RdaCollectLastForState -Scope Script -ValueOnly -ErrorAction SilentlyContinue
    $CollectLast = if ($null -ne $LastGiven -and $LastGiven.Path -eq $Path) { @($LastGiven.Ids) } else { @(Get-CollectLastSubscriptionIds -Path $Path -Tenant $Tenant) }
    $StoppedNow = @($SignInStopped | Where-Object { $_ })
    if ($StoppedNow.Count -gt 0)
    {
        $CollectLast = @(@($CollectLast | Where-Object { $StoppedNow -notcontains $_ }) + $StoppedNow)
        $script:RdaCollectLastForState = @{ Path = $Path; Ids = $CollectLast }
    }
    $CollectLast = @($CollectLast | Where-Object { @($Ids) -notcontains $_ })
    # While a run that starts over for the age of the unfinished run has not begun
    # to collect, the file stays as that run left it ($EarlierRunHeld): the lists
    # stay in memory, and Start-RunCollection writes them.
    if (Get-ResumeStateRunList -Name 'EarlierRunHeld') { if ($PassThru) { return $true }; return }
    # The id of the run the per-stream state files belong to (Get-ResumeStateRunId).
    # Every save writes it, so a save that is not given it writes the script's
    # $RunId, and the per-stream files of this run keep matching.
    # This run's record (Get-ResumeStateRunRecord), when the script holds one:
    # its id and its start time, settings and cost window go into every save.
    # -KeepStoredRun: a new run that has not written its record yet (Write-StartOfRunId)
    # keeps the run id, start time, settings and cost window the file holds.
    $Record = if ($KeepStoredRun) { $null } else { Get-ResumeStateRunRecord }
    if (-not $PSBoundParameters.ContainsKey('RunId')) { $RunId = if ($null -ne $Record) { [string]$Record.RunId } else { [string](Get-ResumeStateRunList -Name 'RunId') } }
    $State = [pscustomobject]@{
        TenantID                  = $Tenant
        CompletedSubscriptionIds  = @($Ids)
        # The report zip each completed subscription wrote, so a -Resume run that
        # skips the subscription can still put its report in the consolidated zip.
        CompletedReports          = @(foreach ($Id in @($Ids)) { if (-not [string]::IsNullOrWhiteSpace($Id) -and $LatestReports.ContainsKey($Id)) { $LatestReports[$Id] } })
        # FailedAttempts is the canonical "what to retry" list. The wrapper
        # counts one more failed run of a sub before it collects it (the
        # write-ahead count), sets the reason when it fails, and removes the
        # entry once a good result of it is saved, so the file is always an
        # accurate snapshot of "subs whose latest run has not been proven a
        # success".
        # A $null (an empty list passed through the pipeline) is dropped, so the
        # file holds [] and never [null].
        FailedAttempts            = @($FailedAttempts | Where-Object { $null -ne $_ })
        # The subscriptions the up-front access check skipped as not readable,
        # so a -ResumeFailedOnly run does not name them as never collected.
        NotReadableSubscriptionIds = @(@($NotReadable) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
        LastUpdated               = (Get-Date).ToString('o')
    }
    if ($CollectLast.Count -gt 0) { $State | Add-Member -NotePropertyName 'CollectLastSubscriptionIds' -NotePropertyValue $CollectLast }
    if (-not [string]::IsNullOrEmpty($RunId)) { $State | Add-Member -NotePropertyName 'RunId' -NotePropertyValue $RunId }
    # The start time, settings and cost window: this run's record, or, without
    # one, the ones the file holds, kept as stored, so a save never turns the
    # file into one that records none.
    $RunInfo = if ($null -ne $Record) { $Record.Info } else { Get-ResumeStateRunInfoValues -Path $Path -Tenant $Tenant }
    foreach ($Key in @($RunInfo.Keys)) { $State | Add-Member -NotePropertyName $Key -NotePropertyValue $RunInfo[$Key] -Force }
    try
    {
        # Every error stops here, so none reaches the move below.
        $ErrorActionPreference = 'Stop'
        # Atomic write: serialize to a sibling temp file, then swap it into place
        # with File.Move(overwrite). A move within the same volume is a rename,
        # which is atomic - so a crash / SIGKILL / disk-full DURING the write can
        # never leave a truncated or half-written resume-state file. That matters
        # because Get-CompletedSubscriptionIds treats an unparseable file as
        # "start fresh", which would silently discard all recorded progress and
        # reprocess every subscription from scratch (potentially hours of work in
        # a large tenant / Cloud Shell run that gets killed). The temp file shares
        # the target directory so the move stays on the same volume.
        $TmpPath = "$Path.tmp"
        # Write-RdaTextFile throws when the file is not whole on the disk (a full
        # disk leaves a cut temp file), so the move below never puts it over the
        # good state.
        Write-RdaTextFile -Path $TmpPath -Text ($State | ConvertTo-Json -Depth 4)
        [System.IO.File]::Move($TmpPath, $Path, $true)
        # Each save writes the whole state this run holds, so one that reaches
        # the disk makes the file right again after an earlier one failed.
        $script:ResumeStateSaveFailed = $false
        if ($PassThru) { return $true }
    }
    catch
    {
        # Its own guard: this runs inside a subscription's try after its
        # success, and the console can be gone with the folder.
        $StateError = $_
        try { Write-Host ('WARNING: Failed to persist resume state to {0}: {1}' -f $Path, $StateError) -ForegroundColor Yellow }
        catch { $null = $_ }
        # Only a temp file or an empty folder is removed (Remove-ResumeStateTempPath).
        # A folder with content is left as it is, with a warning: Remove-Item on
        # a folder with files asks to confirm, which throws in a run with no console.
        try { Remove-ResumeStateTempPath -Path "$Path.tmp" }
        catch { $null = $_ }
        # The file on disk can now be older than this run's state (it can still
        # list a subscription this run failed as completed); the wrapper says so
        # at the end of the run.
        $script:ResumeStateSaveFailed = $true
        if ($PassThru) { return $false }
    }
}

# Whether the resume state file at $Path holds exactly the state given: the
# completed ids, each retry-list entry with its count of failed runs and its
# reason, and the report zip of each completed id. Save-CompletedSubscriptionIds
# reports a failed write only as a warning, so this is read back before the
# per-stream files that gave those records are removed.
function Test-ResumeStateSaved
{
    param([string]$Path, [string]$Tenant, [string[]]$Ids = @(), $FailedAttempts = @(), $Reports = @())
    $WantIds = @(@($Ids) | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    $WantFailed = @(@($FailedAttempts) | Where-Object { $null -ne $_ })
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return ($WantIds.Count -eq 0 -and $WantFailed.Count -eq 0) }
    $SavedIds = @(Get-CompletedSubscriptionIds -Path $Path -Tenant $Tenant | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    if (($SavedIds -join "`n") -ne ($WantIds -join "`n")) { return $false }
    # Each retry entry whole, as JSON (so no field runs into the next): its id,
    # count, time (as UTC round-trip text: the file reads it back as a date),
    # reason and name, compared exactly. Merge-FailedAttempts picks the newest
    # entry by its time, so an entry that differs only there is not saved.
    $FailedKey = {
        param($Entry)
        $Field = { param($Name) if ($Entry.PSObject.Properties[$Name]) { $Entry.$Name } else { $null } }
        $When = & $Field 'LastFailedAt'
        if ($When -is [datetime]) { $When = $When.ToUniversalTime().ToString('o') }
        elseif ($null -ne $When)
        {
            $Parsed = [datetime]::MinValue
            if ([datetime]::TryParse([string]$When, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$Parsed)) { $When = $Parsed.ToUniversalTime().ToString('o') }
            else { $When = [string]$When }
        }
        [ordered]@{ Id = [string](& $Field 'Id'); Attempts = [string](& $Field 'Attempts'); LastFailedAt = $When; Reason = [string](& $Field 'Reason'); Name = [string](& $Field 'Name') } | ConvertTo-Json -Compress
    }
    $SavedFailed = @(Get-FailedAttempts -Path $Path -Tenant $Tenant | Where-Object { $null -ne $_ } | ForEach-Object { & $FailedKey $_ } | Sort-Object -CaseSensitive)
    if (($SavedFailed -join "`n") -cne (@($WantFailed | ForEach-Object { & $FailedKey $_ } | Sort-Object -CaseSensitive) -join "`n")) { return $false }
    $WantReports = Get-LatestCompletedReports -Reports $Reports
    $SavedReports = Get-LatestCompletedReports -Reports @(Get-CompletedReports -Path $Path -Tenant $Tenant)
    foreach ($Id in $WantIds)
    {
        if (-not $WantReports.ContainsKey($Id)) { continue }
        if (-not $SavedReports.ContainsKey($Id) -or [string]$SavedReports[$Id].Zip -ne [string]$WantReports[$Id].Zip) { return $false }
    }
    return $true
}

# Update an in-memory FailedAttempts list to record (or refresh) one sub's
# failure. Increments Attempts when the sub is already in the list. Caller
# is responsible for persisting via Save-CompletedSubscriptionIds afterwards.
function Add-FailedAttempt
{
    param(
        # [object] rather than [System.Collections.IEnumerable]: when the list
        # holds exactly one prior failure, PowerShell collapses it to a single
        # PSCustomObject on assignment at the call site, and a PSCustomObject is
        # NOT IEnumerable - the stricter type threw a parameter-transformation
        # error on the second failure. The @(...) normalization below already
        # handles scalar, $null, and array uniformly.
        [object]$Existing,
        [string]$Id,
        [string]$Name,
        [string]$Reason,
        # The subscription was not attempted (its stream did not start: it did
        # not load the Az.Accounts module or its Az context snapshot): keep it on
        # the retry list with its count of failed runs unchanged, 0 when it had
        # no entry, and mark the entry so the end of the run can say it was not
        # counted and the next run uses one stream.
        [switch]$NotCounted
    )
    $List = @($Existing | Where-Object { $_ })
    $ExistingEntry = $List | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    $Added = if ($NotCounted) { 0 } else { 1 }
    if ($null -ne $ExistingEntry)
    {
        $List = @($List | Where-Object { $_.Id -ne $Id })
        $Attempts = (Get-FailedAttemptCount -Entry $ExistingEntry) + $Added
    }
    else
    {
        $Attempts = $Added
    }
    $List += [pscustomobject]@{
        Id           = $Id
        Name         = $Name
        LastFailedAt = (Get-Date).ToString('o')
        Reason       = $Reason
        Attempts     = $Attempts
    }
    if ($NotCounted) { $List[-1] | Add-Member -NotePropertyName NotCounted -NotePropertyValue $true }
    return $List
}

# Write-ahead count (see the wrapper): a sub's failed-run count is raised before
# it is collected, so a failure only sets the reason and time. -AtLeast raises
# the count to at least that many runs; a sub with no entry gets one.
function Set-FailedAttemptReason
{
    param([object]$Existing, [string]$Id, [string]$Name, [string]$Reason, [int]$AtLeast = 1)
    $List = @($Existing | Where-Object { $_ })
    $Entry = $List | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    $Count = if ($null -ne $Entry) { Get-FailedAttemptCount -Entry $Entry } else { 0 }
    if ($Count -lt $AtLeast) { $Count = $AtLeast }
    if ([string]::IsNullOrEmpty($Name) -and $null -ne $Entry) { $Name = [string]$Entry.Name }
    $List = @($List | Where-Object { $_.Id -ne $Id })
    $List += [pscustomobject]@{
        Id           = $Id
        Name         = $Name
        LastFailedAt = (Get-Date).ToString('o')
        Reason       = $Reason
        Attempts     = $Count
    }
    return $List
}

# The write-ahead step of the fail-safe rule for one sub, before it is collected
# in this process: its earlier completion and report record leave the saved
# state, and one more failed run is added, then the state is saved and read
# back. Returns the new lists and Saved = $false when the file on disk does not
# hold them (the caller then does not collect the sub).
function Save-WriteAheadAttempt
{
    param([string]$Path, [string]$Tenant, [string]$Id, [string]$Name, [object]$CompletedIds, [object]$FailedAttempts, [object]$Reports)
    $Ids = @(@($CompletedIds) | Where-Object { $_ -and [string]$_ -ne $Id })
    $Recs = @(@($Reports) | Where-Object { $null -ne $_ -and [string]$_.Id -ne $Id })
    $Fails = Add-FailedAttempt -Existing $FailedAttempts -Id $Id -Name $Name -Reason 'its collection started and no result was saved'
    Save-CompletedSubscriptionIds -Path $Path -Tenant $Tenant -Ids $Ids -FailedAttempts $Fails -Reports $Recs
    return [pscustomobject]@{
        Saved          = [bool](Test-ResumeStateSaved -Path $Path -Tenant $Tenant -Ids $Ids -FailedAttempts $Fails -Reports $Recs)
        CompletedIds   = $Ids
        FailedAttempts = $Fails
        Reports        = $Recs
    }
}

# Why the way on is a new run with -Fresh only, when this run's records may be
# in no file (Get-ContinueUnsafe): one text for every line that says so. A run
# that continues this one can skip a subscription and carry its earlier report;
# -ResumeFailedOnly carries no earlier report, but can leave one out.
function Get-FreshOnlyReason
{
    return "the resume state on disk may not hold this run's records, so a run that continues it can skip one of them and carry its earlier report, and -ResumeFailedOnly can leave one of them out"
}

# Whether the resume state file at $Path lists as completed only subscriptions
# this run holds as completed ($Ids), each with the report zip this run records
# for it ($Reports) when the file records one, and lists none of them past the
# retry limit (Get-RetryLimitedAttempts). A file that cannot be read, or is for
# another key, does not.
function Test-ResumeStateHeldByRun
{
    param([string]$Path, [string]$Tenant, [string[]]$Ids = @(), $Reports = @())
    try { $State = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { return $false }
    if ($State -isnot [System.Management.Automation.PSCustomObject] -or $null -eq $State.PSObject.Properties['TenantID'] -or [string]$State.TenantID -ne $Tenant) { return $false }
    $Field = { param($Name) if ($null -ne $State.PSObject.Properties[$Name]) { @($State.$Name | Where-Object { $null -ne $_ }) } else { @() } }
    $Held = [System.Collections.Generic.HashSet[string]]::new([string[]]@(@($Ids) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }), [System.StringComparer]::OrdinalIgnoreCase)
    $Want = Get-LatestCompletedReports -Reports $Reports
    $Saved = Get-LatestCompletedReports -Reports (& $Field 'CompletedReports')
    foreach ($Id in @(& $Field 'CompletedSubscriptionIds' | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }))
    {
        if (-not $Held.Contains($Id)) { return $false }
        if ($Saved.ContainsKey($Id) -and (-not $Want.ContainsKey($Id) -or [string]$Saved[$Id].Zip -ne [string]$Want[$Id].Zip)) { return $false }
    }
    foreach ($Entry in @(Get-RetryLimitedAttempts -FailedAttempts (& $Field 'FailedAttempts')))
    {
        if ($Held.Contains([string]$Entry.Id)) { return $false }
    }
    return $true
}

# Whether a run that continues this one can skip a subscription this run did
# not complete and carry its earlier report: true when a parallel run could
# write the records only its stream summaries hold to no file
# ($StreamRecordsUnsaved), or when the last save of the resume state did not
# reach the disk while a resume state file is there ($ResumeStateSaveFailed): the
# file then holds an earlier save, which can list such a subscription as
# completed. That earlier save is safe to continue when it lists as completed
# only what this run completed, with the same reports, and none of them past the
# retry limit (Test-ResumeStateHeldByRun, given -CompletedIds), and no per-stream
# state file is on disk for a run that continues to fold in: a sequential run
# saves and reads back the write-ahead record of each subscription before it
# collects it, so a save after a good result that fails leaves that
# subscription to be collected again, and nothing else. Without this run's
# lists, a failed save is not safe. Every line at the end of the run that names
# a way on then names only a new run with -Fresh.
function Get-ContinueUnsafe
{
    param([bool]$StreamRecordsUnsaved, [bool]$ResumeStateSaveFailed, [string]$ResumeStateFile, [string]$Tenant, [string[]]$CompletedIds = @(), $Reports = @(), [string]$InventoryRoot)
    if ($StreamRecordsUnsaved) { return $true }
    if (-not ($ResumeStateSaveFailed -and -not [string]::IsNullOrEmpty($ResumeStateFile) -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf))) { return $false }
    if (-not $PSBoundParameters.ContainsKey('CompletedIds') -or [string]::IsNullOrEmpty($InventoryRoot)) { return $true }
    if (@(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant).Count -gt 0) { return $true }
    return -not (Test-ResumeStateHeldByRun -Path $ResumeStateFile -Tenant $Tenant -Ids $CompletedIds -Reports $Reports)
}

# Name the retry-list entries whose last run was not counted toward the retry
# limit (Add-FailedAttempt -NotCounted): their stream did not start, as it did
# not load the Az.Accounts module or its Az context snapshot. Prints nothing
# when there are none. -FreshOnly: a run that continues this one is not safe
# (Get-ContinueUnsafe), so the way named is a new run.
function Write-NotCountedRetrySummary
{
    param([object]$FailedAttempts, [switch]$FreshOnly)
    $List = @(@($FailedAttempts) | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['NotCounted'] -and $_.NotCounted -eq $true })
    if ($List.Count -eq 0) { return }
    $Next = if ($FreshOnly) { 'A new run with -Fresh (below) collects them again.' } else { 'The next run that continues this one collects them with one stream, which needs neither: it collects in the process that signed in.' }
    Write-Host ("Not counted toward the retry limit: {0} ({1}) - the last run for these did not start their stream (it did not load the Az.Accounts module or its Az context snapshot), so that run is not counted as a failed run; each keeps its count. {2}" -f $List.Count, (@($List | ForEach-Object { $_.Name }) -join ', '), $Next) -ForegroundColor Yellow
}

# Remove a sub's FailedAttempts entry once it has succeeded on a retry, so
# the resume-state file does not grow into a graveyard of historical
# failures. Caller persists.
function Remove-FailedAttempt
{
    param(
        # [object] not [System.Collections.IEnumerable]: same single-element
        # collapse as Add-FailedAttempt - a lone prior failure arrives as a
        # scalar PSCustomObject. @(...) below normalizes scalar/$null/array.
        [object]$Existing,
        [string]$Id
    )
    return @($Existing | Where-Object { $_ -and $_.Id -ne $Id })
}

# The retry list with $Id's count of failed runs set back to its count in
# $Before, the list before the write-ahead step (0 when it had no entry there).
# Used when Azure could not be reached for the whole network wait while the sub
# was collected: the network stopped that run, not the sub, so it does not
# count toward the retry limit. The entry and its reason stay, so a
# -ResumeFailedOnly run collects it again. -DropNew, for a sign-in that ran out
# while the sub was collected (Get-RdaSignInLoss): an entry $Before did not have
# is taken off, so the sub is left as the subscriptions the run did not start
# after it: not completed, not on the retry list, and a run with -Resume
# collects it.
function Restore-FailedAttemptCount
{
    # [object]: same single-element collapse as Add-FailedAttempt.
    param([object]$Existing, [object]$Before, [string]$Id, [switch]$DropNew)
    $Prior = @($Before | Where-Object { $_ -and [string]$_.Id -eq $Id }) | Select-Object -First 1
    $Count = if ($null -ne $Prior) { Get-FailedAttemptCount -Entry $Prior } else { 0 }
    $List = @($Existing | Where-Object { $_ })
    if ($DropNew -and $null -eq $Prior) { return @($List | Where-Object { [string]$_.Id -ne $Id }) }
    foreach ($Entry in @($List | Where-Object { [string]$_.Id -eq $Id })) { $Entry.Attempts = $Count }
    return $List
}

# The retry-list reason for a subscription whose collection Azure's network
# loss stopped (Test-RdaNetworkDown), with one rule for the sequential run and
# for a stream: a run that wrote its report keeps it and is incomplete, with
# $IncompleteReason or, when none of its parts recorded a gap, this text; a run
# that wrote none is named Not Collected by its caller, so $null here.
# $IncompleteReason as it is when the network is not marked down.
function Get-NetworkStopIncompleteReason
{
    param([AllowNull()][string]$IncompleteReason, [bool]$ReportWritten)
    $NetworkDown = if (Get-Command -Name 'Test-RdaNetworkDown' -ErrorAction SilentlyContinue) { Test-RdaNetworkDown } else { $false }
    if (-not $NetworkDown -or -not $ReportWritten -or -not [string]::IsNullOrEmpty($IncompleteReason)) { return $(if ([string]::IsNullOrEmpty($IncompleteReason)) { $null } else { $IncompleteReason }) }
    return 'Its report was written, but Azure could not be reached for the whole network wait while it was collected, so it is collected again.'
}

# The retry-list reason for a subscription whose report was written but whose
# metrics or consumption were skipped or left incomplete, or one of whose
# collectors left its rows incomplete, or $null when none was.
# ResourceInventory.ps1 appends one entry to $Global:MetricsFailedSubs
# or $Global:ConsumptionFailedSubs for each such gap, and to
# $Global:CollectorFailures, with Incomplete = $true, for a collector that wrote
# its rows but could not read some of them after its retries, or that wrote
# errors that did not stop it (a collector that
# threw is not counted here: it does not keep the subscription on the retry
# list); -MetricsBefore, -ConsumptionBefore and -CollectorBefore are the sizes
# of those lists just before the call for this subscription, so only the
# entries that call appended count. Entries are not matched by Id because a
# consumption sign-in skip is recorded as '(auth)'.
function Get-IncompleteDataReason
{
    param(
        # [object]: same single-element collapse as Add-FailedAttempt.
        [object]$MetricsEntries,
        [int]$MetricsBefore = 0,
        [object]$ConsumptionEntries,
        [int]$ConsumptionBefore = 0,
        [object]$CollectorEntries,
        [int]$CollectorBefore = 0
    )
    $NewEntries = @(@($MetricsEntries | Where-Object { $null -ne $_ }) | Select-Object -Skip ([Math]::Max($MetricsBefore, 0)))
    # A VM size lookup's entry (Source = 'VmSizes') shares the metrics list but is
    # named as VM sizes: no metric is missing for it.
    $NewSizes = @($NewEntries | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ })
    $NewMetrics = @($NewEntries | Where-Object { -not (Test-VmSizesIncompleteEntry -Entry $_) })
    $NewConsumption = @(@($ConsumptionEntries | Where-Object { $null -ne $_ }) | Select-Object -Skip ([Math]::Max($ConsumptionBefore, 0)))
    $NewCollector = @(@(@($CollectorEntries | Where-Object { $null -ne $_ }) | Select-Object -Skip ([Math]::Max($CollectorBefore, 0))) | Where-Object { $null -ne $_.PSObject.Properties['Incomplete'] -and $_.Incomplete -eq $true })
    $Phases = @()
    if ($NewMetrics.Count -gt 0) { $Phases += 'Metrics' }
    if ($NewSizes.Count -gt 0) { $Phases += 'VM sizes' }
    if ($NewConsumption.Count -gt 0) { $Phases += 'Consumption' }
    # Each such collector by name ('Inventory' for an entry that names none).
    $Phases += @($NewCollector | ForEach-Object { $Named = $_.PSObject.Properties['Module']; if ($null -eq $Named -or [string]::IsNullOrWhiteSpace([string]$Named.Value)) { 'Inventory' } else { [string]$Named.Value } } | Select-Object -Unique)
    if ($Phases.Count -eq 0) { return $null }
    # Each message once, in order, compared as Ordinal text: Select-Object -Unique
    # compares with the culture, and th-TH reads two messages that differ only in
    # punctuation as one.
    $SeenMessages = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $Messages = @(@($NewMetrics) + @($NewSizes) + @($NewConsumption) + @($NewCollector) | ForEach-Object { [string]$_.Message } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $SeenMessages.Add($_) })
    if ($Messages.Count -eq 0) { return ('{0} incomplete.' -f ($Phases -join ' and ')) }
    return ('{0} incomplete: {1}' -f ($Phases -join ' and '), ($Messages -join ' '))
}

# The run id the resume state file for $Tenant holds, or $null when there is no
# file, it cannot be read, it is for another tenant, or it was written before
# run ids existed. A new run (Resolve-RunStart chose New) writes a new id at its
# start; a run that continues the unfinished run, with or without -Resume, and
# -ResumeFailedOnly keep this one. The per-stream state files a parallel run
# writes carry the same id (Write-StreamState).
function Get-ResumeStateRunId
{
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Tenant)
    try
    {
        $State = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch
    {
        return $null
    }
    if ($State -isnot [System.Management.Automation.PSCustomObject]) { return $null }
    $TenantProp = $State.PSObject.Properties['TenantID']
    if ($null -eq $TenantProp -or [string]$TenantProp.Value -ne $Tenant) { return $null }
    # Only a text id: the file is read before its shape check, so any other
    # value is not taken for one.
    $Prop = $State.PSObject.Properties['RunId']
    if ($null -eq $Prop -or $Prop.Value -isnot [string] -or [string]::IsNullOrEmpty($Prop.Value)) { return $null }
    return $Prop.Value
}

# Write $RunId into the resume state file for $Tenant at the start of a run
# (Write-StartOfRunId), keeping every other key the file holds
# (a version that keeps more lists keeps them too). With no file, or one that
# cannot be read or is for another tenant, it writes a state with nothing
# completed or failed. Atomic like Save-CompletedSubscriptionIds. Prints nothing:
# the caller reads the id back (Get-ResumeStateRunId) and says what a failed
# write means.
function Set-ResumeStateRunId
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [Parameter(Mandatory = $true)][string]$RunId,
        # The start time, settings and cost window of the run (New-ResumeRunInfo),
        # written over the ones the file holds.
        [System.Collections.IDictionary]$RunInfo,
        # A new run: the completed list and its reports start empty, so a later
        # run that continues this one carries no report of an earlier run. The
        # retry list is kept, with its counts.
        [switch]$NewRun
    )
    $State = $null
    try
    {
        $Read = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $TenantProp = if ($Read -is [System.Management.Automation.PSCustomObject]) { $Read.PSObject.Properties['TenantID'] }
        if ($null -ne $TenantProp -and [string]$TenantProp.Value -eq $Tenant) { $State = $Read }
    }
    catch
    {
        $State = $null
    }
    if ($null -eq $State) { $State = [pscustomobject]@{ TenantID = $Tenant; CompletedSubscriptionIds = @(); FailedAttempts = @() } }
    $State | Add-Member -NotePropertyName 'RunId' -NotePropertyValue $RunId -Force
    if ($NewRun)
    {
        $State | Add-Member -NotePropertyName 'CompletedSubscriptionIds' -NotePropertyValue @() -Force
        $State | Add-Member -NotePropertyName 'CompletedReports' -NotePropertyValue @() -Force
    }
    if ($null -ne $RunInfo)
    {
        foreach ($Key in @($RunInfo.Keys)) { $State | Add-Member -NotePropertyName $Key -NotePropertyValue $RunInfo[$Key] -Force }
    }
    $State | Add-Member -NotePropertyName 'LastUpdated' -NotePropertyValue ((Get-Date).ToString('o')) -Force
    try
    {
        $TmpPath = "$Path.tmp"
        Write-RdaTextFile -Path $TmpPath -Text ($State | ConvertTo-Json -Depth 6)
        [System.IO.File]::Move($TmpPath, $Path, $true)
    }
    catch
    {
        Remove-ResumeStateTempPath -Path "$Path.tmp"
    }
}

# Write the run's record ($Record: its run id, start time, settings and cost
# window) into the resume state file for $Tenant right before the run starts
# collecting (Set-ResumeStateRunId), with a new run id and nothing completed for
# a new run ($Record.NewRun), and read it back: a failed write does not stop the
# run, and the warning says what it means for a later run.
function Write-StartOfRunId
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [Parameter(Mandatory = $true)][object]$Record,
        [string[]]$Ids = @(),
        $FailedAttempts = @(),
        $Reports = @(),
        # Also the retry list and the list of subscriptions skipped as not readable,
        # for a run that kept them in memory until here (Start-RunCollection).
        [switch]$WithLists
    )
    $State = $null
    try
    {
        $Read = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($Read -is [System.Management.Automation.PSCustomObject] -and [string]$Read.TenantID -eq $Tenant) { $State = $Read }
    }
    catch { $State = $null }
    # A run that continues one whose file already holds this record writes
    # nothing here.
    if ($null -ne $State -and -not $Record.NewRun -and [string](Get-ResumeStateRunId -Path $Path -Tenant $Tenant) -eq [string]$Record.RunId)
    {
        $Same = $true
        foreach ($Key in @($Record.Info.Keys))
        {
            $Prop = $State.PSObject.Properties[$Key]
            if ($null -eq $Prop -or (ConvertTo-Json -InputObject $Prop.Value -Depth 4 -Compress) -ne (ConvertTo-Json -InputObject $Record.Info[$Key] -Depth 4 -Compress)) { $Same = $false; break }
        }
        if ($Same) { return }
    }
    if ($null -eq $State)
    {
        # No file of this tenant (a file moved aside, or a new run's first
        # write): one from this run's lists.
        $Latest = Get-LatestCompletedReports -Reports $Reports
        $State = [pscustomobject]@{
            TenantID                   = $Tenant
            CompletedSubscriptionIds   = @($Ids)
            CompletedReports           = @(foreach ($Id in @($Ids)) { if (-not [string]::IsNullOrWhiteSpace($Id) -and $Latest.ContainsKey($Id)) { $Latest[$Id] } })
            FailedAttempts             = @($FailedAttempts)
            NotReadableSubscriptionIds = @()
        }
    }
    elseif ($Record.NewRun)
    {
        # A new run: nothing completed, and it collects in the order of the listing.
        # The file keeps every other key it holds (a version that keeps more lists
        # keeps them).
        $State.PSObject.Properties.Remove('CollectLastSubscriptionIds')
        $State | Add-Member -NotePropertyName 'CompletedSubscriptionIds' -NotePropertyValue @() -Force
        $State | Add-Member -NotePropertyName 'CompletedReports' -NotePropertyValue @() -Force
    }
    if ($WithLists)
    {
        $State | Add-Member -NotePropertyName 'FailedAttempts' -NotePropertyValue @($FailedAttempts | Where-Object { $null -ne $_ }) -Force
        $Given = Get-ResumeStateRunList -Name 'RdaNotReadableForState'
        if ($null -ne $Given -and $Given.Path -eq $Path) { $State | Add-Member -NotePropertyName 'NotReadableSubscriptionIds' -NotePropertyValue @($Given.Ids | Where-Object { $_ }) -Force }
    }
    Add-ResumeRunRecordKeys -State $State -Record $Record -Ids @($State.CompletedSubscriptionIds)
    $State | Add-Member -NotePropertyName 'LastUpdated' -NotePropertyValue ((Get-Date).ToString('o')) -Force
    try
    {
        $TmpPath = "$Path.tmp"
        Write-RdaTextFile -Path $TmpPath -Text ($State | ConvertTo-Json -Depth 6)
        [System.IO.File]::Move($TmpPath, $Path, $true)
    }
    catch
    {
        # The warnings below say what it means for the next run.
        Write-Host ('WARNING: The write of the resume state file {0} at the start of this run failed: {1}' -f $Path, $_.Exception.Message) -ForegroundColor Yellow
        Remove-ResumeStateTempPath -Path "$Path.tmp"
        # As after a failed Save-CompletedSubscriptionIds: the wrapper reads this at the end of the run, and a
        # later save of the whole state that reaches the disk clears it.
        $script:ResumeStateSaveFailed = $true
    }
    $Back = Read-ResumeRunInfo -Path $Path -Tenant $Tenant
    $IdOk = [string]::IsNullOrEmpty([string]$Record.RunId) -or (Get-ResumeStateRunId -Path $Path -Tenant $Tenant) -eq [string]$Record.RunId
    # As dates: the file gives the time back as a date, the record holds text.
    $Want = ConvertFrom-ResumeRunStartTime -Value $Record.Info['RunStartedAt']
    $StartOk = $Back.Exists -and $(if ($null -eq $Want) { $null -eq $Back.StartedAt } else { $null -ne $Back.StartedAt -and $Back.StartedAt -eq $Want })
    if (-not ($IdOk -and $StartOk) -and -not $Record.NewRun)
    {
        Write-Host ("WARNING: Could not record this run's start time, settings and cost window in the resume state file {0}. A later write of it in this run records them; until one succeeds, the next run reads the file as it was." -f (Split-Path -Path $Path -Leaf)) -ForegroundColor Yellow
    }
    elseif (-not ($IdOk -and $StartOk))
    {
        Write-Host ("WARNING: The resume state file {0} could not be written at the start of this run, so it does not hold this run's id. Unless a later write of it in this run succeeds, a later run may not see what this run completed or failed: when an earlier run's resume state file is there, it continues that run and does not use this run's per-stream state files. Once the file can be written, start the next run with -Fresh." -f (Split-Path -Path $Path -Leaf)) -ForegroundColor Yellow
    }
}

# ---- Resume by default --------------------------------------------------------
# A run continues the unfinished run the resume state file holds (as -Resume
# does) and starts a new one (Resolve-RunStart chooses New) only when there is
# none, with -Fresh, or, with neither -Resume nor -ResumeFailedOnly, when the
# unfinished run started more than -ResumeMaxAgeDays days ago or its recorded
# start time cannot be read or is more than a day ahead. The file records the
# run's start time (RunStartedAt, UTC), its settings (RunSettings) and its cost window
# (ConsumptionWindowStart/End); every save of the file keeps them.

# The settings that change what a run collects or how it masks it, so one
# consolidated zip must not mix them: -Obfuscate masks the reports,
# -SkipMetrics and -SkipConsumption leave a phase out, -IncludeDisabled changes
# which subscriptions are in scope, -IncludeNetworkResources puts the network
# types no collector reads back into the pull. The others do not count: -DeviceLogin (how
# the run signs in), -ConcurrencyLimit and -ParallelStreams (how many at once),
# -Detailed (read only when the main summary is built at the end of the run,
# over every report in the zip), -MainSummary and -AllowPartialAccess (accepted
# and change nothing).
function Get-RunDataSettingNames
{
    return @('Obfuscate', 'SkipMetrics', 'SkipConsumption', 'IncludeDisabled', 'IncludeNetworkResources')
}

# Settings added after runs began to record them. A record written before one
# was added has no key for it, and it reads as off, which is what such a run
# collected: before -IncludeNetworkResources the pull already left those
# network rows out of every inventory section. So an unfinished older run
# continues as before; it does not stop on unreadable settings.
function Get-RunDataSettingDefaultOff
{
    return @('IncludeNetworkResources')
}

function Get-RunDataSettings
{
    param([bool]$Obfuscate, [bool]$SkipMetrics, [bool]$SkipConsumption, [bool]$IncludeDisabled, [bool]$IncludeNetworkResources)
    return [ordered]@{ Obfuscate = $Obfuscate; SkipMetrics = $SkipMetrics; SkipConsumption = $SkipConsumption; IncludeDisabled = $IncludeDisabled; IncludeNetworkResources = $IncludeNetworkResources }
}

# The settings as the start line and the stop name them: the switches that are
# on ('-Obfuscate -SkipMetrics'), or 'none of these switches' when none is.
function Format-RunDataSettings
{
    param([System.Collections.IDictionary]$Settings)
    $On = @(foreach ($Name in @(Get-RunDataSettingNames)) { if ($null -ne $Settings -and $Settings[$Name]) { '-' + $Name } })
    if ($On.Count -eq 0) { return 'none of -Obfuscate, -SkipMetrics, -SkipConsumption, -IncludeDisabled, -IncludeNetworkResources' }
    return ($On -join ' ')
}

# The switches the wrapper's printed commands carry: the run settings
# (Get-RunDataSettings), then DeviceLogin, then the subscription of a
# -SubscriptionID run (as SubscriptionID, a text; left out when empty), the
# collectors of a -Service run (as Service, a list) and the dictionary of a
# seeded run (as ObfuscationDictionary, a path), so a printed command goes on
# with the same run. A new dictionary, so the run settings themselves are left
# as they are.
function Get-RetryCommandSettings
{
    param([System.Collections.IDictionary]$Settings, [bool]$DeviceLogin, [string]$SubscriptionID, [string[]]$Service = @(), [string]$ObfuscationDictionary)
    $All = [ordered]@{}
    if ($null -ne $Settings) { foreach ($Name in @($Settings.Keys)) { $All[$Name] = $Settings[$Name] } }
    $All['DeviceLogin'] = $DeviceLogin
    if (-not [string]::IsNullOrWhiteSpace($SubscriptionID)) { $All['SubscriptionID'] = $SubscriptionID.Trim() }
    $Names = [string[]]@(@($Service) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($Names.Count -gt 0) { $All['Service'] = $Names }
    if (-not [string]::IsNullOrWhiteSpace($ObfuscationDictionary)) { $All['ObfuscationDictionary'] = $ObfuscationDictionary }
    return $All
}

# A printed Run-AllSubscriptions.ps1 command: the tenant, $Mode ('-Fresh',
# '-Resume', '-Resume -RetryLimitReached' (Get-RetryLimitReachedCommand), or ''
# for a run that continues by default) and the switches of
# $Settings that are on (Format-RunDataSwitches), so a continuing run does not
# stop on a changed setting and a new run collects with the same ones. A
# SubscriptionID in $Settings (Get-RetryCommandSettings) follows the tenant as
# -SubscriptionID <id>, so the command goes on with that one subscription's run,
# then the Service and ObfuscationDictionary of a -Service or seeded run.
function Get-WrapperRunCommand
{
    param([string]$TenantID, [string]$Mode = '', [System.Collections.IDictionary]$Settings)
    $ModeArg = if ([string]::IsNullOrEmpty($Mode)) { '' } else { ' ' + $Mode }
    $SubArg = ''
    if ($null -ne $Settings -and $Settings.Contains('SubscriptionID') -and -not [string]::IsNullOrWhiteSpace([string]$Settings['SubscriptionID'])) { $SubArg = ' -SubscriptionID {0}' -f ([string]$Settings['SubscriptionID']).Trim() }
    # -Service and -ObfuscationDictionary follow, quoted (Format-CommandValue).
    if ($null -ne $Settings -and $Settings.Contains('Service') -and @($Settings['Service']).Count -gt 0) { $SubArg += ' -Service ' + (@(@($Settings['Service']) | ForEach-Object { Format-CommandValue ([string]$_) }) -join ',') }
    if ($null -ne $Settings -and $Settings.Contains('ObfuscationDictionary') -and -not [string]::IsNullOrWhiteSpace([string]$Settings['ObfuscationDictionary'])) { $SubArg += ' -ObfuscationDictionary ' + (Format-CommandValue ([string]$Settings['ObfuscationDictionary'])) }
    $LimitArg = if ($null -ne $Settings -and $Settings.Contains('TimeLimitMinutes')) { ' -TimeLimitMinutes {0}' -f [string]$Settings['TimeLimitMinutes'] } else { '' }
    return ('./Run-AllSubscriptions.ps1 -TenantID {0}{1}{2}{3}{4}' -f $TenantID, $SubArg, $ModeArg, (Format-RunDataSwitches -Settings $Settings), $LimitArg)
}

# A UTC time as the start lines show it: '29 Oct 2026 14:02 UTC'.
function Format-RunStartTime
{
    param([Parameter(Mandatory = $true)][datetime]$Time)
    return ($Time.ToString('d MMM yyyy HH:mm', [cultureinfo]::InvariantCulture) + ' UTC')
}

# The run start time a resume state file records, as a UTC time, or $null when
# the value is not a date. ConvertFrom-Json turns an ISO 8601 text into a
# [datetime] (Kind Utc for a 'Z' time, Local for one with an offset); any other
# text must parse as a date, read as UTC when it carries no offset.
function ConvertFrom-ResumeRunStartTime
{
    param([object]$Value)
    if ($Value -is [datetime])
    {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value)) { return $null }
    $When = [datetime]::MinValue
    $Styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    if (-not [datetime]::TryParse($Value, [cultureinfo]::InvariantCulture, $Styles, [ref]$When)) { return $null }
    return $When
}

# The start time, settings and cost window to record for a run.
function New-ResumeRunInfo
{
    param(
        [Parameter(Mandatory = $true)][datetime]$StartedAt,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Settings,
        [Parameter(Mandatory = $true)]$Window
    )
    $WindowArgs = ConvertTo-ConsumptionWindowArgument -Window $Window
    return [ordered]@{
        RunStartedAt           = $StartedAt.ToUniversalTime().ToString('o', [cultureinfo]::InvariantCulture)
        RunSettings            = [pscustomobject]$Settings
        ConsumptionWindowStart = $WindowArgs.ConsumptionWindowStart
        ConsumptionWindowEnd   = $WindowArgs.ConsumptionWindowEnd
    }
}

# The names of the keys of a run's record: the four New-ResumeRunInfo writes,
# and MetricsOffSince, which New-ResumeRunRecord adds for a run that continues
# an unfinished run and turns its metrics off (Get-RunMetricsOff).
function Get-ResumeRunInfoKeys
{
    return @('RunStartedAt', 'RunSettings', 'ConsumptionWindowStart', 'ConsumptionWindowEnd', 'MetricsOffSince')
}

# When a run turned the metrics of the run it continued off (-SkipMetrics), from
# the MetricsOffSince key of the run's record ($Values, as Read-ResumeRunInfo
# keeps them, or the Info of New-ResumeRunRecord), or $null when the record has
# none: the run collected with the settings it started with. Returns { At; Text }:
# At the UTC time, or $null when the value is not a date (still metrics off, so a
# later run cannot turn them on again); Text as the lines show it.
function Get-RunMetricsOff
{
    param($Values)
    if ($Values -isnot [System.Collections.IDictionary] -or -not $Values.Contains('MetricsOffSince')) { return $null }
    $Value = $Values['MetricsOffSince']
    if ($null -eq $Value -or ($Value -is [string] -and [string]::IsNullOrWhiteSpace($Value))) { return $null }
    $When = ConvertFrom-ResumeRunStartTime -Value $Value
    return [pscustomobject]@{ At = $When; Text = $(if ($null -ne $When) { Format-RunStartTime -Time $When } else { 'a time that cannot be read' }) }
}

# The run start time, settings and cost window keys the resume state file for
# $Tenant holds, as stored, so a save that rewrites the file keeps them. Empty
# when there is no file, it cannot be read or is for another tenant.
function Get-ResumeStateRunInfoValues
{
    param([string]$Path, [string]$Tenant)
    $Values = [ordered]@{}
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $Values }
    try { $State = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { return $Values }
    if ($State -isnot [System.Management.Automation.PSCustomObject] -or [string]$State.TenantID -ne $Tenant) { return $Values }
    foreach ($Key in @(Get-ResumeRunInfoKeys))
    {
        $Prop = $State.PSObject.Properties[$Key]
        if ($null -ne $Prop) { $Values[$Key] = $Prop.Value }
    }
    return $Values
}

# What the resume state file for $Tenant says about the run it holds. Exists:
# the file is there, is a JSON object and is for this tenant (the test
# Get-ResumeStateRunId makes); that run is unfinished, since a clean run
# removes the file. Legacy: it records neither a start time nor settings (it
# was written before runs recorded them). StartedAt (UTC) or StartedAtProblem;
# Settings (by Get-RunDataSettingNames) or SettingsProblem; Window (as
# Get-ConsumptionWindow returns it) or WindowProblem. Values: the keys of
# Get-ResumeRunInfoKeys the file holds, as stored. Present: a file is at the
# path, whether or not it can be read.
# StreamOnly is set by the caller when there is no such file but per-stream
# state files of an interrupted parallel run are there.
# Reads nothing else from the file.
function Read-ResumeRunInfo
{
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Tenant)
    $Info = [pscustomobject]@{ Present = (Test-Path -LiteralPath $Path -PathType Leaf); Exists = $false; StreamOnly = $false; ShapeProblem = $null; Legacy = $false; StartedAt = $null; StartedAtProblem = $null; Settings = $null; SettingsProblem = $null; Window = $null; WindowProblem = $null; Values = [ordered]@{} }
    try { $State = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { return $Info }
    if ($State -isnot [System.Management.Automation.PSCustomObject]) { return $Info }
    $TenantProp = $State.PSObject.Properties['TenantID']
    if ($null -eq $TenantProp -or [string]$TenantProp.Value -ne $Tenant) { return $Info }
    $Info.Exists = $true
    # A file that is not the right shape is moved aside later in the run
    # (Move-WrongShapeResumeStateFile); the run continues as -Resume does then.
    $Info.ShapeProblem = Get-ResumeStateShapeProblem -Record $State -Kind Main
    Set-ResumeRunInfoFields -Info $Info -State $State
    return $Info
}

# Fill $Info (the object Read-ResumeRunInfo returns) from the run record keys a
# parsed state object ($State: the resume state file, or a per-stream state
# file) holds: Values, Legacy, StartedAt or StartedAtProblem, Settings or
# SettingsProblem, Window or WindowProblem. Reads nothing else.
function Set-ResumeRunInfoFields
{
    param([Parameter(Mandatory = $true)][object]$Info, [Parameter(Mandatory = $true)][object]$State)
    foreach ($Key in @(Get-ResumeRunInfoKeys))
    {
        $Prop = $State.PSObject.Properties[$Key]
        if ($null -ne $Prop) { $Info.Values[$Key] = $Prop.Value }
    }

    $StartProp = $State.PSObject.Properties['RunStartedAt']
    $SettingsProp = $State.PSObject.Properties['RunSettings']
    $Info.Legacy = ($null -eq $StartProp -and $null -eq $SettingsProp)

    if ($null -eq $StartProp) { $Info.StartedAtProblem = 'it is not recorded' }
    else
    {
        $Info.StartedAt = ConvertFrom-ResumeRunStartTime -Value $StartProp.Value
        if ($null -eq $Info.StartedAt) { $Info.StartedAtProblem = 'it is not a date' }
    }

    if ($null -eq $SettingsProp) { $Info.SettingsProblem = 'they are not recorded' }
    elseif ($SettingsProp.Value -isnot [System.Management.Automation.PSCustomObject]) { $Info.SettingsProblem = 'they are not a JSON object' }
    else
    {
        $Settings = [ordered]@{}
        foreach ($Name in @(Get-RunDataSettingNames))
        {
            $Prop = $SettingsProp.Value.PSObject.Properties[$Name]
            if ($null -eq $Prop -and @(Get-RunDataSettingDefaultOff) -contains $Name) { $Settings[$Name] = $false; continue }
            if ($null -eq $Prop) { $Info.SettingsProblem = ('{0} is not recorded' -f $Name); break }
            if ($Prop.Value -isnot [bool]) { $Info.SettingsProblem = ('{0} is not true or false' -f $Name); break }
            $Settings[$Name] = $Prop.Value
        }
        if ($null -eq $Info.SettingsProblem) { $Info.Settings = $Settings }
    }

    $StartText = $State.PSObject.Properties['ConsumptionWindowStart']
    $EndText = $State.PSObject.Properties['ConsumptionWindowEnd']
    if ($null -eq $StartText -or $null -eq $EndText) { $Info.WindowProblem = 'it is not recorded' }
    else
    {
        # Only text: the window is written as two 'yyyy-MM-dd' strings.
        $Window = $null
        if ($StartText.Value -is [string] -and $EndText.Value -is [string]) { $Window = ConvertFrom-ConsumptionWindowArgument -Start $StartText.Value -End $EndText.Value }
        if ($null -eq $Window) { $Info.WindowProblem = 'it is not two yyyy-MM-dd dates, the start not after the end' }
        else { $Info.Window = $Window }
    }
}

# How two run records (as Read-ResumeRunInfo returns them) differ: one
# { What; Main; Other } for the start time, each setting and the cost window
# whose values are not the same (a value that cannot be read counts as its own
# value). Start times are compared as UTC times.
function Get-ResumeRunRecordDifferences
{
    param([Parameter(Mandatory = $true)][object]$Main, [Parameter(Mandatory = $true)][object]$Other)
    $Found = [System.Collections.Generic.List[object]]::new()
    $When = { param($Info) if ($null -ne $Info.StartedAt) { $Info.StartedAt.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss.fffffff', [cultureinfo]::InvariantCulture) + ' UTC' } else { 'a start time that cannot be read' } }
    $A = & $When $Main; $B = & $When $Other
    if ($A -ne $B) { $Found.Add([pscustomobject]@{ What = 'the start time'; Main = $A; Other = $B }) }
    foreach ($Name in @(Get-RunDataSettingNames))
    {
        $Value = { param($Info) if ($null -eq $Info.Settings) { 'not readable' } elseif ($Info.Settings[$Name]) { 'on' } else { 'off' } }
        $A = & $Value $Main; $B = & $Value $Other
        if ($A -ne $B) { $Found.Add([pscustomobject]@{ What = ('-' + $Name); Main = $A; Other = $B }) }
    }
    $Window = { param($Info) if ($null -ne $Info.Window) { Format-ConsumptionWindow -Window $Info.Window } else { 'a cost window that cannot be read' } }
    $A = & $Window $Main; $B = & $Window $Other
    if ($A -ne $B) { $Found.Add([pscustomobject]@{ What = 'the cost window'; Main = $A; Other = $B }) }
    return $Found.ToArray()
}

# The per-stream state files of the run the resume state file holds (its run
# id, Test-StreamStateRunId), readable and of the right shape, whose run record
# is not the one the resume state file records ($Main, from Read-ResumeRunInfo):
# { File; Differences } (Get-ResumeRunRecordDifferences). Files without a record
# (written before runs recorded one) are not compared.
function Get-StreamRecordMismatches
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [string]$RunId = '',
        [Parameter(Mandatory = $true)][object]$Main
    )
    $Found = [System.Collections.Generic.List[object]]::new()
    foreach ($File in @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant | Sort-Object Name))
    {
        $Obj = Read-StreamResumeStateFile -Path $File.FullName
        if ($null -eq $Obj -or $null -ne (Get-ResumeStateShapeProblem -Record $Obj -Kind Stream)) { continue }
        if (-not (Test-StreamStateRunId -State $Obj -RunId $RunId)) { continue }
        if ($null -eq $Obj.PSObject.Properties['RunStartedAt'] -and $null -eq $Obj.PSObject.Properties['RunSettings']) { continue }
        $Info = [pscustomobject]@{ Present = $true; Exists = $true; StreamOnly = $false; ShapeProblem = $null; Legacy = $false; StartedAt = $null; StartedAtProblem = $null; Settings = $null; SettingsProblem = $null; Window = $null; WindowProblem = $null; Values = [ordered]@{} }
        Set-ResumeRunInfoFields -Info $Info -State $Obj
        $Differences = @(Get-ResumeRunRecordDifferences -Main $Main -Other $Info)
        if ($Differences.Count -gt 0) { $Found.Add([pscustomobject]@{ File = $File.Name; Differences = $Differences }) }
    }
    return $Found.ToArray()
}

# The run record the per-stream state files of this tenant hold, for a run
# that has no resume state file it can use: none (-MainExists $false), or one
# that is not the right shape and is moved aside (-MainExists $true, -RunId its
# run id, '' when it has none). Only readable files of the right shape count.
# With a resume state file, the files of its run id; without one, the files
# that carry a record, of the run id whose record started last. Returns
# { HasRecord; RunId; Files; Conflict; Info }: Info as Read-ResumeRunInfo
# returns it (Exists set) when the files of that run that carry a record all
# carry the same one; Conflict lists those files when they do not. Files from
# before and after a run that continued it turned the metrics off carry the same
# record but for MetricsOffSince: Info then has it, as the run has been without
# metrics since. A file without a record (written by a version that did not
# record one) gives none.
function Read-StreamRunInfo
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [bool]$MainExists,
        [string]$RunId = ''
    )
    $Result = [pscustomobject]@{ HasRecord = $false; RunId = ''; Files = @(); Conflict = @(); Info = $null }
    $Read = @()
    foreach ($File in @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant | Sort-Object Name))
    {
        $Obj = Read-StreamResumeStateFile -Path $File.FullName
        if ($null -eq $Obj -or $null -ne (Get-ResumeStateShapeProblem -Record $Obj -Kind Stream)) { continue }
        $IdProp = $Obj.PSObject.Properties['RunId']
        $HasRecord = $null -ne $Obj.PSObject.Properties['RunStartedAt'] -or $null -ne $Obj.PSObject.Properties['RunSettings']
        $Read += [pscustomobject]@{ Name = $File.Name; RunId = $(if ($null -eq $IdProp) { '' } else { [string]$IdProp.Value }); Obj = $Obj; HasRecord = $HasRecord }
    }
    if ($MainExists) { $Run = @($Read | Where-Object { $_.RunId -eq [string]$RunId }) }
    else
    {
        $WithRecord = @($Read | Where-Object { $_.HasRecord })
        if ($WithRecord.Count -eq 0) { return $Result }
        # The run whose record started last; one whose start time cannot be read counts as the oldest.
        $Latest = @($WithRecord | Sort-Object -Property @{ Expression = { $When = ConvertFrom-ResumeRunStartTime -Value $_.Obj.PSObject.Properties['RunStartedAt'].Value; if ($null -eq $When) { [datetime]::MinValue } else { $When } } } -Descending)[0]
        $Run = @($Read | Where-Object { $_.RunId -eq $Latest.RunId })
    }
    $Recorded = @($Run | Where-Object { $_.HasRecord })
    if ($Recorded.Count -eq 0) { return $Result }
    $Result.RunId = [string]$Recorded[0].RunId
    $Result.Files = @($Run | ForEach-Object { $_.Name })
    $MetricsOff = @($Recorded | Where-Object { $null -ne $_.Obj.PSObject.Properties['MetricsOffSince'] })
    $OffTexts = @($MetricsOff | ForEach-Object { ConvertTo-Json -InputObject $_.Obj.MetricsOffSince -Compress } | Sort-Object -Unique)
    $Texts = @($Recorded | ForEach-Object {
            $One = [ordered]@{}
            foreach ($Key in @(Get-ResumeRunInfoKeys | Where-Object { $_ -ne 'MetricsOffSince' })) { $P = $_.Obj.PSObject.Properties[$Key]; $One[$Key] = $(if ($null -eq $P) { $null } else { $P.Value }) }
            ConvertTo-Json -InputObject $One -Depth 4 -Compress
        } | Sort-Object -Unique)
    if ($Texts.Count -gt 1 -or $OffTexts.Count -gt 1)
    {
        # Info holds only the latest start time these files record, so the run
        # can judge its age before it stops for the conflict (Resolve-RunStart).
        $Result.Conflict = @($Recorded | ForEach-Object { $_.Name })
        $Starts = @($Recorded | ForEach-Object { ConvertFrom-ResumeRunStartTime -Value $(if ($null -ne $_.Obj.PSObject.Properties['RunStartedAt']) { $_.Obj.PSObject.Properties['RunStartedAt'].Value }) } | Where-Object { $null -ne $_ } | Sort-Object -Descending)
        $Result.Info = [pscustomobject]@{ Present = $true; Exists = $true; StreamOnly = $false; ShapeProblem = $null; Legacy = $false; StartedAt = $(if ($Starts.Count -gt 0) { $Starts[0] } else { $null }); StartedAtProblem = $(if ($Starts.Count -gt 0) { $null } else { 'none of the per-stream state files records one that can be read' }); Settings = $null; SettingsProblem = 'the per-stream state files record different ones'; Window = $null; WindowProblem = 'the per-stream state files record different ones'; Values = [ordered]@{} }
        return $Result
    }
    $Info = [pscustomobject]@{ Present = $true; Exists = $true; StreamOnly = $false; ShapeProblem = $null; Legacy = $false; StartedAt = $null; StartedAtProblem = $null; Settings = $null; SettingsProblem = $null; Window = $null; WindowProblem = $null; Values = [ordered]@{} }
    Set-ResumeRunInfoFields -Info $Info -State @($MetricsOff + $Recorded)[0].Obj
    $Result.Info = $Info
    $Result.HasRecord = $true
    return $Result
}

# This run's record: { RunId; Info; NewRun }. Every write of the resume state
# carries it: the run id (none for a run that continues a file without one, so
# its per-stream files keep matching), and Info, the start time, settings and
# cost window (New-ResumeRunInfo keys). NewRun: a new run, whose writes start
# with nothing completed. Built once, where the run decides how it starts
# ($Start, from Resolve-RunStart), and kept in the script's $RunRecord:
#   a new run: a new id, this run's start time, settings and window;
#   a run that continues a file that records them: its id and record as
#     stored, with $Window as its cost window (the recorded one when it can be
#     used, which the caller passes), and MetricsOffSince when this run turns
#     the metrics off;
#   a run that continues a file from an earlier version, only per-stream files
#     or a file that is not the right shape (moved aside): the stored id, if
#     any, with this run's start time, settings and window.
function New-ResumeRunRecord
{
    param(
        [Parameter(Mandatory = $true)][object]$Start,
        [Parameter(Mandatory = $true)][object]$StoredRun,
        [string]$StoredRunId,
        [Parameter(Mandatory = $true)][datetime]$StartedAt,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Settings,
        [Parameter(Mandatory = $true)]$Window
    )
    $Own = New-ResumeRunInfo -StartedAt $StartedAt -Settings $Settings -Window $Window
    if ($Start.Mode -ne 'Continue') { return [pscustomobject]@{ RunId = [guid]::NewGuid().ToString(); Info = $Own; NewRun = $true } }
    if ($Start.Reason -in 'legacy', 'stream-only', 'wrong-shape') { return [pscustomobject]@{ RunId = [string]$StoredRunId; Info = $Own; NewRun = $false } }
    $Info = [ordered]@{}
    foreach ($Key in @($StoredRun.Values.Keys)) { $Info[$Key] = $StoredRun.Values[$Key] }
    $Info['ConsumptionWindowStart'] = $Own['ConsumptionWindowStart']
    $Info['ConsumptionWindowEnd'] = $Own['ConsumptionWindowEnd']
    # A run that turns the metrics off (Resolve-RunStart: MetricsOff) records
    # when, and the settings stay as the run started: every later run then reads
    # the unfinished run's -SkipMetrics as on (Resolve-RunStart), and the end of
    # the run lists the subscriptions without metrics.
    if ($null -ne $Start.PSObject.Properties['MetricsOff'] -and $Start.MetricsOff -and $null -eq (Get-RunMetricsOff -Values $Info)) { $Info['MetricsOffSince'] = $StartedAt.ToUniversalTime().ToString('o', [cultureinfo]::InvariantCulture) }
    return [pscustomobject]@{ RunId = [string]$StoredRunId; Info = $Info; NewRun = $false }
}

# The script's $RunRecord (New-ResumeRunRecord), or $null when there is none
# (the helpers used on their own).
function Get-ResumeStateRunRecord
{
    $Record = Get-ResumeStateRunList -Name 'RunRecord'
    if ($null -eq $Record -or $null -eq $Record.PSObject.Properties['Info'] -or $Record.Info -isnot [System.Collections.IDictionary]) { return $null }
    return $Record
}

# Put the run record ($Record) on a resume state object ($State) that is about
# to be written: the run id (when it has one) and the Info keys. For a new run,
# report records are kept only for the completed ids given ($Ids), as
# Save-CompletedSubscriptionIds keeps them. Does nothing without a record.
function Add-ResumeRunRecordKeys
{
    param([Parameter(Mandatory = $true)][object]$State, [object]$Record, [string[]]$Ids = @())
    if ($null -eq $Record) { return }
    if (-not [string]::IsNullOrEmpty([string]$Record.RunId)) { $State | Add-Member -NotePropertyName 'RunId' -NotePropertyValue ([string]$Record.RunId) -Force }
    foreach ($Key in @($Record.Info.Keys)) { $State | Add-Member -NotePropertyName $Key -NotePropertyValue $Record.Info[$Key] -Force }
    if ($Record.NewRun -and $null -ne $State.PSObject.Properties['CompletedReports'])
    {
        $Keep = @($Ids | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $State | Add-Member -NotePropertyName 'CompletedReports' -NotePropertyValue @(@($State.CompletedReports) | Where-Object { $null -ne $_ -and $Keep -contains [string]$_.Id }) -Force
    }
}


# The completed list and the retry list a run would work from after it read
# the resume state file and folded in the per-stream state files of the
# unfinished run, as Run-AllSubscriptions.ps1 does at its start, read only:
# nothing is moved aside, written or removed. $View is Get-RunStartView's
# answer. A new run starts with nothing completed and keeps the retry list.
# Per-stream files are folded only for a run that continues (-Resume, or the
# default continue) or -ResumeFailedOnly, and only those of the same run id (the
# readable files of another run are named in OtherRun, as a run moves them
# aside); one that cannot be read is left out, as the run moves it aside and leaves
# it out (named in Skipped); one that is not the right shape too (named in
# WrongShape, which a -ResumeFailedOnly run stops on). A main file that is not
# the right shape gives empty main lists, as the run moves it aside (named in
# WrongShape). The caller passes a folder where the state files an earlier
# version named with the tenant id already have their current names.
# Returns { Completed (ids); Failed (retry-list entries); Skipped, WrongShape
# and OtherRun (file names; OtherRun: the readable files of another run, which a
# run that continues moves aside and takes nothing from) }.
function Get-PreflightRunLists
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$ResumeStateFile,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)]$View,
        [bool]$Resume,
        [bool]$ResumeFailedOnly
    )
    $Stored = $View.StoredRun
    $Mode = [string]$View.RunStart.Mode
    $Completed = @()
    $Failed = @()
    $Skipped = @()
    $WrongShape = @()
    $OtherRun = @()
    $MainUsable = $null -eq $Stored.PSObject.Properties['ShapeProblem'] -or $null -eq $Stored.ShapeProblem
    if ($Stored.PSObject.Properties['MainShapeProblem'] -and $Stored.MainShapeProblem) { $MainUsable = $false }
    if (-not $MainUsable -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf)) { $WrongShape += (Split-Path -Path $ResumeStateFile -Leaf) }
    if ($MainUsable)
    {
        $Completed = @(Get-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $Key | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $Failed = @(Get-FailedAttempts -Path $ResumeStateFile -Tenant $Key | Where-Object { $null -ne $_ })
    }
    $Continues = $Mode -eq 'Continue'
    if (-not $Continues) { $Completed = @() }
    $RunId = [string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $Key)
    if ($Stored.PSObject.Properties['RecordSource'] -and $Stored.RecordSource -eq 'stream' -and $Continues) { $RunId = [string]$Stored.RunId }
    # The run folds them whenever it continues (-Resume, the default continue,
    # or -ResumeFailedOnly, which always continues).
    if ($Continues)
    {
        $StreamCompleted = @()
        $StreamFailed = @()
        foreach ($File in @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $Key))
        {
            $Obj = Read-StreamResumeStateFile -Path $File.FullName
            if ($null -eq $Obj) { $Skipped += $File.Name; continue }
            if ($null -ne (Get-ResumeStateShapeProblem -Record $Obj -Kind Stream)) { $WrongShape += $File.Name; continue }
            if (-not (Test-StreamStateRunId -State $Obj -RunId $RunId)) { $OtherRun += $File.Name; continue }
            if ($null -ne $Obj.PSObject.Properties['Completed']) { $StreamCompleted += @($Obj.Completed | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
            if ($null -ne $Obj.PSObject.Properties['FailedAttempts']) { $StreamFailed += @($Obj.FailedAttempts | Where-Object { $_ }) }
        }
        if ($StreamCompleted.Count -gt 0) { $Completed = @($Completed + $StreamCompleted | Sort-Object -Unique) }
        # Folded as the run's start-up fold does: the higher count wins.
        $Failed = @(Merge-RecoveredFailedAttempts -ExistingFailedAttempts $Failed -RecoveredFailedAttempts $StreamFailed -CompletedIds $Completed | Where-Object { $null -ne $_ })
    }
    return [pscustomobject]@{ Completed = @($Completed); Failed = @($Failed); Skipped = @($Skipped); WrongShape = @($WrongShape); OtherRun = @($OtherRun) }
}

# How a run starts from the unfinished run (read only): the resume state file
# ($ResumeStateFile, for the state key $Key), and, when it is missing or not
# the right shape, the run record the per-stream state files hold, then
# Resolve-RunStart. Returns { StoredRun; RunStart }. Run-AllSubscriptions.ps1
# calls it once before it signs in; -PreflightOnly calls it the same way, so a
# preflight sees the start a run would make. It reads files only.
function Get-RunStartView
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$ResumeStateFile,
        [Parameter(Mandatory = $true)][string]$Key,
        [bool]$Resume,
        [bool]$ResumeFailedOnly,
        [bool]$Fresh,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Settings,
        [int]$MaxAgeDays = 7,
        [switch]$OneSubscription
    )
    $StoredRun = Read-ResumeRunInfo -Path $ResumeStateFile -Tenant $Key
    $StoredRun | Add-Member -NotePropertyName 'RecordSource' -NotePropertyValue 'main'
    # With no resume state file, or one that is not the right shape (moved aside
    # below), the run record the per-stream state files of the unfinished run hold
    # is checked as the resume state file's would be: age, then settings
    # (Read-StreamRunInfo). Files that carry different records stop the run.
    # Files without a record keep the rule below.
    $StreamRun = $null
    if (-not $Fresh -and (-not $StoredRun.Exists -or $null -ne $StoredRun.ShapeProblem))
    {
        $StreamRun = Read-StreamRunInfo -InventoryRoot $InventoryRoot -Tenant $Key -MainExists ([bool]$StoredRun.Exists) -RunId ([string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $Key))
    }
    if ($null -ne $StreamRun -and ($StreamRun.HasRecord -or @($StreamRun.Conflict).Count -gt 0))
    {
        $MainShape = $null -ne $StoredRun.ShapeProblem
        $StoredRun = if ($null -ne $StreamRun.Info) { $StreamRun.Info } else { [pscustomobject]@{ Present = $true; Exists = $true; StreamOnly = $false; ShapeProblem = $null; Legacy = $false; StartedAt = $null; StartedAtProblem = $null; Settings = $null; SettingsProblem = $null; Window = $null; WindowProblem = $null; Values = [ordered]@{} } }
        $StoredRun | Add-Member -NotePropertyName 'RecordSource' -NotePropertyValue 'stream' -Force
        $StoredRun | Add-Member -NotePropertyName 'RunId' -NotePropertyValue ([string]$StreamRun.RunId) -Force
        $StoredRun | Add-Member -NotePropertyName 'StreamFiles' -NotePropertyValue @($StreamRun.Files) -Force
        $StoredRun | Add-Member -NotePropertyName 'RecordConflict' -NotePropertyValue @($StreamRun.Conflict) -Force
        $StoredRun | Add-Member -NotePropertyName 'MainShapeProblem' -NotePropertyValue $MainShape -Force
    }
    # A resume state file from an earlier version records no run, but the
    # per-stream state files of its run (its run id) can hold the record of a
    # run that continued it and could not write the file: that record is the
    # run's, so it is checked and written back as the file's own, and the
    # per-stream files keep matching it (Get-StreamRecordMismatches below).
    # Files of that run that carry different records leave the file as it is.
    if (-not $Fresh -and $StoredRun.RecordSource -eq 'main' -and $StoredRun.Exists -and $null -eq $StoredRun.ShapeProblem -and $StoredRun.Legacy)
    {
        $LegacyStreams = Read-StreamRunInfo -InventoryRoot $InventoryRoot -Tenant $Key -MainExists $true -RunId ([string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $Key))
        if ($LegacyStreams.HasRecord)
        {
            foreach ($Name in 'Legacy', 'StartedAt', 'StartedAtProblem', 'Settings', 'SettingsProblem', 'Window', 'WindowProblem', 'Values') { $StoredRun.$Name = $LegacyStreams.Info.$Name }
        }
    }
    # With a usable resume state file that records the run, the per-stream state
    # files of the same run that carry a record must record the same one; they are
    # compared before anything of them is folded in (Get-StreamRecordMismatches).
    if (-not $Fresh -and $StoredRun.RecordSource -eq 'main' -and $StoredRun.Exists -and $null -eq $StoredRun.ShapeProblem -and -not $StoredRun.Legacy)
    {
        $StoredRun | Add-Member -NotePropertyName 'StreamMismatch' -NotePropertyValue @(Get-StreamRecordMismatches -InventoryRoot $InventoryRoot -Tenant $Key -RunId ([string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $Key)) -Main $StoredRun) -Force
    }
    $StreamFileMode = if ($Resume) { 'Any' } elseif ($ResumeFailedOnly) { 'Parsed' } else { 'Records' }
    if (-not $StoredRun.Exists -and -not $Fresh -and (Test-ResumableStreamStateFiles -InventoryRoot $InventoryRoot -Tenant $Key -Mode $StreamFileMode))
    {
        $StoredRun.StreamOnly = $true
        $StoredRun.Legacy = $true
    }
    $RunStart = Resolve-RunStart -Info $StoredRun -Resume $Resume -ResumeFailedOnly $ResumeFailedOnly -Fresh $Fresh -Settings $Settings -MaxAgeDays $MaxAgeDays -OneSubscription:$OneSubscription
    return [pscustomobject]@{ StoredRun = $StoredRun; RunStart = $RunStart }
}

# Decide how a run starts, from what the resume state file holds (-Info, from
# Read-ResumeRunInfo), the switches given and this run's settings (-Settings,
# from Get-RunDataSettings). Prints nothing; returns { Mode; Reason; ExitCode;
# Lines; Differences; MetricsOff }. Mode is Continue (continue the unfinished run, as
# -Resume does), New (start a new run) or Stop (end with ExitCode before it
# signs in, collects anything or writes the resume state; the transcript and
# the run lock are written before, as by every run). Lines are { Text; Colour }
# to print now.
# The rules, in order:
#   -Fresh with -Resume or -ResumeFailedOnly: Stop.
#   No resume state file but per-stream state files (StreamOnly), without
#     -Fresh: Continue, as -Resume does.
#   No unfinished run: New; with -ResumeFailedOnly, Stop (there is no retry list).
#   -Fresh: New.
#   A file that is not the right shape: Continue (it is moved aside later, as
#     for -Resume).
#   A file from before runs recorded their start time and settings: Continue
#     (neither can be checked; the start line says so).
#   The age, before the settings: the run started more than -MaxAgeDays ago,
#     its start time cannot be read, or it is more than a day in the future.
#     Without -Resume or -ResumeFailedOnly: New. With one: the settings, and a
#     warning naming its start date once they match.
#   The settings cannot be read, or differ from this run's: Stop. The one
#     change a continuing run may make is to turn the metrics off
#     (-SkipMetrics): Continue with MetricsOff set, and New-ResumeRunRecord
#     records when (MetricsOffSince). From then on the unfinished run's
#     -SkipMetrics reads as on, so a later run that turns the metrics on again
#     stops here as for any other change.
#   Otherwise: Continue.
function Resolve-RunStart
{
    param(
        [Parameter(Mandatory = $true)][object]$Info,
        [bool]$Resume,
        [bool]$ResumeFailedOnly,
        [bool]$Fresh,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Settings,
        [int]$MaxAgeDays = 7,
        [datetime]$Now = [datetime]::UtcNow,
        # A -SubscriptionID run: its lines speak of that one subscription.
        [switch]$OneSubscription
    )
    $Lines = [System.Collections.Generic.List[object]]::new()
    $Differences = [System.Collections.Generic.List[object]]::new()
    $Explicit = $Resume -or $ResumeFailedOnly
    $Switch = if ($ResumeFailedOnly) { '-ResumeFailedOnly' } else { '-Resume' }
    # Set where this run continues and turns the metrics off (the settings below).
    $MetricsOff = $false
    $Decide = {
        param([string]$Mode, [string]$Reason, [int]$Code = 0)
        [pscustomobject]@{ Mode = $Mode; Reason = $Reason; ExitCode = $Code; Lines = $Lines.ToArray(); Differences = $Differences.ToArray(); MetricsOff = $MetricsOff }
    }
    $Say = {
        param([string]$Text, [string]$Colour = 'Cyan')
        if ($OneSubscription) { $Text = $Text.Replace('every subscription', 'the subscription').Replace('processing all subscriptions', 'processing the subscription').Replace('resume state file for this tenant', 'resume state file for this subscription') }
        $Lines.Add([pscustomobject]@{ Text = $Text; Colour = $Colour })
    }
    # How to start over: -Fresh, which -ResumeFailedOnly and -Resume do not take.
    $FreshHow = if ($ResumeFailedOnly) { 'run the same command without -ResumeFailedOnly or -Resume, with -Fresh,' } else { 'pass -Fresh' }
    $FreshAgain = if ($ResumeFailedOnly) { 'end this run and run the same command without -ResumeFailedOnly or -Resume, with -Fresh' } else { 'end this run and start again with -Fresh' }
    # Every setting a continuing run must keep (Get-RunDataSettingNames), for the
    # warnings of a run whose settings cannot be checked: '-A, -B or -C'.
    $SettingSwitches = @(Get-RunDataSettingNames | ForEach-Object { '-' + $_ })
    $SettingList = (@($SettingSwitches | Select-Object -SkipLast 1) -join ', ') + ' or ' + $SettingSwitches[-1]
    # What a stop before sign-in leaves out. The transcript and the run lock are
    # written before this decision, as by every run.
    $NotDone = 'before it signs in, collects anything or writes the resume state'

    if ($Fresh -and $Explicit)
    {
        & $Say ('ERROR: -Fresh starts a new run and {0} continues the unfinished one, so they cannot be used together. This run stops here (exit 1), {1}.' -f $Switch, $NotDone) 'Red'
        & $Say ('  Next: run the same command with only one of them: -Fresh to start over, or {0}.' -f $Switch) 'Yellow'
        return (& $Decide 'Stop' 'fresh-with-resume' 1)
    }
    # Only per-stream state files of an interrupted parallel run: continue it, as
    # -Resume does (the startup fold reads them). Nothing records its start time
    # or settings.
    if (-not $Info.Exists -and $Info.StreamOnly -and -not $Fresh)
    {
        $Goes = if ($ResumeFailedOnly) { 'It reads them as -Resume does. When they hold a retry list it can use, it retries that list, uses its own cost window, and records its own start time, settings and cost window; when one is not the right shape, the retry list is not complete and it stops (see below).' } else { 'It continues that run, as -Resume does, uses its own cost window, and records its own start time, settings and cost window once it starts collecting.' }
        & $Say ('Per-stream state files of an interrupted parallel run are in the inventory folder, but no resume state file records when that run started, with which settings or which cost window, so this run cannot check them. {0}' -f $Goes) 'Yellow'
        & $Say ('  If that run used other settings than this one ({0}), {1}, so one consolidated zip does not mix them.' -f $SettingList, $FreshAgain) 'Yellow'
        return (& $Decide 'Continue' 'stream-only')
    }
    if (-not $Info.Exists)
    {
        if ($ResumeFailedOnly)
        {
            $Why = if ($Info.Present) { 'The resume state file for this tenant cannot be read (it is empty, not JSON, or for another tenant)' } else { 'No resume state file for this tenant is in the inventory folder' }
            & $Say ('ResumeFailedOnly: stopped (exit 1): there is no unfinished run to retry. {0}, so there is no retry list. It did not sign in, collect anything or write the resume state.' -f $Why) 'Red'
            & $Say '  Next: run the same command without -ResumeFailedOnly. It starts a new run that collects every subscription.' 'Yellow'
            return (& $Decide 'Stop' 'nothing-to-retry' 1)
        }
        if ($Resume)
        {
            & $Say 'Resume mode: no previous state found; processing all subscriptions.'
            & $Say 'Starting a new run: there is no unfinished run to continue.'
        }
        else { & $Say 'Starting a new run.' }
        return (& $Decide 'New' 'none')
    }
    $FromStreams = $null -ne $Info.PSObject.Properties['RecordSource'] -and $Info.RecordSource -eq 'stream'
    $Started = if ($null -ne $Info.StartedAt) { Format-RunStartTime -Time $Info.StartedAt } else { $null }
    if ($FromStreams -and -not $Fresh)
    {
        $Why = if ($Info.MainShapeProblem) { 'is not the right shape (it is moved aside below)' } else { 'is not in the inventory folder' }
        & $Say ('The resume state file {0}, so this run checks the start time, settings and cost window that the per-stream state files of the unfinished run record ({1}).' -f $Why, (@($Info.StreamFiles) -join ', ')) 'Yellow'
    }
    if ($Fresh)
    {
        $Which = if ($Started) { 'started {0}' -f $Started } else { 'in the resume state file' }
        & $Say ('Starting a new run (-Fresh). The unfinished run {0} is not continued: this run collects every subscription again.' -f $Which)
        return (& $Decide 'New' 'fresh')
    }
    # Not the right shape: the run continues as -Resume does, and the shape check
    # moves the file aside and says what the run uses instead.
    if ($null -ne $Info.ShapeProblem) { return (& $Decide 'Continue' 'wrong-shape') }
    if ($Info.Legacy)
    {
        & $Say 'The resume state file was written by an earlier version, which did not record when its run started, with which settings or which cost window, so this run cannot check them. It continues that run, as -Resume does, uses its own cost window, and records its own start time, settings and cost window in the file once it starts collecting.' 'Yellow'
        & $Say ('  If that run used other settings than this one ({0}), {1}, so one consolidated zip does not mix them.' -f $SettingList, $FreshAgain) 'Yellow'
        return (& $Decide 'Continue' 'legacy')
    }

    $AgeProblem = Get-ResumeRunAgeProblem -Info $Info -MaxAgeDays $MaxAgeDays -Now $Now
    if ($null -ne $AgeProblem)
    {
        $What = switch ($AgeProblem)
        {
            'old' { 'The unfinished run started {0}, more than {1} days ago' -f $Started, $MaxAgeDays }
            'future' { 'The resume state file records a start time in the future for the unfinished run ({0}), so its age is not known' -f $Started }
            default { 'The start time of the unfinished run cannot be read from the resume state file ({0}), so its age is not known' -f $Info.StartedAtProblem }
        }
        if (-not $Explicit)
        {
            & $Say ('{0}; starting a new run. The new run replaces it when it begins to collect. To continue the unfinished run instead, stop this run before that and run the same command with -Resume and that run''s settings.' -f $What) 'Yellow'
            return (& $Decide 'New' 'too-old')
        }
        # Said once the settings check below passes, so a run it stops does
        # not claim to continue; the metrics claim only when metrics are
        # collected (the settings check makes the stored setting the same).
        $Later = if ($Settings['SkipMetrics']) { '' } else { '; the metrics of the subscriptions it starts cover a later period than those collected earlier in that run' }
        $AgeWarning = 'WARNING: {0}. This run continues it because {1} was passed{2}.' -f $What, $Switch, $Later
    }

    # Per-stream files of the unfinished run that carry different records: the
    # run cannot tell which one is its own, so it stops (-Fresh starts over).
    # After the age check, judged by the latest start time they record: a run
    # without -Resume past the age limit has started a new run above, and the
    # old per-stream files are another run's.
    if ($FromStreams -and @($Info.RecordConflict).Count -gt 0 -and -not $Fresh)
    {
        & $Say ('ERROR: This run stops here (exit 1), {0}: the per-stream state files of the unfinished run record different start times, settings or cost windows ({1}), so this run cannot check that it collects the same way.' -f $NotDone, (@($Info.RecordConflict) -join ', ')) 'Red'
        & $Say ('  Next: {0} to start a new run that collects every subscription again.' -f $FreshHow) 'Yellow'
        return (& $Decide 'Stop' 'stream-records-differ' 1)
    }
    # A usable resume state file whose per-stream state files of the same run
    # record another start time, settings or cost window (StreamMismatch, from
    # Get-StreamRecordMismatches): one of them was changed or damaged after the
    # run wrote it, so this run cannot tell which one its earlier subscriptions
    # were collected with, and stops (-Fresh starts over). After the age check:
    # a run without -Resume past the age limit has started a new run above, and
    # the old per-stream files are another run's.
    $Mismatch = @(if ($null -ne $Info.PSObject.Properties['StreamMismatch']) { $Info.StreamMismatch | Where-Object { $null -ne $_ } })
    if ($Mismatch.Count -gt 0 -and -not $Fresh)
    {
        & $Say ('ERROR: This run stops here (exit 1), {0}: the resume state file and the per-stream state files of the unfinished run no longer record the same start time, settings and cost window ({1}). Only a file that was changed or damaged after the run wrote it can cause this, so this run cannot check that it collects the same way.' -f $NotDone, (@($Mismatch | ForEach-Object { $_.File }) -join ', ')) 'Red'
        foreach ($Item in $Mismatch)
        {
            foreach ($Difference in @($Item.Differences))
            {
                & $Say ('  {0}: {1} is {2} there, {3} in the resume state file.' -f $Item.File, $Difference.What, $Difference.Other, $Difference.Main) 'Red'
            }
        }
        & $Say ('  Next: {0} to start a new run that collects every subscription again.' -f $FreshHow) 'Yellow'
        return (& $Decide 'Stop' 'stream-records-differ-from-main' 1)
    }

    if ($null -ne $Info.SettingsProblem)
    {
        & $Say ('ERROR: This run stops here (exit 1), {0}: the resume state file records the settings of the unfinished run, but they cannot be read ({1}), so this run cannot check that it collects the same way.' -f $NotDone, $Info.SettingsProblem) 'Red'
        & $Say ('  Next: {0} to start a new run that collects every subscription again.' -f $FreshHow) 'Yellow'
        return (& $Decide 'Stop' 'settings-unreadable' 1)
    }
    # The settings the unfinished run collects with: those it recorded at its
    # start, with -SkipMetrics on once a run that continued it turned the
    # metrics off (Get-RunMetricsOff), whatever it recorded at its start.
    $OffBefore = Get-RunMetricsOff -Values $Info.Values
    $Stored = [ordered]@{}
    foreach ($Name in @(Get-RunDataSettingNames)) { $Stored[$Name] = [bool]$Info.Settings[$Name] }
    if ($null -ne $OffBefore) { $Stored['SkipMetrics'] = $true }
    foreach ($Name in @(Get-RunDataSettingNames))
    {
        if ($Stored[$Name] -ne [bool]$Settings[$Name])
        {
            $Differences.Add([pscustomobject]@{ Name = $Name; Stored = $Stored[$Name]; Given = [bool]$Settings[$Name] })
        }
    }
    # -SkipMetrics alone, given to a run that collects metrics: the run
    # continues without them. The subscriptions it collects have no metrics;
    # those collected earlier keep theirs, and the end of the run lists the ones
    # without.
    if ($Differences.Count -eq 1 -and $Differences[0].Name -eq 'SkipMetrics' -and $Differences[0].Given)
    {
        $Differences.Clear()
        $MetricsOff = $true
        $Which = if ($Started) { ' started {0}' -f $Started } else { '' }
        # Metrics on every subscription take a new run without -SkipMetrics;
        # -Fresh does not take -Resume or -ResumeFailedOnly (the first rule above).
        $MetricsFreshHow = if ($ResumeFailedOnly) { 'run the same command without -ResumeFailedOnly, -Resume or -SkipMetrics, with -Fresh,' } else { 'run the same command without -Resume or -SkipMetrics, with -Fresh,' }
        & $Say ('Metrics off: the unfinished run{0} collected metrics, and this run continues it with -SkipMetrics, so the subscriptions it collects have none; those collected earlier in the run keep theirs. The end of this run, its RunSummary.log and its MainSummary.html list the subscriptions without metrics. To go on after this run, run the same command without -Fresh or -ResumeFailedOnly, with -Resume, and keep -SkipMetrics (the commands this run prints carry it); for metrics on every subscription, {1} to start a new run that collects every subscription again.' -f $Which, $MetricsFreshHow) 'Yellow'
    }
    if ($Differences.Count -gt 0)
    {
        $Which = if ($Started) { ' started {0}' -f $Started } else { '' }
        & $Say ('ERROR: This run stops here (exit 1), {0}: the unfinished run{1} used other settings than this run, and one consolidated zip must not mix them.' -f $NotDone, $Which) 'Red'
        foreach ($Difference in $Differences)
        {
            $OnOff = { param([bool]$Value) if ($Value) { 'on' } else { 'off' } }
            # Metrics a run turned off part way: a run that continues cannot turn them on again.
            if ($Difference.Name -eq 'SkipMetrics' -and $null -ne $OffBefore -and -not [bool]$Info.Settings['SkipMetrics'])
            {
                & $Say ('  -SkipMetrics: on in the unfinished run since {0}, when a run that continued it turned the metrics off; off in this run. A run that continues it cannot turn them on again.' -f $OffBefore.Text) 'Red'
                continue
            }
            & $Say ('  -{0}: {1} in the unfinished run, {2} in this run.' -f $Difference.Name, (& $OnOff $Difference.Stored), (& $OnOff $Difference.Given)) 'Red'
        }
        & $Say ('  Next: run the same command with the unfinished run''s settings ({0}) to continue it, or {1} to start a new run that collects every subscription again.' -f (Format-RunDataSettings -Settings $Stored), $FreshHow) 'Yellow'
        if (@($Differences | Where-Object { $_.Name -eq 'Obfuscate' -and -not $_.Stored -and $_.Given }).Count -gt 0)
        {
            & $Say '  To share a plain report masked without collecting again, mask it offline: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip of the plain run, once it has finished> (docs/offline-obfuscate.md).' 'Yellow'
        }
        return (& $Decide 'Stop' 'settings-differ' 1)
    }
    if ($null -ne $AgeProblem) { & $Say $AgeWarning 'Yellow' }
    return (& $Decide 'Continue' $(if ($null -ne $AgeProblem) { 'old-explicit' } else { 'continue' }))
}

# True when per-stream state files of this tenant are in the inventory folder
# that a run continuing without a resume state file reads at its start: one
# with no run id (written before run ids existed, so the startup fold uses it),
# or one that cannot be read or is not the right shape (the startup fold moves
# it aside, as -Resume did). -Mode says which other files count: Any (-Resume)
# counts every file that cannot be used; Parsed (-ResumeFailedOnly) counts one
# that parses as JSON but is not the right shape, which the startup check moves
# aside and which stops -ResumeFailedOnly there (its retry list is not
# complete), but not one that cannot be parsed, which holds no retry list;
# Records (a run without either switch) counts neither, so such a run starts a
# new run and handles them as before. A file that carries a run id belongs to a
# run whose resume state file is gone, so no run can continue it; the end of a
# run names it or moves it aside as another run's.
function Test-ResumableStreamStateFiles
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [ValidateSet('Any', 'Parsed', 'Records')][string]$Mode = 'Any'
    )
    foreach ($File in @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant))
    {
        $Obj = Read-StreamResumeStateFile -Path $File.FullName
        $Usable = $null -ne $Obj -and $null -eq (Get-ResumeStateShapeProblem -Record $Obj -Kind Stream)
        if ($Usable)
        {
            if (Test-StreamStateRunId -State $Obj -RunId '') { return $true }
            continue
        }
        if ($Mode -eq 'Any') { return $true }
        if ($Mode -eq 'Parsed')
        {
            $Parsed = $null
            try { $Parsed = Get-Content -LiteralPath $File.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop } catch { $Parsed = $null }
            if ($null -ne $Parsed) { return $true }
        }
    }
    return $false
}

# Why a run without -Resume or -ResumeFailedOnly does not continue the run
# $Info (from Read-ResumeRunInfo) for its age: 'old' (it started more than
# $MaxAgeDays days ago), 'future' (more than a day ahead), 'unreadable' (no
# start time can be read), or $null when its age lets it continue.
function Get-ResumeRunAgeProblem
{
    param([Parameter(Mandatory = $true)][object]$Info, [int]$MaxAgeDays = 7, [datetime]$Now = [datetime]::UtcNow)
    if ($null -eq $Info.StartedAt) { return 'unreadable' }
    if ($Info.StartedAt -gt $Now.AddDays(1)) { return 'future' }
    if (($Now - $Info.StartedAt).TotalDays -gt $MaxAgeDays) { return 'old' }
    return $null
}

# The start line of a run that continues an unfinished run: when it started,
# how many of the subscriptions in scope are done and past the retry limit, its
# settings, and how to start over instead.
function Get-RunContinueLine
{
    param(
        [Parameter(Mandatory = $true)][object]$Info,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Settings,
        [int]$Done,
        [int]$Total,
        [int]$PastRetryLimit,
        # -ResumeFailedOnly does not take -Fresh: say to run without it.
        [switch]$ResumeFailedOnly
    )
    $Counts = '{0} of {1} subscriptions done' -f $Done, $Total
    if ($PastRetryLimit -gt 0) { $Counts += (', {0} past the retry limit' -f $PastRetryLimit) }
    $Lead = if ($null -ne $Info.StartedAt) { 'Continuing the run started {0} ({1})' -f (Format-RunStartTime -Time $Info.StartedAt), $Counts }
    elseif ($Info.Legacy) { 'Continuing the unfinished run (its start time is not recorded; {0})' -f $Counts }
    else { 'Continuing the unfinished run (its start time cannot be read; {0})' -f $Counts }
    $Over = if ($ResumeFailedOnly) { 'To start over, run the same command without -ResumeFailedOnly or -Resume, with -Fresh.' } else { 'Pass -Fresh to start over.' }
    return ('{0}. Settings: {1}. {2}' -f $Lead, (Format-RunDataSettings -Settings $Settings), $Over)
}


# True when a per-stream state file ($State, as Read-StreamResumeStateFile
# returns it) belongs to the run with id $RunId: its RunId is the same, or
# neither has one (files written before run ids existed), or it is the file
# for rows only the stream summaries hold that an earlier version wrote for
# this run (no RunId key; its StreamId names the run). A file of another
# run is never folded in or merged by this run. A run that continues moves it
# aside where it begins to collect; a new run's start takes its retry entries
# and removes it. One that is written later is left out by the end-of-run merge,
# and a clean end moves it aside.
function Test-StreamStateRunId
{
    param([object]$State, [string]$RunId)
    if ($null -eq $State) { return $false }
    $Prop = $State.PSObject.Properties['RunId']
    # A RunId that is not text belongs to no run: [string] of the number 5
    # would match a run id '5' (Get-ResumeStateShapeProblem also rejects it).
    if ($null -eq $Prop -or $null -eq $Prop.Value) { $FileRunId = '' }
    elseif ($Prop.Value -is [string]) { $FileRunId = $Prop.Value }
    else { return $false }
    # An earlier version wrote the file for rows only the stream summaries hold
    # (Save-StreamSummaryOnlyState) with no RunId key and named its run in the
    # StreamId, 'summary-<run id>': that file is this run's own. Every other
    # file with no run id beside a run that has one stays another run's.
    $StreamProp = $State.PSObject.Properties['StreamId']
    if ($null -eq $Prop -and -not [string]::IsNullOrEmpty($RunId) -and $null -ne $StreamProp -and $StreamProp.Value -is [string] -and $StreamProp.Value -ceq ('summary-' + $RunId)) { return $true }
    return ($FileRunId -eq [string]$RunId)
}

# The per-stream state files of this tenant on disk now that another run wrote:
# readable, the right shape (Get-ResumeStateShapeProblem), with a run id other
# than $RunId (Test-StreamStateRunId), sorted by name. Files that cannot be read
# are not among them, nor files that are not the right shape: those are handled
# where per-stream files are read (Move-WrongShapeResumeStateFile, and the
# wrapper's reads of them at its start).
function Get-OtherRunStreamStateFiles
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [string]$RunId
    )
    return @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant | Sort-Object -Property Name | Where-Object {
            $Obj = Read-StreamResumeStateFile -Path $_.FullName
            $null -ne $Obj -and $null -eq (Get-ResumeStateShapeProblem -Record $Obj -Kind Stream) -and -not (Test-StreamStateRunId -State $Obj -RunId $RunId)
        })
}

# A run that does not end clean names the per-stream state files of another run
# still on disk (Get-OtherRunStreamStateFiles): at its normal end and at every
# early exit (Exit-Wrapper) once its run id is set. Prints nothing when there
# are none.
function Write-OtherRunStreamStateLine
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [string]$RunId
    )
    $Names = @(Get-OtherRunStreamStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant -RunId $RunId | ForEach-Object { $_.Name })
    if ($Names.Count -gt 0)
    {
        Write-Host ("The per-stream state files {0} were written by another run, so this run does not use them; they are left in place." -f ($Names -join ', ')) -ForegroundColor DarkGray
    }
}

# The per-stream state files of this tenant that a run with id $RunId works
# with after its start: those that carry its id (Test-StreamStateRunId), and
# those that cannot be read (no JSON object, or no Completed list): the
# end-of-run merge moves such a file aside or stops on it, and the two places
# that take completed records out (Clear-StreamStateCompletions) remove one
# they can no longer read. A readable file of another run, or one whose RunId
# is not text, is not on the list. $RunId is the id this run gave its streams,
# as the run holds it.
function Get-RunStreamStateFiles
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [string]$RunId
    )
    return @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant | Where-Object {
            $Obj = Read-StreamResumeStateFile -Path $_.FullName
            $null -eq $Obj -or -not $Obj.PSObject.Properties['Completed'] -or (Test-StreamStateRunId -State $Obj -RunId $RunId)
        })
}

# Move per-stream state files that another run wrote aside (where a run that
# continues begins to collect, and at a clean end for those that came while the
# run went): each is renamed in place to <name>.other-run-<UTC time>,
# with -2, -3 and so on added when that name is taken (up to 100 names are
# tried), one after the other in the order of their names, character code by
# character code, which needs no language data of the machine. The time is the
# same on a machine set to any language. That name ends
# neither in '.json' nor matches Get-StreamResumeStateFiles, so no run reads it
# again, no stream writes over it and no zip step that picks '*.json' takes it.
# Nothing in a file is read or changed. A file that cannot be renamed does not
# end the move: the others are still moved. Any other error at a file is given
# back the same way, as the reason that file was not moved. A file that is not
# there (taken out since the list was made) is no file to move and gets no row;
# one that cannot be looked at (no access to its folder) is not taken for gone
# and is given back as not moved, with that reason.
# Returns one { Name; MovedTo; Reason; NotMoved } for each file that is there,
# in that order.
function Move-OtherRunStreamStateFiles
{
    param([object]$Files, [datetime]$Now = [datetime]::UtcNow)
    $Ordered = [System.Collections.Generic.List[object]]::new()
    foreach ($File in @($Files | Where-Object { $null -ne $_ })) { $Ordered.Add($File) }
    $Ordered.Sort([System.Comparison[object]] { param($A, $B) [string]::CompareOrdinal([string]$A.Name, [string]$B.Name) })
    foreach ($File in $Ordered)
    {
        try
        {
            $Base = '{0}.other-run-{1}' -f $File.Name, $Now.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
            $MovedTo = $Base
            $N = 1
            while ($null -ne $MovedTo -and (Test-Path -LiteralPath (Join-Path $File.DirectoryName $MovedTo)))
            {
                $N++
                $MovedTo = if ($N -le 100) { '{0}-{1}' -f $Base, $N } else { $null }
            }
            if ($null -eq $MovedTo) { throw ('every name from {0} to {0}-100 is taken' -f $Base) }
            Rename-Item -LiteralPath $File.FullName -NewName $MovedTo -ErrorAction Stop
            [pscustomobject]@{ Name = $File.Name; MovedTo = $MovedTo; Reason = $null; NotMoved = $false }
        }
        catch
        {
            # Gone only when the file system answers "not found". With any
            # other answer (no access to the folder) the file is not moved.
            $Reason = $_.Exception.Message
            $Gone = $false
            try { $null = [System.IO.File]::GetAttributes([string]$File.FullName) }
            catch
            {
                $Why = $_.Exception.GetBaseException()
                $Gone = $Why -is [System.IO.FileNotFoundException] -or $Why -is [System.IO.DirectoryNotFoundException]
            }
            if ($Gone) { continue }
            [pscustomobject]@{ Name = $File.Name; MovedTo = $null; Reason = $Reason; NotMoved = $true }
        }
    }
}

# Where a run that continues begins to collect: the per-stream state files of
# another run that its fold found ($Files) are moved aside
# (Move-OtherRunStreamStateFiles) and the run says so. One that cannot be moved
# stops the run here with exit 1, before its record is written, a subscription
# is collected or a stream starts; the others are moved all the same.
function Move-OtherRunStreamStateFilesOrStop
{
    param([object]$Files)
    $Moves = @(Move-OtherRunStreamStateFiles -Files $Files)
    Write-OtherRunStreamMoveLines -Moves $Moves
    $Stuck = @($Moves | Where-Object { $_.NotMoved })
    if ($Stuck.Count -eq 0) { return }
    foreach ($One in $Stuck)
    {
        Write-Host ("ERROR: Could not move the per-stream state file {0} of another run aside: {1}. Move it out of the inventory folder or remove it, then run again. Nothing was collected (exit 1)." -f $One.Name, $One.Reason) -ForegroundColor Red
    }
    Exit-Wrapper -Code 1
}

# What a run prints about the per-stream state files of another run it moved
# aside (Move-OtherRunStreamStateFiles): one line for all of them, then one for
# each file that was moved.
function Write-OtherRunStreamMoveLines
{
    param([object[]]$Moves)
    $Done = @($Moves | Where-Object { $null -ne $_ -and -not $_.NotMoved })
    if (@($Moves | Where-Object { $null -ne $_ }).Count -eq 0) { return }
    Write-Host 'Per-stream state files of another run were in this folder. This run does not use them: not their completed subscriptions, not their reports and not their retry counts.' -ForegroundColor Cyan
    foreach ($Move in $Done) { Write-Host ('  {0} was moved aside to {1}, kept for inspection; no run reads it again.' -f $Move.Name, $Move.MovedTo) -ForegroundColor Cyan }
}

# Discover every per-stream resume-state file on disk for a tenant, rather
# than iterating 0..($StreamCount-1). $StreamCount reflects THIS run's
# -ParallelStreams value; if an earlier interrupted run used a LARGER value,
# its higher-numbered per-stream files would otherwise never be read (losing
# their failures and write-ahead counts) nor cleaned up (leaving them as
# orphans). -Force is required because these filenames are dot-prefixed and
# Get-ChildItem hides dot-files by default on Unix. Pulled out to its own
# function purely so it can be exercised by a Pester test against a temp
# directory without spinning up any streams.
function Get-StreamResumeStateFiles
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant
    )
    return @(Get-ChildItem -LiteralPath $InventoryRoot -Filter (".resume-state-{0}-stream-*.json" -f (Get-TenantFileKey -Tenant $Tenant)) -File -Force -ErrorAction SilentlyContinue)
}

# Read one per-stream resume-state file. Returns its content, or $null when the
# file cannot be read, does not hold a JSON object, or is not in the shape
# Write-StreamState writes (its lists and their entries, below). A write cut
# short leaves a partial file, which fails to parse, or an empty one, which
# ConvertFrom-Json turns into $null without an error; both come back as $null.
function Read-StreamResumeStateFile
{
    param([Parameter(Mandatory = $true)][string]$Path)
    try
    {
        $Obj = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch
    {
        return $null
    }
    if ($Obj -isnot [System.Management.Automation.PSCustomObject]) { return $null }
    # Write-StreamState always writes Completed as a list of ids and, when
    # there, FailedAttempts as a list of Add-FailedAttempt records (each with a
    # text Id and a LastFailedAt date, which Merge-FailedAttempts converts):
    # any other shape (FailedAttempts null included) is a file that cannot be
    # read. A null FailedAttempts entry is written ("FailedAttempts": [null] for
    # an empty list, as @($null)), so it is let through; the readers drop it.
    if ($Obj.PSObject.Properties['Completed'] -and ($Obj.Completed -isnot [array] -or @($Obj.Completed | Where-Object { $_ -isnot [string] -or $_ -eq '' }).Count -gt 0)) { return $null }
    if ($Obj.PSObject.Properties['FailedAttempts'])
    {
        if ($Obj.FailedAttempts -isnot [array]) { return $null }
        foreach ($Entry in @($Obj.FailedAttempts))
        {
            if ($null -eq $Entry) { continue }
            if ($Entry -isnot [System.Management.Automation.PSCustomObject] -or -not $Entry.PSObject.Properties['Id'] -or $Entry.Id -isnot [string] -or $Entry.Id -eq '') { return $null }
            # ConvertFrom-Json turns an ISO 8601 date text into a [datetime]; any
            # other text must parse the way the [datetime] cast does.
            $When = [datetime]::MinValue
            $At = if ($Entry.PSObject.Properties['LastFailedAt']) { $Entry.LastFailedAt } else { $null }
            if ($At -isnot [datetime] -and -not ($At -is [string] -and [datetime]::TryParse($At, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$When))) { return $null }
        }
    }
    return $Obj
}

# A per-stream state file that a run cannot read: the startup fold of a
# resuming run (an interrupted write can leave it cut short), or, with
# -AtRunEnd, the end-of-run merge of a parallel run (Read-StreamResumeStateFile).
# Its records are not used. At startup the subscriptions it lists are not
# counted as completed: a -Resume run collects them again, and under
# -ResumeFailedOnly a later -Resume does. After the end-of-run merge none of
# that run's subscriptions counts as completed, and a later -Resume collects
# them all. The file is renamed in place to
# <name>.unreadable-<UTC time>, with -2, -3 and so on added when that name is
# taken, and kept for inspection: that name ends neither in '.json' nor
# matches Get-StreamResumeStateFiles, so no later run reads it
# and no zip step that picks files by '*.json' takes it. Prints a warning
# naming the file, never its content. Returns { Kind; Name; MovedTo; Path;
# Problem; Reason; NotMoved; Unreadable }.
# When the file cannot be renamed, later runs would read it again and warn
# again with no end, so the run stops (Stop-WrongShapeStateNotMoved): the
# result has NotMoved set and MovedTo $null, and this prints nothing at
# startup, where the caller stops with exit 1 before any file is folded in;
# with -AtRunEnd it prints the notice and the wrapper ends the run with exit 1
# in place of 0 and 3-5 (exit 2 keeps its code).
function Move-UnreadableStreamStateFile
{
    param(
        [Parameter(Mandatory = $true)][System.IO.FileInfo]$File,
        [datetime]$Now = [datetime]::UtcNow,
        # -ResumeFailedOnly retries only the retry list, so it does not collect
        # the subscriptions the file lists; a later -Resume does.
        [switch]$ResumeFailedOnly,
        # Found by the end-of-run merge of a parallel run, after collection.
        [switch]$AtRunEnd
    )
    # The time in the invariant culture: the Gregorian date on every host.
    $Base = '{0}.unreadable-{1}' -f $File.Name, $Now.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
    # A second move in the same second, or a name an earlier run left, must not
    # make the rename fail. Up to 100 names are tried.
    $MovedTo = $Base
    $N = 1
    while ($null -ne $MovedTo -and (Test-Path -LiteralPath (Join-Path $File.DirectoryName $MovedTo)))
    {
        $N++
        $MovedTo = if ($N -le 100) { '{0}-{1}' -f $Base, $N } else { $null }
    }
    if ($AtRunEnd)
    {
        $Lead = 'WARNING: The per-stream state file {0} could not be read, so its records are not used: none of this run''s subscriptions is counted as completed, and a later -Resume collects them all again.' -f $File.Name
    }
    else
    {
        $Then = if ($ResumeFailedOnly) { 'a later -Resume collects them (-ResumeFailedOnly retries only the retry list)' } else { 'this run collects them again' }
        $Lead = 'WARNING: The per-stream state file {0} from an interrupted parallel run could not be read, so its records are not used: the subscriptions it lists are not counted as completed and {1}.' -f $File.Name, $Then
    }
    try
    {
        if ($null -eq $MovedTo) { throw ('every name from {0} to {0}-100 is taken' -f $Base) }
        Rename-Item -LiteralPath $File.FullName -NewName $MovedTo -ErrorAction Stop
        Write-Host ('{0} It was moved aside to {1}.' -f $Lead, $MovedTo) -ForegroundColor Yellow
    }
    catch
    {
        $NotMoved = [pscustomobject]@{ Kind = 'Stream'; Name = $File.Name; MovedTo = $null; Path = $File.FullName; Problem = $null; Reason = $_.Exception.Message; NotMoved = $true; Unreadable = $true }
        if ($AtRunEnd)
        {
            Write-WrongShapeNotMovedLine -File $NotMoved
            Write-Host "  This run does not use the file's records and does not write over it. It goes on as usual and ends with exit 1 (exit 2 when a report is missing or a subscription failed), with what to do next at its end." -ForegroundColor Red
        }
        return $NotMoved
    }
    return [pscustomobject]@{ Kind = 'Stream'; Name = $File.Name; MovedTo = $MovedTo; Path = $File.FullName; Problem = $null; Reason = $null; NotMoved = $false; Unreadable = $true }
}

# The end-of-run line for each per-stream state file this run could not read
# (Move-UnreadableStreamStateFile): whether the resume state was cleared or
# kept, and where the file went. Such a run is not a clean run, whatever else
# happened, so it never prints "Resume state cleared (clean run).".
function Write-UnreadableStreamStateSummary
{
    param([object[]]$Unreadable, [bool]$StateKept)
    $Word = if ($StateKept) { 'kept' } else { 'cleared' }
    foreach ($File in @($Unreadable | Where-Object { $null -ne $_ }))
    {
        # Exit-Wrapper says it only when no summary was said before it.
        $script:UnreadableSummaryShown = $true
        $Where = if ([string]::IsNullOrEmpty([string]$File.MovedTo)) { 'was left in place (it could not be moved aside)' } else { 'was moved aside to {0}' -f $File.MovedTo }
        Write-Host ('Resume state {0}, but not a clean run: the per-stream state file {1} could not be read and {2}; its records were not used.' -f $Word, $File.Name, $Where) -ForegroundColor Yellow
    }
}

# Remove the resume state at the end of a run that clears it: first each
# per-stream state file in -StreamFiles (the ones this run read), then the
# resume state file -StateFile. Each removal stops on an error and is then
# checked: a file that is still there gets a warning naming it. While a
# per-stream file is left, the resume state file is kept too, so the next
# -Resume reads the same state and that per-stream file again. Only some runs
# remove per-stream files, so the warning asks for the named files to be
# removed once the folder can be written. Returns the paths left on disk (none
# when all were removed).
function Remove-ResumeStateFiles
{
    param([string[]]$StreamFiles = @(), [Parameter(Mandatory = $true)][string]$StateFile)
    $Left = [System.Collections.Generic.List[string]]::new()
    foreach ($Path in @(@($StreamFiles | Where-Object { -not [string]::IsNullOrEmpty($_) }) + $StateFile))
    {
        $IsState = $Path -eq $StateFile
        if ($IsState -and $Left.Count -gt 0)
        {
            Write-Host ('  The resume state file {0} is kept, so the next -Resume reads the same state and the per-stream state file(s) above again. Once the folder can be written, remove the file(s) named above.' -f (Split-Path -Path $StateFile -Leaf)) -ForegroundColor Yellow
            $Left.Add($Path)
            continue
        }
        $Reason = $null
        try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
        catch { $Reason = $_.Exception.Message }
        if (-not (Test-Path -LiteralPath $Path)) { continue }
        if ([string]::IsNullOrEmpty($Reason)) { $Reason = 'it is still there after the removal' }
        $What = if ($IsState) { 'resume state file' } else { 'per-stream state file' }
        Write-Host ('WARNING: Could not remove the {0} {1}: {2}' -f $What, (Split-Path -Path $Path -Leaf), $Reason) -ForegroundColor Yellow
        if ($IsState) { Write-Host '  The next run reads it again and retries the removal.' -ForegroundColor Yellow }
        $Left.Add($Path)
    }
    return $Left.ToArray()
}

# Remove per-stream state files while the resume state file stays: the files a
# run that keeps the resume state folded in at startup, or that its streams
# wrote. Each removal stops on an error and is then checked, with the same
# warning as Remove-ResumeStateFiles, and the same line under it: the resume
# state file is kept, so the next -Resume reads the same state and the named
# files again. Returns the paths left on disk (none when all were removed).
function Remove-StreamStateFiles
{
    param([string[]]$StreamFiles = @(), [Parameter(Mandatory = $true)][string]$StateFile)
    $Left = [System.Collections.Generic.List[string]]::new()
    foreach ($Path in @($StreamFiles | Where-Object { -not [string]::IsNullOrEmpty($_) }))
    {
        $Reason = $null
        try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
        catch { $Reason = $_.Exception.Message }
        if (-not (Test-Path -LiteralPath $Path)) { continue }
        if ([string]::IsNullOrEmpty($Reason)) { $Reason = 'it is still there after the removal' }
        Write-Host ('WARNING: Could not remove the per-stream state file {0}: {1}' -f (Split-Path -Path $Path -Leaf), $Reason) -ForegroundColor Yellow
        $Left.Add($Path)
    }
    if ($Left.Count -gt 0)
    {
        Write-Host ('  The resume state file {0} is kept, so the next -Resume reads the same state and the per-stream state file(s) above again. Once the folder can be written, remove the file(s) named above.' -f (Split-Path -Path $StateFile -Leaf)) -ForegroundColor Yellow
    }
    return $Left.ToArray()
}

# The subscription ids a per-stream state file holds records for: every id in
# its lists, whether listed as an id (Completed) or as a record with an Id
# (FailedAttempts, and any other list of per-id records the file carries).
function Get-StreamStateRecordIds
{
    param([object]$State)
    if ($null -eq $State) { return @() }
    $Ids = @()
    foreach ($Prop in @($State.PSObject.Properties))
    {
        if ($null -eq $Prop.Value -or $Prop.Value -is [string] -or $Prop.Value -isnot [System.Collections.IEnumerable]) { continue }
        foreach ($Item in @($Prop.Value))
        {
            if ($Item -is [string]) { $Ids += $Item }
            elseif ($null -ne $Item -and $null -ne $Item.PSObject.Properties['Id']) { $Ids += [string]$Item.Id }
        }
    }
    return @($Ids | Where-Object { $_ } | Sort-Object -Unique)
}

# One per-id record as a string that two copies of the same record share
# whether they come from this run's memory or from the file: a round trip
# through JSON (so a date read from the file and the one this run wrote compare
# alike), then every field in name order.
function ConvertTo-ResumeRecordText
{
    param([object]$Record)
    if ($null -eq $Record) { return '' }
    $Copy = $Record | ConvertTo-Json -Depth 6 -Compress | ConvertFrom-Json
    $Sorted = [ordered]@{}
    foreach ($Name in @($Copy.PSObject.Properties.Name | Sort-Object)) { $Sorted[$Name] = $Copy.$Name }
    return ($Sorted | ConvertTo-Json -Depth 6 -Compress)
}

# The per-id lists this version keeps in the resume state and in a per-stream
# state file, and the script variable a run keeps each one in: State is the key
# in the resume state file, Stream the key in a per-stream state file, Run the
# variable. CompletedOnly marks a list the resume state keeps for completed
# subscriptions only. A list a later version adds needs its entry here, or a
# per-stream state file holding it is renamed aside once its other records are
# held (Get-StreamStateUntrackedLists, Move-UntrackedStreamStateFiles).
function Get-ResumeStateRecordLists
{
    return @(
        [pscustomobject]@{ State = 'CompletedSubscriptionIds'; Stream = 'Completed'; Run = 'CompletedIds'; CompletedOnly = $false }
        [pscustomobject]@{ State = 'FailedAttempts'; Stream = 'FailedAttempts'; Run = 'FailedAttempts'; CompletedOnly = $false }
        # The report zip of each completed subscription (New-CompletedReportRecord):
        # 'CompletedReports' in the resume state, 'Reports' in a per-stream file.
        [pscustomobject]@{ State = 'CompletedReports'; Stream = 'Reports'; Run = 'CompletedReports'; CompletedOnly = $true }
    )
}

# The value of the script variable $Name, or $null when there is none. The name
# is taken literally (no wildcard), and only the script scope is read, so a
# local of the same name in a calling function is not used.
function Get-ResumeStateRunList
{
    param([Parameter(Mandatory = $true)][string]$Name)
    $Variable = $ExecutionContext.SessionState.PSVariable.Get('script:' + $Name)
    if ($null -eq $Variable) { return $null }
    return $Variable.Value
}

# True for a per-id record: an object with an Id.
function Test-ResumeStateRecord
{
    param([object]$Item)
    return ($null -ne $Item -and $Item -isnot [string] -and $Item -isnot [ValueType] -and $null -ne $Item.PSObject.Properties['Id'])
}

# The lists with entries in a per-stream state file ($State, as
# Read-StreamResumeStateFile returns it) that this version does not keep: keys
# holding a list other than the Stream names of Get-ResumeStateRecordLists.
function Get-StreamStateUntrackedLists
{
    param([object]$State)
    if ($null -eq $State) { return @() }
    $Tracked = @(Get-ResumeStateRecordLists | ForEach-Object { $_.Stream })
    return @($State.PSObject.Properties | Where-Object {
            $Tracked -notcontains $_.Name -and $null -ne $_.Value -and $_.Value -isnot [string] -and
            $_.Value -is [System.Collections.IEnumerable] -and @($_.Value | Where-Object { $null -ne $_ }).Count -gt 0
        } | ForEach-Object { $_.Name })
}

# The ids among $Ids whose record in the resume state file on disk is not the
# one this run holds. Compared: whether the id is completed ($CompletedIds
# against CompletedSubscriptionIds), then, as whole records, every list of
# per-id records that this version keeps (Get-ResumeStateRecordLists: the retry
# list $FailedAttempts, and each other list from its script variable) or that
# the file holds (records with an Id). A list the file does not have, or the
# run does not keep, reads as none on that side, so a record on only one side is
# a mismatch. Lists marked CompletedOnly are compared for the ids this run holds
# as completed, every other list for every id. Each list is indexed by id once,
# the last record winning, as each writer lets it. Every id comes back when the
# file is missing, cannot be read or is for another tenant. Read before
# per-stream state files are deleted, so they are deleted only once the resume
# state holds every record they gave as this run holds it.
function Get-ResumeStateRecordMismatch
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Tenant,
        # [object]: a one-item list arrives as a bare string or object.
        [object]$Ids,
        [object]$CompletedIds,
        [object]$FailedAttempts
    )
    $Wanted = @($Ids | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    if ($Wanted.Count -eq 0) { return @() }
    try
    {
        $OnDisk = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch
    {
        return $Wanted
    }
    if ($OnDisk -isnot [System.Management.Automation.PSCustomObject]) { return $Wanted }
    # A key the file does not have reads as none.
    $Key = { param($Name) $Prop = $OnDisk.PSObject.Properties[$Name]; if ($null -ne $Prop) { $Prop.Value } }
    if ([string](& $Key 'TenantID') -ne $Tenant) { return $Wanted }
    $OnDiskCompleted = [System.Collections.Generic.HashSet[string]]::new([string[]]@(& $Key 'CompletedSubscriptionIds' | Where-Object { $_ } | ForEach-Object { [string]$_ }))
    $RunCompleted = [System.Collections.Generic.HashSet[string]]::new([string[]]@($CompletedIds | Where-Object { $_ } | ForEach-Object { [string]$_ }))
    $Index = {
        param($List)
        $ById = @{}
        foreach ($Item in @($List)) { if (Test-ResumeStateRecord -Item $Item) { $ById[[string]$Item.Id] = $Item } }
        $ById
    }
    # The record lists to compare, by their key in the resume state file.
    $Lists = [ordered]@{}
    foreach ($Entry in @(Get-ResumeStateRecordLists))
    {
        if ($Entry.State -eq 'CompletedSubscriptionIds') { continue }
        $RunList = if ($Entry.Run -eq 'FailedAttempts') { $FailedAttempts } else { Get-ResumeStateRunList -Name $Entry.Run }
        $Lists[$Entry.State] = [pscustomobject]@{ Run = $RunList; CompletedOnly = [bool]$Entry.CompletedOnly }
    }
    foreach ($Prop in @($OnDisk.PSObject.Properties))
    {
        if ($Prop.Name -eq 'CompletedSubscriptionIds' -or $Lists.Contains($Prop.Name)) { continue }
        if (@($Prop.Value | Where-Object { Test-ResumeStateRecord -Item $_ }).Count -gt 0)
        {
            $Lists[$Prop.Name] = [pscustomobject]@{ Run = $null; CompletedOnly = $false }
        }
    }
    $Mismatch = [System.Collections.Generic.List[string]]::new()
    foreach ($Id in $Wanted)
    {
        if ($OnDiskCompleted.Contains($Id) -ne $RunCompleted.Contains($Id)) { $Mismatch.Add($Id) }
    }
    foreach ($Name in @($Lists.Keys))
    {
        $RunById = & $Index $Lists[$Name].Run
        $DiskById = & $Index (& $Key $Name)
        foreach ($Id in $Wanted)
        {
            if ($Mismatch.Contains($Id)) { continue }
            if ($Lists[$Name].CompletedOnly -and -not $RunCompleted.Contains($Id)) { continue }
            $InRun = $RunById.ContainsKey($Id)
            $OnFile = $DiskById.ContainsKey($Id)
            if (-not $InRun -and -not $OnFile) { continue }
            if ($InRun -ne $OnFile -or (ConvertTo-ResumeRecordText -Record $RunById[$Id]) -ne (ConvertTo-ResumeRecordText -Record $DiskById[$Id])) { $Mismatch.Add($Id) }
        }
    }
    return @($Mismatch | Sort-Object -Unique)
}

# A per-stream state file holding a list this version does not keep
# (Get-StreamStateUntrackedLists) is not deleted where the others are: its
# completed and failed subscriptions were used, and the file is renamed in place
# to <name>.unused-<UTC time> (with -2, -3 and so on added when that name is
# taken) with a warning naming the list, kept for
# inspection. That name ends neither in '.json' nor matches
# Get-StreamResumeStateFiles, so no run reads it, and it stays a dot-file in the
# inventory root, which no zip step takes. $Files are file objects or paths.
# Returns { Left = the paths of the other files; Moved = @({ Name; MovedTo;
# Lists }); NotMoved = the paths that could not be renamed }.
function Move-UntrackedStreamStateFiles
{
    param([object]$Files, [datetime]$Now = [datetime]::UtcNow)
    $Left = @()
    $Moved = @()
    $NotMoved = @()
    foreach ($File in @($Files | Where-Object { $null -ne $_ }))
    {
        $Path = if ($File -is [string]) { $File } else { $File.FullName }
        $Lists = @(Get-StreamStateUntrackedLists -State (Read-StreamResumeStateFile -Path $Path))
        if ($Lists.Count -eq 0) { $Left += $Path; continue }
        $Name = Split-Path -Path $Path -Leaf
        # The time in the invariant culture: the Gregorian date on every host.
        $Base = '{0}.unused-{1}' -f $Name, $Now.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)
        # A second move in the same second, or a name an earlier run left, must
        # not make the rename fail: up to 100 names are tried, as
        # Move-UnreadableStreamStateFile does.
        $Dir = Split-Path -Path $Path -Parent
        $MovedTo = $Base
        $N = 1
        while ($null -ne $MovedTo -and (Test-Path -LiteralPath (Join-Path $Dir $MovedTo)))
        {
            $N++
            $MovedTo = if ($N -le 100) { '{0}-{1}' -f $Base, $N } else { $null }
        }
        $Lead = 'WARNING: The per-stream state file {0} holds records this version does not keep ({1}); its completed and failed subscriptions were used.' -f $Name, ($Lists -join ', ')
        try
        {
            if ($null -eq $MovedTo) { throw ('every name from {0} to {0}-100 is taken' -f $Base) }
            Rename-Item -LiteralPath $Path -NewName $MovedTo -ErrorAction Stop
            Write-Host ('{0} It was moved aside to {1}.' -f $Lead, $MovedTo) -ForegroundColor Yellow
            $Moved += [pscustomobject]@{ Name = $Name; MovedTo = $MovedTo; Lists = $Lists }
        }
        catch
        {
            Write-Host ('{0} It could not be moved aside ({1}), so a later -Resume reads it again.' -f $Lead, $_.Exception.Message) -ForegroundColor Yellow
            $NotMoved += $Path
        }
    }
    return [pscustomobject]@{ Left = $Left; Moved = $Moved; NotMoved = $NotMoved }
}

# Take the completed records of $Ids (their ids in Completed and their report
# records in Reports) out of the per-stream state files $Files, in place. Used
# when a run puts completed subscriptions back on the retry list while a
# per-stream file it folded in at startup still lists them as completed and
# could not be removed: a later -Resume folds that completion in again, skips
# the subscription again and stops the same way. Each file is rewritten with a
# temp file and one rename; when that fails the file is removed instead. Each
# file is read back after, and every one that still lists an id comes back as a
# path in the result, with a warning that names it (the caller says what to do
# by hand). Files that are gone, or that hold none of the ids, are left alone.
function Clear-StreamStateCompletions
{
    param([object]$Files, [object]$Ids)
    $Wanted = @($Ids | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $Stuck = [System.Collections.Generic.List[string]]::new()
    if ($Wanted.Count -eq 0) { return @() }
    $Holds = {
        param($Obj)
        $InCompleted = @(@($Obj.Completed) | Where-Object { $Wanted -contains [string]$_ }).Count
        $InReports = if ($Obj.PSObject.Properties['Reports']) { @(@($Obj.Reports) | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Id'] -and $Wanted -contains [string]$_.Id }).Count } else { 0 }
        ($InCompleted + $InReports) -gt 0
    }
    foreach ($File in @($Files | Where-Object { $null -ne $_ }))
    {
        $Path = if ($File -is [System.IO.FileSystemInfo]) { $File.FullName } else { [string]$File }
        if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { continue }
        $Obj = Read-StreamResumeStateFile -Path $Path
        if ($null -ne $Obj -and -not (& $Holds $Obj)) { continue }
        $Reason = $null
        try
        {
            if ($null -eq $Obj) { throw 'it can no longer be read' }
            $Obj.Completed = @(@($Obj.Completed) | Where-Object { $Wanted -notcontains [string]$_ })
            if ($Obj.PSObject.Properties['Reports']) { $Obj.Reports = @(@($Obj.Reports) | Where-Object { $null -ne $_ -and -not ($_.PSObject.Properties['Id'] -and $Wanted -contains [string]$_.Id) }) }
            Write-RdaTextFile -Path "$Path.tmp" -Text ($Obj | ConvertTo-Json -Depth 6)
            [System.IO.File]::Move("$Path.tmp", $Path, $true)
        }
        catch
        {
            $Reason = $_.Exception.Message
            try { Remove-ResumeStateTempPath -Path "$Path.tmp" } catch { $null = $_ }
        }
        $After = if (Test-Path -LiteralPath $Path -PathType Leaf) { Read-StreamResumeStateFile -Path $Path } else { $false }
        if ($After -is [bool]) { continue }
        if ($null -ne $After -and -not (& $Holds $After)) { continue }
        # The rewrite failed: removing the file takes its records away too.
        try { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop } catch { if ([string]::IsNullOrEmpty($Reason)) { $Reason = $_.Exception.Message } }
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { continue }
        if ([string]::IsNullOrEmpty($Reason)) { $Reason = 'it still lists them after the rewrite' }
        Write-Host ('WARNING: Could not take the completed records out of the per-stream state file {0}: {1}' -f (Split-Path -Path $Path -Leaf), $Reason) -ForegroundColor Yellow
        $Stuck.Add($Path)
    }
    return $Stuck.ToArray()
}

# Delete per-stream state files ($Files, the ids they hold records for in $Ids)
# once the resume state file on disk holds those records as this run holds
# them (Get-ResumeStateRecordMismatch); each removal is checked
# (Remove-StreamStateFiles), and the resume state file is kept while one is
# left. A file holding a list this version does not keep is renamed aside
# instead (Move-UntrackedStreamStateFiles); -Moved, when given, collects those.
# Otherwise keep them all, with a warning naming them, so a later -Resume folds
# them in again and nothing is lost. That holds while the resume state file
# holds this run's id ($RunId, the script's when not given), and while no
# resume state file is there (the next run then starts from these files); when
# a file is there that does not hold that id (its write failed from the start
# of the run), a later -Resume does not read these files, and the warning says
# so. Used for the files a run folded in at
# startup when it keeps the resume state or ends early, and for the files of a
# parallel run's streams at its end-of-run merge ($Source says which, for the
# warning). Returns the paths left on disk.
function Invoke-FoldedStreamStateCleanup
{
    param(
        [object]$Files,
        [Parameter(Mandatory = $true)][string]$ResumeStateFile,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [object]$Ids,
        [object]$CompletedIds,
        [object]$FailedAttempts,
        [string]$Source = 'this run read at startup',
        [System.Collections.Generic.List[object]]$Moved,
        [string]$RunId
    )
    if (-not $PSBoundParameters.ContainsKey('RunId')) { $RunId = [string](Get-ResumeStateRunList -Name 'RunId') }
    $Left = @($Files | Where-Object { $null -ne $_ -and (Test-Path -LiteralPath $_.FullName -PathType Leaf) })
    if ($Left.Count -eq 0) { return @() }
    $NotHeld = @(Get-ResumeStateRecordMismatch -Path $ResumeStateFile -Tenant $Tenant -Ids $Ids -CompletedIds $CompletedIds -FailedAttempts $FailedAttempts)
    if ($NotHeld.Count -gt 0)
    {
        $StateName = Split-Path -Path $ResumeStateFile -Leaf
        $Names = @($Left | ForEach-Object { $_.Name }) -join ', '
        if (-not (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) -or [string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $Tenant) -eq [string]$RunId)
        {
            Write-Host ("WARNING: The resume state file {0} could not be written or read back with every record of the per-stream state files {1}, so they are kept and a later -Resume reads them again: {2}" -f $StateName, $Source, $Names) -ForegroundColor Yellow
        }
        else
        {
            Write-Host ("WARNING: The resume state file {0} could not be written or read back with every record of the per-stream state files {1}, so they are kept: {2}. The resume state file does not hold this run's id. When an earlier run's resume state file is there, a later run that continues that run does not use them and moves them aside, so it may not see what this run completed or failed. Once the file can be written, start the next run with -Fresh." -f $StateName, $Source, $Names) -ForegroundColor Yellow
        }
        return @($Left | ForEach-Object { $_.FullName })
    }
    $Untracked = Move-UntrackedStreamStateFiles -Files $Left
    if ($null -ne $Moved) { foreach ($Item in @($Untracked.Moved)) { $Moved.Add($Item) } }
    return @($Untracked.NotMoved) + @(Remove-StreamStateFiles -StreamFiles @($Untracked.Left) -StateFile $ResumeStateFile)
}

# The retry-list entries ($FailedAttempts) of the subscriptions the up-front
# role check ($Decision) skipped because the identity has no read role on them
# (State NoAccess), and the list without them: { FailedAttempts; Removed }. A
# check that could not finish, or answers that disagree, keep their entries
# (Add-RoleCheckRetryAttempts).
function Remove-NoRoleRetryAttempts
{
    param([object]$FailedAttempts, $Decision)
    $NoRoleIds = @(if ($null -ne $Decision) { @($Decision.Inaccessible) | Where-Object { $null -ne $_ -and [string]$_.State -eq 'NoAccess' } | ForEach-Object { [string]$_.Id } })
    $List = @($FailedAttempts | Where-Object { $null -ne $_ })
    return [pscustomobject]@{
        FailedAttempts = @($List | Where-Object { $NoRoleIds -notcontains [string]$_.Id })
        Removed        = @($List | Where-Object { $NoRoleIds -contains [string]$_.Id })
    }
}

# The subscriptions the up-front role check skipped for a cause that can pass
# on a later run: the check could not finish (Unknown), or the two answers
# disagree while a role change takes effect (Disagree). Each one is put on the
# retry list with its reason and its count of failed runs as it was (0 for a
# new entry), and taken off the completed list, so the resume state is kept and
# -Resume and -ResumeFailedOnly check it again, as for any failed subscription:
# it stays on the list, with its run count and reason, until a later run
# collects it. The failed run is counted only once the run starts collecting
# (Add-RoleCheckRunCount), so a start that stops while it sets up counts none. A
# subscription skipped for a missing role is not added: it needs Reader first.
# Pure; the caller persists. Returns { FailedAttempts; CompletedIds; Added }.
function Add-RoleCheckRetryAttempts
{
    param([object]$FailedAttempts, [object]$CompletedIds, $Decision)
    $Added = @(if ($null -ne $Decision) { @($Decision.Inaccessible) | Where-Object { $null -ne $_ -and @('Unknown', 'Disagree') -contains [string]$_.State } })
    $List = @($FailedAttempts | Where-Object { $_ })
    foreach ($Skip in $Added)
    {
        $List = @(Set-FailedAttemptReason -Existing $List -Id ([string]$Skip.Id) -Name ([string]$Skip.Name) -Reason ('skipped by the up-front role check: {0}' -f $Skip.Reason) -AtLeast 0)
    }
    $AddedIds = @($Added | ForEach-Object { [string]$_.Id })
    return [pscustomobject]@{
        FailedAttempts = $List
        CompletedIds   = @(@($CompletedIds) | Where-Object { $_ -and $AddedIds -notcontains [string]$_ })
        Added          = $Added
    }
}

# One more failed run for each subscription the up-front role check put on the
# retry list this run ($Added, from Add-RoleCheckRetryAttempts), counted when
# the run starts collecting: the caller does it with the run's record
# (Write-StartOfRunId), after every setup stop. A start that stops while it sets
# up (a setup stop, an up-front check that stops the run, Ctrl+C) collected
# nothing, so it counts nothing; a subscription whose check fails on every run
# that collects still reaches the retry limit. An entry the list does not hold
# is skipped. Pure; the caller persists.
function Add-RoleCheckRunCount
{
    param([object]$FailedAttempts, [object]$Added)
    $List = @($FailedAttempts | Where-Object { $_ })
    foreach ($Skip in @(@($Added) | Where-Object { $null -ne $_ }))
    {
        $Entry = @($List | Where-Object { [string]$_.Id -eq [string]$Skip.Id }) | Select-Object -First 1
        if ($null -eq $Entry) { continue }
        $List = @(Add-FailedAttempt -Existing $List -Id ([string]$Entry.Id) -Name ([string]$Entry.Name) -Reason ([string]$Entry.Reason))
    }
    return $List
}

# The start of collecting, the same in each of the three ways the run collects:
# the role check's failed runs are counted (Add-RoleCheckRunCount), the run's
# record is written (Write-StartOfRunId), and the counted list is saved when the
# check put any subscription on the retry list. Returns the retry list.
# A run that starts over for the age of the unfinished run held that run's files
# until here ($EarlierRunHeld). It writes its whole state in one write, and only
# once the file holds it are that run's per-stream files removed, so a stop
# between the two loses no record of either run. When one of them cannot be
# removed, that run's files are put back as they were ($Before).
function Start-RunCollection
{
    param([string]$Path, [string]$Tenant, [object]$Record, [string[]]$Ids = @(), [object]$FailedAttempts, [object]$Reports, [object]$RoleCheckAdded)
    $List = @(Add-RoleCheckRunCount -FailedAttempts $FailedAttempts -Added $RoleCheckAdded)
    $Held = [bool](Get-ResumeStateRunList -Name 'EarlierRunHeld')
    $Before = if ($Held) { Get-ReplacedStateFile -Path $Path }
    $script:EarlierRunHeld = $false
    Write-StartOfRunId -Path $Path -Tenant $Tenant -Record $Record -Ids $Ids -FailedAttempts $List -Reports $Reports -WithLists:$Held
    if (@(@($RoleCheckAdded) | Where-Object { $null -ne $_ }).Count -gt 0) { Save-CompletedSubscriptionIds -Path $Path -Tenant $Tenant -Ids $Ids -FailedAttempts $List -Reports $Reports }
    if ($Held) { Remove-ReplacedStreamStateFiles -Path $Path -Tenant $Tenant -Record $Record -FailedAttempts $List -Before $Before }
    return $List
}

# One resume state file of the unfinished run as it is on disk, so it can be put
# back (Restore-ReplacedStateFile): { Path, Bytes, WrittenAt }, Bytes being $null
# when there is no such file. A file that cannot be read stops the run here, with
# nothing changed.
function Get-ReplacedStateFile
{
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return [pscustomobject]@{ Path = $Path; Bytes = $null; WrittenAt = $null } }
    try { return [pscustomobject]@{ Path = $Path; Bytes = [System.IO.File]::ReadAllBytes($Path); WrittenAt = [System.IO.File]::GetLastWriteTimeUtc($Path) } }
    catch
    {
        Write-Host ("ERROR: Could not read the resume state file {0} of an earlier run: {1}. Fix the cause, then run again. Nothing was collected (exit 1)." -f $Path, $_.Exception.InnerException.Message) -ForegroundColor Red
        Exit-Wrapper -Code 1
    }
}

# Puts files of the unfinished run back as Get-ReplacedStateFile read them, each
# through a temporary file, so none is ever cut short; a file that was not there is
# removed. Returns $true when every one is back.
function Restore-ReplacedStateFile
{
    param([object[]]$Files)
    $Back = $true
    foreach ($File in @($Files | Where-Object { $null -ne $_ }))
    {
        try
        {
            if ($null -eq $File.Bytes) { Remove-Item -LiteralPath $File.Path -Force -ErrorAction Stop; continue }
            [System.IO.File]::WriteAllBytes($File.Path + '.tmp', $File.Bytes)
            [System.IO.File]::SetLastWriteTimeUtc($File.Path + '.tmp', $File.WrittenAt)
            [System.IO.File]::Move($File.Path + '.tmp', $File.Path, $true)
        }
        catch
        {
            $Back = $false
            Remove-ResumeStateTempPath -Path ($File.Path + '.tmp')
        }
    }
    return $Back
}

# The per-stream files of the unfinished run that this run replaces: removed once
# the resume state file on disk holds this run's id and its retry list, which has
# their entries. When it does not, the run stops here. When one cannot be removed,
# the run stops too, and that run's resume state file ($Before) and the files
# already removed are put back, so it can still be continued.
function Remove-ReplacedStreamStateFiles
{
    param([string]$Path, [string]$Tenant, [object]$Record, [object]$FailedAttempts, [object]$Before)
    $Files = @(Get-StreamResumeStateFiles -InventoryRoot (Split-Path -Path $Path -Parent) -Tenant $Tenant)
    if ($Files.Count -eq 0) { return }
    if ([string](Get-ResumeStateRunId -Path $Path -Tenant $Tenant) -ne [string]$Record.RunId -or -not (Test-ResumeStateSaved -Path $Path -Tenant $Tenant -FailedAttempts $FailedAttempts))
    {
        Write-Host ("ERROR: The resume state file {0} could not be written with the retry entries of the per-stream files of an earlier run, so they are kept. Free disk space or fix the folder, then run again. Nothing was collected (exit 1)." -f $Path) -ForegroundColor Red
        Exit-Wrapper -Code 1
    }
    $Removed = @($Before)
    foreach ($File in $Files)
    {
        try
        {
            $Copy = Get-ReplacedStateFile -Path $File.FullName
            Remove-Item -LiteralPath $File.FullName -Force -ErrorAction Stop
            $Removed += $Copy
        }
        catch
        {
            $Reason = $_.Exception.Message
            $Back = Restore-ReplacedStateFile -Files $Removed
            Write-Host ("ERROR: Could not remove the per-stream resume state file {0} of an earlier run: {1}. Remove it, then run again. Nothing was collected (exit 1)." -f $File.FullName, $Reason) -ForegroundColor Red
            if ($Back) { Write-Host "  The unfinished run is kept as it was. When another program holds the file, close that program first. To continue the unfinished run, run the same command with -Resume." -ForegroundColor Yellow }
            else { Write-Host "  The resume state of the unfinished run could not be put back, so the next run collects every subscription again." -ForegroundColor Yellow }
            Exit-Wrapper -Code 1
        }
    }
}

# Write the retry list and the completed ids into the resume state file and
# leave every other key the file holds as it is, so records other code keeps
# there survive. Writes a new file through Save-CompletedSubscriptionIds when
# there is none (or it is for another tenant or cannot be read). Same atomic
# write as Save-CompletedSubscriptionIds.
function Update-ResumeStateRetryList
{
    param([string]$Path, [string]$Tenant, [string[]]$Ids, $FailedAttempts = @())
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    # Nothing is written while the unfinished run is held, as in Save-CompletedSubscriptionIds.
    if (Get-ResumeStateRunList -Name 'EarlierRunHeld') { return }
    $State = $null
    if (Test-Path -LiteralPath $Path -PathType Leaf)
    {
        try { $State = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -ErrorAction Stop } catch { $State = $null }
    }
    if ($null -eq $State -or $State -isnot [pscustomobject] -or [string]$State.TenantID -ne $Tenant)
    {
        Save-CompletedSubscriptionIds -Path $Path -Tenant $Tenant -Ids $Ids -FailedAttempts $FailedAttempts
        return
    }
    $State | Add-Member -NotePropertyName CompletedSubscriptionIds -NotePropertyValue @($Ids) -Force
    $State | Add-Member -NotePropertyName FailedAttempts -NotePropertyValue @($FailedAttempts) -Force
    # This run's record goes into the same write, so the file never pairs this
    # run's lists with the record of the run it replaces (Add-ResumeRunRecordKeys).
    Add-ResumeRunRecordKeys -State $State -Record (Get-ResumeStateRunRecord) -Ids $Ids
    $State | Add-Member -NotePropertyName LastUpdated -NotePropertyValue (Get-Date).ToString('o') -Force
    try
    {
        # Every error stops here, a failed write of Write-RdaTextFile (a full
        # disk) too: the move below would put a cut-short file over the last
        # good one.
        $ErrorActionPreference = 'Stop'
        $TmpPath = "$Path.tmp"
        Write-RdaTextFile -Path $TmpPath -Text ($State | ConvertTo-Json -Depth 6)
        [System.IO.File]::Move($TmpPath, $Path, $true)
    }
    catch
    {
        Write-Host ("WARNING: Failed to persist resume state to {0}: $_" -f $Path) -ForegroundColor Yellow
        # As after a failed Save-CompletedSubscriptionIds: the file on disk is older than this run's lists, the
        # wrapper reads this at the end of the run, and only a later save of the whole state that reaches the
        # disk clears it (this function writes the lists and the run's record, not the whole state).
        $script:ResumeStateSaveFailed = $true
        # Only a temp file or an empty folder is removed, as in
        # Save-CompletedSubscriptionIds: a folder with content is named with
        # the command that removes it (Remove-ResumeStateTempPath).
        # Remove-Item on it would ask to confirm, which ends a run with no
        # console.
        try { Remove-ResumeStateTempPath -Path "$Path.tmp" } catch { $null = $_ }
    }
}

# Reconcile FailedAttempts entries gathered from multiple streams (plus any
# pre-existing entries) against the unified CompletedIds list.
#   - A sub that now appears in CompletedIds (any stream, or a prior run,
#     succeeded for it) is dropped entirely.
#   - Otherwise, when the same sub failed in more than one place, the entry
#     with the most recent LastFailedAt wins - so a stale failure recorded
#     before a later, more informative failure never shadows it.
# Pulled out to its own function (previously inlined) so this decision can
# be unit-tested directly instead of only via full multi-stream runs.
function Merge-FailedAttempts
{
    param(
        # [object], not [System.Collections.IEnumerable], for all three: same
        # single-element-collapse hazard as Add-/Remove-FailedAttempt. When any
        # of these lists holds exactly one item it arrives as a scalar
        # PSCustomObject/string, which is not IEnumerable and would throw a
        # parameter-transformation error. Every use below is already @()-wrapped,
        # so scalar/$null/array all normalize correctly.
        [object]$ExistingFailedAttempts,
        [object]$StreamFailedAttempts,
        [object]$CompletedIds
    )
    $CompletedIds = @($CompletedIds)
    if (@($StreamFailedAttempts).Count -eq 0)
    {
        # No new stream failures: still prune any existing entry whose sub
        # now appears in CompletedIds (a different stream succeeded for it).
        return @($ExistingFailedAttempts | Where-Object { $_ -and -not ($CompletedIds -contains $_.Id) })
    }
    $Merged = @($ExistingFailedAttempts) + @($StreamFailedAttempts)
    $ById = $Merged | Where-Object { $_ } | Group-Object -Property Id
    $Reconciled = @()
    foreach ($g in $ById)
    {
        if ($CompletedIds -contains $g.Name) { continue }
        $Best = $g.Group | Sort-Object -Property @{Expression = { [datetime]($_.LastFailedAt) } } -Descending | Select-Object -First 1
        $Reconciled += $Best
    }
    return $Reconciled
}

# For the start-up folds of recovered state (a kept per-stream file, a state put
# aside as not saved): the entries are counts of failed runs that only grow, so
# per sub the one with the most failed runs wins, and the time only breaks a tie
# (a clock moved back cannot undo a counted run). An entry for a completed id is
# dropped, as Merge-FailedAttempts does.
function Merge-RecoveredFailedAttempts
{
    param([object]$ExistingFailedAttempts, [object]$RecoveredFailedAttempts, [object]$CompletedIds)
    $Done = @(@($CompletedIds) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $Result = @()
    foreach ($g in @(@(@($ExistingFailedAttempts) + @($RecoveredFailedAttempts)) | Where-Object { $_ } | Group-Object -Property Id))
    {
        if ($Done -contains [string]$g.Name) { continue }
        $Result += $g.Group | Sort-Object -Property @{ Expression = { Get-FailedAttemptCount -Entry $_ } ; Descending = $true }, @{ Expression = { try { [datetime]$_.LastFailedAt } catch { [datetime]::MinValue } } ; Descending = $true } | Select-Object -First 1
    }
    return $Result
}

# The eligible subscriptions that no run has completed and that are not on the
# retry list: after an interrupted run, the ones it never reached.
# -ResumeFailedOnly retries only the retry list, so it does not collect these;
# -Resume does. A subscription the up-front access check skipped as not readable
# (-NotReadableIds) is left out: the run that skipped it already listed it, and
# a later run checks it again.
function Get-NotCollectedSubscriptions
{
    param([object]$Eligible, [object]$CompletedIds, [object]$RetryIds, [object]$NotReadableIds)
    $Done = @(@($CompletedIds) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $Retry = @(@($RetryIds) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $NotReadable = @(@($NotReadableIds) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    return @(@($Eligible) | Where-Object { $null -ne $_ -and $Done -notcontains [string]$_.Id -and $Retry -notcontains [string]$_.Id -and $NotReadable -notcontains [string]$_.Id })
}

# Name the subscriptions Get-NotCollectedSubscriptions returned on a
# -ResumeFailedOnly run, which keeps the resume state for them. Prints nothing
# for an empty list. -FreshCommand: a run that continues this one is not safe
# (Get-ContinueUnsafe), so the way named is that new run. -StateNotSaved: a
# save of the resume state failed in this run and no state file is there, so
# the second line says that in place of naming a kept file.
function Write-NotCollectedSummary
{
    param([object]$NotCollected, [string]$ResumeStateFile, [string]$FreshCommand = '', [switch]$StateNotSaved)
    $List = @(@($NotCollected) | Where-Object { $null -ne $_ })
    if ($List.Count -eq 0) { return }
    Write-Host ("Not Collected:           {0} ({1}) - no run has completed these and -ResumeFailedOnly retries only the retry list" -f $List.Count, (@($List | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Yellow
    if ($StateNotSaved) { Write-Host 'Resume State:            not saved (see the WARNING above); fix its cause, then:' -ForegroundColor Yellow }
    else { Write-Host ("Resume State:            {0} (kept)" -f $ResumeStateFile) -ForegroundColor Yellow }
    if ($FreshCommand) { Write-Host ("Start a new run to collect them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow }
    # Not 'with -Resume' alone: the same command plus -Resume is still a
    # -ResumeFailedOnly run, which leaves them out again.
    else { Write-Host "Run the same command without -ResumeFailedOnly, with -Resume, to collect them; it skips the subscriptions already completed, and one that is still without a read role is named and not collected." -ForegroundColor Yellow }
}

# The number of failed runs a retry-list entry records (its Attempts): one more
# for each run that failed the subscription, removed when it completes. 0 is a
# subscription on the retry list that no run has failed: its stream did not
# start (Add-FailedAttempt -NotCounted), its role check was put on the list by a
# start that stopped while it set up (Add-RoleCheckRetryAttempts), its stream
# ended without reaching it, or its earlier report could not be carried. An entry without a
# whole number of at least 0 there (written by hand, or damaged) counts as one
# failed run, so it is retried as before instead of stopping the run.
function Get-FailedAttemptCount
{
    param([object]$Entry)
    $Count = 0
    # Read only when it is there, so an entry without it counts as one under
    # Set-StrictMode too.
    if ($null -ne $Entry -and $Entry.PSObject.Properties['Attempts'] -and [int]::TryParse([string]$Entry.Attempts, [ref]$Count) -and $Count -ge 0) { return $Count }
    return 1
}

# The retry-list entries of the subscriptions that failed $RetryLimit runs in a
# row. A run that continues the unfinished run (with or without -Resume) and
# -ResumeFailedOnly do not collect these unless the run has -RetryLimitReached;
# a new run (Resolve-RunStart chooses New: -Fresh, or, with neither -Resume nor
# -ResumeFailedOnly, an unfinished run past -ResumeMaxAgeDays or whose start
# time cannot be read or is more than a day ahead) still does. A run that completes one takes it
# off the retry list.
function Get-RetryLimitedAttempts
{
    param([object]$FailedAttempts)
    $RetryLimit = 3
    return @(@($FailedAttempts) | Where-Object { $null -ne $_ -and (Get-FailedAttemptCount -Entry $_) -ge $RetryLimit })
}

# Says once in a run that its failures log cannot be written: $true as the answer, which
# the caller keeps and gives back as -Said, so later writes that fail say nothing more.
function Write-FailuresLogWarning
{
    param([string]$Path, [string]$Reason, [bool]$Said)
    if (-not $Said) { Write-Host ('WARNING: the log {0} could not be written in full ({1}). The console names each failure too. This is said once.' -f $Path, $Reason) -ForegroundColor Yellow }
    return $true
}

# The printed command that continues the unfinished run and also collects the
# subscriptions past the retry limit (-RetryLimitReached): -Resume, so it
# continues the run even past -ResumeMaxAgeDays, and the run's settings.
function Get-RetryLimitReachedCommand
{
    param([string]$TenantID, [System.Collections.IDictionary]$Settings)
    return (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume -RetryLimitReached' -Settings $Settings)
}

# The lines under the wrapper's FAILED (consumption) banner: the command that
# collects each such subscription again. It is on the retry list, so a run that
# continues this one collects it again and carries the other reports into a
# new consolidated zip; -ResumeFailedOnly collects only the retry list and
# carries no other report. One that has now failed $RetryLimit runs in a row
# is not collected by a run that continues this one, so it is named apart with
# the -RetryLimitReached command, as Write-RetryLimitSummary names it. Each
# command carries the run's settings ($Settings, Get-RunDataSettings).
function Get-ConsumptionFailedAdvice
{
    param([object[]]$Entries, [object]$FailedAttempts, [string]$TenantID, [System.Collections.IDictionary]$Settings, [switch]$FreshOnly)
    $List = @(Get-ConsumptionIncompleteEntries -Entries $Entries)
    # -FreshOnly: a run that continues this one is not safe (Get-ContinueUnsafe).
    if ($FreshOnly)
    {
        if ($List.Count -eq 0) { return @() }
        return @(
            ('To collect {0} again, start a new run ({1}):' -f (@($List | ForEach-Object { $_.Name }) -join ', '), (Get-FreshOnlyReason))
            ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $Settings))
        )
    }
    $LimitIds = @(Get-RetryLimitedAttempts -FailedAttempts $FailedAttempts | ForEach-Object { [string]$_.Id })
    $Retried = @($List | Where-Object { $LimitIds -notcontains [string]$_.Id })
    $AtLimit = @($List | Where-Object { $LimitIds -contains [string]$_.Id })
    $Lines = @()
    if ($Retried.Count -gt 0)
    {
        $Lines += ('On the retry list, so a run that continues this one collects {0} again and carries the other reports into a new consolidated zip:' -f (@($Retried | ForEach-Object { $_.Name }) -join ', '))
        $Lines += ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $Settings))
        $Lines += 'A subscription that fails 3 runs in a row is not collected again by a run that continues this one (Retry Limit Reached), unless the run has -RetryLimitReached.'
    }
    if ($AtLimit.Count -gt 0)
    {
        $Lines += ('{0} failed 3 runs in a row (Retry Limit Reached), so a run that continues this one does not collect {1} again without -RetryLimitReached; to try again, keeping what the unfinished run completed, run (or start a new run with -Fresh, which collects everything this run covers again):' -f (@($AtLimit | ForEach-Object { $_.Name }) -join ', '), $(if ($AtLimit.Count -eq 1) { 'it' } else { 'them' }))
        $Lines += ('  ' + (Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $Settings))
        $Lines += ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $Settings))
    }
    return $Lines
}

# Name the retry-list entries Get-RetryLimitedAttempts returned at the end of a
# run, with their count and last reason, as incomplete. Prints nothing for an
# empty list. Each command carries the run's settings ($Settings).
function Write-RetryLimitSummary
{
    param([object]$RetryLimited, [string]$TenantID, [string[]]$ExcludedIds = @(), [string[]]$NotListedIds = @(), [string[]]$NotReadableIds = @(), [System.Collections.IDictionary]$Settings, [switch]$FreshOnly)
    $List = @(@($RetryLimited) | Where-Object { $null -ne $_ })
    if ($List.Count -eq 0) { return }
    Write-Host ("Retry Limit Reached:     {0} ({1}) - incomplete; a run that continues this one (with or without -Resume) and -ResumeFailedOnly do not collect these without -RetryLimitReached" -f $List.Count, (@($List | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Yellow
    foreach ($Entry in $List)
    {
        Write-Host ("  - {0} ({1}): failed {2} runs in a row; last reason: {3}" -f $Entry.Name, $Entry.Id, (Get-FailedAttemptCount -Entry $Entry), $Entry.Reason) -ForegroundColor Yellow
    }
    # A subscription that can never be collected would keep every run at exit
    # 2, so the way to start over is named for all of them.
    # The run's own state files (Get-ResumeStateScope): a -SubscriptionID run's name one subscription, and a
    # -Service run's are its own, apart from a run of every collector.
    $OneSub = if ($null -ne $Settings -and $Settings.Contains('SubscriptionID')) { [string]$Settings['SubscriptionID'] } else { '' }
    $OneService = [string[]]@(if ($null -ne $Settings -and $Settings.Contains('Service')) { @($Settings['Service']) })
    $StartOverWhat = if ([string]::IsNullOrWhiteSpace($OneSub)) { 'collects every subscription' } else { 'collects that subscription again' }
    Write-Host ("  To start over with an empty retry list instead, delete the resume state files {0} in the inventory folder: the next run {1}." -f (Get-ResumeStateFileNames -Scope (Get-ResumeStateScope -Tenant $TenantID -SubscriptionID $OneSub -Service $OneService)), $StartOverWhat) -ForegroundColor Yellow
    # -FreshOnly: a run that continues this one is not safe (Get-ContinueUnsafe),
    # so the one way named is a new run, with -IncludeDisabled when one of them
    # is not Enabled.
    if ($FreshOnly)
    {
        $FreshSettings = [ordered]@{}
        if ($null -ne $Settings) { foreach ($Name in @($Settings.Keys)) { $FreshSettings[$Name] = $Settings[$Name] } }
        if (@($List | Where-Object { @($ExcludedIds) -contains [string]$_.Id }).Count -gt 0) { $FreshSettings['IncludeDisabled'] = $true }
        # The new run skips one missing from the listing, or one the access check
        # skips, as this run did: what to fix first comes before the command.
        $NotListed = @($List | Where-Object { @($NotListedIds) -contains [string]$_.Id })
        if ($NotListed.Count -gt 0)
        {
            Write-Host ("  {0} not in the subscription list, which came back with warnings or errors (printed at the start of the run). Fix those until 'Get-AzSubscription -TenantId {1}' lists the tenant without them, then start the new run below." -f ((@($NotListed | ForEach-Object { $_.Name }) -join ', ') + $(if ($NotListed.Count -eq 1) { ' is' } else { ' are' })), $TenantID) -ForegroundColor Yellow
        }
        $NotReadable = @($List | Where-Object { @($NotReadableIds) -contains [string]$_.Id -and @($NotListedIds) -notcontains [string]$_.Id })
        if ($NotReadable.Count -gt 0)
        {
            Write-Host ("  {0} skipped by the access check at the start of this run (the reason and the fix are printed there). Fix that first: the new run below skips {1} too until the check passes." -f ((@($NotReadable | ForEach-Object { $_.Name }) -join ', ') + $(if ($NotReadable.Count -eq 1) { ' was' } else { ' were' })), $(if ($NotReadable.Count -eq 1) { 'it' } else { 'them' })) -ForegroundColor Yellow
        }
        Write-Host ("  To try them again, start a new run ({0}), for example:" -f (Get-FreshOnlyReason)) -ForegroundColor Yellow
        Write-Host ('    ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $FreshSettings)) -ForegroundColor Yellow
        return
    }
    # A subscription missing from a listing that came back with warnings or
    # errors is kept until a complete listing: no run can tell whether it is
    # gone (then the run drops it) or only hidden (then a run with
    # -RetryLimitReached, or a new run, collects it), so the advice is to fix
    # the listing first. The command is the -RetryLimitReached one: a run that
    # continues this one leaves a listed one past the limit out without it.
    $NotListed = @($List | Where-Object { @($NotListedIds) -contains [string]$_.Id })
    if ($NotListed.Count -gt 0)
    {
        Write-Host ("  {0} not in the subscription list, which came back with warnings or errors (printed at the start of the run). Fix those until 'Get-AzSubscription -TenantId {1}' lists the tenant without them, then run again: the run drops a subscription that is gone from the retry list, and collects one that is listed again, for example:" -f ((@($NotListed | ForEach-Object { $_.Name }) -join ', ') + $(if ($NotListed.Count -eq 1) { ' is' } else { ' are' })), $TenantID) -ForegroundColor Yellow
        Write-Host ('    ' + (Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $Settings)) -ForegroundColor Yellow
    }
    $List = @($List | Where-Object { @($NotListedIds) -notcontains [string]$_.Id })
    if ($List.Count -eq 0) { return }
    # A subscription this run's access check skipped stays out of every run until
    # the check passes for it, so the advice names that first. Such an entry is
    # one whose check could not finish or whose two answers disagree; one with no
    # read role was taken off the retry list by the check.
    $NotReadable = @($List | Where-Object { @($NotReadableIds) -contains [string]$_.Id })
    if ($NotReadable.Count -gt 0)
    {
        Write-Host ("  {0} skipped by the access check at the start of this run (the reason and the fix are printed there). Once the check passes for {1}, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed; or start a new run with -Fresh), for example:" -f ((@($NotReadable | ForEach-Object { $_.Name }) -join ', ') + $(if ($NotReadable.Count -eq 1) { ' was' } else { ' were' })), $(if ($NotReadable.Count -eq 1) { 'it' } else { 'them' })) -ForegroundColor Yellow
        Write-Host ('    ' + (Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $Settings)) -ForegroundColor Yellow
    }
    $List = @($List | Where-Object { @($NotReadableIds) -notcontains [string]$_.Id })
    if ($List.Count -eq 0) { return }
    # A subscription that is not Enabled is left out of every run without
    # -IncludeDisabled, so the advice for it adds that switch.
    $NotEnabled = @($List | Where-Object { @($ExcludedIds) -contains [string]$_.Id })
    if ($NotEnabled.Count -gt 0)
    {
        $WithDisabled = [ordered]@{}
        if ($null -ne $Settings) { foreach ($Name in @($Settings.Keys)) { $WithDisabled[$Name] = $Settings[$Name] } }
        $WithDisabled['IncludeDisabled'] = $true
        Write-Host ("  To try them again, continue this run with -Resume -RetryLimitReached; {0} not Enabled, so add -IncludeDisabled, for example:" -f ((@($NotEnabled | ForEach-Object { $_.Name }) -join ', ') + $(if ($NotEnabled.Count -eq 1) { ' is' } else { ' are' }))) -ForegroundColor Yellow
        Write-Host ('    ' + (Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $WithDisabled)) -ForegroundColor Yellow
        return
    }
    # Scope-neutral wording (fail-safe rule): it reads right for a run of the
    # tenant and for a -SubscriptionID run, so no text is chosen per kind of run.
    Write-Host "  To try them again, keeping what the unfinished run completed and its reports (anything not done yet is collected too), continue this run with -Resume -RetryLimitReached (or start a new run with -Fresh, which collects everything this run covers again), for example:" -ForegroundColor Yellow
    Write-Host ('    ' + (Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $Settings)) -ForegroundColor Yellow
}

# The subscriptions of the run's completed list ($CompletedIds) whose report
# is not in this run's consolidated zip ($InZipIds). A -ResumeFailedOnly run
# collects only the retry list and carries no earlier report into its zip, so
# while this list is not empty the run's consolidated zip with every report is
# owed: the run keeps the resume state and exits 2, and a run that continues
# it carries these reports into a new consolidated zip.
function Get-ZipOwedSubscriptionIds
{
    param([object[]]$CompletedIds = @(), [object[]]$InZipIds = @())
    $InZip = @(@($InZipIds) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ })
    return @(@($CompletedIds) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ } | Where-Object { $InZip -notcontains $_ } | Select-Object -Unique)
}

# The FAILED (report missing) banner for the subscriptions completed this run
# whose report zip is missing ($MissingReportCount of them, $MissingReports
# those that can be named). One that has now failed 3 runs in a row
# ($RetryLimited, Get-RetryLimitedAttempts) is not collected by a run that
# continues this one, so it is named apart with the -RetryLimitReached command, as
# Write-RetryLimitSummary names it. $ZipBuilt is $false when the run built no
# consolidated zip (for example when every report of the run is missing).
function Write-MissingReportBanner
{
    param([object[]]$MissingReports = @(), [int]$MissingReportCount = 0, [object]$RetryLimited, [bool]$ZipBuilt = $true, [string]$TenantID, [System.Collections.IDictionary]$Settings,
        # The inventory folder, when it is gone at the end of the run: its report
        # zips and the resume state went with it, so one line says that instead.
        [string]$GoneFolder = '',
        # A run that continues this one is not safe (Get-ContinueUnsafe): the
        # one way named is a new run.
        [switch]$FreshOnly,
        # -ResumeMaxAgeDays: these days after the first start of the unfinished
        # run, a run with none of -Resume, -ResumeFailedOnly or -Fresh starts a
        # new run in place of continuing it, so the line names them.
        [int]$MaxAgeDays = 7)
    if ($MissingReportCount -le 0) { return }
    if (-not [string]::IsNullOrEmpty($GoneFolder))
    {
        Write-Host ""
        Write-Host ("FAILED (report missing): the inventory folder {0} is gone, with the report zips and the resume state that were in it, so no consolidated zip was built. The next run starts a new run and collects every subscription again." -f $GoneFolder) -ForegroundColor Red
        return
    }
    $Named = @(@($MissingReports) | Where-Object { $null -ne $_ })
    $LimitIds = @(@($RetryLimited) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
    $AtLimit = @($Named | Where-Object { $LimitIds -contains [string]$_.Id })
    $Where = if ($ZipBuilt) { 'so they are NOT in the consolidated zip' } else { 'and no consolidated zip was built' }
    Write-Host ""
    Write-Host "================== FAILED (report missing) ==================" -ForegroundColor Red
    Write-Host ("{0} subscription(s) completed collection this run, but their report zip is missing, {1}:" -f $MissingReportCount, $Where) -ForegroundColor Red
    foreach ($M in $Named)
    {
        Write-Host ("  - {0} ({1})" -f $M.Name, $M.Id) -ForegroundColor Red
    }
    if ($Named.Count -lt $MissingReportCount)
    {
        Write-Host ("  ({0} more could not be named; see 'Per-subscription output verification failed' above.)" -f ($MissingReportCount - $Named.Count)) -ForegroundColor Red
    }
    if ($FreshOnly)
    {
        Write-Host ("To collect them again, start a new run ({0}):" -f (Get-FreshOnlyReason)) -ForegroundColor Red
        Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $Settings)) -ForegroundColor Red
        Write-Host "=============================================================" -ForegroundColor Red
        return
    }
    if ($MissingReportCount - $AtLimit.Count -gt 0)
    {
        $Which = if ($AtLimit.Count -gt 0) { 'the others above' } else { 'these subscriptions' }
        $Into = if ($ZipBuilt) { 'carries the other reports into a new consolidated zip' } else { 'builds the consolidated zip' }
        Write-Host ("The resume state is kept. Run the same command without -Fresh or -ResumeFailedOnly, with -Resume: it collects {0} again and {1}. A run with none of -Resume, -ResumeFailedOnly or -Fresh does that only within {2} day(s) of when the unfinished run first started (-ResumeMaxAgeDays); after that it starts a new run, which collects everything this run covers again." -f $Which, $Into, $MaxAgeDays) -ForegroundColor Red
    }
    if ($AtLimit.Count -gt 0)
    {
        Write-Host ("{0} failed 3 runs in a row (Retry Limit Reached), so a run that continues this one does not collect {1} again without -RetryLimitReached; to try again, keeping what the unfinished run completed, run (or start a new run with -Fresh, which collects everything this run covers again):" -f (@($AtLimit | ForEach-Object { $_.Name }) -join ', '), $(if ($AtLimit.Count -eq 1) { 'it' } else { 'them' })) -ForegroundColor Red
        # Both commands in one call: the -RetryLimitReached one, then -Fresh.
        Write-Host (('  ' + (Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $Settings)) + [Environment]::NewLine + ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $Settings))) -ForegroundColor Red
    }
    Write-Host "=============================================================" -ForegroundColor Red
}

# The resume-state record for one completed subscription's report zip:
# { Id, Name, Zip, Obfuscated }, where Zip is the path relative to the inventory
# root (so the state still resolves if the root is mounted elsewhere later) and
# Obfuscated is the -Obfuscate setting the report was written with. A report
# collected with -SkipMetrics also has NoMetrics = $true, so a run that carries
# it names it among the subscriptions without metrics (Get-MetricsOffSubscriptions).
# A report of a subscription whose plan has no Marketplace usage list also has
# NoMarketplace = $true, so the run and one that carries it can name it. A record
# without one of these says no.
# Returns $null when there is no zip on disk at $ZipPath or it is not under the
# inventory root; such a subscription is then reported by a later -Resume run
# instead of carried.
function New-CompletedReportRecord
{
    param(
        [string]$InventoryRoot,
        [string]$Id,
        [string]$Name,
        [string]$ZipPath,
        [bool]$Obfuscated,
        [bool]$NoMetrics,
        [bool]$NoMarketplace
    )
    if ([string]::IsNullOrWhiteSpace($InventoryRoot) -or [string]::IsNullOrWhiteSpace($Id) -or [string]::IsNullOrWhiteSpace($ZipPath)) { return $null }
    if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) { return $null }
    try
    {
        $Rel = [System.IO.Path]::GetRelativePath([System.IO.Path]::GetFullPath($InventoryRoot), [System.IO.Path]::GetFullPath($ZipPath))
    }
    catch
    {
        return $null
    }
    if ([System.IO.Path]::IsPathRooted($Rel) -or (@($Rel -split '[\\/]') -contains '..')) { return $null }
    $Record = [pscustomobject]@{
        Id         = $Id
        Name       = $Name
        Zip        = $Rel
        Obfuscated = $Obfuscated
    }
    if ($NoMetrics) { $Record | Add-Member -NotePropertyName 'NoMetrics' -NotePropertyValue $true }
    if ($NoMarketplace) { $Record | Add-Member -NotePropertyName 'NoMarketplace' -NotePropertyValue $true }
    return $Record
}

# Whether ResourceInventory.ps1, just run for the subscription $Id, found that its plan
# has no Marketplace usage list ($Global:MarketplaceNotOfferedSubs, which each run of it
# starts empty). A list that was never set names none, also under Set-StrictMode.
function Test-MarketplaceNotOffered
{
    param([string]$Id)
    $Listed = Get-Variable -Name 'MarketplaceNotOfferedSubs' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    return (@($Listed | Where-Object { $null -ne $_ -and [string]$_.Id -eq $Id }).Count -gt 0)
}

# The subscriptions whose report in this run's consolidated zip has no metrics,
# for a run whose record says a run turned the metrics off part way
# (Get-RunMetricsOff): each one this run collected, when it ran with -SkipMetrics
# ($Collected: { Id; Name }), and each report it carries ($Carried: { Id; Name })
# whose resume-state record ($Reports, New-CompletedReportRecord) has NoMetrics.
# Returns { Name; Id }, sorted by name, then id, each id once.
function Get-MetricsOffSubscriptions
{
    param([object]$Collected = @(), [object]$Carried = @(), [object]$Reports = @(), [bool]$SkipMetrics)
    $ById = Get-LatestCompletedReports -Reports $Reports
    $Rows = @(
        if ($SkipMetrics) { @($Collected | Where-Object { $null -ne $_ }) }
        foreach ($One in @($Carried | Where-Object { $null -ne $_ }))
        {
            $Record = $ById[[string]$One.Id]
            if ($null -ne $Record -and $null -ne $Record.PSObject.Properties['NoMetrics'] -and $Record.NoMetrics -eq $true) { $One }
        }
    )
    $Seen = @{}
    return @(foreach ($Row in @($Rows | Sort-Object -Property @{ Expression = { [string]$_.Name } }, @{ Expression = { [string]$_.Id } }))
        {
            if ($Seen.ContainsKey([string]$Row.Id)) { continue }
            $Seen[[string]$Row.Id] = $true
            [pscustomobject]@{ Name = [string]$Row.Name; Id = [string]$Row.Id }
        })
}

# The subscriptions of $Subscriptions ({ Id; Name }: those with a report in this
# run's consolidated zip) whose report lacks their Marketplace usage, because
# Microsoft gives no Marketplace usage list for their plan: the ones whose
# resume-state record ($Reports, New-CompletedReportRecord) has NoMarketplace. A
# record without that field says no. Returns { Name; Id }, sorted by name, then
# id, each id once.
function Get-NoMarketplaceSubscriptions
{
    param([object]$Subscriptions = @(), [object]$Reports = @())
    $ById = Get-LatestCompletedReports -Reports $Reports
    $Rows = @(foreach ($One in @($Subscriptions | Where-Object { $null -ne $_ }))
        {
            $Record = $ById[[string]$One.Id]
            if ($null -ne $Record -and $null -ne $Record.PSObject.Properties['NoMarketplace'] -and $Record.NoMarketplace -eq $true) { [pscustomobject]@{ Name = [string]$One.Name; Id = [string]$One.Id } }
        })
    return @($Rows | Sort-Object -Property Id -Unique | Sort-Object -Property Name, Id)
}

# Index report records by subscription id, the last record for an id winning.
# Entries that are not objects with a non-empty string Id (a hand-edited or
# corrupted state file) are ignored, so they read as "no record" for that id.
function Get-LatestCompletedReports
{
    param([object]$Reports)
    $ById = @{}
    foreach ($Report in @($Reports))
    {
        if ($null -eq $Report -or $Report -is [string] -or $Report -is [ValueType]) { continue }
        $IdProp = $Report.PSObject.Properties['Id']
        if ($null -eq $IdProp -or $IdProp.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($IdProp.Value)) { continue }
        $ById[$IdProp.Value] = $Report
    }
    return $ById
}

# Decide, for each subscription a -Resume run skipped because an earlier run
# completed it, whether that earlier run's report zip can go into this run's
# consolidated zip. A record is carried only when its path is a relative path
# inside the inventory root, names a .zip one folder or more down (a report
# folder, Test-ReportZipRecordPath) that is not a de-obfuscated (*_revealed*)
# copy and that no other subscription names (-ClaimedZips, or the record of
# another skipped subscription: then none of them is carried, whatever their
# order, as nothing tells whose report the zip holds), exists, opens as a zip with at least one entry, and was
# written with the same -Obfuscate setting as this run, so one bundle never mixes
# obfuscated and real identifiers. Everything else is returned under Missing with
# the reason. Cost: one file-exists check and one zip-directory read per skipped
# subscription; no Azure calls. Returns { Carried = @({ Id, Name, Zip, Folder }),
# Missing = @({ Id, Name, Reason }) }, where Zip is the full path.
function Get-ResumeCarriedReports
{
    param(
        [object]$SkippedSubscriptions = @(),
        [object]$Reports = @(),
        [string]$InventoryRoot,
        [bool]$Obfuscated = $false,
        # The zips this run's own rows already name (full, or relative to the
        # inventory root): a skipped subscription's record that names one of
        # them, or one an earlier skipped subscription carries, is not carried.
        [object]$ClaimedZips = @()
    )
    $ById = Get-LatestCompletedReports -Reports $Reports
    $Carried = @()
    $Missing = @()
    $SeenIds = @{}
    $Claimed = @{}
    foreach ($C in @($ClaimedZips)) { $Key = Get-ReportZipPathKey -Path ([string]$C) -InventoryRoot $InventoryRoot; if ($null -ne $Key) { $Claimed[$Key] = $true } }
    # How many skipped subscriptions' records name each zip. A zip two of them
    # name is carried for neither: keeping the first in list order would let a
    # bad record stand in for the right one, and the next run would hold one
    # report twice and lose the other. Both are collected again instead.
    $SkippedPerZip = @{}
    $CountedIds = @{}
    foreach ($Sub in @($SkippedSubscriptions))
    {
        if ($null -eq $Sub -or [string]::IsNullOrWhiteSpace([string]$Sub.Id)) { continue }
        $Id = [string]$Sub.Id
        if ($CountedIds.ContainsKey($Id) -or -not $ById.ContainsKey($Id)) { continue }
        $CountedIds[$Id] = $true
        $Zip = $ById[$Id].PSObject.Properties['Zip']
        if ($null -eq $Zip -or $Zip.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Zip.Value)) { continue }
        if ([System.IO.Path]::IsPathRooted($Zip.Value) -or (@($Zip.Value -split '[\\/]') -contains '..')) { continue }
        $Key = Get-ReportZipPathKey -Path $Zip.Value -InventoryRoot $InventoryRoot
        if ($null -eq $Key) { continue }
        if (-not $SkippedPerZip.ContainsKey($Key)) { $SkippedPerZip[$Key] = 0 }
        $SkippedPerZip[$Key]++
    }
    foreach ($Sub in @($SkippedSubscriptions))
    {
        if ($null -eq $Sub -or [string]::IsNullOrWhiteSpace([string]$Sub.Id)) { continue }
        $Id = [string]$Sub.Id
        if ($SeenIds.ContainsKey($Id)) { continue }
        $SeenIds[$Id] = $true

        $Record = if ($ById.ContainsKey($Id)) { $ById[$Id] } else { $null }
        $Reason = $null
        $FullPath = $null
        if ($null -eq $Record)
        {
            $Reason = 'the resume state records no report zip for it (state written by an older version of this tool)'
        }
        else
        {
            $Zip = $Record.PSObject.Properties['Zip']
            $Obf = $Record.PSObject.Properties['Obfuscated']
            if ($null -eq $Zip -or $Zip.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Zip.Value))
            {
                $Reason = 'its report path in the resume state is missing or not text'
            }
            elseif ($null -eq $Obf -or $Obf.Value -isnot [bool])
            {
                $Reason = 'its -Obfuscate setting in the resume state is missing or not true/false'
            }
            else
            {
                $Rel = $Zip.Value
                try
                {
                    $Unsafe = [System.IO.Path]::IsPathRooted($Rel) -or (@($Rel -split '[\\/]') -contains '..')
                    if (-not $Unsafe) { $FullPath = [System.IO.Path]::GetFullPath((Join-Path $InventoryRoot $Rel)) }
                }
                catch
                {
                    $Unsafe = $true
                }
                if ($Unsafe)
                {
                    $Reason = 'its report path in the resume state is not a path inside the inventory root'
                }
                elseif ([System.IO.Path]::GetExtension($FullPath) -ne '.zip' -or [System.IO.Path]::GetFileName($FullPath) -like '*_revealed*' -or -not (Test-ReportZipRecordPath -Path $Rel))
                {
                    # A report zip is a .zip in a report folder (Test-ReportZipRecordPath),
                    # never a file in the inventory folder itself, such as an earlier
                    # consolidated zip, whose reports would sit two zips deep.
                    $Reason = ('its report path in the resume state is not a report zip: {0}' -f $Rel)
                }
                elseif ($Claimed.ContainsKey((Get-ReportZipPathKey -Path $FullPath)) -or [int]$SkippedPerZip[(Get-ReportZipPathKey -Path $FullPath)] -gt 1)
                {
                    $Reason = ('its report zip is one another subscription already names, and one zip holds one report: {0}' -f $Rel)
                }
                elseif (-not (Test-Path -LiteralPath $FullPath -PathType Leaf))
                {
                    $Reason = ('its report zip is no longer on disk: {0}' -f $Rel)
                }
                else
                {
                    $EntryCount = -1
                    try
                    {
                        Add-Type -AssemblyName System.IO.Compression.FileSystem
                        $Archive = [System.IO.Compression.ZipFile]::OpenRead($FullPath)
                        try { $EntryCount = $Archive.Entries.Count }
                        finally { $Archive.Dispose() }
                    }
                    catch
                    {
                        Write-Verbose ("Could not open {0} as a zip: {1}" -f $FullPath, $_.Exception.Message)
                    }
                    if ($EntryCount -lt 0)
                    {
                        $Reason = ('its report zip cannot be opened as a zip: {0}' -f $Rel)
                    }
                    elseif ($EntryCount -eq 0)
                    {
                        $Reason = ('its report zip is empty: {0}' -f $Rel)
                    }
                    elseif ($Obf.Value -ne $Obfuscated)
                    {
                        $WasText = if ($Obf.Value) { 'with' } else { 'without' }
                        $NowText = if ($Obfuscated) { 'with' } else { 'without' }
                        $Reason = ('its report was written {0} -Obfuscate and this run is {1} it, and one bundle never mixes the two: {2}' -f $WasText, $NowText, $Rel)
                    }
                }
            }
        }

        if ($null -eq $Reason)
        {
            $Carried += [pscustomobject]@{
                Id     = $Id
                Name   = [string]$Sub.Name
                Zip    = $FullPath
                Folder = Split-Path -Path (Split-Path -Path $FullPath -Parent) -Leaf
            }
        }
        else
        {
            $Missing += [pscustomobject]@{ Id = $Id; Name = [string]$Sub.Name; Reason = $Reason }
        }
    }
    return [pscustomobject]@{ Carried = $Carried; Missing = $Missing }
}

# A new, empty file <Stem><Extension> in Directory, or, when that name is taken,
# <Stem>-2<Extension> to <Stem>-100<Extension> (the names Move-UnreadableStreamStateFile
# also tries). It is created here, only if absent, so a run that starts or ends in
# the same second for another tenant never writes over it, and this run never
# writes over another's. Returns its path; throws when every name is taken or the
# file cannot be created.
function New-RunOutputFile
{
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Stem,
        [Parameter(Mandatory = $true)][string]$Extension
    )
    for ($N = 1; $N -le 100; $N++)
    {
        $Name = if ($N -eq 1) { $Stem + $Extension } else { '{0}-{1}{2}' -f $Stem, $N, $Extension }
        $Path = Join-Path $Directory $Name
        try
        {
            $Stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $Stream.Dispose()
            return $Path
        }
        catch [System.IO.IOException], [System.UnauthorizedAccessException]
        {
            # Taken (Windows gives access denied for a folder of that name):
            # try the next name. Any other failure is the caller's.
            if (-not ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path))) { throw }
        }
    }
    throw ('every name from {0}{1} to {0}-100{1} is taken' -f $Stem, $Extension)
}

# Moves the file $Source to <Stem><Extension> in Directory, or, when that name
# is taken, to <Stem>-2<Extension> up to <Stem>-100<Extension>, never over a
# file that is there (the same names New-RunOutputFile tries). Returns the new
# path; throws when every name is taken or the move fails for another reason.
function Move-RunOutputFile
{
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Stem,
        [Parameter(Mandatory = $true)][string]$Extension
    )
    for ($N = 1; $N -le 100; $N++)
    {
        $Name = if ($N -eq 1) { $Stem + $Extension } else { '{0}-{1}{2}' -f $Stem, $N, $Extension }
        $Path = Join-Path $Directory $Name
        if ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path)) { continue }
        try
        {
            [System.IO.File]::Move($Source, $Path, $false)
            return $Path
        }
        catch [System.IO.IOException]
        {
            # Taken since the look above: try the next name. Any other failure is the caller's.
            if (-not ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path))) { throw }
        }
    }
    throw ('every name from {0}{1} to {0}-100{1} is taken' -f $Stem, $Extension)
}

# Add files and folders to a zip that is there, as Compress-Archive -Update
# does: a file goes in under its name, a folder under its name with the
# '/'-separated paths of the files under it (hidden ones left out), and an
# empty folder under it as '<path>/' (an empty folder given on its own adds
# nothing). An entry with the same name (in any case) is replaced.
# Compress-Archive -Update cannot be used for this: it reads the zip's own
# path as a wildcard pattern, so for a zip in a folder whose path holds [ or ]
# (a Unix home such as /home/u[1]) it fails and nothing is added.
function Add-ItemsToZipArchive
{
    param(
        [Parameter(Mandatory = $true)][string]$ZipPath,
        [Parameter(Mandatory = $true)][string[]]$Items
    )

    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $Adds = [System.Collections.Generic.List[object]]::new()
    foreach ($Item in $Items)
    {
        if (Test-Path -LiteralPath $Item -PathType Leaf)
        {
            $Adds.Add([pscustomobject]@{ Source = $Item; Name = [System.IO.Path]::GetFileName($Item) })
            continue
        }
        $Dir = [System.IO.DirectoryInfo]::new($Item)
        $Base = $Dir.Parent.FullName.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
        foreach ($Child in @(Get-ChildItem -LiteralPath $Item -Recurse))
        {
            $Relative = $Child.FullName.Substring($Base.Length).Replace([System.IO.Path]::DirectorySeparatorChar, '/')
            if ($Child -is [System.IO.DirectoryInfo])
            {
                if (@($Child.GetFiles()).Count -eq 0) { $Adds.Add([pscustomobject]@{ Source = $null; Name = $Relative + '/' }) }
            }
            else
            {
                $Adds.Add([pscustomobject]@{ Source = $Child.FullName; Name = $Relative })
            }
        }
    }

    $Zip = [System.IO.Compression.ZipFile]::Open($ZipPath, [System.IO.Compression.ZipArchiveMode]::Update)
    try
    {
        foreach ($Add in $Adds)
        {
            $Old = @($Zip.Entries | Where-Object { [string]::Equals($_.FullName.Replace([System.IO.Path]::DirectorySeparatorChar, '/'), $Add.Name, [System.StringComparison]::OrdinalIgnoreCase) }) | Select-Object -First 1
            if ($null -ne $Old) { $Old.Delete() }
            if ($null -eq $Add.Source)
            {
                $null = $Zip.CreateEntry($Add.Name, [System.IO.Compression.CompressionLevel]::Optimal)
            }
            else
            {
                $null = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Zip, $Add.Source, $Add.Name, [System.IO.Compression.CompressionLevel]::Optimal)
            }
        }
    }
    finally { $Zip.Dispose() }
}

# The short key of a run: the first 8 hex characters of the random id its run
# lock records (InvocationId), known from the moment the lock is taken. It
# names this run's own files in the inventory folder, so a run for another
# tenant in the same folder never reads or removes them. It holds no tenant
# data. $null when the record has no usable id.
function Get-RunLockRunKey
{
    param([string]$InvocationId)
    $Hex = [string]$InvocationId -replace '[^0-9a-fA-F]', ''
    if ($Hex.Length -lt 8) { return $null }
    return $Hex.Substring(0, 8).ToLowerInvariant()
}

# Whether a report record's Zip (a path relative to the inventory folder) has the
# shape of a report zip: a .zip file one or more folders down, as
# New-CompletedReportRecord writes it.
function Test-ReportZipRecordPath
{
    # $Separators: the characters the file system splits a path on, the
    # platform's own ('/' on Unix, '\' and '/' on Windows). A backslash on Unix
    # is part of one file name, so 'folder\report.zip' is one name there, a file
    # at the top of the inventory folder, and is refused.
    param([string]$Path, [char[]]$Separators = @([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar))
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $Parts = @($Path.Split($Separators) | Where-Object { $_ -ne '' -and $_ -ne '.' })
    return ($Parts.Count -ge 2 -and $Parts[-1] -like '*.zip')
}

# The key a report zip path is compared by: its full path (a relative path is
# taken under $InventoryRoot), lower-cased where the file system ignores case
# (Windows), so two spellings of one file give one key. $null when the path is
# empty or not a path.
function Get-ReportZipPathKey
{
    param([string]$Path, [string]$InventoryRoot = '')
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try
    {
        $Full = if ([System.IO.Path]::IsPathRooted($Path) -or [string]::IsNullOrWhiteSpace($InventoryRoot)) { [System.IO.Path]::GetFullPath($Path) } else { [System.IO.Path]::GetFullPath((Join-Path $InventoryRoot $Path)) }
    }
    catch { return $null }
    if ([System.IO.Path]::DirectorySeparatorChar -eq '\') { $Full = $Full.ToLowerInvariant() }
    return $Full
}

# The rows of the output check ($Rows: Id, Name and Zip) whose zip another
# subscription's row also names (Get-ReportZipPathKey). One zip holds one
# subscription's report, and nothing tells whose report a shared zip holds, so
# no claim wins by row order: every subscription that names a shared zip comes
# back once, in first-seen order, with no zip and RepeatClaim set, to be counted
# as missing and collected again. A row with no zip claims nothing; one
# subscription's rows that name one zip twice are one claim.
function Get-RepeatReportZipClaims
{
    param([object]$Rows = @(), [string]$InventoryRoot = '')
    $IdsByKey = @{}
    $Order = [System.Collections.Generic.List[object]]::new()
    foreach ($Row in @($Rows))
    {
        if ($null -eq $Row -or $Row -is [string] -or $Row -is [ValueType]) { continue }
        $ZipProp = $Row.PSObject.Properties['Zip']
        $Key = if ($null -eq $ZipProp) { $null } else { Get-ReportZipPathKey -Path ([string]$ZipProp.Value) -InventoryRoot $InventoryRoot }
        if ($null -eq $Key) { continue }
        if (-not $IdsByKey.ContainsKey($Key)) { $IdsByKey[$Key] = [System.Collections.Generic.List[string]]::new() }
        $Id = [string]$Row.Id
        if (-not $IdsByKey[$Key].Contains($Id)) { $IdsByKey[$Key].Add($Id) }
        $Order.Add([pscustomobject]@{ Key = $Key; Id = $Id; Name = [string]$Row.Name })
    }
    $Seen = @{}
    foreach ($Entry in $Order)
    {
        if ($IdsByKey[$Entry.Key].Count -lt 2 -or $Seen.ContainsKey($Entry.Id)) { continue }
        $Seen[$Entry.Id] = $true
        [pscustomobject]@{ Name = $Entry.Name; Id = $Entry.Id; Count = 0; Skipped = 0; Zip = $null; RepeatClaim = $true }
    }
}

# The expected rows of the output check for the report records of a stream whose
# summary is missing or could not be read ($Records, from its own state file):
# one row for each record that has the shape of a report zip record
# (Test-ReportZipRecordPath, not rooted, no '..'), whose id the stream completed
# ($CompletedIds) and that no success row ($SuccessIds) already covers. Each id
# counts once (its first record). Each zip path belongs to one subscription:
# when the records of two or more subscriptions name one zip, nothing tells
# whose report it holds, so every one of them gets a row with no zip and is a
# gap (one zip cannot stand in for two subscriptions, and no record wins by its
# order). A row is made whether or not its zip is on disk now, so a zip that is
# gone by the time the zips are picked is a gap too.
function Get-UnconfirmedReportRows
{
    param([object]$Records = @(), [object]$CompletedIds = @(), [object]$SuccessIds = @(), [Parameter(Mandatory = $true)][string]$InventoryRoot)
    $SeenIds = @{}
    $ZipIds = @{}
    $PathCase = if ([System.IO.Path]::DirectorySeparatorChar -eq '/') { { param($P) $P } } else { { param($P) $P.ToLowerInvariant() } }
    $Kept = @(foreach ($Record in @($Records))
        {
            if ($null -eq $Record -or $Record -is [string] -or $Record -is [ValueType] -or $null -eq $Record.PSObject.Properties['Id']) { continue }
            $Zip = $Record.PSObject.Properties['Zip']
            if ($null -eq $Zip -or $Zip.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Zip.Value)) { continue }
            if ([System.IO.Path]::IsPathRooted($Zip.Value) -or (@($Zip.Value -split '[\\/]') -contains '..') -or -not (Test-ReportZipRecordPath -Path $Zip.Value)) { continue }
            $Id = [string]$Record.Id
            if ($SeenIds.ContainsKey($Id) -or @($SuccessIds) -contains $Id -or @($CompletedIds) -notcontains $Id) { continue }
            $SeenIds[$Id] = $true
            $FullZip = [System.IO.Path]::GetFullPath((Join-Path $InventoryRoot $Zip.Value))
            $Key = & $PathCase $FullZip
            if (-not $ZipIds.ContainsKey($Key)) { $ZipIds[$Key] = 0 }
            $ZipIds[$Key]++
            $Name = $Record.PSObject.Properties['Name']
            [pscustomobject]@{ Name = $(if ($null -eq $Name) { $Id } else { [string]$Name.Value }); Id = $Id; FullZip = $FullZip; Key = $Key }
        })
    foreach ($Row in $Kept)
    {
        # A row with no zip because its zip is shared says so (RepeatClaim), so the
        # output check names that cause, not the unread summary.
        if ($ZipIds[$Row.Key] -gt 1) { [pscustomobject]@{ Name = $Row.Name; Id = $Row.Id; Count = 0; Skipped = 0; Zip = $null; FromRecord = $true; RepeatClaim = $true } }
        else { [pscustomobject]@{ Name = $Row.Name; Id = $Row.Id; Count = 0; Skipped = 0; Zip = $Row.FullZip; FromRecord = $true } }
    }
}

# The report zips this run wrote, from its own records (New-CompletedReportRecord,
# one per subscription that wrote a zip this run, complete or not), each once and
# only when it is still on disk under the inventory root. Not every zip written
# since the run started: a run for another tenant in the same folder writes zips
# in that time too.
function Get-RunReportZipItems
{
    param([string]$InventoryRoot, [object]$Reports = @())
    $Seen = @{}
    foreach ($Report in @($Reports))
    {
        if ($null -eq $Report -or $Report -is [string] -or $Report -is [ValueType]) { continue }
        $Zip = $Report.PSObject.Properties['Zip']
        if ($null -eq $Zip -or $Zip.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Zip.Value)) { continue }
        if ([System.IO.Path]::IsPathRooted($Zip.Value) -or (@($Zip.Value -split '[\\/]') -contains '..')) { continue }
        # A report zip is a .zip in a report folder, never a file in the inventory
        # folder itself (its state files, its context snapshots, an earlier run's
        # consolidated zip) or one that is not a zip.
        if (-not (Test-ReportZipRecordPath -Path $Zip.Value)) { continue }
        $Item = Get-Item -LiteralPath (Join-Path $InventoryRoot $Zip.Value) -ErrorAction SilentlyContinue
        if ($null -eq $Item -or $Item.PSIsContainer -or $Seen.ContainsKey($Item.FullName)) { continue }
        $Seen[$Item.FullName] = $true
        $Item
    }
}

# This run's per-subscription zips plus the zips carried from an earlier run
# (Get-ResumeCarriedReports), each file once, this run's first. Used by both the
# output verification and the consolidation so they always count the same set.
function Join-CarriedReportZips
{
    param([object]$Zips = @(), [object]$CarriedReports = @())
    $Seen = @{}
    $Result = @()
    $CarriedItems = @(foreach ($C in @($CarriedReports)) { if ($null -ne $C -and -not [string]::IsNullOrWhiteSpace([string]$C.Zip)) { Get-Item -LiteralPath $C.Zip -ErrorAction SilentlyContinue } })
    foreach ($Item in @(@($Zips) + $CarriedItems))
    {
        if ($null -eq $Item -or $Seen.ContainsKey($Item.FullName)) { continue }
        $Seen[$Item.FullName] = $true
        $Result += $Item
    }
    return $Result
}
# Machine-facing signal. Exit code 3 == "completed, but a requested data phase
# was auth-skipped". Exit code 4 == "completed, but one or more collectors
# failed for one or more subscriptions" (#22). Exit code 5 == BOTH occurred in
# the same run. A plain if/elseif chain would let 3 mask 4 (or vice versa) when
# both problems occur together, silently hiding one from any automation that
# only checks the exit code (the console banners above always print both
# independently, but the exit code itself must not lose information either -
# same "do not sweep failures under the rug" requirement as everywhere else in
# this fix). Distinct from the existing codes (1 = hard pre-flight / auth /
# setup failure, or a per-stream state file the end-of-run merge could not
# move aside, 2 = a subscription's report is missing from the consolidated
# zip, 0 = clean).
#
# Exit code 2 comes with or without a consolidated zip:
#   - a failed subscription (listed under Subscriptions Failed): this function
#     returns 2, after consolidation, so the zip holds the reports of the
#     subscriptions that worked, or no zip is made when none worked;
#   - a stream summary that is missing or could not be read (parallel streams): the
#     wrapper also asks this function with -SubscriptionsFailed for it, but
#     names it to Get-WrapperExitCodeSummary as -UnreadableStreams, so its
#     subscriptions are named as not confirmed and are not counted as
#     failed; a zip, if one is made, may hold their reports;
#   - a per-subscription output verification gap (a subscription reported
#     success but its zip is missing): the wrapper stops with 2 before
#     consolidation, so no zip is made.
# An old stream summary that cannot be removed is a setup stop before any
# stream starts: exit 1, not 2.
# A per-stream state file the end-of-run merge could not move aside stops the
# next run at its start (Stop-WrongShapeStateNotMoved names it): 1 in place of
# 0 and 3-5; 2 keeps its code.
# 2 takes precedence over 1 and 3-5, and 1 over 3-5. What each case prints:
#   - failed subscription or unreadable stream summary: the Summary block
#     (Subscriptions Failed / Stream Summary Unreadable), the FAILED (auth)
#     and FAILED (collectors) banners, and the Exit code lines
#     (Get-WrapperExitCodeSummary) at the end of the console and in
#     RunSummary.log when a zip is made; those lines also name the sign-in
#     skip and collector failures that 2 hides;
#   - verification gap: the "Per-subscription output verification failed"
#     block, the failed-subscription count if any, the subscriptions of a
#     stream with no readable summary, and the Exit code lines
#     (with -VerificationGap, also naming the 3-5 condition it hides). No
#     Summary block, no FAILED banners and no RunSummary.log (no zip).
# Nothing inside this repo consumes the WRAPPER's exit code (it is the
# top-level entrypoint); the inner ResourceInventory.ps1 exit code is left
# UNCHANGED because the wrapper treats inner non-zero as "this whole
# subscription failed" (see the $LASTEXITCODE checks in the run loops).
#
# Priority logic pulled into its own function so it is independently
# unit-testable (see Tests/RunAllSubscriptionsReconciliation.Tests.ps1) without
# requiring a live wrapper run. Pure function: booleans in, exit code out.
function Get-WrapperExitCode
{
    param(
        [bool]$AuthSkipped,
        [bool]$CollectorsFailed,
        # A subscription's billing download failed or stopped part-way for a
        # reason other than the sign-in: its cost data is incomplete, so 3, as
        # for a data phase skipped for the sign-in.
        [bool]$ConsumptionFailed = $false,
        # A subscription's Azure Monitor metric request (grouped or for one
        # metric) still failed after its retries (throttling, timeout, server
        # error): its metrics are incomplete, so 3, as for a failed billing
        # download.
        [bool]$MetricsIncomplete = $false,
        # A subscription's report was written while Azure could not be reached for
        # the whole network wait (Stopped By Network): kept, but incomplete, so 3,
        # as for incomplete metrics.
        [bool]$NetworkStopped = $false,
        # A -Resume run skipped a subscription whose earlier report zip could not
        # be carried into the consolidated zip, so that report is missing from it.
        # Same meaning as the verification gap (2) and takes precedence over 3-5:
        # a missing report is worse than an incomplete one.
        [bool]$ReportsMissing = $false,
        # A subscription failed this run (it is listed under Subscriptions
        # Failed), so its report is missing from the consolidated zip: the same
        # meaning as a missing report, so 2, and the run is never reported as clean.
        [bool]$SubscriptionsFailed = $false,
        # A per-stream state file the end-of-run merge could not move aside: the
        # next run stops at its start while it stays, so 1 in place of 0 and 3-5.
        # A missing report (2) keeps its code.
        [bool]$StateFileNotMoved = $false
    )
    if ($ReportsMissing -or $SubscriptionsFailed) { return 2 }
    if ($StateFileNotMoved) { return 1 }
    $DataIncomplete = $AuthSkipped -or $ConsumptionFailed -or $MetricsIncomplete -or $NetworkStopped
    if ($DataIncomplete -and $CollectorsFailed) { return 5 }
    if ($DataIncomplete) { return 3 }
    if ($CollectorsFailed) { return 4 }
    return 0
}

# Plain lines that say what the wrapper's exit code means for this run, for the
# end of the console output and RunSummary.log. The first line names the code
# and, for 2, whether a consolidated zip was made. When 2 or 1 wins over a 3, 4
# or 5 condition, a second line names that condition, so no signal is lost. Counts
# and fixed text only, so the lines are safe in an obfuscated bundle.
function Get-WrapperExitCodeSummary
{
    param(
        [bool]$AuthSkipped,
        [bool]$CollectorsFailed,
        [bool]$SubscriptionsFailed = $false,
        # Streams whose summary file is missing or could not be read:
        # { StreamId; SubCount; Reason }, Reason 'Missing' or 'Unreadable'
        # (no Reason reads as 'Unreadable'). Their subscriptions are not
        # confirmed, so the code is 2, but they are not failed subscriptions.
        [object[]]$UnreadableStreams = @(),
        # The wrapper stopped at the per-subscription output verification gap
        # (a subscription reported success but its zip is missing): 2, before
        # consolidation.
        [bool]$VerificationGap = $false,
        # A consolidated zip was made this run.
        [bool]$ReportMade = $true,
        # Other causes of 2, each a short text (a report not carried, a resume
        # state not saved, a per-stream file kept, a retry entry not in the run,
        # no consolidated zip): one line each.
        [string[]]$OtherReasons = @(),
        # A billing download that failed or stopped part-way, and metrics left
        # incomplete: 3 (5 with a collector failure), as Get-WrapperExitCode.
        [bool]$ConsumptionFailed = $false,
        [bool]$MetricsIncomplete = $false,
        # The metrics list ($Global:MetricsFailedSubs), so the line names the same
        # banner as Write-MetricsIncompleteBanner (metrics, VM sizes or both).
        [object[]]$MetricsEntries = @(),
        # A kept report the network stop left incomplete (Stopped By Network): 3, as Get-WrapperExitCode.
        [bool]$NetworkStopped = $false,
        # The subscriptions the up-front role check skipped as not readable, as the list at the end of the
        # run counts them (Write-SkippedSubscriptionSummary). They do not change the exit code, but a run
        # that skipped one is not clean: its exit 0 line says how many.
        [int]$NotReadableSkipped = 0,
        # A per-stream state file the end-of-run merge could not move aside: 1 in
        # place of 0 and 3-5, as Get-WrapperExitCode, and a second line names the
        # 3-5 condition it hides. A run with exit 2 keeps its lines.
        [bool]$StateFileNotMoved = $false
    )
    $CollectorText = 'one or more collectors failed'
    # The causes of 3, each with its banner, in the order the banners print.
    $DataCauses = @(
        if ($AuthSkipped) { [pscustomobject]@{ Text = 'Metrics and/or Consumption were skipped for a sign-in problem'; Banner = 'FAILED (auth)' } }
        if ($ConsumptionFailed) { [pscustomobject]@{ Text = 'the billing download of one or more subscriptions failed or stopped part-way'; Banner = 'FAILED (consumption)' } }
        if ($MetricsIncomplete)
        {
            $MetricsHeading = Get-MetricsIncompleteHeading -Entries $MetricsEntries
            [pscustomobject]@{ Text = ('the {0} of one or more subscriptions are incomplete' -f $MetricsHeading); Banner = ('FAILED ({0})' -f $MetricsHeading) }
        }
        if ($NetworkStopped) { [pscustomobject]@{ Text = 'Azure could not be reached for the whole network wait while one or more subscriptions were collected; their reports are kept but incomplete'; Banner = 'Stopped By Network' } }
    )
    $AuthText = (@($DataCauses | ForEach-Object Text) -join ' and ')
    $AuthBanner = (@($DataCauses | ForEach-Object Banner) -join ' and ')
    $Unreadable = @(@($UnreadableStreams) | Where-Object { $null -ne $_ })
    $Others = @(@($OtherReasons) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $Code = Get-WrapperExitCode -AuthSkipped $AuthSkipped -CollectorsFailed $CollectorsFailed -ConsumptionFailed $ConsumptionFailed -MetricsIncomplete $MetricsIncomplete -NetworkStopped $NetworkStopped -SubscriptionsFailed ($SubscriptionsFailed -or $Unreadable.Count -gt 0 -or $VerificationGap) -ReportsMissing ($Others.Count -gt 0) -StateFileNotMoved $StateFileNotMoved
    $Lines = [System.Collections.Generic.List[string]]::new()
    switch ($Code)
    {
        0
        {
            if ($NotReadableSkipped -gt 0) { $Lines.Add(('Exit code 0: completed; {0} subscription(s) skipped as not readable (listed above).' -f $NotReadableSkipped)) }
            else { $Lines.Add('Exit code 0: clean run, no failures of any kind.') }
        }
        1 { $Lines.Add('Exit code 1: a per-stream state file could not be moved aside (see the ERROR above); the rest of the run went as usual.') }
        2
        {
            if ($VerificationGap)
            {
                $Lines.Add('Exit code 2: a report is missing (verification gap, see Per-subscription output verification failed); no consolidated zip was made.')
            }
            if ($SubscriptionsFailed)
            {
                $ZipText = if ($ReportMade) { 'the consolidated zip holds the reports of the subscriptions that worked' } else { 'no consolidated zip was made' }
                $Lines.Add(('Exit code 2: one or more subscriptions failed (see Subscriptions Failed); {0}.' -f $ZipText))
            }
            foreach ($U in $Unreadable)
            {
                $ZipText = if ($ReportMade) { 'check the consolidated zip for their reports' } else { 'no consolidated zip was made' }
                $StateText = if ($U.Reason -eq 'Missing') { 'is missing' } else { 'could not be read' }
                $Lines.Add(('Exit code 2: the summary of stream {0} {1}; its {2} subscription(s) are not confirmed; {3}.' -f $U.StreamId, $StateText, $U.SubCount, $ZipText))
            }
            foreach ($Other in $Others) { $Lines.Add(('Exit code 2: {0}.' -f $Other)) }
        }
        3 { $Lines.Add(('Exit code 3: {0} (see {1}); the rest of the report was made.' -f $AuthText, $AuthBanner)) }
        4 { $Lines.Add(('Exit code 4: {0} (see FAILED (collectors)); the rest of the report was made.' -f $CollectorText)) }
        5 { $Lines.Add(('Exit code 5: {0} and {1} (see {2} and FAILED (collectors)); the rest of the report was made.' -f $AuthText, $CollectorText, $AuthBanner)) }
    }
    if ($Code -eq 2 -or $Code -eq 1)
    {
        $Hidden = Get-WrapperExitCode -AuthSkipped $AuthSkipped -CollectorsFailed $CollectorsFailed -ConsumptionFailed $ConsumptionFailed -MetricsIncomplete $MetricsIncomplete -NetworkStopped $NetworkStopped
        $HiddenText = switch ($Hidden) { 3 { $AuthText } 4 { $CollectorText } 5 { '{0} and {1}' -f $AuthText, $CollectorText } default { $null } }
        if ($null -ne $HiddenText) { $Lines.Add(('Exit code {0} takes priority over exit code {1}, which this run also has: {2}.' -f $Code, $Hidden, $HiddenText)) }
    }
    return $Lines.ToArray()
}

# ---- One run at a time for each tenant --------------------------------------
# Two runs for one tenant in one inventory folder would share the resume state
# file and the per-stream state files and overwrite each other's progress, so
# the wrapper holds a lock file for the tenant from before it reads any resume
# state until it exits:
#   <InventoryRoot>/.run-lock-<tenant key>.json
# It is a dot-file named like the resume state file; no resume-state,
# per-stream or zip step reads it or packs it. A run creates the lock only when
# there is none (the file is created only if it is absent, and written to disk
# before the run goes on), and only that run refreshes it and removes it. A run
# that finds a lock stops with exit 1, whoever wrote it: a lock is never taken
# over. The lock holds the full host name, the process id, that process's
# start time (on Linux also the boot id and the start in clock ticks since
# boot), the run's start time, a heartbeat time refreshed every minute (all
# UTC), an id for this run of the wrapper and the id of the runspace it runs
# in. They are used only to say in the stop message who holds the lock and
# what to do about it (Get-RunLockHolder, Write-RunLockHeldMessage).
# Stream worker processes never take the lock; the wrapper holds it for them.

# The key that names a tenant's files in the inventory folder (the run lock and
# the resume state files of a run of the whole tenant; those of a
# -SubscriptionID or -Service run are named the same way from that run's own
# key, Get-ResumeStateScope): the first 12 hex characters of the SHA-256 of the
# tenant id (or that key) in small letters, so no file name holds the tenant id
# or any part of it, and a tenant id typed in capitals names the same files. The
# files themselves still record the full tenant id (or that key), and the
# resume state readers check it, so two tenants whose keys clash never share a
# resume state; a lock whose key clashes stops the other tenant's run, as any
# lock does.
# SHA256.Create() and ComputeHash, with the hex written byte by byte, run on
# every PowerShell the scripts accept (#Requires -Version 7.2); SHA256.HashData
# and Convert.ToHexString need .NET 5, which PowerShell 7.0 does not have.
function Get-TenantFileKey
{
    param([Parameter(Mandatory = $true)][string]$Tenant)
    $Sha = [System.Security.Cryptography.SHA256]::Create()
    try
    {
        $Bytes = $Sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Tenant.Trim().ToLowerInvariant()))
    }
    finally
    {
        $Sha.Dispose()
    }
    return (@($Bytes | Select-Object -First 6 | ForEach-Object { $_.ToString('x2', [System.Globalization.CultureInfo]::InvariantCulture) }) -join '')
}

function Get-RunLockPath
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant
    )
    return (Join-Path $InventoryRoot ('.run-lock-{0}.json' -f (Get-TenantFileKey -Tenant $Tenant)))
}

# The lock an earlier version of this tool names with the tenant id itself
# ('.run-lock-<tenant id in small letters>.json'). A run of that version may
# still hold it, so it is never moved or taken over: a run that finds it stops
# on it as on its own lock (Get-RunLockHolder, Write-RunLockHeldMessage).
function Get-RunLockLegacyPath
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant
    )
    return (Join-Path $InventoryRoot ('.run-lock-{0}.json' -f $Tenant.Trim().ToLowerInvariant()))
}

# Why -SubscriptionID cannot be used ($Value), or $null when it can: it must be
# a subscription id, which Azure writes as a GUID (8-4-4-4-12 hex digits,
# spaces around it allowed). Empty is a reason too, so a -SubscriptionID that
# was given never turns into a run of the whole tenant.
function Get-SubscriptionIdProblem
{
    param([AllowNull()][AllowEmptyString()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 'it is empty' }
    if ($Value.Trim() -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
    {
        return 'it is not a subscription id, which is a GUID such as 00000000-0000-0000-0000-000000000000'
    }
    return $null
}

# Why the dictionary at $Path cannot seed a masked run of subscription
# $SubscriptionID, or $null when it can: it must be a file holding the
# ResourceIdMap of an ObfuscationDictionary_*.json (masked id -> real id), and
# that subscription's own: some of its real ids are in the subscription, and
# no other subscription has more of them. A run of one subscription writes
# mostly ids of that subscription (a few may be of resources it points at in
# others), so a dictionary from another subscription's run is refused instead
# of giving every resource new tokens.
function Get-ObfuscationDictionaryProblem
{
    param([AllowEmptyString()][string]$Path, [Parameter(Mandatory = $true)][string]$SubscriptionID)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return ('the file {0} is not there' -f $Path) }
    try { $Dictionary = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { return ('{0} is not valid JSON' -f $Path) }
    $Map = if ($Dictionary -is [System.Management.Automation.PSCustomObject]) { $Dictionary.PSObject.Properties['ResourceIdMap'] } else { $null }
    if ($null -eq $Map -or $Map.Value -isnot [System.Management.Automation.PSCustomObject]) { return ('{0} holds no ResourceIdMap, so it is no ObfuscationDictionary_*.json file' -f $Path) }
    $Counts = @{}
    foreach ($Entry in $Map.Value.PSObject.Properties)
    {
        $IdMatch = [regex]::Match([string]$Entry.Value, '^/subscriptions/([^/]+)(/|$)', 'IgnoreCase, CultureInvariant')
        if ($IdMatch.Success)
        {
            $Sub = $IdMatch.Groups[1].Value.ToLowerInvariant()
            $Counts[$Sub] = 1 + [int]$Counts[$Sub]
        }
    }
    $Own = [int]$Counts[$SubscriptionID.Trim().ToLowerInvariant()]
    if ($Own -eq 0) { return ('{0} holds no id of subscription {1}, so it is not the dictionary of that subscription''s run' -f $Path, $SubscriptionID) }
    $Other = @($Counts.GetEnumerator() | Where-Object { $_.Value -gt $Own } | Sort-Object -Property Value -Descending | Select-Object -First 1)
    if ($Other.Count -gt 0) { return ('most ids in {0} are of subscription {1}, not {2}, so it is the dictionary of another subscription''s run' -f $Path, $Other[0].Key, $SubscriptionID) }
    return $null
}

# The key that names a run's resume state files (passed as -Tenant to
# Get-ResumeStatePath, Get-StreamResumeStateFiles and the readers and writers
# of the resume state, which also record it as the file's TenantID): the
# tenant for a run of the whole tenant, as before, and
# '<tenant>/subscriptions/<subscription>' in small letters for a run with
# -SubscriptionID. The second never equals a tenant id, so the files of a
# one-subscription run and of a run of the whole tenant never share a name or
# pass each other's TenantID check. Each name holds only the key's hash
# (Get-TenantFileKey), never the ids. A run with -Service adds
# '/service/<names>' (the names asked for, in small letters, sorted, split by
# commas): it collects only those collectors, so it must never mark a
# subscription completed for a run of every collector, nor continue one.
function Get-ResumeStateScope
{
    param([Parameter(Mandatory = $true)][string]$Tenant, [string]$SubscriptionID, [string[]]$Service = @())
    # Ordered letter by letter, so a computer in another language finds the same files.
    $Names = @([System.Collections.Generic.SortedSet[string]]::new([string[]]@(@($Service) | ForEach-Object { ([string]$_).Split(',') } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_.Length -gt 0 }), [System.StringComparer]::Ordinal))
    if ([string]::IsNullOrWhiteSpace($SubscriptionID) -and $Names.Count -eq 0) { return $Tenant }
    $Key = $Tenant.Trim().ToLowerInvariant()
    if (-not [string]::IsNullOrWhiteSpace($SubscriptionID)) { $Key += '/subscriptions/' + $SubscriptionID.Trim().ToLowerInvariant() }
    if ($Names.Count -gt 0) { $Key += '/service/' + ($Names -join ',') }
    return $Key
}

# The subscription a -SubscriptionID run collects, from the list
# Get-AzSubscription gave for the tenant ($Subscriptions). Returns
# { Subscription; Stop; Lines }; Lines are { Text; Colour } to print. Stop is
# true, with the reason and the way on in Lines, when the list does not hold
# the id ($ListingProblems: the warnings and errors the listing gave, named so
# a list cut short by them is told apart from a wrong id), or when the
# subscription is not Enabled and -IncludeDisabled was not passed. The run
# then ends with exit 1 before it collects anything: never a run of no
# subscription, and never a run of another one.
function Select-OneSubscription
{
    param(
        [object[]]$Subscriptions = @(),
        [Parameter(Mandatory = $true)][string]$SubscriptionID,
        [bool]$IncludeDisabled,
        [string]$Tenant,
        [string[]]$ListingProblems = @()
    )
    $Lines = [System.Collections.Generic.List[object]]::new()
    $Say = { param([string]$Text, [string]$Colour) $Lines.Add([pscustomobject]@{ Text = $Text; Colour = $Colour }) }
    $All = @($Subscriptions | Where-Object { $null -ne $_ })
    $Match = @($All | Where-Object { [string]::Equals(([string]$_.Id).Trim(), $SubscriptionID.Trim(), [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    $Problems = @($ListingProblems | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($Match.Count -eq 0)
    {
        & $Say ("ERROR: -SubscriptionID {0} is not among the {1} subscription(s) Get-AzSubscription lists for tenant {2}, so this run stopped before collecting anything (exit 1)." -f $SubscriptionID, $All.Count, $Tenant) 'Red'
        if ($Problems.Count -gt 0)
        {
            & $Say '  The list came back with warnings or errors, so it may be incomplete:' 'Red'
            foreach ($Problem in $Problems) { & $Say ('    - {0}' -f $Problem) 'Red' }
            & $Say ("  Next: fix those until 'Get-AzSubscription -TenantId {0}' lists the subscription, then run the same command again." -f $Tenant) 'Yellow'
        }
        else
        {
            & $Say ("  Next: check the id, and that the signed-in identity can see the subscription in this tenant: 'Get-AzSubscription -TenantId {0}' lists the ones it can." -f $Tenant) 'Yellow'
        }
        return [pscustomobject]@{ Subscription = $null; Stop = $true; Lines = $Lines.ToArray() }
    }
    $Sub = $Match[0]
    if (-not $IncludeDisabled -and [string]$Sub.State -ne 'Enabled')
    {
        & $Say ("ERROR: Subscription {0} ({1}) is {2}, not Enabled, so this run stopped before collecting anything (exit 1). A subscription that is not Enabled returns little or no data." -f $Sub.Name, $Sub.Id, $(if ([string]::IsNullOrWhiteSpace([string]$Sub.State)) { 'in no state' } else { [string]$Sub.State })) 'Red'
        & $Say '  Next: to collect it anyway, run the same command with -IncludeDisabled.' 'Yellow'
        return [pscustomobject]@{ Subscription = $null; Stop = $true; Lines = $Lines.ToArray() }
    }
    & $Say ("Only subscription {0} ({1}) is collected (-SubscriptionID); the tenant lists {2}." -f $Sub.Name, $Sub.Id, $All.Count) 'Cyan'
    return [pscustomobject]@{ Subscription = $Sub; Stop = $false; Lines = $Lines.ToArray() }
}

# The access failure of a -PreflightOnly run ($Decision, from
# Resolve-AccessPreflight, with at least one subscription not readable): each
# such subscription with its reason, then the fix for each cause
# (Write-AccessRemedyLines), ending in running the check again. A run would
# skip these and collect the rest; a preflight names them as a failure, so
# its exit code says that the run would not be complete.
function Write-PreflightOnlyAccessFailure
{
    param([Parameter(Mandatory = $true)]$Decision)
    $Inaccessible = @($Decision.Inaccessible | Where-Object { $null -ne $_ })
    Write-Host ("  {0} subscription(s) are NOT readable by the signed-in identity, so a run would skip them:" -f $Inaccessible.Count) -ForegroundColor Red
    foreach ($NA in $Inaccessible)
    {
        $Label = if (-not [string]::IsNullOrEmpty([string]$NA.Reason)) { [string]$NA.Reason } else { 'not readable' }
        Write-Host ("    - {0} ({1}) - {2}" -f $NA.Name, $NA.Id, $Label) -ForegroundColor Red
    }
    $null = Write-AccessRemedyLines -Inaccessible $Inaccessible -Lead '  To fix it:' -ReRun 'run the check again' -Colour 'Yellow'
}

# The names of a run's resume state files, as the advice to delete them prints them: the file of the run's key
# ($Scope, from Get-ResumeStateScope) and its per-stream files (Get-ResumeStatePath names both).
function Get-ResumeStateFileNames
{
    param([Parameter(Mandatory = $true)][string]$Scope)
    return ('.resume-state-{0}.json and .resume-state-{0}-stream-*.json' -f (Get-TenantFileKey -Tenant $Scope))
}

# The resume state file of a run's key (-Tenant: the tenant, or the key of a
# -SubscriptionID or -Service run, Get-ResumeStateScope), and its per-stream
# state files with -Stream.
function Get-ResumeStatePath
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant,
        [string]$Stream
    )
    $Key = Get-TenantFileKey -Tenant $Tenant
    if ([string]::IsNullOrEmpty($Stream)) { return (Join-Path $InventoryRoot ('.resume-state-{0}.json' -f $Key)) }
    return (Join-Path $InventoryRoot ('.resume-state-{0}-stream-{1}.json' -f $Key, $Stream))
}

# Moves the files an earlier version of this tool named with the tenant id (the
# id in any letter case) off those names, once, after this run took its lock:
#   - a resume state file, '.resume-state-<tenant id>.json' or
#     '-stream-<N>.json', goes to its name with the tenant key, and the run
#     continues it;
#   - such a file whose tenant-key name is already taken, and the temporary and
#     set-aside files of that version ('<state file>.tmp',
#     '<state file>.unreadable-<UTC time>[-N]' and
#     '.run-lock-<tenant id>.json.<8 hex>.tmp'), are moved aside to their name
#     with the tenant key plus '.earlier-version' (Move-LegacyTenantFileAside).
#     That name ends neither in '.json' nor in '.tmp', so no run reads, moves,
#     merges or removes it.
# The run lock of that version, '.run-lock-<tenant id>.json', is never moved
# (Get-RunLockLegacyPath), and the files of other tenants are not touched.
# Prints one line per file, naming only tenant-key names, and returns the
# number of resume state files moved to their tenant-key names.
function Move-LegacyResumeStateFiles
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [Parameter(Mandatory = $true)][string]$Tenant
    )
    $Id = [regex]::Escape($Tenant.Trim())
    $Key = Get-TenantFileKey -Tenant $Tenant
    $StatePattern = '^\.resume-state-{0}(-stream-(?<Stream>\d+))?\.json$' -f $Id
    $LeftPattern = '^(?<Head>\.resume-state-){0}(?<Rest>(-stream-\d+)?\.json(\.tmp|\.unreadable-\d{{8}}-\d{{6}}(-\d+)?))$|^(?<Head>\.run-lock-){0}(?<Rest>\.json\.[0-9a-f]{{8}}\.tmp)$' -f $Id
    # An error text can hold the file's old name; the lines name no tenant id.
    $Masked = { param([string]$Text) [regex]::Replace($Text, $Id, '<tenant id>', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) }
    $Moved = 0
    $Files = @(foreach ($Filter in @('.resume-state-*', '.run-lock-*')) { Get-ChildItem -LiteralPath $InventoryRoot -Filter $Filter -File -Force -ErrorAction SilentlyContinue })
    foreach ($File in @($Files | Sort-Object -Property Name))
    {
        if ($File.Name -match $StatePattern)
        {
            $Target = Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $Tenant -Stream $Matches['Stream']
            $KeyName = Split-Path -Path $Target -Leaf
            $What = 'resume state file'
            if (-not (Test-Path -LiteralPath $Target))
            {
                try
                {
                    Move-Item -LiteralPath $File.FullName -Destination $Target -ErrorAction Stop
                    Write-Host ('Renamed a resume state file of an earlier version of this tool to {0}: file names no longer hold the tenant id.' -f $KeyName) -ForegroundColor Cyan
                    $Moved++
                }
                catch
                {
                    Write-Host ('WARNING: Could not rename a resume state file of an earlier version of this tool to {0}: {1}. It is not used.' -f $KeyName, (& $Masked $_.Exception.Message)) -ForegroundColor Yellow
                }
                continue
            }
        }
        elseif ($File.Name -match $LeftPattern)
        {
            $KeyName = $Matches['Head'] + $Key + $Matches['Rest']
            $What = if ($KeyName -like '.run-lock-*') { 'temporary run lock file' } elseif ($KeyName -like '*.tmp') { 'temporary resume state file' } else { 'resume state file set aside as unreadable' }
        }
        else
        {
            continue
        }
        $Base = $KeyName + '.earlier-version'
        try
        {
            $MovedTo = Move-LegacyTenantFileAside -File $File -Base $Base
            if ($null -eq $MovedTo)
            {
                Write-Host ('WARNING: Could not move a {0} of an earlier version of this tool, named with the tenant id, aside: every name from {1} to {1}-100 is taken. It is left where it is.' -f $What, $Base) -ForegroundColor Yellow
            }
            elseif ($What -eq 'resume state file')
            {
                Write-Host ('WARNING: A resume state file of an earlier version of this tool, named with the tenant id, is not used, because {0} is there: it was moved aside to {1}, which no run reads.' -f $KeyName, $MovedTo) -ForegroundColor Yellow
            }
            else
            {
                Write-Host ('Moved a {0} of an earlier version of this tool, named with the tenant id, aside to {1}, which no run reads.' -f $What, $MovedTo) -ForegroundColor Cyan
            }
        }
        catch
        {
            Write-Host ('WARNING: Could not move a {0} of an earlier version of this tool, named with the tenant id, aside to {1}: {2}. It is left where it is.' -f $What, $Base, (& $Masked $_.Exception.Message)) -ForegroundColor Yellow
        }
    }
    return $Moved
}

# Moves File to Base, or, when that name is taken, to Base-2 up to Base-100 (as
# New-RunOutputFile tries names), never over another file. Returns the name it
# moved the file to, or $null when every name is taken; throws when the move
# fails for another reason.
function Move-LegacyTenantFileAside
{
    param(
        [Parameter(Mandatory = $true)][System.IO.FileInfo]$File,
        [Parameter(Mandatory = $true)][string]$Base
    )
    for ($N = 1; $N -le 100; $N++)
    {
        $Name = if ($N -eq 1) { $Base } else { '{0}-{1}' -f $Base, $N }
        $Path = Join-Path $File.DirectoryName $Name
        try
        {
            [System.IO.File]::Move($File.FullName, $Path, $false)
            return $Name
        }
        catch [System.IO.IOException]
        {
            # Taken: try the next name. Any other failure is the caller's.
            if (-not ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path))) { throw }
        }
    }
    return $null
}

# The lock's times are written as round-trip UTC text ('o'). Returns that time
# as UTC, or $null for a value that is missing, not text, or not a date.
function ConvertTo-RunLockTime
{
    param($Value)
    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value)) { return $null }
    $Parsed = [datetime]::MinValue
    $Styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $Styles, [ref]$Parsed)) { return $Parsed }
    return $null
}

function Format-RunLockTime
{
    param([Parameter(Mandatory = $true)][datetime]$Value)
    return ('{0} UTC' -f $Value.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture))
}

# Reads a lock file. Returns Exists, Valid, Problem (why it is not valid), Raw
# (its text; $null when it could not be read), FileWriteTimeUtc and the
# recorded values, times as UTC. A read that fails, or a lock that is not
# valid, is read again for about 2 seconds (Attempts): a run that has just
# created its lock may not have written it yet, and a file another process has
# open for a moment, or a share that is away for a moment, is not reported as
# unreadable. Read as plain JSON (System.Text.Json) so the recorded times stay
# text until ConvertTo-RunLockTime parses them. The run id and the runspace id
# are not required.
function Read-RunLock
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$Attempts = 10,
        [int]$RetryMilliseconds = 200
    )
    for ($Try = 1; $Try -le $Attempts; $Try++)
    {
        $Lock = Read-RunLockOnce -Path $Path
        if (-not $Lock.Exists -or $Lock.Valid) { return $Lock }
        if ($Try -lt $Attempts) { Start-Sleep -Milliseconds $RetryMilliseconds }
    }
    return $Lock
}

function Read-RunLockOnce
{
    param([Parameter(Mandatory = $true)][string]$Path)
    $Lock = [pscustomobject]@{
        Exists              = $false
        Valid               = $false
        Problem             = $null
        Raw                 = $null
        FileWriteTimeUtc    = $null
        MachineName         = $null
        ProcessId           = $null
        ProcessStartTimeUtc = $null
        RunStartTimeUtc     = $null
        HeartbeatUtc        = $null
        BootId              = $null
        ProcessStartTicks   = $null
        InvocationId        = $null
        RunspaceId          = $null
        SnapshotFolder      = $null
    }
    $Item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $Item) { return $Lock }
    $Lock.Exists = $true
    $Lock.FileWriteTimeUtc = $Item.LastWriteTimeUtc
    try
    {
        $Lock.Raw = Read-RunLockText -Path $Item.FullName
    }
    catch [System.IO.FileNotFoundException]
    {
        $Lock.Exists = $false
        return $Lock
    }
    catch
    {
        $Lock.Problem = Get-RunLockErrorText -ErrorRecord $_
        return $Lock
    }

    $Values = @{}
    try
    {
        $Document = [System.Text.Json.JsonDocument]::Parse($Lock.Raw)
        try
        {
            foreach ($Property in $Document.RootElement.EnumerateObject())
            {
                $Number = 0
                if ($Property.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $Values[$Property.Name] = $Property.Value.GetString() }
                elseif ($Property.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Number -and $Property.Value.TryGetInt32([ref]$Number)) { $Values[$Property.Name] = $Number }
                else { $Values[$Property.Name] = $null }
            }
        }
        finally
        {
            $Document.Dispose()
        }
    }
    catch
    {
        $Lock.Problem = $(if ($Lock.Raw.Length -eq 0) { 'it is empty' } else { 'it is not a JSON object' })
        return $Lock
    }

    $NotValid = @()
    if ($Values['MachineName'] -is [string] -and -not [string]::IsNullOrWhiteSpace($Values['MachineName'])) { $Lock.MachineName = $Values['MachineName'] }
    else { $NotValid += 'MachineName' }
    if ($Values['ProcessId'] -is [int] -and $Values['ProcessId'] -gt 0) { $Lock.ProcessId = $Values['ProcessId'] }
    else { $NotValid += 'ProcessId' }
    foreach ($Name in 'ProcessStartTimeUtc', 'RunStartTimeUtc', 'HeartbeatUtc')
    {
        $Time = ConvertTo-RunLockTime -Value $Values[$Name]
        if ($null -eq $Time) { $NotValid += $Name }
        else { $Lock.$Name = $Time }
    }
    if ($NotValid.Count -gt 0)
    {
        $Lock.Problem = ('{0} missing or not valid' -f ($NotValid -join ', '))
        return $Lock
    }
    if ($Values['InvocationId'] -is [string] -and -not [string]::IsNullOrWhiteSpace($Values['InvocationId'])) { $Lock.InvocationId = $Values['InvocationId'] }
    if ($Values['RunspaceId'] -is [int]) { $Lock.RunspaceId = $Values['RunspaceId'] }
    if ($Values['SnapshotFolder'] -is [string] -and [System.IO.Path]::IsPathFullyQualified($Values['SnapshotFolder'])) { $Lock.SnapshotFolder = $Values['SnapshotFolder'] }
    # Linux only; a lock without them is described by its start time.
    if ($Values['BootId'] -is [string] -and $Values['BootId'] -match '^[0-9a-f-]{36}$') { $Lock.BootId = $Values['BootId'] }
    if ($Values['ProcessStartTicks'] -is [string] -and $Values['ProcessStartTicks'] -match '^[0-9]{1,20}$') { $Lock.ProcessStartTicks = $Values['ProcessStartTicks'] }
    $Lock.Valid = $true
    return $Lock
}

# The text of a lock file (one function, so a failed read can be tested).
function Read-RunLockText
{
    param([Parameter(Mandatory = $true)][string]$Path)
    return [System.IO.File]::ReadAllText($Path)
}

# The message of an error, without the 'Exception calling "Move" with "2"
# argument(s):' text PowerShell puts around an error from a .NET method.
function Get-RunLockErrorText
{
    param([Parameter(Mandatory = $true)]$ErrorRecord)
    $Exception = $ErrorRecord.Exception
    if ($Exception -is [System.Management.Automation.MethodInvocationException] -and $null -ne $Exception.InnerException) { return $Exception.InnerException.Message }
    return $Exception.Message
}

# This machine's full host name. On Linux and macOS [Environment]::MachineName
# is the host name cut at the first dot, so build.east.example and
# build.west.example would both be 'build'. Host names are compared without
# regard to case (Test-RunLockThisMachine).
function Get-RunLockHostName
{
    $Name = $null
    try { $Name = [System.Net.Dns]::GetHostName() }
    catch { Write-Verbose ('Host name not readable: {0}' -f $_.Exception.Message) }
    if ([string]::IsNullOrWhiteSpace($Name)) { return [Environment]::MachineName }
    return $Name
}

# A computer's name for a line of the run: in a -Obfuscate run a token, with its row in
# the names file (Functions/MaskedScreen.Functions.ps1), else the name as it is.
function Get-RunLockShownHost
{
    param([AllowNull()][AllowEmptyString()][string]$Name)
    $Screen = Get-Variable -Name 'RdaMaskedScreen' -ValueOnly -ErrorAction Ignore
    if ($null -eq $Screen -or [string]::IsNullOrEmpty($Name)) { return $Name }
    return $Screen.Machine($Name)
}

function Test-RunLockThisMachine
{
    param([string]$Name)
    return [string]::Equals($Name, (Get-RunLockHostName), [System.StringComparison]::OrdinalIgnoreCase)
}

# The id of the current boot of this machine (Linux; $null elsewhere or when it
# cannot be read). A process recorded under another boot id is from before a
# restart.
function Get-RunLockBootId
{
    if (-not $IsLinux) { return $null }
    try { $Id = [System.IO.File]::ReadAllText('/proc/sys/kernel/random/boot_id').Trim() }
    catch { return $null }
    if ($Id -match '^[0-9a-f-]{36}$') { return $Id }
    return $null
}

# When this machine started (UTC; Linux, from 'btime' in /proc/stat; $null
# elsewhere or when it cannot be read).
function Get-RunLockBootTime
{
    if (-not $IsLinux) { return $null }
    try { $Lines = [System.IO.File]::ReadAllLines('/proc/stat') }
    catch { return $null }
    foreach ($Line in $Lines)
    {
        $Seconds = [long]0
        if ($Line.StartsWith('btime ') -and [long]::TryParse($Line.Substring(6).Trim(), [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$Seconds)) { return [DateTimeOffset]::FromUnixTimeSeconds($Seconds).UtcDateTime }
    }
    return $null
}

# When a process started, in clock ticks since boot, and its state (Linux;
# $null elsewhere or when it cannot be read). On Linux .NET works out
# Process.StartTime from the current wall clock, so a clock step (time
# synchronisation, a virtual machine paused or resumed) moves it; the ticks
# since boot do not move. They are field 22 of /proc/<id>/stat. The command
# name (field 2) is in parentheses and can hold spaces and parentheses, so the
# fields are counted from the last ')'.
function Get-RunLockLinuxStart
{
    param([Parameter(Mandatory = $true)][int]$ProcessId)
    if (-not $IsLinux) { return $null }
    try { $Text = [System.IO.File]::ReadAllText(('/proc/{0}/stat' -f $ProcessId)) }
    catch { return $null }
    $End = $Text.LastIndexOf([char]')')
    if ($End -lt 0) { return $null }
    $Fields = $Text.Substring($End + 1).Trim().Split(' ')
    # $Fields[0] is field 3 (the state), so field 22 is $Fields[19].
    if ($Fields.Count -lt 20) { return $null }
    $Ticks = [long]0
    if (-not [long]::TryParse($Fields[19], [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$Ticks)) { return $null }
    return [pscustomobject]@{ State = $Fields[0]; Ticks = [string]$Ticks }
}

# Whether a process with this id is running on this machine and, when they can
# be read, when it started (UTC; $null when it cannot be read) and, on Linux,
# its start in clock ticks since boot (StartTicks). A process that has ended
# but whose parent has not yet collected it (state Z) is not running.
function Get-RunLockProcess
{
    param([Parameter(Mandatory = $true)][int]$ProcessId)
    try
    {
        $Process = [System.Diagnostics.Process]::GetProcessById($ProcessId)
    }
    catch
    {
        return [pscustomobject]@{ Running = $false; StartTimeUtc = $null; StartTicks = $null }
    }
    try
    {
        $StartTimeUtc = $null
        try { $StartTimeUtc = $Process.StartTime.ToUniversalTime() }
        catch { Write-Verbose ('Start time of process {0} not readable: {1}' -f $ProcessId, $_.Exception.Message) }
        $Exited = $false
        try { $Exited = $Process.HasExited }
        catch { Write-Verbose ('Exit state of process {0} not readable: {1}' -f $ProcessId, $_.Exception.Message) }
        $Linux = Get-RunLockLinuxStart -ProcessId $ProcessId
        if ($null -ne $Linux -and $Linux.State -eq 'Z') { $Exited = $true }
        return [pscustomobject]@{ Running = (-not $Exited); StartTimeUtc = $StartTimeUtc; StartTicks = $(if ($null -ne $Linux) { $Linux.Ticks } else { $null }) }
    }
    finally
    {
        $Process.Dispose()
    }
}

# ---- Runs of the wrapper in this process ----
# Every run that holds a lock is listed, by its run id, in one table for the
# whole process (kept in the process's AppDomain data, so every runspace sees
# the same table). Each entry is the run's lock state (a synchronized
# hashtable, New-RunLockState): Path, Identity (the values that make the lock
# this run's), InvocationId, Runspace, Pipeline (the command the run's
# runspace was running when the run took the lock), Stopped (no more
# heartbeats), Released (this run no longer touches the file) and Warned.

function Get-RunLockRegistry
{
    $Domain = [System.AppDomain]::CurrentDomain
    [System.Threading.Monitor]::Enter($Domain)
    try
    {
        $Registry = $Domain.GetData('RdaRunLock.Runs.V3')
        if ($null -eq $Registry)
        {
            $Registry = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new()
            $Domain.SetData('RdaRunLock.Runs.V3', $Registry)
        }
    }
    finally
    {
        [System.Threading.Monitor]::Exit($Domain)
    }
    return , $Registry
}

# The command the calling runspace is running now ($null when it cannot be
# read). PowerShell has no public way to see from another thread whether a
# runspace is still running a given command: its RunspaceAvailability reads
# Available while a 'pwsh -File' script is still running (measured). So this
# reads the runspace's own record of its running command, a non-public
# method, here only. When it cannot be read, the heartbeat keeps going and the
# lock is removed when the session is closed (see Get-RunLockInvocationState).
function Get-RunLockCurrentPipeline
{
    try
    {
        $Method = [System.Management.Automation.Runspaces.Runspace].GetMethod('GetCurrentlyRunningPipeline', [System.Reflection.BindingFlags]'NonPublic, Instance')
        if ($null -eq $Method) { return $null }
        return $Method.Invoke([System.Management.Automation.Runspaces.Runspace]::DefaultRunspace, @())
    }
    catch
    {
        return $null
    }
}

# Whether the run behind a lock state is still going: Running, Ended (its
# runspace is closed, or the command that started it has finished, stopped or
# failed, its clean-up included) or Unknown (that command cannot be read).
# Self-contained, because the heartbeat runspace runs it too.
function Get-RunLockInvocationState
{
    param([Parameter(Mandatory = $true)]$State)
    $Runspace = $State['Runspace']
    if ($null -eq $Runspace -or $Runspace.RunspaceStateInfo.State -ne [System.Management.Automation.Runspaces.RunspaceState]::Opened) { return 'Ended' }
    $Pipeline = $State['Pipeline']
    if ($null -eq $Pipeline) { return 'Unknown' }
    $PipelineState = [string]$Pipeline.PipelineStateInfo.State
    if ($PipelineState -eq 'Completed' -or $PipelineState -eq 'Failed' -or $PipelineState -eq 'Stopped') { return 'Ended' }
    return 'Running'
}

# Lists a run in the process's table (Request-RunLock does this before the
# lock file can appear). An earlier run of the same runspace is left as it
# is: its own heartbeat removes its lock once the command that started it has
# ended, and its release at process exit when the process ends. Only the run
# that created a lock removes it.
function Register-RunLockInvocation
{
    param([Parameter(Mandatory = $true)]$State)
    $null = (Get-RunLockRegistry).TryAdd([string]$State['InvocationId'], $State)
}

function Unregister-RunLockInvocation
{
    param([Parameter(Mandatory = $true)]$State)
    $Registry = Get-RunLockRegistry
    $Removed = $null
    $null = $Registry.TryRemove([string]$State['InvocationId'], [ref]$Removed)
    $ExitRelease = 'RdaRunLock.ExitReleaseV3' -as [type]
    if ($null -ne $ExitRelease) { $ExitRelease::Remove($State) }
}

# Who holds an existing lock (from Read-RunLock), only to choose what the stop
# message says (Write-RunLockHeldMessage); no run acts on it. Returns Kind,
# Why, AgeSeconds (how long ago the heartbeat was refreshed; $null for a lock
# that is not valid). Kind is one of:
#   Running      this machine, and the process that wrote the lock is running
#                (Why: ThisSession when it is this process: a run of this
#                PowerShell session always counts as still going);
#   Ended        this machine, and that process is not running (Why:
#                ProcessGone, ProcessIdReused, Restarted);
#   Unknown      this machine, a process with that id is running, but whether
#                it is the one that wrote the lock cannot be told (Why:
#                StartUnreadable, or StartTimeDiffers on Linux for a lock
#                without the boot id and start ticks, where a clock step
#                also moves the start time);
#   OtherMachine another full host name, or this host name with another boot
#                id and a refresh after this machine started (Why: OtherBoot),
#                which is another machine with the same name, not a restart;
#   Unreadable   the lock cannot be read or holds values that are not valid.
# On Linux the process is told by the boot id and the start in clock ticks
# since boot, which a clock step does not move; elsewhere, and for a lock
# written without them, by the start time, to within one second.
function Get-RunLockHolder
{
    param([Parameter(Mandatory = $true)]$Lock)
    if (-not $Lock.Valid) { return [pscustomobject]@{ Kind = 'Unreadable'; Why = $null; AgeSeconds = $null } }
    $Age = [int][math]::Floor([math]::Max(0, ([datetime]::UtcNow - $Lock.HeartbeatUtc).TotalSeconds))
    $Holder = [pscustomobject]@{ Kind = 'Running'; Why = $null; AgeSeconds = $Age }
    if (-not (Test-RunLockThisMachine -Name $Lock.MachineName)) { $Holder.Kind = 'OtherMachine'; return $Holder }
    $BootId = $null
    if ($null -ne $Lock.BootId -and $null -ne $Lock.ProcessStartTicks) { $BootId = Get-RunLockBootId }
    if ($null -ne $BootId -and $BootId -ne $Lock.BootId)
    {
        # A restart only when the lock was last refreshed before this boot.
        $BootTime = Get-RunLockBootTime
        if ($null -ne $BootTime -and $Lock.HeartbeatUtc -lt $BootTime) { $Holder.Kind = 'Ended'; $Holder.Why = 'Restarted' }
        else { $Holder.Kind = 'OtherMachine'; $Holder.Why = 'OtherBoot' }
        return $Holder
    }
    $Process = Get-RunLockProcess -ProcessId $Lock.ProcessId
    if (-not $Process.Running) { $Holder.Kind = 'Ended'; $Holder.Why = 'ProcessGone'; return $Holder }
    if ($null -ne $BootId)
    {
        if ($null -eq $Process.StartTicks) { $Holder.Kind = 'Unknown'; $Holder.Why = 'StartUnreadable'; return $Holder }
        if ($Process.StartTicks -cne $Lock.ProcessStartTicks) { $Holder.Kind = 'Ended'; $Holder.Why = 'ProcessIdReused'; return $Holder }
    }
    elseif ($null -eq $Process.StartTimeUtc) { $Holder.Kind = 'Unknown'; $Holder.Why = 'StartUnreadable'; return $Holder }
    elseif ([math]::Abs(($Process.StartTimeUtc - $Lock.ProcessStartTimeUtc).TotalSeconds) -gt 1)
    {
        # Another process reads a process's start time to within a fraction of
        # a millisecond of what the process reads for itself.
        if ($IsLinux) { $Holder.Kind = 'Unknown'; $Holder.Why = 'StartTimeDiffers' }
        else { $Holder.Kind = 'Ended'; $Holder.Why = 'ProcessIdReused' }
        return $Holder
    }
    if ($Lock.ProcessId -eq $PID)
    {
        # A run of this PowerShell session always counts as still going: its
        # lock is removed when its command ends (its heartbeat) or when the
        # session is closed (its release at process exit).
        $Holder.Why = 'ThisSession'
    }
    return $Holder
}

# The record this run writes into its lock (all values as written).
function New-RunLockRecord
{
    param(
        [Parameter(Mandatory = $true)][datetime]$RunStartTime,
        [Parameter(Mandatory = $true)][string]$InvocationId,
        # Where the run writes its sign-in copies (Get-AzContextSnapshotFolders).
        [Parameter(Mandatory = $true)][string]$SnapshotFolder
    )
    $Self = [System.Diagnostics.Process]::GetCurrentProcess()
    try { $SelfStart = $Self.StartTime.ToUniversalTime() }
    finally { $Self.Dispose() }
    $Record = [ordered]@{
        MachineName         = (Get-RunLockHostName)
        ProcessId           = $PID
        ProcessStartTimeUtc = $SelfStart.ToString('o')
        RunStartTimeUtc     = $RunStartTime.ToUniversalTime().ToString('o')
        HeartbeatUtc        = [datetime]::UtcNow.ToString('o')
        InvocationId        = $InvocationId
        RunspaceId          = [System.Management.Automation.Runspaces.Runspace]::DefaultRunspace.Id
        SnapshotFolder      = $SnapshotFolder
    }
    # Linux: which process this is, in a form a clock step does not move.
    $BootId = Get-RunLockBootId
    $Start = Get-RunLockLinuxStart -ProcessId $PID
    if ($null -ne $BootId -and $null -ne $Start)
    {
        $Record['BootId'] = $BootId
        $Record['ProcessStartTicks'] = $Start.Ticks
    }
    return $Record
}

# Whether the lock file at Path is still this run's: the same machine name,
# process id, process start time and run id as Record (the lock record, or a
# state's Identity). Returns State (Ours, Other, Missing or Unreadable: the
# file could not be read now) and Holder (who holds it, or why it cannot be
# read). A file that is not a valid lock is not this run's. Self-contained,
# because the heartbeat runspace runs it too.
function Test-RunLockOwner
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Record
    )
    try
    {
        $Text = [System.IO.File]::ReadAllText($Path)
    }
    catch [System.IO.FileNotFoundException]
    {
        return [pscustomobject]@{ State = 'Missing'; Holder = $null }
    }
    catch
    {
        $Problem = if ($null -ne $_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        return [pscustomobject]@{ State = 'Unreadable'; Holder = $Problem }
    }
    $Values = @{}
    try
    {
        $Document = [System.Text.Json.JsonDocument]::Parse($Text)
        try
        {
            foreach ($Property in $Document.RootElement.EnumerateObject()) { $Values[$Property.Name] = $Property.Value.ToString() }
        }
        finally
        {
            $Document.Dispose()
        }
    }
    catch
    {
        return [pscustomobject]@{ State = 'Other'; Holder = 'a file that is not a valid run lock' }
    }
    foreach ($Name in 'MachineName', 'ProcessId', 'ProcessStartTimeUtc', 'InvocationId')
    {
        if ([string]$Values[$Name] -cne [string]$Record[$Name])
        {
            $Holder = if ([string]$Values['ProcessId'] -eq [string]$PID -and [string]::Equals([string]$Values['MachineName'], [string]$Record['MachineName'], [System.StringComparison]::OrdinalIgnoreCase)) { 'another run in this process' } else { 'process {0} on {1}' -f $Values['ProcessId'], $Values['MachineName'] }
            return [pscustomobject]@{ State = 'Other'; Holder = $Holder }
        }
    }
    return [pscustomobject]@{ State = 'Ours'; Holder = $null }
}

# Rewrites (NewText) or removes (-Remove) this run's lock file, only while it
# is still this run's (Test-RunLockOwner). Once it is not (another lock is in
# its place, or it is gone), Released is set and this run never writes or
# removes that file again. The heartbeat, the release and the release at
# process exit of one run take the state's own lock (its SyncRoot) first, so
# they never interleave. A rewrite goes through a temporary file written to
# disk and a rename, so a reader never sees a half-written lock. Returns
# Outcome (Written, Removed, Released (this run no longer touches the file),
# Missing, Other, Busy (another part of this run held the state for
# TimeoutSeconds) or Failed), Holder (for Other) and Problem. Self-contained,
# because the heartbeat runspace runs it too.
function Invoke-RunLockFileChange
{
    param(
        [Parameter(Mandatory = $true)]$State,
        [string]$NewText,
        [switch]$Remove,
        [int]$TimeoutSeconds = 10
    )
    $Gate = $State.SyncRoot
    $Held = $false
    try
    {
        $Held = [System.Threading.Monitor]::TryEnter($Gate, [TimeSpan]::FromSeconds($TimeoutSeconds))
        if (-not $Held) { return [pscustomobject]@{ Outcome = 'Busy'; Holder = $null; Problem = ('another part of this run held the run lock state for {0} seconds' -f $TimeoutSeconds) } }
        if ($State['Released']) { return [pscustomobject]@{ Outcome = 'Released'; Holder = $null; Problem = $null } }
        $Path = [string]$State['Path']
        $Owner = Test-RunLockOwner -Path $Path -Record $State['Identity']
        if ($Owner.State -eq 'Unreadable') { return [pscustomobject]@{ Outcome = 'Failed'; Holder = $null; Problem = $Owner.Holder } }
        if ($Owner.State -eq 'Missing' -or $Owner.State -eq 'Other')
        {
            $State['Released'] = $true
            return [pscustomobject]@{ Outcome = $Owner.State; Holder = $Owner.Holder; Problem = $null }
        }
        if ($Remove)
        {
            [System.IO.File]::Delete($Path)
            $State['Released'] = $true
            return [pscustomobject]@{ Outcome = 'Removed'; Holder = $null; Problem = $null }
        }
        $Temp = '{0}.{1}.tmp' -f $Path, [guid]::NewGuid().ToString('N').Substring(0, 8)
        try
        {
            # Written to disk before the rename, so a crash does not leave an
            # empty lock in its place.
            $TempStream = [System.IO.File]::Open($Temp, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try
            {
                $TempBytes = [System.Text.Encoding]::UTF8.GetBytes($NewText)
                $TempStream.Write($TempBytes, 0, $TempBytes.Length)
                $TempStream.Flush($true)
            }
            finally
            {
                $TempStream.Dispose()
            }
            [System.IO.File]::Move($Temp, $Path, $true)
        }
        catch
        {
            try { if ([System.IO.File]::Exists($Temp)) { [System.IO.File]::Delete($Temp) } }
            catch { Write-Verbose ('Could not remove {0}: {1}' -f $Temp, $_.Exception.Message) }
            throw
        }
        return [pscustomobject]@{ Outcome = 'Written'; Holder = $null; Problem = $null }
    }
    catch
    {
        $Problem = if ($_.Exception -is [System.Management.Automation.MethodInvocationException] -and $null -ne $_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        return [pscustomobject]@{ Outcome = 'Failed'; Holder = $null; Problem = $Problem }
    }
    finally
    {
        if ($Held) { [System.Threading.Monitor]::Exit($Gate) }
    }
}

# Removes this run's lock when the process exits, if a run of the wrapper still
# holds it then: a 'pwsh -File' run that was interrupted (Ctrl+C) or ended
# with an error ends its process right after its clean-up, before the
# heartbeat may see it. Compiled, because a process-exit handler runs on a
# thread with no PowerShell runspace. Same checks as Invoke-RunLockFileChange.
$script:RunLockTypeSource = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Text.Json;
using System.Threading;

namespace RdaRunLock
{
    public static class ExitReleaseV3
    {
        private static readonly object Gate = new object();
        private static readonly List<Hashtable> States = new List<Hashtable>();
        private static bool hooked;

        public static void Add(Hashtable state)
        {
            lock (Gate)
            {
                if (!States.Contains(state)) { States.Add(state); }
                if (!hooked)
                {
                    AppDomain.CurrentDomain.ProcessExit += OnExit;
                    hooked = true;
                }
            }
        }

        public static void Remove(Hashtable state)
        {
            lock (Gate) { States.Remove(state); }
        }

        private static void OnExit(object sender, EventArgs e)
        {
            Hashtable[] all;
            lock (Gate) { all = States.ToArray(); }
            foreach (Hashtable state in all)
            {
                try { Release(state); } catch (Exception) { }
            }
        }

        private static void Release(Hashtable state)
        {
            object gate = state.SyncRoot;
            if (!Monitor.TryEnter(gate, TimeSpan.FromSeconds(5))) { return; }
            try
            {
                if (true.Equals(state["Released"])) { return; }
                string path = Convert.ToString(state["Path"], CultureInfo.InvariantCulture);
                string text;
                try { text = File.ReadAllText(path); }
                catch (IOException) { return; }
                catch (UnauthorizedAccessException) { return; }
                if (IsOwn(text, state["Identity"] as Hashtable))
                {
                    File.Delete(path);
                    state["Released"] = true;
                }
            }
            finally
            {
                Monitor.Exit(gate);
            }
        }

        private static bool IsOwn(string text, Hashtable identity)
        {
            if (identity == null) { return false; }
            try
            {
                using (JsonDocument document = JsonDocument.Parse(text))
                {
                    if (document.RootElement.ValueKind != JsonValueKind.Object) { return false; }
                    foreach (string name in new[] { "MachineName", "ProcessId", "ProcessStartTimeUtc", "InvocationId" })
                    {
                        JsonElement value;
                        if (!document.RootElement.TryGetProperty(name, out value)) { return false; }
                        if (!string.Equals(value.ToString(), Convert.ToString(identity[name], CultureInfo.InvariantCulture), StringComparison.Ordinal)) { return false; }
                    }
                    return true;
                }
            }
            catch (JsonException)
            {
                return false;
            }
        }
    }
}
'@

# The state of a lock this run has just taken (see Get-RunLockRegistry): the
# values that make the lock this run's, and the runspace and the command that
# took it.
function New-RunLockState
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Record
    )
    $Identity = @{}
    foreach ($Name in 'MachineName', 'ProcessId', 'ProcessStartTimeUtc', 'InvocationId') { $Identity[$Name] = [string]$Record[$Name] }
    return [hashtable]::Synchronized(@{
            Path         = $Path
            Identity     = $Identity
            InvocationId = [string]$Record['InvocationId']
            Runspace     = [System.Management.Automation.Runspaces.Runspace]::DefaultRunspace
            Pipeline     = (Get-RunLockCurrentPipeline)
            Stopped      = $false
            Released     = $false
            Warned       = $false
            Beating      = $false
        })
}

# The runspace the heartbeat runs in.
function New-RunLockHeartbeatRunspace
{
    $Runspace = [runspacefactory]::CreateRunspace($Host)
    $Runspace.Open()
    return $Runspace
}

# Starts the background runspace that rewrites the heartbeat every
# IntervalSeconds and, once the command that started the run has finished (its
# clean-up included), releases the lock and stops. That covers a run ended by
# an error or by Ctrl+C in an interactive session, where the process goes on
# (Cloud Shell runs every command in one pwsh process). In 'pwsh -File' the
# process exits right after the run, so the lock is also released at process
# exit. A runspace of its own rather than Start-ThreadJob: thread jobs share
# one limit of five running jobs per process, and on a sequential run the
# metrics phase (Extension/Metrics.ps1) runs its calls as thread jobs in this
# process, so a heartbeat thread job would hold one of those five for the
# whole run. Returns $false, after one ERROR line, when the heartbeat cannot
# start: without it the lock would not be released when the command ends in a
# session that goes on, so the caller stops before reading or writing any run
# state. The release at process exit needs a compiled handler; when that
# cannot be set up, one warning says so and the run goes on.
function Start-RunLockHeartbeat
{
    param(
        [Parameter(Mandatory = $true)]$Lock,
        [int]$IntervalSeconds = 60
    )
    # Request-RunLock listed the run when it took the lock; the heartbeat
    # attaches to that entry.
    $State = $Lock.State
    if ($null -eq $State)
    {
        $State = New-RunLockState -Path $Lock.Path -Record $Lock.Record
        $Lock.State = $State
        Register-RunLockInvocation -State $State
    }
    try
    {
        $Runspace = New-RunLockHeartbeatRunspace
        $PowerShell = [powershell]::Create()
        $PowerShell.Runspace = $Runspace
        $Loop = {
            param($State, $Record, $IntervalSeconds, $Functions)
            foreach ($Name in $Functions.Keys) { Set-Item -Path ('Function:{0}' -f $Name) -Value ([scriptblock]::Create($Functions[$Name])) }
            $Warned = $false
            $Due = [datetime]::UtcNow.AddSeconds($IntervalSeconds)
            while (-not $State['Stopped'] -and -not $State['Released'])
            {
                Start-Sleep -Milliseconds 250
                if ((Get-RunLockInvocationState -State $State) -eq 'Ended')
                {
                    $null = Invoke-RunLockFileChange -State $State -Remove
                    $State['Stopped'] = $true
                    Unregister-RunLockInvocation -State $State
                    break
                }
                if ([datetime]::UtcNow -lt $Due) { continue }
                $Due = [datetime]::UtcNow.AddSeconds($IntervalSeconds)
                $Copy = [ordered]@{}
                foreach ($Key in $Record.Keys) { $Copy[$Key] = $Record[$Key] }
                $Copy['HeartbeatUtc'] = [datetime]::UtcNow.ToString('o')
                $Change = Invoke-RunLockFileChange -State $State -NewText ($Copy | ConvertTo-Json -Compress)
                if ($Change.Outcome -eq 'Failed' -or $Change.Outcome -eq 'Busy')
                {
                    if (-not $Warned)
                    {
                        Write-Host ('WARNING: Could not refresh the run lock {0}: {1}. The run goes on; the lock shows the time of its last refresh.' -f $State['Path'], $Change.Problem) -ForegroundColor Yellow
                        $Warned = $true
                    }
                    continue
                }
                if ($Change.Outcome -eq 'Other' -or $Change.Outcome -eq 'Missing')
                {
                    $Why = if ($Change.Outcome -eq 'Missing') { 'it was removed' } else { 'it is now held by {0}' -f $Change.Holder }
                    Write-Host ('WARNING: This run no longer refreshes or removes the run lock {0}: {1}. The run goes on.' -f $State['Path'], $Why) -ForegroundColor Yellow
                    $State['Warned'] = $true
                    $State['Stopped'] = $true
                    break
                }
            }
        }
        $Functions = @{}
        foreach ($Name in 'Get-RunLockInvocationState', 'Invoke-RunLockFileChange', 'Test-RunLockOwner', 'Get-RunLockRegistry', 'Unregister-RunLockInvocation')
        {
            $Functions[$Name] = (Get-Command -Name $Name -CommandType Function).ScriptBlock.ToString()
        }
        $null = $PowerShell.AddScript($Loop.ToString()).AddArgument($State).AddArgument($Lock.Record).AddArgument($IntervalSeconds).AddArgument($Functions)
        $Lock.Heartbeat = [pscustomobject]@{ PowerShell = $PowerShell; Runspace = $Runspace; Handle = $PowerShell.BeginInvoke() }
        $State['Beating'] = $true
    }
    catch
    {
        Write-Host ''
        Write-Host ('ERROR: Could not start the heartbeat of the run lock {0}: {1}' -f $Lock.Path, (Get-RunLockErrorText -ErrorRecord $_)) -ForegroundColor Red
        Write-Host '  Without it, this run''s lock would not be refreshed, and would not be removed if the run ended with an error in a session that goes on, so this run stopped before reading or writing any run state.' -ForegroundColor Red
        # Release the new lock and take the run off the list now.
        Remove-RunLock -Lock $Lock
        return $false
    }
    try
    {
        # A run in another runspace of this process may compile it at the same
        # moment; the type it compiled serves this run too.
        try { if (-not ('RdaRunLock.ExitReleaseV3' -as [type])) { Add-Type -TypeDefinition $script:RunLockTypeSource -ErrorAction Stop } }
        catch { if (-not ('RdaRunLock.ExitReleaseV3' -as [type])) { throw } }
        ('RdaRunLock.ExitReleaseV3' -as [type])::Add($State)
    }
    catch
    {
        Write-Host ('WARNING: Could not set up the release of the run lock {0} at process exit: {1}. The run goes on. If it is interrupted or ends with an error, the lock is removed when its command ends; when its process exits before that (pwsh -File, a closed session), the lock stays and the next run stops with the command to remove it.' -f $Lock.Path, (Get-RunLockErrorText -ErrorRecord $_)) -ForegroundColor Yellow
    }
    return $true
}

function Stop-RunLockHeartbeat
{
    param([Parameter(Mandatory = $true)]$Lock)
    if ($null -ne $Lock.State) { $Lock.State['Stopped'] = $true }
    if ($null -eq $Lock.Heartbeat) { return }
    try
    {
        $Lock.Heartbeat.PowerShell.Stop()
        $Lock.Heartbeat.PowerShell.Dispose()
        $Lock.Heartbeat.Runspace.Dispose()
    }
    catch
    {
        Write-Verbose ('Stopping the run lock heartbeat failed: {0}' -f $_.Exception.Message)
    }
    $Lock.Heartbeat = $null
}

# How long ago a time was, for the messages: seconds under 2 minutes, minutes
# under 2 hours, hours under 2 days, then days.
function Format-RunLockAge
{
    param([Parameter(Mandatory = $true)][int]$Seconds)
    if ($Seconds -lt 120) { return ('{0} seconds' -f $Seconds) }
    if ($Seconds -lt 7200) { return ('{0} minutes' -f [int][math]::Floor($Seconds / 60)) }
    if ($Seconds -lt 172800) { return ('{0} hours' -f [int][math]::Floor($Seconds / 3600)) }
    return ('{0} days' -f [int][math]::Floor($Seconds / 86400))
}

# Removes, with one line each, the temporary files '<lock>.<8 hex>.tmp' that a
# run leaves next to the lock when it is killed while it refreshes its lock
# (Invoke-RunLockFileChange). Called right after this run created the lock:
# only the run that holds the lock writes them, so one that is there now was
# left by an earlier run.
function Remove-RunLockTemp
{
    param([Parameter(Mandatory = $true)][string]$Path)
    $Folder = Split-Path -Path $Path -Parent
    $Leaf = Split-Path -Path $Path -Leaf
    $Pattern = '^{0}\.[0-9a-f]{{8}}\.tmp$' -f [regex]::Escape($Leaf)
    try
    {
        $Files = @([System.IO.Directory]::EnumerateFiles($Folder, ($Leaf + '.*.tmp')) | Where-Object { [System.IO.Path]::GetFileName($_) -match $Pattern } | Sort-Object)
    }
    catch
    {
        Write-Verbose ('Could not list {0}: {1}' -f $Folder, (Get-RunLockErrorText -ErrorRecord $_))
        return
    }
    foreach ($File in $Files)
    {
        try
        {
            [System.IO.File]::Delete($File)
            Write-Host ('Removed {0}: a run left it when it was stopped while it refreshed its run lock.' -f $File) -ForegroundColor Yellow
        }
        catch
        {
            Write-Host ('WARNING: Could not remove {0}, left by a run that was stopped while it refreshed its run lock: {1}' -f $File, (Get-RunLockErrorText -ErrorRecord $_)) -ForegroundColor Yellow
        }
    }
}

# Takes the lock for this run. The run is listed in the process's table first
# (Register-RunLockInvocation), so a run in another runspace of this process
# that reads the new lock finds it listed, and it is taken off the list again
# when the request ends without the lock. The file is created only if it is
# absent, so of two runs that start together exactly one gets it, and it is
# written to disk before the run goes on. A lock that is there already is never
# replaced or removed: the run does not get the lock, and Held (the lock as
# read) and Holder (Get-RunLockHolder) say who holds it. When the lock is gone
# again by the time it is read (its run released it in between), the run tries
# to create it again, at most MaxAttempts times in all. When it is the lock of
# a run of this PowerShell session, the run waits up to
# SessionWaitMilliseconds, once, for it to go (a command that ended an instant
# ago is released by its heartbeat within a quarter of a second), then tries
# to create it again; a lock still there is that of a run still going. Returns Acquired, Path,
# Record, Text (the lock as written), State and Heartbeat (set by
# Start-RunLockHeartbeat), Held, Holder and Problem (why the lock could not be
# created, when there is no lock to name).
function Request-RunLock
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][datetime]$RunStartTime,
        [int]$MaxAttempts = 3,
        [int]$SessionWaitMilliseconds = 1000
    )
    $Result = [pscustomobject]@{ Acquired = $false; Path = $Path; Record = $null; Text = $null; State = $null; Heartbeat = $null; Held = $null; Holder = $null; Problem = $null }
    $InvocationId = [guid]::NewGuid().ToString()
    $State = New-RunLockState -Path $Path -Record (New-RunLockRecord -RunStartTime $RunStartTime -InvocationId $InvocationId -SnapshotFolder (Get-AzContextSnapshotFolder -InventoryRoot (Split-Path -Parent $Path)))
    $null = (Get-RunLockRegistry).TryAdd($InvocationId, $State)
    try
    {
        return (Request-RunLockListed -Result $Result -State $State -RunStartTime $RunStartTime -InvocationId $InvocationId -MaxAttempts $MaxAttempts -SessionWaitMilliseconds $SessionWaitMilliseconds)
    }
    finally
    {
        if (-not $Result.Acquired) { Unregister-RunLockInvocation -State $State }
    }
}

# The attempts of Request-RunLock, made while this run is listed.
function Request-RunLockListed
{
    param(
        [Parameter(Mandatory = $true)]$Result,
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][datetime]$RunStartTime,
        [Parameter(Mandatory = $true)][string]$InvocationId,
        [int]$MaxAttempts = 3,
        [int]$SessionWaitMilliseconds = 1000
    )
    $Path = $Result.Path
    $Waited = $false
    for ($Attempt = 1; $Attempt -le $MaxAttempts; $Attempt++)
    {
        $Record = New-RunLockRecord -RunStartTime $RunStartTime -InvocationId $InvocationId -SnapshotFolder (Get-AzContextSnapshotFolder -InventoryRoot (Split-Path -Parent $Path))
        $Text = $Record | ConvertTo-Json -Compress
        $Bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $Stream = $null
        try
        {
            $Stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        }
        catch
        {
            $Result.Problem = Get-RunLockErrorText -ErrorRecord $_
        }
        if ($null -ne $Stream)
        {
            try
            {
                $Stream.Write($Bytes, 0, $Bytes.Length)
                # On disk before the run goes on, so a crash does not leave an
                # empty lock.
                $Stream.Flush($true)
                $Stream.Dispose()
            }
            catch
            {
                # Created but not written (for example a full disk): remove the
                # empty file so later runs do not stop on it.
                $Result.Problem = Get-RunLockErrorText -ErrorRecord $_
                $Stream.Dispose()
                Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
                continue
            }
            $Result.State = $State
            Register-RunLockInvocation -State $State
            Remove-RunLockTemp -Path $Path
            $Result.Acquired = $true
            $Result.Record = $Record
            $Result.Text = $Text
            $Result.Held = $null
            $Result.Holder = $null
            $Result.Problem = $null
            return $Result
        }
        $Held = Read-RunLock -Path $Path
        # Gone already: its run released it in between (or the file could not
        # be created for another reason, kept in Problem). Try again.
        if (-not $Held.Exists) { continue }
        $Result.Held = $Held
        $Result.Holder = Get-RunLockHolder -Lock $Held
        $Result.Problem = $null
        if ($Result.Holder.Why -eq 'ThisSession' -and -not $Waited -and $Attempt -lt $MaxAttempts)
        {
            # Only that run removes it; nothing is taken over.
            $Waited = $true
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            while ([System.IO.File]::Exists($Path) -and $Clock.ElapsedMilliseconds -lt $SessionWaitMilliseconds) { Start-Sleep -Milliseconds 25 }
            continue
        }
        return $Result
    }
    return $Result
}

# What a run that did not get the lock prints before it stops with exit 1:
# who holds the lock (host name, process id and start, the last refresh and
# how long ago), then one of four things by what Get-RunLockHolder found:
# the process is running on this machine (wait for it or stop it; no remove
# command, since removing a live lock would give two holders); it is not
# running (the remove command); another machine, or this machine but the
# process cannot be told apart (how to check, and the remove command for once
# no run is using the folder); the lock cannot be read (the remove command,
# with the same check first). When there was no lock to name, the reason the
# lock could not be created.
function Write-RunLockHeldMessage
{
    param(
        [Parameter(Mandatory = $true)]$Request,
        [Parameter(Mandatory = $true)][string]$Tenant
    )
    $Held = $Request.Held
    $Holder = $Request.Holder
    $Remove = "    Remove-Item -LiteralPath '{0}' -Force" -f ($Request.Path -replace "'", "''")
    $Stopped = 'so this run stopped before reading or writing any run state.'
    Write-Host ''
    if ($null -eq $Held -or $null -eq $Holder)
    {
        Write-Host ('ERROR: Could not create the run lock for tenant {0}, {1}' -f $Tenant, $Stopped) -ForegroundColor Red
        Write-Host ('  Lock file: {0}' -f $Request.Path) -ForegroundColor Red
        Write-Host ('  Reason:    {0}' -f $Request.Problem) -ForegroundColor Red
        return
    }
    if ($Holder.Kind -eq 'Unreadable')
    {
        Write-Host ('ERROR: The run lock for tenant {0} cannot be read ({1}), {2}' -f $Tenant, $Held.Problem, $Stopped) -ForegroundColor Red
        Write-Host ('  Lock file:    {0}' -f $Request.Path) -ForegroundColor Red
        if ($null -ne $Held.FileWriteTimeUtc) { Write-Host ('  Last written: {0} ({1} ago)' -f (Format-RunLockTime -Value $Held.FileWriteTimeUtc), (Format-RunLockAge -Seconds ([int][math]::Floor([math]::Max(0, ([datetime]::UtcNow - $Held.FileWriteTimeUtc).TotalSeconds))))) -ForegroundColor Red }
        Write-Host '  It was read again for about 2 seconds. Which machine and process hold it is not known; it may have been left by a run that stopped while it was writing it.' -ForegroundColor Yellow
        Write-Host '  Check that no run for this tenant is going on any machine that uses this folder. Then remove the lock and run this command again:' -ForegroundColor Yellow
        Write-Host $Remove -ForegroundColor Yellow
        return
    }
    $Started = Format-RunLockTime -Value $Held.ProcessStartTimeUtc
    $Machine = Get-RunLockShownHost -Name $Held.MachineName
    Write-Host ('ERROR: Another run for tenant {0} holds the lock on this inventory folder, {1}' -f $Tenant, $Stopped) -ForegroundColor Red
    Write-Host ('  Lock file:    {0}' -f $Request.Path) -ForegroundColor Red
    Write-Host ('  Held by:      process {0} on {1}, started {2}; its run started {3}' -f $Held.ProcessId, $Machine, $Started, (Format-RunLockTime -Value $Held.RunStartTimeUtc)) -ForegroundColor Red
    # The run key the holder printed when it took the lock ('Run lock: ...').
    $HeldKey = Get-RunLockRunKey -InvocationId ([string]$Held.InvocationId)
    if (-not [string]::IsNullOrEmpty($HeldKey)) { Write-Host ('  Run key:      {0}' -f $HeldKey) -ForegroundColor Red }
    Write-Host ('  Last refresh: {0} ({1} ago)' -f (Format-RunLockTime -Value $Held.HeartbeatUtc), (Format-RunLockAge -Seconds $Holder.AgeSeconds)) -ForegroundColor Red
    $Check = "Get-Process -Id {0} | Select-Object Id, ProcessName, @{{ Name = 'StartTimeUtc'; Expression = {{ `$_.StartTime.ToUniversalTime() }} }}" -f $Held.ProcessId
    switch ($Holder.Kind)
    {
        'Running'
        {
            if ($Holder.Why -eq 'ThisSession')
            {
                Write-Host ('  It is held by a run of this PowerShell session (process {0}), which counts as a run that is still going.' -f $Held.ProcessId) -ForegroundColor Yellow
                Write-Host '  The lock is removed when that command ends, or when this session is closed; then run this command again.' -ForegroundColor Yellow
            }
            else
            {
                Write-Host ('  Process {0} on this machine is still running, so a run is using this folder.' -f $Held.ProcessId) -ForegroundColor Yellow
                Write-Host '  Wait for that run to finish, or stop it, then run this command again.' -ForegroundColor Yellow
            }
        }
        'Ended'
        {
            $Why = switch ($Holder.Why)
            {
                'ProcessIdReused' { 'process {0} on this machine is now another process' -f $Held.ProcessId }
                'Restarted' { 'this machine has restarted since' }
                default { 'process {0} is not running on this machine' -f $Held.ProcessId }
            }
            Write-Host ('  That run is no longer running ({0}). It ended without removing its lock, for example because it was killed or its terminal or Cloud Shell session was closed.' -f $Why) -ForegroundColor Yellow
            Write-Host '  Remove the lock, then run this command again:' -ForegroundColor Yellow
            Write-Host $Remove -ForegroundColor Yellow
        }
        'Unknown'
        {
            $Why = if ($Holder.Why -eq 'StartTimeDiffers') { 'its start time differs from the recorded one, and a change of the clock also moves it' } else { 'its start time cannot be read' }
            Write-Host ('  A process {0} is running on this machine, but whether it is the run that wrote the lock cannot be told ({1}).' -f $Held.ProcessId, $Why) -ForegroundColor Yellow
            Write-Host ('  To check: {0}' -f $Check) -ForegroundColor Yellow
            Write-Host ('  Once you know that no run is using this folder (no process {0} that started at {1} is running), remove the lock, then run this command again:' -f $Held.ProcessId, $Started) -ForegroundColor Yellow
            Write-Host $Remove -ForegroundColor Yellow
        }
        default
        {
            if ($Holder.Why -eq 'OtherBoot') { Write-Host ('  The lock names this host name, {0}, but another start of the machine, and it was refreshed after this machine started: it is from another machine with the same name, so whether that run is still going cannot be checked from here.' -f $Machine) -ForegroundColor Yellow }
            else { Write-Host ('  The lock is from another machine, {0}, so whether that run is still going cannot be checked from here.' -f $Machine) -ForegroundColor Yellow }
            Write-Host ('  To check, on {0}: {1}' -f $Machine, $Check) -ForegroundColor Yellow
            Write-Host ('  Once you know that no run is using this folder (no process {0} that started at {1} is running on {2}), remove the lock, then run this command again:' -f $Held.ProcessId, $Started, $Machine) -ForegroundColor Yellow
            Write-Host $Remove -ForegroundColor Yellow
        }
    }
}

# Releases this run's lock on its way out: removes the lock file only while it
# is still this run's (Invoke-RunLockFileChange), then stops the heartbeat.
# Safe to call twice. A lock that is no longer this run's is left in place,
# with one warning for the run (none when the heartbeat already gave it).
function Remove-RunLock
{
    param($Lock)
    if ($null -eq $Lock -or -not $Lock.Acquired) { return }
    $Lock.Acquired = $false
    $State = $Lock.State
    if ($null -eq $State)
    {
        # A lock object that Request-RunLock did not make.
        $State = New-RunLockState -Path ([string]$Lock.Path) -Record $Lock.Record
        $State['Stopped'] = $true
    }
    $Change = Invoke-RunLockFileChange -State $State -Remove
    Stop-RunLockHeartbeat -Lock $Lock
    Unregister-RunLockInvocation -State $State
    if ($Change.Outcome -eq 'Other' -and -not $State['Warned'])
    {
        Write-Host ('WARNING: Left the run lock {0} in place: it is now held by {1}.' -f $Lock.Path, $Change.Holder) -ForegroundColor Yellow
        $State['Warned'] = $true
    }
    elseif ($Change.Outcome -eq 'Failed' -or $Change.Outcome -eq 'Busy')
    {
        Write-RunLockNotRemoved -Path $Lock.Path -Reason $Change.Problem
    }
}

function Write-RunLockNotRemoved
{
    param([string]$Path, [string]$Reason)
    Write-Host ('WARNING: The run lock {0} was not removed: {1}' -f $Path, $Reason) -ForegroundColor Yellow
    Write-Host ("  Until it is removed, every run for this tenant in this folder stops with exit 1. To remove it now: Remove-Item -LiteralPath '{0}' -Force" -f ($Path -replace "'", "''")) -ForegroundColor Yellow
}

# ---- Stream worker output + per-stream state --------------------------------

function Write-Stream
{
    param([string]$Message, [string]$Color = 'Gray')
    # The text of an error can hold the address of a proxy with its user and password.
    Write-Host ("{0} {1}" -f $Tag, (Hide-RdaProxySignIn -Text $Message)) -ForegroundColor $Color
}

function Read-StreamState
{
    # $RunId: a file of another run (Test-StreamStateRunId) reads as empty.
    param([string]$Path, [string]$RunId)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ Completed = @(); Failed = @(); Reports = @() } }
    try
    {
        $Obj = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        # The wrapper moves a file that is not the right shape aside before any
        # stream starts; one left in place is not used either, nor one of
        # another run.
        $Problem = Get-ResumeStateShapeProblem -Record $Obj -Kind Stream
        if ($null -ne $Problem) { throw ('it is not the right shape ({0})' -f $Problem) }
        if (-not (Test-StreamStateRunId -State $Obj -RunId $RunId)) { return @{ Completed = @(); Failed = @(); Reports = @() } }
        return @{
            Completed = if ($null -eq $Obj.Completed) { @() } else { @($Obj.Completed) }
            # Backward-compatible: state files written by an older worker had
            # no FailedAttempts key, so default to @().
            # A [null] an older worker wrote after its last failure was cleared is
            # no failure, as in Get-FailedAttempts.
            Failed    = if ($null -eq $Obj.FailedAttempts) { @() } else { @($Obj.FailedAttempts | Where-Object { $null -ne $_ }) }
            # Same for Reports (see New-CompletedReportRecord).
            Reports   = if ($null -eq $Obj.Reports) { @() } else { @($Obj.Reports) }
        }
    }
    catch
    {
        # Its own guard, as in Write-StreamState: this runs at stream start,
        # and a warning that cannot be written must not end the stream.
        $StateError = $_.Exception.Message
        try { Write-Stream ("WARNING: could not read stream state at {0}: {1}" -f $Path, $StateError) 'Yellow' }
        catch { $null = $_ }
        return @{ Completed = @(); Failed = @(); Reports = @() }
    }
}

function Write-StreamState
{
    param([string]$Path, [string[]]$Completed, $FailedAttempts = @(), $Reports = @())
    $State = [ordered]@{
        Tenant         = $TenantID
        StreamId       = $StreamId
        # The run this file belongs to (Test-StreamStateRunId).
        RunId          = $RunId
    }
    # The run's record (start time, settings, cost window), as the parent run
    # passed it ($StreamRunRecord), in the same write as the lists, so a run
    # that continues from this file can check them (Read-StreamRunInfo).
    $Record = Get-Variable -Name 'StreamRunRecord' -ValueOnly -ErrorAction SilentlyContinue
    if ($Record -is [System.Management.Automation.PSCustomObject])
    {
        foreach ($Key in @(Get-ResumeRunInfoKeys)) { $P = $Record.PSObject.Properties[$Key]; if ($null -ne $P) { $State[$Key] = $P.Value } }
    }
    $State.Completed = $Completed
    # A $null (the empty list Remove-FailedAttempt gives back, once
    # assigned) is dropped, so the file holds [] and never [null],
    # as in Save-CompletedSubscriptionIds.
    $State.FailedAttempts = @($FailedAttempts | Where-Object { $null -ne $_ })
    $State.Reports = @($Reports)
    try
    {
        Write-RdaTextFile -Path "$Path.tmp" -Text ($State | ConvertTo-Json -Depth 6)
        # Swapped into place in one rename, as Save-CompletedSubscriptionIds
        # does: a stream stopped during the write (Ctrl+C, a killed process)
        # leaves the file it had, never one cut short, which the next run could
        # not read and would put aside with the failures it holds.
        [System.IO.File]::Move("$Path.tmp", $Path, $true)
    }
    catch
    {
        # A failed write (the folder is gone, the disk is full, or the swap of the
        # temp file) is named. The wrapper then takes the subscription from the stream summary: one that worked is in
        # its success rows, which clear its failure entry so -ResumeFailedOnly
        # does not run it again; one that failed is in its Failed rows, which
        # the wrapper adds to the resume state for -ResumeFailedOnly. Should
        # the stream stop before its summary, the next -Resume runs a
        # subscription that worked again.
        # Its own guard, as in Save-CompletedSubscriptionIds.
        $StateError = $_.Exception.Message
        try { Write-Stream ("WARNING: failed to persist stream state to {0}: {1}" -f $Path, $StateError) 'Yellow' }
        catch { $null = $_ }
        try { Remove-ResumeStateTempPath -Path "$Path.tmp" }
        catch { $null = $_ }
    }
}

# The one reader of a stream's summary (the parsed JSON a stream worker wrote)
# for the wrapper's aggregation. The summary is taken as this run's summary of
# the stream only when every field the aggregation reads has the shape the
# worker writes:
#   RunId                  this run's (-RunId): a summary another run wrote
#                          in the same inventory root is not this run's
#   StreamId               this stream's
#   ResourceCounts         absent, or a list of rows: Id text, Name text or
#                          empty, Count a whole number of 0 or more, Zip
#                          empty or a path
#   Failed                 absent, or a list of rows: Id text, Name text or
#                          empty, Reason text, and SignIn absent or text (as
#                          on NotAttempted; the worker writes it there)
#   ConsumptionRecords     absent, or a whole number of 0 or more
#   ConsumptionFailedSubs, MetricsFailedSubs, CollectorFailures
#                          absent, or lists of rows: Id text; Name, Message
#                          and Module text or empty when present;
#                          SubscriptionId text, not empty, on a sign-in
#                          ('(auth)') row, else text or empty when present
#   Status, Reason         absent, or text
#   ProxySignIn            $true when the network wait of the stream gave up on a
#                          proxy that asks for a sign-in; any other value is $false
#   Skipped, NoReport, Incomplete
#                          absent, or lists of rows: Id text, Name text or
#                          empty, and on Incomplete a Reason text or empty;
#                          the subscriptions the stream skipped on -Resume,
#                          ran with no zip, or ran with metrics or
#                          consumption left incomplete (not outcome rows)
#   NotAttempted           absent, or a list of rows as above, with a Reason:
#                          the subscriptions the stream did not collect
#                          because it could not save their write-ahead
#                          count first, because Azure could not be
#                          reached (Network $true when present), or because
#                          the sign-in ran out, the one whose collection met
#                          it included (SignIn absent or text: why the sign-in
#                          ran out, Get-RdaSignInLostKind) (an outcome row:
#                          nothing is counted)
#   RunReports             absent, or a list of report records
#                          (New-CompletedReportRecord): Id text, Name text or
#                          empty, Zip a path relative to the inventory folder
#                          (not rooted, no '..'), Obfuscated true or false
#                          when present; the zips the output check and the
#                          consolidated zip take for this stream
#   FailedStep             absent, or 'module', 'autosave' or 'import' (the
#                          step that stopped a stream that did not start)
# and it holds exactly one row (ResourceCounts, Failed or NotAttempted) for every
# subscription the stream ran this time (-ExpectedIds), and no row for any
# other subscription. Returns Accepted $true with the checked
# values, which are all the aggregation uses, or Accepted $false with the
# reason. The reason is fixed text and counts only (the values can hold real
# names). A bad value never throws here.
function Resolve-StreamSummary
{
    param(
        $Summary,
        # Empty for a run that continues a resume state written before run ids existed.
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$RunId,
        [string]$StreamId,
        [string[]]$ExpectedIds = @(),
        # The inventory folder: when given, each report record's Zip must be the
        # zip its subscription's success row names.
        [string]$InventoryRoot = ''
    )

    $NotConfirmed = { param([string]$Reason) [pscustomobject]@{ Accepted = $false; Reason = $Reason } }
    $IsObject = { param($Value) $Value -is [System.Management.Automation.PSCustomObject] }
    # A JSON list, or absent. One object, text or a number is not a list.
    $IsList = { param($Value) $null -eq $Value -or $Value -is [array] }
    $IsText = { param($Value) $Value -is [string] }
    $IsTextOrEmpty = { param($Value) $null -eq $Value -or $Value -is [string] }
    $IsCount = { param($Value) ($Value -is [int] -or $Value -is [long]) -and $Value -ge 0 -and $Value -le [int]::MaxValue }
    $Field = { param($Object, [string]$Name) $Object.PSObject.Properties[$Name] }
    # The rows of a list field; none when it is absent or empty.
    $ListRows = { param($Object, [string]$Name) $List = & $Field $Object $Name; if ($null -ne $List -and $List.Value -is [array]) { , $List.Value } else { , @() } }
    # Why a row's sign-in ran out (SignIn): its text, or empty when it is absent
    # or not text, which the advice reads as a sign-in to make again.
    $SignInKind = { param($Row) $Value = & $Field $Row 'SignIn'; if ($null -ne $Value -and (& $IsText $Value.Value)) { [string]$Value.Value } else { '' } }

    if (-not (& $IsObject $Summary)) { return (& $NotConfirmed 'it is not a JSON object') }
    $RunField = & $Field $Summary 'RunId'
    if ($null -eq $RunField -or -not (& $IsText $RunField.Value) -or $RunField.Value -ne $RunId) { return (& $NotConfirmed 'it is not from this run') }
    $StreamField = & $Field $Summary 'StreamId'
    if ($null -eq $StreamField -or [string]$StreamField.Value -ne [string]$StreamId)
    {
        $Named = if ($null -eq $StreamField) { '' } else { [string]$StreamField.Value }
        return (& $NotConfirmed ("it names stream '{0}'" -f $Named))
    }
    foreach ($Name in @('Status', 'Reason'))
    {
        $Value = & $Field $Summary $Name
        if ($null -ne $Value -and -not (& $IsTextOrEmpty $Value.Value)) { return (& $NotConfirmed ('its {0} is not text' -f $Name)) }
    }
    foreach ($Name in @('ResourceCounts', 'Failed', 'ConsumptionFailedSubs', 'MetricsFailedSubs', 'CollectorFailures', 'Skipped', 'NoReport', 'Incomplete', 'NotAttempted', 'RunReports'))
    {
        $Value = & $Field $Summary $Name
        if ($null -ne $Value -and -not (& $IsList $Value.Value)) { return (& $NotConfirmed ('its {0} is not a list' -f $Name)) }
    }
    $FailedStep = ''
    $StepField = & $Field $Summary 'FailedStep'
    if ($null -ne $StepField -and $null -ne $StepField.Value)
    {
        if (-not (& $IsText $StepField.Value) -or @('module', 'autosave', 'import') -cnotcontains $StepField.Value) { return (& $NotConfirmed 'its FailedStep is not module, autosave or import') }
        $FailedStep = [string]$StepField.Value
    }

    # The report records: the output check and the consolidated zip take the
    # zip each names under the inventory folder (Get-RunReportZipItems).
    $RunReports = @()
    $BadRows = 0
    foreach ($Row in (& $ListRows $Summary 'RunReports'))
    {
        $Ok = (& $IsObject $Row)
        if ($Ok)
        {
            $Id = & $Field $Row 'Id'
            $RowName = & $Field $Row 'Name'
            $Zip = & $Field $Row 'Zip'
            $Obf = & $Field $Row 'Obfuscated'
            $IdOk = $null -ne $Id -and (& $IsText $Id.Value) -and $Id.Value -ne ''
            $NameOk = $null -eq $RowName -or (& $IsTextOrEmpty $RowName.Value)
            $ZipOk = $null -ne $Zip -and (& $IsText $Zip.Value) -and $Zip.Value -ne '' -and $(try { -not [System.IO.Path]::IsPathRooted($Zip.Value) } catch { $false }) -and (@($Zip.Value -split '[\\/]') -notcontains '..') -and (Test-ReportZipRecordPath -Path $Zip.Value)
            $ObfOk = $null -eq $Obf -or $Obf.Value -is [bool]
            $Ok = $IdOk -and $NameOk -and $ZipOk -and $ObfOk
        }
        if (-not $Ok) { $BadRows++; continue }
        $RunReports += [pscustomobject]@{
            Id         = [string]$Id.Value
            Name       = if ($null -eq $RowName) { '' } else { [string]$RowName.Value }
            Zip        = [string]$Zip.Value
            Obfuscated = if ($null -eq $Obf) { $false } else { [bool]$Obf.Value }
        }
    }
    if ($BadRows -gt 0) { return (& $NotConfirmed ('{0} of its RunReports row(s) have no Id, or a Zip that is not a .zip file in a report folder under the inventory folder' -f $BadRows)) }

    # Success rows: Count must be there (on a row with no Count, $Row.Count is
    # PowerShell's own count of 1) and a whole number of 0 or more; Zip empty
    # or a path the output verification can look for.
    $ResourceCounts = @()
    $BadRows = 0
    foreach ($Row in (& $ListRows $Summary 'ResourceCounts'))
    {
        $Ok = (& $IsObject $Row)
        if ($Ok)
        {
            $Id = & $Field $Row 'Id'
            $RowName = & $Field $Row 'Name'
            $Count = & $Field $Row 'Count'
            $Zip = & $Field $Row 'Zip'
            $ZipValue = if ($null -eq $Zip) { $null } else { $Zip.Value }
            $IdOk = $null -ne $Id -and (& $IsText $Id.Value) -and $Id.Value -ne ''
            $NameOk = $null -eq $RowName -or (& $IsTextOrEmpty $RowName.Value)
            $CountOk = $null -ne $Count -and (& $IsCount $Count.Value)
            $ZipOk = $null -eq $ZipValue -or ((& $IsText $ZipValue) -and ($ZipValue -eq '' -or $(try { $null = [System.IO.Path]::GetFullPath($ZipValue); $true } catch { $false })))
            $Ok = $IdOk -and $NameOk -and $CountOk -and $ZipOk
        }
        if (-not $Ok) { $BadRows++; continue }
        $ResourceCounts += [pscustomobject]@{
            Name  = if ($null -eq $RowName) { '' } else { [string]$RowName.Value }
            Id    = [string]$Id.Value
            Count = [int]$Count.Value
            Zip   = [string]$ZipValue
        }
    }
    if ($BadRows -gt 0) { return (& $NotConfirmed ('{0} of its success row(s) have a Count that is not a whole number of 0 or more, or a Zip that is not a path' -f $BadRows)) }

    $Failed = @()
    $BadRows = 0
    foreach ($Row in (& $ListRows $Summary 'Failed'))
    {
        $Ok = (& $IsObject $Row)
        if ($Ok)
        {
            $Id = & $Field $Row 'Id'
            $RowName = & $Field $Row 'Name'
            $Reason = & $Field $Row 'Reason'
            $IdOk = $null -ne $Id -and (& $IsText $Id.Value) -and $Id.Value -ne ''
            $NameOk = $null -eq $RowName -or (& $IsTextOrEmpty $RowName.Value)
            $ReasonOk = $null -ne $Reason -and (& $IsText $Reason.Value)
            $Ok = $IdOk -and $NameOk -and $ReasonOk
        }
        if (-not $Ok) { $BadRows++; continue }
        $Failed += [pscustomobject]@{
            Id     = [string]$Id.Value
            Name   = if ($null -eq $RowName) { '' } else { [string]$RowName.Value }
            Reason = [string]$Reason.Value
            SignIn = (& $SignInKind $Row)
        }
    }
    if ($BadRows -gt 0) { return (& $NotConfirmed ('{0} of its failed row(s) have no Id or Reason text' -f $BadRows)) }

    $ConsumptionRecords = $null
    $RecordsField = & $Field $Summary 'ConsumptionRecords'
    if ($null -ne $RecordsField -and $null -ne $RecordsField.Value)
    {
        if (-not (& $IsCount $RecordsField.Value)) { return (& $NotConfirmed 'its ConsumptionRecords is not a whole number of 0 or more') }
        $ConsumptionRecords = [int]$RecordsField.Value
    }

    # The health lists: the wrapper reads Id, Name, Message, Module and
    # SubscriptionId (the sign-in skips are counted once per SubscriptionId of
    # the '(auth)' rows, so a stream's '(auth)' row, made for one
    # subscription, must name it).
    $Health = @{}
    foreach ($Name in @('ConsumptionFailedSubs', 'MetricsFailedSubs', 'CollectorFailures'))
    {
        $Rows = @((& $ListRows $Summary $Name) | Where-Object { $null -ne $_ })
        $BadRows = @($Rows | Where-Object {
                $Row = $_
                if (-not (& $IsObject $Row)) { return $true }
                $Id = & $Field $Row 'Id'
                if ($null -eq $Id -or -not (& $IsText $Id.Value) -or $Id.Value -eq '') { return $true }
                foreach ($Text in @('Name', 'Message', 'Module'))
                {
                    $Value = & $Field $Row $Text
                    if ($null -ne $Value -and -not (& $IsTextOrEmpty $Value.Value)) { return $true }
                }
                $SubscriptionId = & $Field $Row 'SubscriptionId'
                if ($Id.Value -eq '(auth)')
                {
                    if ($null -eq $SubscriptionId -or -not (& $IsText $SubscriptionId.Value) -or $SubscriptionId.Value -eq '') { return $true }
                }
                elseif ($null -ne $SubscriptionId -and -not (& $IsTextOrEmpty $SubscriptionId.Value)) { return $true }
                $false
            }).Count
        if ($BadRows -gt 0) { return (& $NotConfirmed ('{0} of its {1} row(s) have no Id, a Name, Message, Module or SubscriptionId that is not text, or are a sign-in row with no SubscriptionId' -f $BadRows, $Name)) }
        $Health[$Name] = $Rows
    }

    # The skipped, no-zip and incomplete lists: Id text, Name text or empty,
    # and Reason text or empty on Incomplete. They add to the outcome rows.
    $Lists = @{}
    foreach ($Name in @('Skipped', 'NoReport', 'Incomplete', 'NotAttempted'))
    {
        $Rows = @()
        $BadRows = 0
        foreach ($Row in (& $ListRows $Summary $Name))
        {
            $Ok = (& $IsObject $Row)
            if ($Ok)
            {
                $Id = & $Field $Row 'Id'
                $RowName = & $Field $Row 'Name'
                $Reason = & $Field $Row 'Reason'
                $Ok = $null -ne $Id -and (& $IsText $Id.Value) -and $Id.Value -ne '' -and ($null -eq $RowName -or (& $IsTextOrEmpty $RowName.Value)) -and ($null -eq $Reason -or (& $IsTextOrEmpty $Reason.Value))
            }
            if (-not $Ok) { $BadRows++; continue }
            $Checked = [pscustomobject]@{
                Id     = [string]$Id.Value
                Name   = if ($null -eq $RowName) { '' } else { [string]$RowName.Value }
                Reason = if ($null -eq $Reason) { '' } else { [string]$Reason.Value }
            }
            # A NotAttempted row stopped by network loss (Network $true) is
            # named as not collected, not as failed; an Incomplete row with it
            # had its run's count taken back by its stream, so the parent does
            # not count it again. Any other value is $false.
            if ($Name -eq 'NotAttempted' -or $Name -eq 'Incomplete')
            {
                $Network = $Row.PSObject.Properties['Network']
                $Checked | Add-Member -NotePropertyName Network -NotePropertyValue ($null -ne $Network -and $Network.Value -is [bool] -and $Network.Value)
                # One the stream was collecting when its sign-in ran out: the next run collects it last.
                $Stopped = $Row.PSObject.Properties['SignInStopped']
                $Checked | Add-Member -NotePropertyName SignInStopped -NotePropertyValue ($null -ne $Stopped -and $Stopped.Value -is [bool] -and $Stopped.Value)
            }
            if ($Name -eq 'NotAttempted')
            {
                $Checked | Add-Member -NotePropertyName SignIn -NotePropertyValue (& $SignInKind $Row)
                # One the time limit of the run left not started: not collected, not failed.
                $TimeLimit = $Row.PSObject.Properties['TimeLimit']
                $Checked | Add-Member -NotePropertyName TimeLimit -NotePropertyValue ($null -ne $TimeLimit -and $TimeLimit.Value -is [bool] -and $TimeLimit.Value)
            }
            $Rows += $Checked
        }
        if ($BadRows -gt 0) { return (& $NotConfirmed ('{0} of its {1} row(s) have no Id, or a Name or Reason that is not text' -f $BadRows, $Name)) }
        $Lists[$Name] = $Rows
    }

    # Exactly one outcome row (success or failed) for each subscription the
    # stream ran, and none for any other: a second row would count that
    # subscription's resources and zip twice, and a row for a subscription
    # the stream did not run would add counts and a zip it did not make.
    # Ids are compared without regard to case, as -contains does.
    $RowIds = @(@($ResourceCounts) + @($Failed) + @($Lists['NotAttempted']) | ForEach-Object { $_.Id })
    $NoRow = @(@($ExpectedIds) | Where-Object { $RowIds -notcontains $_ })
    if ($NoRow.Count -gt 0) { return (& $NotConfirmed ('it has no row for {0} of the {1} subscription(s) the stream ran' -f $NoRow.Count, @($ExpectedIds).Count)) }
    $Unexpected = @($RowIds | Where-Object { @($ExpectedIds) -notcontains $_ })
    if ($Unexpected.Count -gt 0) { return (& $NotConfirmed ('it has {0} row(s) for a subscription the stream did not run' -f $Unexpected.Count)) }
    $Repeated = @($RowIds | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($Repeated.Count -gt 0) { return (& $NotConfirmed ('it has more than one row for {0} of the {1} subscription(s) the stream ran' -f $Repeated.Count, @($ExpectedIds).Count)) }

    # A report record belongs to one subscription the stream ran, once, and
    # names the zip that subscription's success row names: otherwise a summary
    # could add another tenant's or another run's zip to this run's bundle.
    $ReportIds = @($RunReports | ForEach-Object { $_.Id })
    $ReportOutside = @($ReportIds | Where-Object { @($ExpectedIds) -notcontains $_ })
    if ($ReportOutside.Count -gt 0) { return (& $NotConfirmed ('it has {0} RunReports row(s) for a subscription the stream did not run' -f $ReportOutside.Count)) }
    $ReportRepeated = @($ReportIds | Group-Object | Where-Object { $_.Count -gt 1 })
    if ($ReportRepeated.Count -gt 0) { return (& $NotConfirmed ('it has more than one RunReports row for {0} subscription(s)' -f $ReportRepeated.Count)) }
    $ReportNoSuccess = @($ReportIds | Where-Object { $Id = $_; @($ResourceCounts | Where-Object { $_.Id -eq $Id }).Count -eq 0 })
    if ($ReportNoSuccess.Count -gt 0) { return (& $NotConfirmed ('it has {0} RunReports row(s) for a subscription with no success row' -f $ReportNoSuccess.Count)) }
    # One zip holds one subscription's report: two subscriptions' rows that name
    # one zip (the same path, however it is spelled) would let one report stand
    # in for both.
    $ReportRepeatZip = @(Get-RepeatReportZipClaims -Rows $RunReports -InventoryRoot $InventoryRoot).Count
    $SuccessRepeatZip = @(Get-RepeatReportZipClaims -Rows @($ResourceCounts | Where-Object { -not [string]::IsNullOrEmpty($_.Zip) }) -InventoryRoot $InventoryRoot).Count
    if (($ReportRepeatZip + $SuccessRepeatZip) -gt 0) { return (& $NotConfirmed ('{0} of its row(s) name a zip another subscription''s row already names' -f ($ReportRepeatZip + $SuccessRepeatZip))) }
    if (-not [string]::IsNullOrWhiteSpace($InventoryRoot))
    {
        $Compare = if ([System.IO.Path]::DirectorySeparatorChar -eq '\') { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
        $Disagree = 0
        foreach ($Report in $RunReports)
        {
            $Success = @($ResourceCounts | Where-Object { $_.Id -eq $Report.Id })[0]
            $Same = $false
            if (-not [string]::IsNullOrEmpty($Success.Zip))
            {
                try { $Same = [string]::Equals([System.IO.Path]::GetFullPath((Join-Path $InventoryRoot $Report.Zip)), [System.IO.Path]::GetFullPath($Success.Zip), $Compare) }
                catch { $Same = $false }
            }
            if (-not $Same) { $Disagree++ }
        }
        if ($Disagree -gt 0) { return (& $NotConfirmed ('{0} RunReports row(s) name a zip that is not the one the success row names' -f $Disagree)) }
    }

    return [pscustomobject]@{
        Accepted              = $true
        Reason                = $null
        Status                = if ($null -eq $Summary.Status) { '' } else { [string]$Summary.Status }
        StatusReason          = if ($null -eq $Summary.Reason) { '' } else { [string]$Summary.Reason }
        ProxySignIn           = $Summary.ProxySignIn -is [bool] -and $Summary.ProxySignIn
        ResourceCounts        = @($ResourceCounts)
        Failed                = @($Failed)
        ConsumptionRecords    = $ConsumptionRecords
        ConsumptionFailedSubs = @($Health['ConsumptionFailedSubs'])
        MetricsFailedSubs     = @($Health['MetricsFailedSubs'])
        CollectorFailures     = @($Health['CollectorFailures'])
        Skipped               = @($Lists['Skipped'])
        NoReport              = @($Lists['NoReport'])
        Incomplete            = @($Lists['Incomplete'])
        NotAttempted          = @($Lists['NotAttempted'])
        RunReports            = @($RunReports)
        FailedStep            = $FailedStep
    }
}


# How long Azure could not be reached before a run stopped, for the lines at its end:
# the whole network wait, or no time when a proxy asked for a sign-in (HTTP 407), since
# the wait then gives up after three checks (Wait-RdaNetworkRecovery sets the mark).
function Get-NetworkStopTime
{
    param([bool]$ProxySignIn)
    if ($ProxySignIn) { return '' }
    return ' for 10 minutes'
}
function Test-NetworkStopProxySignIn { return [bool](Get-Variable -Name 'RdaNetworkProxySignIn' -Scope Global -ValueOnly -ErrorAction SilentlyContinue) }

# The one rule for the consumption failure rows, the same for a sequential
# and a parallel run: Subscriptions holds each real subscription whose
# consumption failed once, by Name and Id; SignInSkipped is how many
# subscriptions had the phase skipped for sign-in (the '(auth)' rows, one per
# SubscriptionId; a row with none, from a direct run of all, counts once).
function Get-ConsumptionFailureView
{
    param([object]$ConsumptionFailedSubs)
    $Rows = @(@($ConsumptionFailedSubs) | Where-Object { $null -ne $_ })
    [pscustomobject]@{
        Subscriptions = @(@($Rows | Where-Object { $_.Id -ne '(auth)' }) | Sort-Object -Property Name, Id -Unique)
        SignInSkipped = @(@($Rows | Where-Object { $_.Id -eq '(auth)' }) | ForEach-Object { [string]$_.SubscriptionId } | Sort-Object -Unique).Count
    }
}

# ---- Az context snapshot for stream workers ---------------------------------
# Each stream worker signs in by importing its own copy of the wrapper's Az
# context, written by Save-AzContext to the temporary folder of the user just
# before the worker is started, never to the inventory folder: a run that is
# killed leaves its copies behind, and the inventory folder is the one people
# send. The copy holds a full token cache, including a refresh
# token that can get new access tokens after the ones in the file expire. A
# worker reads its copy once, at start-up, and deletes it straight after; the
# wrapper deletes any copy still there when the streams end. A copy's name
# says which process wrote it, so a later run can delete the copies of a run
# that was killed, and only those.

# The command that removes one file, as printed for the operator.
function Get-RemoveFileCommand
{
    param([Parameter(Mandatory = $true)][string]$Path)
    return ("Remove-Item -LiteralPath '{0}' -Force" -f $Path.Replace("'", "''"))
}

# The folder of the snapshots: the temporary folder of this user, or the
# inventory folder when no file can be made in a temporary folder. Also the
# inventory folder where a file cannot be made private as it is created
# (New-OwnerOnlyFile, before PowerShell 7.3 on Linux and macOS): the temporary
# folder there can be /tmp, which other users read.
# https://learn.microsoft.com/en-us/dotnet/api/system.io.path.gettemppath
function Get-AzContextSnapshotFolder
{
    param(
        [Parameter(Mandatory = $true)][string]$InventoryRoot,
        [bool]$PrivateFiles = ($IsWindows -or $null -ne ('System.IO.UnixFileMode' -as [type]))
    )
    if (-not $PrivateFiles) { return $InventoryRoot }
    $Temp = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetTempPath())
    # An empty file that goes when it is closed shows whether the folder takes files.
    try { ([System.IO.FileStream]::new((Join-Path $Temp ('.rda-write-probe-' + [guid]::NewGuid().ToString('N'))), [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 1, [System.IO.FileOptions]::DeleteOnClose)).Dispose() }
    catch { return $InventoryRoot }
    return $Temp
}

# The folders a run looks in at its start for the snapshots of a run that was
# killed: the inventory folder, the one of its own snapshots, and the one each
# run lock names. A killed run leaves its lock, and its temporary folder can be
# another one than this run's (TMPDIR).
function Get-AzContextSnapshotFolders
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot)
    $Folders = @($InventoryRoot, (Get-AzContextSnapshotFolder -InventoryRoot $InventoryRoot))
    foreach ($File in @(Get-ChildItem -LiteralPath $InventoryRoot -Filter '.run-lock-*.json' -File -Force -ErrorAction SilentlyContinue))
    {
        $Lock = Read-RunLockOnce -Path $File.FullName
        if ($Lock.Valid -and $Lock.SnapshotFolder -and (Test-RunLockThisMachine -Name $Lock.MachineName)) { $Folders += $Lock.SnapshotFolder }
    }
    return @($Folders | Select-Object -Unique)
}

# A path for a new snapshot in the folder given. The name holds the owner:
# this machine's name (escaped so it is a valid file name), this process's id
# and start time (UTC), and a random id.
function New-AzContextSnapshotPath
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot)
    $Self = [System.Diagnostics.Process]::GetCurrentProcess()
    $Started = $Self.StartTime.ToUniversalTime()
    $Stamp = $Started.ToString('yyyyMMddTHHmmssfffZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $Name = '.rda-stream-azcontext-{0}-{1}-{2}-{3}.json' -f [uri]::EscapeDataString([Environment]::MachineName), $PID, $Stamp, [guid]::NewGuid().ToString('N')
    return (Join-Path $InventoryRoot $Name)
}

# The owner recorded in a snapshot's file name: { Valid, MachineName,
# ProcessId, ProcessStartTimeUtc }. Valid is $false for a name in another form
# (such as the random-only names of earlier versions) or with a value that
# cannot be read.
function ConvertFrom-AzContextSnapshotName
{
    param([Parameter(Mandatory = $true)][string]$Name)
    $Owner = [pscustomobject]@{ Valid = $false; MachineName = $null; ProcessId = 0; ProcessStartTimeUtc = $null }
    if ($Name -notmatch '^\.rda-stream-azcontext-(?<Machine>[A-Za-z0-9._~%-]+)-(?<Pid>\d{1,10})-(?<Start>\d{8}T\d{9}Z)-[0-9a-f]{32}\.json$') { return $Owner }
    $Machine = $Matches['Machine']; $PidText = $Matches['Pid']; $StartText = $Matches['Start']
    try { $MachineName = [uri]::UnescapeDataString($Machine) } catch { return $Owner }
    $ProcessId = 0
    if (-not [int]::TryParse($PidText, [ref]$ProcessId) -or $ProcessId -le 0) { return $Owner }
    $Started = [datetime]::MinValue
    $Styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
    if (-not [datetime]::TryParseExact($StartText, 'yyyyMMddTHHmmssfffZ', [System.Globalization.CultureInfo]::InvariantCulture, $Styles, [ref]$Started)) { return $Owner }
    $Owner.Valid = $true
    $Owner.MachineName = $MachineName
    $Owner.ProcessId = $ProcessId
    $Owner.ProcessStartTimeUtc = $Started
    return $Owner
}

# Whether the process that wrote a snapshot can still use it. Returns one of:
#   ProcessGone, ProcessIdReused - that process has ended, so its runs have
#     too, and the copy can be deleted. The id counts as reused only when the
#     process now holding it started more than ReusedAfter (one hour) after
#     the start time in the name: a process started at another time is
#     usually far apart, while a clock correction can shift the start time
#     one process reads for another (on Linux each .NET process computes it
#     from a boot time it fixes when it starts), so a smaller difference, or
#     a process that seems to have started earlier, keeps the copy;
#   ThisProcess, ProcessRunning, StartTimeUnknown - it may still be in use.
#     ThisProcess is this process itself: PowerShell can run several
#     invocations of the wrapper at once in one process (in runspaces or
#     thread jobs), and the name does not say which of them wrote the copy;
#   OtherMachine, Unreadable - this machine cannot tell.
function Get-AzContextSnapshotOwnerState
{
    param(
        [Parameter(Mandatory = $true)]$Owner,
        [timespan]$ReusedAfter = [timespan]::FromHours(1)
    )
    if (-not $Owner.Valid) { return 'Unreadable' }
    if ($Owner.MachineName -ne [Environment]::MachineName) { return 'OtherMachine' }
    try { $Process = [System.Diagnostics.Process]::GetProcessById($Owner.ProcessId) }
    catch { return 'ProcessGone' }
    try
    {
        $Exited = $false
        try { $Exited = $Process.HasExited }
        catch { Write-Verbose ('Exit state of process {0} not readable: {1}' -f $Owner.ProcessId, $_.Exception.Message) }
        if ($Exited) { return 'ProcessGone' }
        $Started = $null
        try { $Started = $Process.StartTime.ToUniversalTime() }
        catch { Write-Verbose ('Start time of process {0} not readable: {1}' -f $Owner.ProcessId, $_.Exception.Message) }
        if ($null -eq $Started) { return 'StartTimeUnknown' }
        if (($Started - $Owner.ProcessStartTimeUtc) -gt $ReusedAfter) { return 'ProcessIdReused' }
        if ($Owner.ProcessId -eq $PID) { return 'ThisProcess' }
        return 'ProcessRunning'
    }
    finally { $Process.Dispose() }
}

# The security descriptor of a new Windows snapshot: full control for the
# current user, SYSTEM and Administrators, and nothing inherited from the
# folder. Throws off Windows.
function New-OwnerOnlyFileSecurity
{
    $Security = [System.Security.AccessControl.FileSecurity]::new()
    $Security.SetAccessRuleProtection($true, $false)
    foreach ($Sid in @([System.Security.Principal.WindowsIdentity]::GetCurrent().User, [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18'), [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')))
    {
        $Security.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($Sid, [System.Security.AccessControl.FileSystemRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow))
    }
    return $Security
}

# Create an empty file for a secret, before anything is written to it. On Linux
# and macOS it is created with mode 600 in the same call, and on Windows with
# the access list of New-OwnerOnlyFileSecurity, so it is never readable by
# other users. Save-AzContext and the copies below write into it in place,
# which keeps that mode or list. On Windows, an error in building or applying
# the access list that is not an I/O error makes it create the file with the
# folder's access list instead, and Test-OwnerOnlyFile then reports it; an
# I/O error (the file already exists, the folder cannot be written) is thrown,
# and no file is created. Before PowerShell 7.3 on Linux and macOS the file
# gets the default mode, which Test-OwnerOnlyFile reports. Throws when the
# file already exists.
function New-OwnerOnlyFile
{
    param([Parameter(Mandatory = $true)][string]$Path)
    if ($IsWindows)
    {
        try
        {
            $Security = New-OwnerOnlyFileSecurity
            ([System.IO.FileSystemAclExtensions]::Create([System.IO.FileInfo]::new($Path), [System.IO.FileMode]::CreateNew, [System.Security.AccessControl.FileSystemRights]::Write, [System.IO.FileShare]::None, 4096, [System.IO.FileOptions]::None, $Security)).Dispose()
            return
        }
        catch [System.IO.IOException] { throw }
        catch { Write-Verbose ('Could not create {0} with an owner-only access list: {1}' -f $Path, $_.Exception.Message) }
    }
    else
    {
        # UnixCreateMode needs .NET 7 (PowerShell 7.3 or later).
        $OptionsType = 'System.IO.FileStreamOptions' -as [type]
        if ($null -ne $OptionsType -and $null -ne $OptionsType.GetProperty('UnixCreateMode'))
        {
            $Options = $OptionsType::new()
            $Options.Mode = [System.IO.FileMode]::CreateNew
            $Options.Access = [System.IO.FileAccess]::Write
            $Options.UnixCreateMode = [System.IO.UnixFileMode]'UserRead, UserWrite'
            ([System.IO.FileStream]::new($Path, $Options)).Dispose()
            return
        }
    }
    ([System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)).Dispose()
}

# $true when an access list lets no one but the allowed accounts in: it does not
# inherit from its folder, and every Allow entry is for one of AllowedSids.
# Rules are { Sid, Type } (SID text, 'Allow' or 'Deny').
function Test-OwnerOnlyAccessList
{
    param(
        [Parameter(Mandatory = $true)][bool]$Protected,
        [object[]]$Rules = @(),
        [Parameter(Mandatory = $true)][string[]]$AllowedSids
    )
    if (-not $Protected) { return $false }
    foreach ($Rule in @($Rules))
    {
        if ([string]$Rule.Type -eq 'Allow' -and $AllowedSids -notcontains [string]$Rule.Sid) { return $false }
    }
    return $true
}

# $true when no user other than the owner can read or write the file: on Linux
# and macOS no group or other permission bit is set; on Windows its effective
# access list, read back from the file, passes Test-OwnerOnlyAccessList for the
# current user, SYSTEM and Administrators. $false when that cannot be read.
function Test-OwnerOnlyFile
{
    param([Parameter(Mandatory = $true)][string]$Path)
    try
    {
        if ($IsWindows)
        {
            $Acl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.FileInfo]::new($Path))
            $Rules = @($Acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { [pscustomobject]@{ Sid = $_.IdentityReference.Value; Type = [string]$_.AccessControlType } })
            $Allowed = @([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value, 'S-1-5-18', 'S-1-5-32-544')
            return (Test-OwnerOnlyAccessList -Protected $Acl.AreAccessRulesProtected -Rules $Rules -AllowedSids $Allowed)
        }
        $Mode = (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).UnixFileMode
        if ($null -eq $Mode) { return $false }
        $GroupOrOther = [System.IO.UnixFileMode]'GroupRead, GroupWrite, GroupExecute, OtherRead, OtherWrite, OtherExecute'
        return (([int]$Mode -band [int]$GroupOrOther) -eq 0)
    }
    catch
    {
        Write-Verbose ('Could not read the access of {0}: {1}' -f $Path, $_.Exception.Message)
        return $false
    }
}

# Write one stream's snapshot. The file is created owner-only first. Without
# Content, Save-AzContext writes the wrapper's current context into it; with
# Content (the bytes of an earlier snapshot of this run), those bytes are
# written. On Linux and macOS a write that widened the mode is narrowed again.
# Returns { OwnerOnly, Content }, Content being the bytes written. Throws when
# the file cannot be written (the caller deletes it).
function Save-StreamAzContextSnapshot
{
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [byte[]]$Content
    )
    New-OwnerOnlyFile -Path $Path
    if ($null -eq $Content)
    {
        Save-AzContext -Path $Path -Force -ErrorAction Stop | Out-Null
        $Content = [System.IO.File]::ReadAllBytes($Path)
    }
    else
    {
        [System.IO.File]::WriteAllBytes($Path, $Content)
    }
    # $null before .NET 7, which has no API to set a mode.
    $ModeType = 'System.IO.UnixFileMode' -as [type]
    if (-not $IsWindows -and $null -ne $ModeType -and -not (Test-OwnerOnlyFile -Path $Path))
    {
        # A file system that refuses the change only earns the caller's warning.
        try { [System.IO.File]::SetUnixFileMode($Path, ($ModeType::UserRead -bor $ModeType::UserWrite)) }
        catch { Write-Verbose ("Could not set mode 600 on {0}: {1}" -f $Path, $_.Exception.Message) }
    }
    return [pscustomobject]@{ OwnerOnly = (Test-OwnerOnlyFile -Path $Path); Content = $Content }
}

# Delete Az context snapshots. Never throws, so a failed delete cannot hide the
# real exit reason. A file that is gone, also when another process deleted it
# first, counts as deleted. Returns one { Path, Message } per file that is
# still there, so the caller can say it must be deleted by hand.
function Remove-AzContextSnapshot
{
    param([string[]]$Path = @())
    $Failed = @()
    foreach ($Item in @($Path | Where-Object { -not [string]::IsNullOrEmpty($_) }))
    {
        if (-not (Test-Path -LiteralPath $Item)) { continue }
        try { Remove-Item -LiteralPath $Item -Force -ErrorAction Stop }
        catch
        {
            if (Test-Path -LiteralPath $Item) { $Failed += [pscustomobject]@{ Path = $Item; Message = $_.Exception.Message } }
        }
    }
    return $Failed
}

# Look at the Az context snapshots in a folder at the start of a run: the
# temporary folder, and the inventory folder, where earlier versions wrote them.
# A run that is killed (for example when its terminal window is closed)
# never reaches its own cleanup, and its copies stay. A copy is deleted only
# when its name shows it was written by a process on this machine that has
# ended; the copies of a process that is still running, this one included,
# are kept, however old they are and whatever the tenant of their run. Such a
# copy is deleted by its own run's cleanup, or by a later run once that
# process has ended. A copy from another machine or with a name in another
# form is never deleted here: it is returned in Unknown so the caller can
# name it. With -OwnOnly, for a folder that several users share, a copy this
# user cannot read is left alone and not returned: it is another user's.
# Returns { Removed, Failed, Unknown }; Unknown entries are
# { Path, Reason, MachineName }.
function Remove-OrphanedAzContextSnapshot
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot, [switch]$OwnOnly)
    $Orphaned = @()
    $Unknown = @()
    foreach ($File in @(Get-ChildItem -LiteralPath $InventoryRoot -Filter '.rda-stream-azcontext-*.json' -File -Force -ErrorAction SilentlyContinue))
    {
        if ($OwnOnly)
        {
            try { ([System.IO.File]::Open($File.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]'ReadWrite, Delete')).Dispose() }
            catch [System.UnauthorizedAccessException] { continue }
            catch { Write-Verbose ('{0} could not be opened: {1}' -f $File.FullName, $_.Exception.Message) }
        }
        $Owner = ConvertFrom-AzContextSnapshotName -Name $File.Name
        $State = Get-AzContextSnapshotOwnerState -Owner $Owner
        switch ($State)
        {
            { $_ -in 'ProcessGone', 'ProcessIdReused' } { $Orphaned += $File.FullName }
            { $_ -in 'OtherMachine', 'Unreadable' } { $Unknown += [pscustomobject]@{ Path = $File.FullName; Reason = $State; MachineName = $Owner.MachineName } }
        }
    }
    $Failed = @(Remove-AzContextSnapshot -Path $Orphaned)
    return [pscustomobject]@{
        Removed = $Orphaned.Count - $Failed.Count
        Failed  = $Failed
        Unknown = $Unknown
    }
}

# Whether Az context autosave is off for this process, so an imported context
# (and its token cache) is kept in memory and not written to the user's Az
# profile files: Get-AzContextAutosaveSetting reports Process mode with no
# context or cache file. Returns { Disabled; Detail }, Detail saying what the
# setting reported, or why it could not be read, when it is not off.
function Get-AzContextAutosaveCheck
{
    try { $Setting = Get-AzContextAutosaveSetting -Scope Process -ErrorAction Stop }
    catch { return [pscustomobject]@{ Disabled = $false; Detail = ('Get-AzContextAutosaveSetting failed: {0}' -f $_.Exception.Message) } }
    if ($null -eq $Setting) { return [pscustomobject]@{ Disabled = $false; Detail = 'Get-AzContextAutosaveSetting returned nothing' } }
    $NoFile = { param($Value) [string]::IsNullOrEmpty([string]$Value) -or [string]$Value -eq 'None' }
    if ([string]$Setting.Mode -eq 'Process' -and (& $NoFile $Setting.ContextFile) -and (& $NoFile $Setting.CacheFile)) { return [pscustomobject]@{ Disabled = $true; Detail = $null } }
    return [pscustomobject]@{ Disabled = $false; Detail = ('Get-AzContextAutosaveSetting reports Mode={0}, ContextFile={1}, CacheFile={2}' -f $Setting.Mode, $Setting.ContextFile, $Setting.CacheFile) }
}

# The subscriptions visible to the tenant that have no report in this run's
# consolidated zip, each with the reason the run recorded, and the numbers the
# main summary and RunSummary.log give: the subscriptions in the run (those
# visible and not left out as not enabled), those visible to the tenant, and
# the reports in the zip. The first reason that applies is used, in this
# order: report missing, skipped by the up-front role check, retry limit
# reached, completed earlier in the run (a
# -ResumeFailedOnly run carries no earlier report), not enabled or excluded,
# collection failed (on the retry list after this run), not collected. A
# report missing on the run that takes it to the retry limit is named as
# retry limit reached, since a run that continues this one does not collect
# it without -RetryLimitReached. Kind is a fixed
# word for each reason; Reason is the text, which for a failed collection
# ends with the reason the retry list records (raw error text, so a summary of
# an obfuscated run does not show it).
function Get-RunReportCoverage
{
    param(
        # Get-AzSubscription answers ({ Id; Name; State }).
        $Visible = @(),
        # Ids of the subscriptions the run covers.
        $RunIds = @(),
        # Ids of the subscriptions whose report is in the consolidated zip.
        $InZipIds = @(),
        [int]$ReportsInZip = 0,
        # { Name; Id } of the subscriptions completed this run whose report zip
        # is missing, and how many there are (some may not be nameable).
        $MissingReports = @(),
        [int]$MissingReportCount = 0,
        $NotReadableIds = @(),
        # Retry-list entries past the retry limit (Get-RetryLimitedAttempts).
        $RetryLimited = @(),
        # The retry list after this run ({ Id; Name; Attempts; Reason }).
        $FailedAttempts = @(),
        # Ids of the subscriptions completed earlier in the run whose report a
        # -ResumeFailedOnly run did not carry (Get-ZipOwedSubscriptionIds).
        $CompletedEarlierIds = @(),
        # A run that continues this one is not safe (Get-ContinueUnsafe): a
        # reason that names a way on names only a new run with -Fresh. Each
        # reason keeps its first words (the offline mask reads the kind by them).
        [switch]$FreshOnly,
        # A -ResumeFailedOnly run: the run that collects a subscription it did
        # not reach is the same command without that switch, with -Resume.
        [switch]$ResumeFailedOnly
    )
    $Ids = { param($Items) @(@($Items) | Where-Object { $null -ne $_ } | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.Id } } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
    $VisibleSubs = @(@($Visible) | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) })
    $Run = @(& $Ids $RunIds)
    $InZip = @(& $Ids $InZipIds)
    $Missing = @(& $Ids $MissingReports)
    $NotReadable = @(& $Ids $NotReadableIds)
    $Limited = @(@($RetryLimited) | Where-Object { $null -ne $_ })
    $LimitedIds = @(& $Ids $Limited)
    $Retry = @(@($FailedAttempts) | Where-Object { $null -ne $_ })
    $RetryIds = @(& $Ids $Retry)
    $EarlierIds = @(& $Ids $CompletedEarlierIds)
    $LimitReason = {
        param($Id)
        $Entry = @($Limited | Where-Object { [string]$_.Id -eq $Id })[0]
        if ($FreshOnly) { 'retry limit reached (failed {0} runs in a row; to try it again, start a new run with -Fresh)' -f (Get-FailedAttemptCount -Entry $Entry) }
        else { 'retry limit reached (failed {0} runs in a row; to try it again, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed), or start a new run with -Fresh)' -f (Get-FailedAttemptCount -Entry $Entry) }
    }
    $Next = if ($FreshOnly) { 'a new run with -Fresh collects it' } else { 'the next run collects it' }
    $Without = @(foreach ($Sub in $VisibleSubs)
        {
            $Id = [string]$Sub.Id
            if ($InZip -contains $Id) { continue }
            $AtLimit = $LimitedIds -contains $Id
            $Kind, $Reason = if ($AtLimit -and $Missing -contains $Id) { 'retry limit reached', (& $LimitReason $Id) }
            elseif ($Missing -contains $Id) { 'report missing', ('report missing (collected, but its report zip was not written or is gone; {0})' -f $Next) }
            elseif ($NotReadable -contains $Id) { 'skipped by the role check', 'skipped by the up-front role check (not readable)' }
            elseif ($AtLimit) { 'retry limit reached', (& $LimitReason $Id) }
            elseif ($EarlierIds -contains $Id -and $FreshOnly) { 'completed earlier in the run', 'completed earlier in the run; -ResumeFailedOnly does not carry its report, and a run that continues this one is not safe, so a new run with -Fresh collects it again' }
            elseif ($EarlierIds -contains $Id) { 'completed earlier in the run', 'completed earlier in the run; -ResumeFailedOnly does not carry its report, so a run that continues this one puts it into a new consolidated zip' }
            elseif ($Run -notcontains $Id) { 'not enabled or excluded', ('not enabled or excluded (state: {0})' -f [string]$Sub.State) }
            elseif ($RetryIds -contains $Id)
            {
                $Entry = @($Retry | Where-Object { [string]$_.Id -eq $Id })[0]
                'collection failed', ('collection failed: {0}' -f [string]$Entry.Reason)
            }
            else { 'not collected', ('not collected by this run (for example an interrupted run; {0})' -f $(if ($ResumeFailedOnly -and -not $FreshOnly) { 'the same command without -ResumeFailedOnly, with -Resume, collects it; while it still has no read role it is named and not collected' } else { $Next })) }
            [pscustomobject]@{ Name = [string]$Sub.Name; Id = $Id; Kind = $Kind; Reason = $Reason }
        })
    # A subscription completed this run whose report is missing but which could
    # not be named still counts.
    $Unnamed = [math]::Max(0, $MissingReportCount - @($Without | Where-Object { $Missing -contains $_.Id }).Count)
    return [pscustomobject]@{
        InRun          = @($VisibleSubs | Where-Object { $Run -contains [string]$_.Id }).Count
        Visible        = $VisibleSubs.Count
        ReportsInZip   = $ReportsInZip
        WithoutReport  = $Without
        UnnamedMissing = [int]$Unnamed
    }
}

# The lines MainSummary.html and RunSummary.log give for Get-RunReportCoverage:
# the two numbers, then each subscription without a report in this zip with its
# reason. Under -Obfuscated, each subscription that has a token in -Tokens
# (subscription id -> token) by that token, with its reason, but for a failed
# collection's, which is raw error text; the number of any others for each kind
# of reason.
function Get-RunReportCoverageLines
{
    param($Coverage, [switch]$Obfuscated, [System.Collections.IDictionary]$Tokens = @{})
    if ($null -eq $Coverage) { return @() }
    $Without = @(@($Coverage.WithoutReport) | Where-Object { $null -ne $_ })
    $Lines = [System.Collections.Generic.List[string]]::new()
    $Lines.Add(('{0} subscription(s) in this run ({1} visible to the tenant), {2} report(s) in this zip.' -f [int]$Coverage.InRun, [int]$Coverage.Visible, [int]$Coverage.ReportsInZip))
    $Unnamed = [int]$Coverage.UnnamedMissing
    if ($Without.Count + $Unnamed -eq 0) { return $Lines.ToArray() }
    $Lines.Add(('{0} subscription(s) without a report in this zip:' -f ($Without.Count + $Unnamed)))
    if ($Obfuscated)
    {
        $Token = { param($Sub) if ($null -ne $Tokens -and -not [string]::IsNullOrEmpty([string]$Sub.Id)) { [string]$Tokens[[string]$Sub.Id] } else { '' } }
        # In the order of the tokens, so the order of the names is not shown.
        foreach ($Sub in @($Without | Where-Object { (& $Token $_) -ne '' } | Sort-Object -Property Kind, { & $Token $_ }))
        {
            $Reason = if ($Sub.Kind -eq 'collection failed') { 'collection failed (its reason is in the logs of the run, on the machine that ran it)' } else { [string]$Sub.Reason }
            $Lines.Add(('  - {0}: {1}' -f (& $Token $Sub), $Reason))
        }
        foreach ($Group in @($Without | Where-Object { (& $Token $_) -eq '' } | Group-Object -Property Kind | Sort-Object -Property Name)) { $Lines.Add(('  - {0} {1}' -f $Group.Count, $Group.Name)) }
    }
    else
    {
        # A subscription the role check found not readable is named without its
        # id: no zip a run leaves holds the id of a not-readable subscription.
        foreach ($Sub in @($Without | Sort-Object -Property Name, Id))
        {
            if ($Sub.Kind -eq 'skipped by the role check') { $Lines.Add(('  - {0}: {1}' -f $Sub.Name, $Sub.Reason)) }
            else { $Lines.Add(('  - {0} ({1}): {2}' -f $Sub.Name, $Sub.Id, $Sub.Reason)) }
        }
    }
    if ($Unnamed -gt 0) { $Lines.Add(('  - {0} report missing that could not be named (see Per-subscription output verification on the console)' -f $Unnamed)) }
    return $Lines.ToArray()
}

# The subscriptions of each stream whose summary is missing or could not be read
# ($UnreadableStreams), as { StreamId; Name; Id }: the ones the stream had to
# collect in this run (ExpectedIds of its $StreamSummaries entry).
function Get-UnconfirmedStreamSubscription
{
    param($UnreadableStreams = @(), $StreamSummaries = @())
    foreach ($Unreadable in @(@($UnreadableStreams) | Where-Object { $null -ne $_ }))
    {
        foreach ($Stream in @(@($StreamSummaries) | Where-Object { $null -ne $_ -and [string]$_.StreamId -eq [string]$Unreadable.StreamId }))
        {
            foreach ($Sub in @(@($Stream.Subs) | Where-Object { $null -ne $_ -and $Stream.ExpectedIds -contains [string]$_.Id })) { [pscustomobject]@{ StreamId = $Stream.StreamId; Name = [string]$Sub.Name; Id = [string]$Sub.Id } }
        }
    }
}

# One line for each stream whose summary is missing or could not be read, then
# each of its subscriptions by name and id. They are not confirmed, not failed.
function Write-UnreadableStreamSummary
{
    param($UnreadableStreams = @(), $Unconfirmed = @(), [string]$ZipText)
    foreach ($Unreadable in @(@($UnreadableStreams) | Where-Object { $null -ne $_ }))
    {
        $Heading = if ($Unreadable.Reason -eq 'Missing') { 'Stream Summary Missing:   ' } else { 'Stream Summary Unreadable:' }
        Write-Host ("{0} stream-{1} ({2} subscription(s) not confirmed; {3})" -f $Heading, $Unreadable.StreamId, $Unreadable.SubCount, $ZipText) -ForegroundColor Red
        foreach ($Sub in @(@($Unconfirmed) | Where-Object { $null -ne $_ -and [string]$_.StreamId -eq [string]$Unreadable.StreamId })) { Write-Host ("    - {0} ({1})" -f $Sub.Name, $Sub.Id) -ForegroundColor Red }
    }
}

# Build the run-level "RunSummary.log" content for the consolidated
# AllSubscriptions zip. Pure and deterministic apart from the generation
# timestamp (no file I/O, no Azure calls) so it is unit-testable offline: the
# caller writes the returned lines to RunSummary.log and adds that file to the
# outer zip.
#
# Safety posture: an obfuscated run emits counts, and the subscriptions whose
# metrics were turned off, that were not listed or are not confirmed by the
# tokens the caller gives (-Tokens, the tokens of the run's reports) - never
# subscription names, ids, or raw failure messages - so the shipped log is safe
# to share. Without -Tokens it emits counts only. A
# non-obfuscated run emits the per-subscription detail (names / ids / messages),
# consistent with the rest of that (non-obfuscated) bundle. The TenantID and
# SubscriptionID parameters are always dropped from the recorded parameter list
# regardless of mode (the operator asked for the invocation flags, not the
# targeted identifiers).
function Get-RunSummaryLogContent
{
    param(
        # PSBoundParameters (or any name -> value map) of the wrapper invocation.
        [System.Collections.IDictionary]$InvocationParameters = @{},
        [string]$Version,
        [datetime]$StartTime,
        [datetime]$EndTime,
        [int]$Visible,
        [int]$Excluded,
        [int]$Eligible,
        [int]$Processed,
        [int]$Skipped,
        # Per-subscription health collections ({ Name; Id } / { Name; Id; Message }).
        # FailedSubscriptions may also hold text (a stream with no readable summary).
        $EmptyNoAccess = @(),
        $EmptyGenuinelyEmpty = @(),
        $EmptyUndetermined = @(),
        $FailedSubscriptions = @(),
        $CollectorFailures = @(),
        $MetricsFailedSubs = @(),
        $ConsumptionFailedSubs = @(),
        # Retry-list entries past the retry limit ({ Name; Id; Attempts; Reason }),
        # from Get-RetryLimitedAttempts.
        $RetryLimited = @(),
        # Retry-list entries this run's subscription listing did not show ({ Name; Id }):
        # no run can collect them while the listing leaves them out.
        $RetryNotListed = @(),
        # Subscriptions of a stream whose summary is missing or could not be read
        # ({ Name; Id }, Get-UnconfirmedStreamSubscription): not confirmed, not failed.
        $UnconfirmedSubs = @(),
        # Subscriptions completed this run whose report zip is missing, so the
        # consolidated zip does not hold them: the count (some may not be
        # nameable) and the ones named ({ Name; Id }).
        [int]$MissingReportCount = 0,
        $MissingReports = @(),
        # Get-RunReportCoverageLines: the subscriptions in the run, the reports in
        # this zip, and each subscription without one with its reason.
        [string[]]$CoverageLines = @(),
        # The subscriptions whose report in this zip has no metrics because a run
        # turned the metrics off part way (Get-MetricsOffSubscriptions: { Name; Id }).
        $MetricsOffSubs = @(),
        # The subscriptions whose report in this zip lacks their Marketplace usage
        # (Get-NoMarketplaceSubscriptions: { Name; Id }).
        $NoMarketplaceSubs = @(),
        [int]$ConsumptionRecordCount = 0,
        # Host size and resolved parallelism (run-environment metadata, not
        # identifiers). Emitted in both modes. Defaults mean "not supplied" and
        # the whole section is omitted (keeps standalone/offline callers clean).
        [int]$HostVCpu = 0,
        [double]$HostRamGB = 0,
        [int]$Streams = 0,
        [string]$StreamsSource,
        [int]$Concurrency = 0,
        [string]$ConcurrencySource,
        # The switches the printed commands carry (Get-RetryCommandSettings): the
        # run settings, DeviceLogin and, for a -SubscriptionID run, the
        # subscription. Used by the 'Which flag to use' guide.
        [System.Collections.IDictionary]$CommandSettings,
        # The wrapper's own test that work is left: the work-left terms of the
        # test that keeps the resume state at the end of the run (a failure, any
        # retry-list entry, a subscription no run has reached, an owed
        # consolidated zip, a missing report). Its other terms (a zip lost, a
        # state file that cannot be removed or read) leave no work to continue. The guide
        # shows whenever it is set or a count below says the run is not complete.
        [switch]$WorkLeft,
        # The only work left is retry-list entries the listing does not show (the
        # wrapper's Not Listed): every command of the guide ends with exit code 2
        # again while the listing leaves them out, so the guide names none.
        [switch]$NotListedOnly,
        # Get-WrapperExitCodeSummary's lines (fixed text, no identifiers), so
        # emitted in both modes. None given: the section is omitted.
        [string[]]$ExitCodeLines = @(),
        # A run that continues this one is not safe (Get-ContinueUnsafe): the
        # guide names only a new run with -Fresh.
        [switch]$FreshOnly,
        # When set, emit counts and tokens only (no names / ids / raw messages).
        [switch]$Obfuscated,
        # Subscription id -> the token that stands for it in the masked reports.
        [System.Collections.IDictionary]$Tokens = @{}
    )

    # Parameters that identify the TARGET rather than describe the run - never
    # recorded, in either mode. Matched case-insensitively.
    $ExcludedParamNames = @('TenantID', 'SubscriptionID', 'InventoryRoot')

    # Valued (non-switch) parameters whose VALUE is safe to print verbatim even in
    # an obfuscated bundle (tuning knobs, never identifiers). Any other valued
    # parameter has its value omitted under -Obfuscated so a future value-carrying
    # parameter cannot leak into a shared log.
    $SafeValueParamNames = @('ParallelStreams', 'ConcurrencyLimit')

    # Normalise possibly-$null collections to real arrays so .Count is stable.
    $NoAccess = @(@($EmptyNoAccess) | Where-Object { $null -ne $_ })
    $Empty = @(@($EmptyGenuinelyEmpty) | Where-Object { $null -ne $_ })
    $Undetermined = @(@($EmptyUndetermined) | Where-Object { $null -ne $_ })
    $Failed = @(@($FailedSubscriptions) | Where-Object { $null -ne $_ })
    $Collector = @(@($CollectorFailures) | Where-Object { $null -ne $_ })
    # Metrics skipped for the sign-in, and metrics left incomplete because Azure
    # Monitor kept failing (Complete = $false), each with its own count. VM size
    # lookups that still failed (Source = 'VmSizes') get their own count too.
    $Metrics = @(@($MetricsFailedSubs) | Where-Object { $null -ne $_ -and -not (Test-MetricsIncompleteEntry -Entry $_) })
    $MetricsIncomplete = @(Get-MetricsIncompleteEntries -Entries @(@($MetricsFailedSubs) | Where-Object { -not (Test-VmSizesIncompleteEntry -Entry $_) }))
    $SizesIncomplete = @(Get-MetricsIncompleteEntries -Entries @(@($MetricsFailedSubs) | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }))
    # Consumption by the console's rule (Get-ConsumptionFailureView).
    $ConsumptionView = Get-ConsumptionFailureView -ConsumptionFailedSubs $ConsumptionFailedSubs
    $Consumption = @($ConsumptionView.Subscriptions)
    $Limited = @(@($RetryLimited) | Where-Object { $null -ne $_ })
    $MetricsOff = @(@($MetricsOffSubs) | Where-Object { $null -ne $_ })
    $NoMarketplace = @(@($NoMarketplaceSubs) | Where-Object { $null -ne $_ })
    $NotListed = @(@($RetryNotListed) | Where-Object { $null -ne $_ })
    $Unconfirmed = @(@($UnconfirmedSubs) | Where-Object { $null -ne $_ })
    $Missing = @(@($MissingReports) | Where-Object { $null -ne $_ })
    $MissingTotal = [math]::Max($MissingReportCount, $Missing.Count)
    # A report missing on the run that takes it to the retry limit is not
    # collected by the next run that continues this one: named apart.
    $LimitedIds = @($Limited | ForEach-Object { [string]$_.Id })
    $MissingAtLimit = @($Missing | Where-Object { $LimitedIds -contains [string]$_.Id })
    $Missing = @($Missing | Where-Object { $LimitedIds -notcontains [string]$_.Id })
    $MissingTotal = $MissingTotal - $MissingAtLimit.Count

    $Lines = [System.Collections.Generic.List[string]]::new()
    $Lines.Add('Resource Discovery for Azure - run summary')
    if ($Obfuscated)
    {
        $Lines.Add('Obfuscated run: subscription names/ids and raw error text are omitted')
        $Lines.Add($(if ($null -ne $Tokens -and $Tokens.Count -gt 0) { '(counts and tokens only) so this log is safe to share.' } else { '(counts only) so this log is safe to share.' }))
    }
    else
    {
        $Lines.Add('Non-obfuscated run: contains real subscription names/ids.')
    }
    $Lines.Add(('Generated (UTC) : {0}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)))
    $Lines.Add(('Tool version    : {0}' -f [string]$Version))
    if ($StartTime -is [datetime] -and $StartTime -ne [datetime]::MinValue)
    {
        $Lines.Add(('Run started     : {0}' -f $StartTime.ToString('yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)))
    }
    if ($EndTime -is [datetime] -and $EndTime -ne [datetime]::MinValue)
    {
        $Lines.Add(('Run finished    : {0}' -f $EndTime.ToString('yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)))
    }
    if (($StartTime -is [datetime]) -and ($EndTime -is [datetime]) -and ($EndTime -ge $StartTime) -and ($StartTime -ne [datetime]::MinValue))
    {
        $TotalSec = [int][math]::Round((($EndTime - $StartTime).TotalSeconds))
        $DurText = if ($TotalSec -ge 3600)
        {
            '{0}h {1:D2}m {2:D2}s' -f [int][math]::Floor($TotalSec / 3600), [int][math]::Floor(($TotalSec % 3600) / 60), ($TotalSec % 60)
        }
        else
        {
            '{0}m {1:D2}s' -f [int][math]::Floor($TotalSec / 60), ($TotalSec % 60)
        }
        $Lines.Add(('Total duration  : {0}' -f $DurText))
    }

    # --- Invocation parameters (target identifiers dropped) ------------------
    $Lines.Add('')
    $Lines.Add('Parameters:')
    $ParamNames = @()
    if ($null -ne $InvocationParameters) { $ParamNames = @($InvocationParameters.Keys | Sort-Object) }
    $Emitted = 0
    foreach ($Name in $ParamNames)
    {
        if ($ExcludedParamNames -contains $Name) { continue }
        $Value = $InvocationParameters[$Name]
        # Switch / boolean parameters: list the flag only when it was enabled.
        if ($Value -is [switch])
        {
            if ($Value.IsPresent) { $Lines.Add(('  -{0}' -f $Name)); $Emitted++ }
            continue
        }
        if ($Value -is [bool])
        {
            if ($Value) { $Lines.Add(('  -{0}' -f $Name)); $Emitted++ }
            continue
        }
        # Valued parameter. Print the value verbatim only for known-safe tuning
        # knobs OR any non-obfuscated run; otherwise omit the value so an
        # obfuscated bundle never carries a raw parameter value.
        if (($SafeValueParamNames -contains $Name) -or (-not $Obfuscated))
        {
            $Lines.Add(('  -{0} {1}' -f $Name, [string]$Value))
        }
        else
        {
            $Lines.Add(('  -{0} <value omitted>' -f $Name))
        }
        $Emitted++
    }
    if ($Emitted -eq 0) { $Lines.Add('  (defaults - no switches or values passed)') }

    # --- Host / parallelism --------------------------------------------------
    # vCPU/RAM counts and the resolved streams/concurrency (auto vs explicit) are
    # run-environment metadata, not identifiers, so they are emitted in BOTH
    # modes. Each line is guarded on a supplied value; when nothing is passed
    # (standalone/offline callers) the whole section is omitted.
    $HostLines = [System.Collections.Generic.List[string]]::new()
    if ($HostVCpu -gt 0) { $HostLines.Add(('  Host vCPU         : {0}' -f $HostVCpu)) }
    if ($HostRamGB -gt 0) { $HostLines.Add(('  Host RAM (GB)     : {0}' -f $HostRamGB)) }
    if ($Streams -gt 0)
    {
        $StreamsSrcText = if (-not [string]::IsNullOrEmpty($StreamsSource)) { ' ({0})' -f $StreamsSource } else { '' }
        $HostLines.Add(('  Parallel streams  : {0}{1}' -f $Streams, $StreamsSrcText))
    }
    if ($Concurrency -gt 0)
    {
        $ConcurrencySrcText = if (-not [string]::IsNullOrEmpty($ConcurrencySource)) { ' ({0})' -f $ConcurrencySource } else { '' }
        $HostLines.Add(('  Concurrency limit : {0}{1}' -f $Concurrency, $ConcurrencySrcText))
    }
    if ($HostLines.Count -gt 0)
    {
        $Lines.Add('')
        $Lines.Add('Host / parallelism:')
        foreach ($HostLine in $HostLines) { $Lines.Add($HostLine) }
    }

    # --- Subscription tally --------------------------------------------------
    $Lines.Add('')
    $Lines.Add('Subscriptions:')
    $Lines.Add(('  Visible   : {0}' -f $Visible))
    $Lines.Add(('  Excluded  : {0} (non-Enabled)' -f $Excluded))
    $Lines.Add(('  Eligible  : {0}' -f $Eligible))
    $Lines.Add(('  Skipped   : {0} (already completed / resume)' -f $Skipped))
    $Lines.Add(('  Processed : {0}' -f $Processed))
    $Lines.Add(('  Failed    : {0}' -f $Failed.Count))
    $Lines.Add(('  Retry limit reached : {0} (incomplete; a run that continues this one and -ResumeFailedOnly do not collect these without -RetryLimitReached)' -f $Limited.Count))
    if ($MissingTotal -gt 0)
    {
        $Lines.Add(('  Report missing      : {0} (completed, but their report zip is not in this zip; the next run collects them)' -f $MissingTotal))
    }
    if ($MissingAtLimit.Count -gt 0)
    {
        $Lines.Add(('  Report missing, retry limit reached : {0} (not in this zip; a run that continues this one does not collect these without -RetryLimitReached; to try them again, see Which flag to use below)' -f $MissingAtLimit.Count))
    }
    # In the words of the console's Not Listed line, which the exit line points to. The resume state files are
    # named by their pattern, as the README names them: this log never records the target. As on the console,
    # the log of a -ResumeFailedOnly run names the command without that switch for the run after the delete.
    if ($NotListed.Count -gt 0)
    {
        $AfterDelete = if ($null -ne $InvocationParameters -and @($InvocationParameters.Keys) -contains 'ResumeFailedOnly' -and ([string]$InvocationParameters['ResumeFailedOnly']) -eq 'True') { '; then run the same command without -ResumeFailedOnly: it starts a new run that collects every subscription' } else { ', so the next run collects every subscription' }
        $Lines.Add(('  Not Listed : {0} (on the retry list, but not in this run''s subscription listing, so this run could not collect them. If they are gone for good, delete the resume state files .resume-state-<key>.json and .resume-state-<key>-stream-*.json in the inventory folder to drop them; that also forgets every completion and other retry entry{1})' -f $NotListed.Count, $AfterDelete))
    }
    if ($Unconfirmed.Count -gt 0) { $Lines.Add(('  Not confirmed : {0} (their stream left no summary that could be read; look for their reports in this zip)' -f $Unconfirmed.Count)) }
    $Lines.Add(('  0 resources - no access   : {0}' -f $NoAccess.Count))
    $Lines.Add(('  0 resources - empty       : {0}' -f $Empty.Count))
    $Lines.Add(('  0 resources - undetermined: {0}' -f $Undetermined.Count))
    $Coverage = @(@($CoverageLines) | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($Coverage.Count -gt 0)
    {
        $Lines.Add('')
        $Lines.Add('Reports in this zip:')
        foreach ($CoverageLine in $Coverage) { $Lines.Add(('  {0}' -f $CoverageLine)) }
    }

    # --- Health --------------------------------------------------------------
    $Lines.Add('')
    $Lines.Add('Health:')
    $Lines.Add(('  Consumption records collected : {0}' -f $ConsumptionRecordCount))
    $Lines.Add(('  Failed subscriptions          : {0}' -f $Failed.Count))
    $Lines.Add(('  Collector failures            : {0}' -f $Collector.Count))
    $Lines.Add(('  Metrics auth-skipped subs     : {0}' -f $Metrics.Count))
    $Lines.Add(('  Metrics incomplete subs       : {0}' -f $MetricsIncomplete.Count))
    # Written only when there is one, so a log of a run with none reads as the
    # logs of earlier versions, which have no such line.
    if ($SizesIncomplete.Count -gt 0) { $Lines.Add(('  VM sizes incomplete subs      : {0}' -f $SizesIncomplete.Count)) }
    $Lines.Add(('  Consumption failed subs       : {0}' -f $Consumption.Count))
    $Lines.Add(('  Consumption sign-in skipped   : {0} subscription(s)' -f $ConsumptionView.SignInSkipped))
    # Written only when there is one, as for VM sizes above. Not work left: the
    # run collected them as it was asked to.
    if ($MetricsOff.Count -gt 0) { $Lines.Add(('  Metrics turned off subs       : {0}' -f $MetricsOff.Count)) }
    if ($NoMarketplace.Count -gt 0) { $Lines.Add(('  Marketplace not included subs : {0}' -f $NoMarketplace.Count)) }

    # --- Which flag to use ---------------------------------------------------
    # Fail-safe rule: the guide shows whenever work is left, the work-left terms
    # of the wrapper's keep-the-state test (-WorkLeft), or, for a caller without it,
    # any count below of a subscription that goes on the retry list. A
    # collector failure alone (exit 4) is not among them: that subscription
    # completed, the run ends clean and clears the state, so there is no run to
    # continue and the guide's ways on do not apply (Health shows the failure). It never
    # works out which way on applies; it lists every way on with what each one
    # does, so one rule covers every kind of incomplete run, except -FreshOnly
    # (a run that continues this one can skip a subscription and carry its
    # earlier report): then the one way on is a new run. One line per way
    # on, with the command the wrapper prints (Get-WrapperRunCommand, this run's
    # switches). The tenant, the subscription and the dictionary file stay
    # placeholders: this log never records the target (see $ExcludedParamNames)
    # or a local path, in either mode.
    $NotComplete = $WorkLeft -or ($Failed.Count + $Limited.Count + $Metrics.Count + $MetricsIncomplete.Count + $SizesIncomplete.Count + $Consumption.Count + $ConsumptionView.SignInSkipped + $MissingTotal + $MissingAtLimit.Count) -gt 0
    if ($NotComplete)
    {
        $GuideSettings = [ordered]@{}
        if ($null -ne $CommandSettings) { foreach ($Key in @($CommandSettings.Keys)) { $GuideSettings[$Key] = $CommandSettings[$Key] } }
        if ($GuideSettings.Contains('SubscriptionID') -and -not [string]::IsNullOrWhiteSpace([string]$GuideSettings['SubscriptionID'])) { $GuideSettings['SubscriptionID'] = '<subscription id>' }
        # The dictionary's path is a local path, which can hold the account name (a home folder), so it is never
        # written here either.
        if ($GuideSettings.Contains('ObfuscationDictionary') -and -not [string]::IsNullOrWhiteSpace([string]$GuideSettings['ObfuscationDictionary'])) { $GuideSettings['ObfuscationDictionary'] = '<dictionary file>' }
        $Command = { param([string]$Mode) Get-WrapperRunCommand -TenantID '<tenant id>' -Mode $Mode -Settings $GuideSettings }
        # An array also when it holds one line (-FreshOnly), so a line added below is a line.
        if ($FreshOnly)
        {
            $Guide = @(('  Start over: {0} (collects everything this run covers again: {1})' -f (& $Command '-Fresh'), (Get-FreshOnlyReason)))
        }
        elseif ($NotListedOnly -and $NotListed.Count -gt 0)
        {
            $Guide = @('  Not Listed only: while the subscription listing leaves them out, every run ends with exit code 2 again, so no command is named here; see Not Listed above.')
        }
        else
        {
            $Guide = @(
                ('  Run stopped part way, or not everything done: {0} (it continues the unfinished run at any age; the same command without -Resume continues it only while it is newer than -ResumeMaxAgeDays)' -f (& $Command '-Resume'))
                ('  Retry only the subscriptions on the retry list (failed or incomplete; those past the retry limit only with -RetryLimitReached): {0} (its zip holds only the reports it collects; a later -Resume builds the full zip)' -f (& $Command '-ResumeFailedOnly'))
                ('  Past the retry limit (3 failed runs in a row): {0} (keeps what the unfinished run completed, with its reports)' -f (Get-RetryLimitReachedCommand -TenantID '<tenant id>' -Settings $GuideSettings))
                ('  Start over: {0} (collects everything this run covers again; slow when it covers many subscriptions)' -f (& $Command '-Fresh'))
                ('  Settings: a run that continues this one must use the settings of the unfinished run ({0}); the commands above carry them. To change them, start over with -Fresh.' -f (Format-RunDataSettings -Settings $GuideSettings))
            )
        }
        # A masked log whose commands are of a run without -Obfuscate is the log of a plain run that
        # Protect-RdaReport.ps1 masked after it ended (a run writes its log with its own settings): the commands
        # continue that plain run, so the log says to mask the finished run's bundle again.
        if ($Obfuscated -and $GuideSettings.Contains('Obfuscate') -and -not $GuideSettings['Obfuscate'])
        {
            $AsRan = if ($FreshOnly) { 'the command above runs it again as it ran' } else { 'the commands above continue it as it ran' }
            $Guide += ('  Masked after the run: this run did not use -Obfuscate, and {0}. When it is complete, mask its consolidated zip again: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip>' -f $AsRan)
        }
        # The wording is scope-neutral, so it reads right for a -SubscriptionID run too.
        $Lines.Add('')
        $Lines.Add('Which flag to use (this run is not complete):')
        foreach ($GuideLine in $Guide) { $Lines.Add($GuideLine) }
    }

    # --- Exit code -----------------------------------------------------------
    $ExitText = @(@($ExitCodeLines) | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($ExitText.Count -gt 0)
    {
        $Lines.Add('')
        $Lines.Add('Exit code:')
        foreach ($ExitLine in $ExitText) { $Lines.Add(('  {0}' -f $ExitLine)) }
    }

    # Names, ids and messages are emitted ONLY for a non-obfuscated bundle, where
    # real names already appear throughout the report. An obfuscated bundle names
    # by token the subscriptions the reader of the reports cannot tell from the
    # counts above: those with metrics turned off, without their Marketplace usage,
    # not listed and not confirmed.
    if ($Obfuscated -and $null -ne $Tokens -and $Tokens.Count -gt 0)
    {
        foreach ($List in @{ Head = 'Metrics turned off subscriptions (their reports have no metrics; the others keep theirs):'; Subs = $MetricsOff }, @{ Head = 'Marketplace not included subscriptions (Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports):'; Subs = $NoMarketplace }, @{ Head = 'Not Listed (by token):'; Subs = $NotListed }, @{ Head = 'Not confirmed (by token):'; Subs = $Unconfirmed })
        {
            $Shown = @($List.Subs | ForEach-Object { [string]$Tokens[[string]$_.Id] } | Where-Object { $_ -ne '' } | Sort-Object)
            if ($Shown.Count -eq 0) { continue }
            $Lines.Add('')
            $Lines.Add($List.Head)
            foreach ($Token in $Shown) { $Lines.Add(('  - {0}' -f $Token)) }
        }
    }
    if (-not $Obfuscated)
    {
        if ($Failed.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Failed subscriptions (detail):')
            # The wrapper passes { Name; Id } for each subscription that
            # failed; an entry given as text is printed as given.
            foreach ($FailedSub in $Failed)
            {
                if ($FailedSub -is [string]) { $Lines.Add(('  - {0}' -f $FailedSub)) }
                else { $Lines.Add(('  - {0} ({1})' -f [string]$FailedSub.Name, [string]$FailedSub.Id)) }
            }
        }
        if ($Limited.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Retry limit reached (detail; to try them again, see Which flag to use above):')
            foreach ($LimitedSub in $Limited) { $Lines.Add(('  - {0} ({1}): failed {2} runs in a row; last reason: {3}' -f [string]$LimitedSub.Name, [string]$LimitedSub.Id, (Get-FailedAttemptCount -Entry $LimitedSub), [string]$LimitedSub.Reason)) }
        }
        if ($Missing.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Report missing (detail; not in this zip, the next run collects them):')
            foreach ($MissingSub in $Missing) { $Lines.Add(('  - {0} ({1})' -f [string]$MissingSub.Name, [string]$MissingSub.Id)) }
        }
        if ($MissingAtLimit.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Report missing, retry limit reached (detail; not in this zip; to try them again, see Which flag to use above):')
            foreach ($MissingSub in $MissingAtLimit) { $Lines.Add(('  - {0} ({1})' -f [string]$MissingSub.Name, [string]$MissingSub.Id)) }
        }
        if ($NoAccess.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('0-resource subscriptions with no access (detail):')
            foreach ($NoAccessSub in $NoAccess) { $Lines.Add(('  - {0} ({1})' -f [string]$NoAccessSub.Name, [string]$NoAccessSub.Id)) }
        }
        if ($Collector.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Collector failures (detail):')
            # A collector that wrote its rows but not all of them (Incomplete) is named partly collected, as the console names it.
            foreach ($CollectorFail in $Collector) { $Lines.Add(('  - [sub {0}] {1}{2}: {3}' -f [string]$CollectorFail.Id, [string]$CollectorFail.Module, $(if ($null -ne $CollectorFail.PSObject.Properties['Incomplete'] -and $CollectorFail.Incomplete -eq $true) { ' (partly collected)' } else { '' }), [string]$CollectorFail.Message)) }
        }
        if ($Metrics.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Metrics auth-skipped subscriptions (detail):')
            foreach ($MetricSub in $Metrics) { $Lines.Add(('  - {0} ({1}): {2}' -f [string]$MetricSub.Name, [string]$MetricSub.Id, [string]$MetricSub.Message)) }
        }
        if ($MetricsIncomplete.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Metrics incomplete subscriptions (detail):')
            foreach ($MetricSub in $MetricsIncomplete) { $Lines.Add(('  - {0} ({1}): {2}' -f [string]$MetricSub.Name, [string]$MetricSub.Id, [string]$MetricSub.Message)) }
        }
        if ($SizesIncomplete.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('VM sizes incomplete subscriptions (detail):')
            foreach ($SizesSub in $SizesIncomplete) { $Lines.Add(('  - {0} ({1}): {2}' -f [string]$SizesSub.Name, [string]$SizesSub.Id, [string]$SizesSub.Message)) }
        }
        if ($Consumption.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Consumption failed subscriptions (detail):')
            foreach ($ConsumpSub in $Consumption) { $Lines.Add(('  - {0} ({1}): {2}' -f [string]$ConsumpSub.Name, [string]$ConsumpSub.Id, [string]$ConsumpSub.Message)) }
        }
        if ($MetricsOff.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Metrics turned off subscriptions (detail; -SkipMetrics part way through the run, so their reports have no metrics; the others keep theirs):')
            foreach ($OffSub in $MetricsOff) { $Lines.Add(('  - {0} ({1})' -f [string]$OffSub.Name, [string]$OffSub.Id)) }
        }
        if ($NoMarketplace.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Marketplace not included subscriptions (detail; Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports):')
            foreach ($NoMarketplaceSub in $NoMarketplace) { $Lines.Add(('  - {0} ({1})' -f [string]$NoMarketplaceSub.Name, [string]$NoMarketplaceSub.Id)) }
        }
        if ($NotListed.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Not Listed (detail):')
            foreach ($NotListedSub in $NotListed) { $Lines.Add(('  - {0} ({1})' -f [string]$NotListedSub.Name, [string]$NotListedSub.Id)) }
        }
        if ($Unconfirmed.Count -gt 0)
        {
            $Lines.Add('')
            $Lines.Add('Not confirmed (detail):')
            foreach ($UnconfirmedSub in $Unconfirmed) { $Lines.Add(('  - {0} ({1})' -f [string]$UnconfirmedSub.Name, [string]$UnconfirmedSub.Id)) }
        }
    }

    return $Lines.ToArray()
}

# ---- Consolidated zip check -------------------------------------------------

# Returns $null when the consolidated zip at $Path opens and holds every
# per-subscription zip named in $SubZipNames, otherwise one line saying why not.
# Compress-Archive removes its destination when a write fails (a full disk does
# this, also during -Update), so "the command finished" does not mean the zip is
# there. Reads only the zip's directory, not the reports in it.
function Get-ConsolidatedZipProblem
{
    param(
        [string]$Path,
        [string[]]$SubZipNames
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf))
    {
        return 'the zip is not on disk.'
    }
    try
    {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Path)
        try
        {
            $EntryNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Archive.Entries | ForEach-Object { $_.FullName }), [System.StringComparer]::Ordinal)
        }
        finally
        {
            $Archive.Dispose()
        }
    }
    catch
    {
        return ('the zip cannot be read: {0}' -f $_.Exception.Message)
    }
    $Missing = @($SubZipNames | Where-Object { -not $EntryNames.Contains($_) })
    if ($Missing.Count -gt 0)
    {
        return ('{0} of the {1} per-subscription zip(s) are not in it.' -f $Missing.Count, @($SubZipNames).Count)
    }
    return $null
}
