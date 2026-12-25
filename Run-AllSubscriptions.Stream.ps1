#Requires -Version 7.2

# Run-AllSubscriptions.Stream.ps1
#
# Worker script invoked by Run-AllSubscriptions.ps1 when -ParallelStreams > 1.
# Each instance of this worker:
#   - Runs as a separate `pwsh` background job (fresh process, fresh AppDomain).
#   - Owns its own slice of the subscription list.
#   - Owns its own resume-state file (.resume-state-<key>-stream-<N>.json),
#     so the streams cannot race on a shared file.
#   - Imports an Az PowerShell context from its own snapshot file written by
#     the parent wrapper, so authentication is not re-prompted per stream,
#     and deletes that file once read.
#   - Calls ResourceInventory.ps1 once per subscription in its slice.
#   - Emits structured progress lines to stdout (prefixed [stream-N]) so the
#     parent wrapper can collate output across streams.
#   - Writes a per-stream JSON summary at the end so the parent can aggregate
#     resource counts, consumption results, and failures into the final
#     wrapper-level summary.
#
# Start-Job runs this script block in a fresh runspace (separate process) where
# the parent's functions and variables are NOT in scope, so the wrapper passes
# everything via explicit parameters. Shared helper functions are dot-sourced
# below from this worker's OWN $PSScriptRoot (Functions/RunAllSubscriptions.Functions.ps1)
# - the same file the parent loads - rather than inherited from the parent.

param (
    [Parameter(Mandatory = $true)] [string]   $TenantID,
    # The wrapper run's id, written in the summary so the wrapper accepts only
    # its own run's summaries. Also written into this stream's state file, and an
    # existing file is read on -Resume only when it carries the same id. Empty
    # when the run continues a resume state written before run ids existed.
    [Parameter(Mandatory = $true)] [AllowEmptyString()] [string]   $RunId,
    [Parameter(Mandatory = $true)] [string]   $StreamId,
    [Parameter(Mandatory = $true)] [string]   $InventoryRoot,
    [Parameter(Mandatory = $true)] [string]   $ScriptRoot,
    [Parameter(Mandatory = $true)] [string]   $AzContextPath,
    [Parameter(Mandatory = $true)] [string]   $StreamSummaryPath,
    [Parameter(Mandatory = $true)] [string]   $StreamFailuresPath,
    # SubscriptionIds / SubscriptionNames are intentionally NOT Mandatory.
    # PowerShell rejects empty arrays passed to Mandatory [string[]] params,
    # which would hard-fail the worker before any logging runs. The parent
    # currently guarantees non-empty slices via [Math]::Min(StreamCount, subs)
    # but a future change to the slicing logic should not silently break the
    # worker's binding. Default to @() and guard the body explicitly.
    [string[]] $SubscriptionIds = @(),
    [string[]] $SubscriptionNames = @(),
    # The parent's retry-list entries for this slice ({ Id, Name, LastFailedAt,
    # Reason, Attempts }). [object] for the same single-element collapse as
    # Add-FailedAttempt's -Existing.
    [object] $PriorFailedAttempts = @(),

    [switch] $Resume,
    # The parent already narrowed $SubscriptionIds to just the failed subs
    # before starting this worker, so the worker does no filtering of its own.
    # This flag is passed in only so the worker can note "failed-only mode" in
    # its summary, and so it's already wired up if the parent ever needs it.
    [switch] $ResumeFailedOnly,
    [switch] $DeviceLogin,
    [switch] $Obfuscate,
    [switch] $SkipMetrics,
    [switch] $SkipConsumption,
    [switch] $IncludeNetworkResources,
    [Alias('UseMetricsBatch')]
    [switch] $UseBatchMetrics,
    [int]    $ConcurrencyLimit = 6,
    # The parent's consumption window ('yyyy-MM-dd'), forwarded to every
    # ResourceInventory.ps1 so each collects the window the parent checked.
    [string] $ConsumptionWindowStart,
    [string] $ConsumptionWindowEnd,
    # The parent run's record (start time, settings, cost window) as JSON:
    # written into this stream's state file with its lists (Write-StreamState).
    [string] $RunRecordJson = '',
    # The parent's -UseBatchMetrics preflight: subscriptions whose metrics stay
    # on the per-resource path this run (Microsoft.Insights not registered).
    # After the parameters above, so the position of every earlier one stays.
    [string[]] $MetricsBatchPerCallSubscriptionIds = @(),
    # The parent's -Service collectors and -ObfuscationDictionary, forwarded
    # to every ResourceInventory.ps1.
    [string[]] $Service = @(),
    [string]   $ObfuscationDictionary = '',
    # The key of the parent's resume state (Get-ResumeStateScope), which names
    # this stream's state file: a -Service run has its own. Empty: the tenant.
    # After the parameters above, so the position of every earlier one stays.
    [string]   $ResumeScope = '',
    # The parent's folder of metric answers kept while they are collected
    # (Functions/MetricsProgress.Functions.ps1), forwarded to every
    # ResourceInventory.ps1. Empty: nothing is kept.
    [string]   $MetricsProgressFolder = '',
    # The parent's -TimeLimitMinutes and when it is over (UTC, the round-trip
    # form); 0 and empty when the run has none.
    [int]      $TimeLimitMinutes = 0,
    [string]   $TimeLimitEnd = '',
    # The parent's file of the real names behind the tokens of a -Obfuscate run:
    # this stream reads its tokens from it and adds its own.
    [string]   $PrivateNamesPath = '',
    # The tokens the parent of a -Obfuscate run gave the tenant and each of
    # $SubscriptionIds (in that order), so this stream masks their names whether
    # or not it can open that file.
    [string]   $TenantToken = '',
    [string[]] $SubscriptionTokens = @()
)

# A Ctrl+C in a terminal reaches every process started from it, this worker
# included. It would end the worker at once, and Stop-Job in the wrapper then
# waits about a minute for a job whose process is gone, with the run lock still
# held. So the worker leaves the Ctrl+C to the wrapper, which stops its jobs at
# once. The handler is built from expressions, not from a script block: it runs
# on a thread with no PowerShell runspace.
# https://learn.microsoft.com/en-us/dotnet/api/system.console.cancelkeypress
if ($Host.Name -eq 'ServerRemoteHost')
{
    try
    {
        $CancelSender = [System.Linq.Expressions.Expression]::Parameter([object], 'sender')
        $CancelEvent = [System.Linq.Expressions.Expression]::Parameter([System.ConsoleCancelEventArgs], 'e')
        $KeepRunning = [System.Linq.Expressions.Expression]::Assign([System.Linq.Expressions.Expression]::Property($CancelEvent, 'Cancel'), [System.Linq.Expressions.Expression]::Constant($true))
        [Console]::add_CancelKeyPress([System.Linq.Expressions.Expression]::Lambda([System.ConsoleCancelEventHandler], $KeepRunning, [System.Linq.Expressions.ParameterExpression[]]@($CancelSender, $CancelEvent)).Compile())
    }
    catch { Write-Verbose ('A Ctrl+C ends this stream at once: {0}' -f $_.Exception.Message) }
}

# ---------------------------------------------------------------------------
# Load shared helper functions. Dot-sourced (NOT invoked via &) so they load
# into this script's scope. Fail loud if the file is missing rather than
# breaking later with a confusing "command not found".
# ---------------------------------------------------------------------------
$FunctionsFile = Join-Path $PSScriptRoot 'Functions/RunAllSubscriptions.Functions.ps1'
if (-not (Test-Path -LiteralPath $FunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $FunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $FunctionsFile

# The per-subscription count line (Get-RdaResourceCountMessage) is shared with
# the wrapper and the inner script.
$CommonFunctionsFile = Join-Path $PSScriptRoot 'Functions/Common.Functions.ps1'
if (-not (Test-Path -LiteralPath $CommonFunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $CommonFunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $CommonFunctionsFile
. (Join-Path $PSScriptRoot 'Functions/MetricsProgress.Functions.ps1')

# What a -Obfuscate run prints and logs. Same dot-source pattern.
$MaskedScreenFunctionsFile = Join-Path $PSScriptRoot 'Functions/MaskedScreen.Functions.ps1'
if (-not (Test-Path -LiteralPath $MaskedScreenFunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $MaskedScreenFunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $MaskedScreenFunctionsFile
# From here a -Obfuscate stream prints and logs tokens in place of real names and
# ids. Without that filter it would print the real ones, so it does not start;
# the parent reports a stream that ended without a summary.
$script:RdaMaskedScreen = $null
if ($Obfuscate)
{
    try
    {
        Start-RdaMaskedScreen -ToolFolder $PSScriptRoot -KeepPath $InventoryRoot
        # The parent says once, for the whole run, what the streams could not mask or save.
        $script:RdaMaskedScreen.HandsOver = $true
        # First what the parent knows, then the file, which another program can hold.
        if (-not [string]::IsNullOrEmpty($TenantToken)) { $script:RdaMaskedScreen.AddTenant($TenantID, $TenantToken) }
        for ($I = 0; $I -lt $SubscriptionTokens.Count; $I++)
        {
            if (-not [string]::IsNullOrEmpty($SubscriptionTokens[$I])) { $script:RdaMaskedScreen.AddSubscription($SubscriptionIds[$I], $SubscriptionNames[$I], $SubscriptionTokens[$I]) }
        }
        if (-not [string]::IsNullOrEmpty($PrivateNamesPath)) { $script:RdaMaskedScreen.OpenNames($PrivateNamesPath) }
        # One that came without a token.
        Add-RdaMaskedTenant -TenantID $TenantID -InventoryRoot $InventoryRoot
        Add-RdaMaskedSubscription -Subscriptions @(for ($I = 0; $I -lt $SubscriptionIds.Count; $I++) { [pscustomobject]@{ Id = $SubscriptionIds[$I]; Name = $SubscriptionNames[$I] } })
    }
    catch
    {
        Write-Host ("ERROR: [stream-{0}] stopped: the part that masks the screen and the logs did not load: {1}" -f $StreamId, $_.Exception.GetType().Name) -ForegroundColor Red
        exit 1
    }
}

# The supported Az.Accounts version (Get-RdaAzAccountsMinimumVersion). The
# wrapper stops when this file is missing, but the worker checks too: without
# it, it would load any Az.Accounts and make Azure calls with it.
$AzModulesFunctionsFile = Join-Path $PSScriptRoot 'Functions/AzModules.Functions.ps1'
if (-not (Test-Path -LiteralPath $AzModulesFunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $AzModulesFunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $AzModulesFunctionsFile

# The parent run's record for Write-StreamState, which reads it by name from
# this script's scope; a stream started without one writes none.
$script:StreamRunRecord = $null
if (-not [string]::IsNullOrWhiteSpace($RunRecordJson))
{
    try { $script:StreamRunRecord = $RunRecordJson | ConvertFrom-Json -ErrorAction Stop } catch { $script:StreamRunRecord = $null }
}

# The key that names this stream's state file: the parent's resume state key.
$StateKey = if ([string]::IsNullOrWhiteSpace($ResumeScope)) { $TenantID } else { $ResumeScope }

# Tag used to prefix all stdout lines so the parent wrapper can demultiplex
# interleaved output across streams.
$Tag = "[stream-$StreamId]"


# Empty slice = nothing to do. Write a minimal "ok with zero subs" summary so
# the parent's aggregation step (which expects a summary file from every
# stream) does not flag this as a missing-summary failure, and exit cleanly.
if ($SubscriptionIds.Count -eq 0)
{
    Write-Stream "no subscriptions in slice; exiting cleanly" 'Yellow'
    # This stream never imports its Az context snapshot, so delete it now.
    foreach ($Failure in @(Remove-AzContextSnapshot -Path $AzContextPath))
    {
        Write-Stream ("WARNING: could not remove Az context snapshot at {0}: {1}. It holds an Azure token cache; remove it with: {2}" -f $Failure.Path, $Failure.Message, (Get-RemoveFileCommand -Path $Failure.Path)) 'Yellow'
    }
    # Write-RdaTextFile throws when the summary is not whole on the disk, so a
    # full disk does not end the worker with exit 0 and an empty or cut summary.
    try
    {
        $Summary = @{
            RunId                 = $RunId
            StreamId              = $StreamId
            Tenant                = $TenantID
            Status                = 'ok'
            SubsProcessed         = 0
            Completed             = @()
            Failed                = @()
            Skipped               = @()
            NoReport              = @()
            Incomplete            = @()
            RunReports            = @()
            NotAttempted          = @()
            ResourceCounts        = @()
            ConsumptionRecords    = 0
            ConsumptionFailedSubs = @()
            MetricsFailedSubs     = @()
            CollectorFailures     = @()
            ProxySignIn           = $false
            Masked                = if ($Obfuscate) { Get-RdaMaskTotal } else { $null }
        }
        Write-RdaTextFile -Path $StreamSummaryPath -Text ($Summary | ConvertTo-Json -Depth 5)
    }
    catch
    {
        Write-Stream ("FATAL: could not write stream summary to {0}: {1}" -f $StreamSummaryPath, $_.Exception.Message) 'Red'
        exit 1
    }
    exit 0
}

Write-Stream ("starting; subs in slice: {0}" -f $SubscriptionIds.Count) 'Cyan'

# ---- Az context import -------------------------------------------------------
#
# The parent wrapper called Save-AzContext on its already-authenticated session
# and passed us the path of this stream's own copy. Importing it gives this
# child process a working Az context without prompting for sign-in. The file
# holds a token cache and nothing reads it again, so it is deleted in the
# `finally`, whether the import worked or not.
$ImportStep = 'module'
try
{
    # -MinimumVersion, as in the wrapper: a plain import takes the first copy
    # in PSModulePath order, which can be older than the supported one.
    Import-Module Az.Accounts -MinimumVersion (Get-RdaAzAccountsMinimumVersion) -ErrorAction Stop -Force | Out-Null
    # The imported context and its token cache must stay in this process's
    # memory. With autosave on, Import-AzContext also writes them to the user's
    # Az profile files (AzureRmContext.json and the token cache file), where
    # they outlive this stream's snapshot and every stream writes to the same
    # files. So the snapshot is imported only once autosave is confirmed off
    # for this process.
    $ImportStep = 'autosave'
    $AutosaveError = $null
    try { Disable-AzContextAutosave -Scope Process -ErrorAction Stop | Out-Null }
    catch { $AutosaveError = $_.Exception.Message }
    $AutosaveCheck = Get-AzContextAutosaveCheck
    if (-not $AutosaveCheck.Disabled)
    {
        $Detail = if ($AutosaveError) { 'Disable-AzContextAutosave failed: {0}; {1}' -f $AutosaveError, $AutosaveCheck.Detail } else { $AutosaveCheck.Detail }
        throw ("Az context autosave could not be turned off for this stream ({0}), so its Az context snapshot was not imported: importing it would write the token cache to the user's Az profile files." -f $Detail)
    }
    $ImportStep = 'import'
    Import-AzContext -Path $AzContextPath -ErrorAction Stop | Out-Null
    Write-Stream "Az context imported from snapshot" 'Green'
}
catch
{
    $Reason = Protect-RdaText -Text (Hide-RdaProxySignIn -Text $_.Exception.Message)
    if ($ImportStep -eq 'autosave')
    {
        Write-Stream ("FATAL: {0} Its subscriptions are reported as failed and stay on the retry list; the end of the run says how to collect them." -f $Reason) 'Red'
        $SubReason = 'stream did not start: Az context autosave could not be turned off'
    }
    elseif ($ImportStep -eq 'module')
    {
        Write-Stream ("FATAL: could not load the Az.Accounts module: {0}" -f $Reason) 'Red'
        $SubReason = 'stream did not start: the Az.Accounts module could not be loaded'
    }
    else
    {
        Write-Stream ("FATAL: could not import Az context from {0}: {1}. Its subscriptions are reported as failed and stay on the retry list; the end of the run says how to collect them." -f $AzContextPath, $Reason.TrimEnd().TrimEnd('.')) 'Red'
        $SubReason = 'stream did not start: Az context import failed'
    }
    # Under -Resume the stream would have skipped the subscriptions its own
    # resume file lists as completed, so they are not failed this run and get
    # no row. A file that cannot be read skips none (Read-StreamState), as in
    # the loop below.
    $PriorDone = @()
    if ($Resume)
    {
        $PriorDone = @((Read-StreamState -Path (Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $StateKey -Stream $StreamId) -RunId $RunId).Completed)
    }
    # Write a minimum stream summary so the parent doesn't think the stream
    # disappeared silently. A failed write is named.
    try
    {
        $Summary = @{
            RunId         = $RunId
            StreamId      = $StreamId
            Tenant        = $TenantID
            Status        = 'failed-to-start'
            Reason        = $Reason
            # The step that stopped the stream: 'module' (Az.Accounts did not
            # load), 'autosave' or 'import' (its Az context snapshot was not
            # loaded). The parent counts no failed run for any of them.
            FailedStep    = $ImportStep
            Completed     = @()
            Failed        = @(0..([Math]::Max($SubscriptionIds.Count, $SubscriptionNames.Count) - 1) | ForEach-Object {
                    $Name = if ($_ -lt $SubscriptionNames.Count) { $SubscriptionNames[$_] } else { '<unknown>' }
                    $Id = if ($_ -lt $SubscriptionIds.Count) { $SubscriptionIds[$_] }   else { '<unknown>' }
                    [pscustomobject]@{ Id = $Id; Name = $Name; Reason = $SubReason }
                } | Where-Object { $PriorDone -notcontains $_.Id })
            # Every property of the full summary, so the wrapper reads it under
            # Set-StrictMode too.
            SubsProcessed         = 0
            Skipped               = @()
            NoReport              = @()
            Incomplete            = @()
            RunReports            = @()
            NotAttempted          = @()
            ResourceCounts        = @()
            ConsumptionRecords    = 0
            ConsumptionFailedSubs = @()
            MetricsFailedSubs     = @()
            CollectorFailures     = @()
            ProxySignIn           = $false
            Masked                = if ($Obfuscate) { Get-RdaMaskTotal } else { $null }
        }
        Write-RdaTextFile -Path $StreamSummaryPath -Text ($Summary | ConvertTo-Json -Depth 5)
    }
    catch
    {
        Write-Stream ("FATAL: could not write stream summary to {0}: {1}" -f $StreamSummaryPath, $_.Exception.Message) 'Red'
    }
    exit 1
}
finally
{
    foreach ($Failure in @(Remove-AzContextSnapshot -Path $AzContextPath))
    {
        Write-Stream ("WARNING: could not remove Az context snapshot at {0}: {1}. It holds an Azure token cache; remove it with: {2}" -f $Failure.Path, $Failure.Message, (Get-RemoveFileCommand -Path $Failure.Path)) 'Yellow'
    }
}

# ---- Per-stream resume state -------------------------------------------------
#
# Each stream owns a separate file. No races, no locking, simple semantics.
$StreamStateFile = Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $StateKey -Stream $StreamId





$CompletedIds = @()
$FailedAttempts = @()
# The report zip recorded per completed sub (New-CompletedReportRecord), kept in
# this stream's state so the parent can carry it on a later -Resume.
$Reports = @()
if ($Resume -or $ResumeFailedOnly)
{
    $State = Read-StreamState -Path $StreamStateFile -RunId $RunId
    $CompletedIds = $State.Completed
    $FailedAttempts = $State.Failed
    $Reports = @($State.Reports)
    # The parent leaves completed subscriptions out of the slices, so this file
    # usually lists none of this slice; count only those that are in it.
    $CompletedInSlice = @($CompletedIds | Where-Object { $SubscriptionIds -contains $_ })
    if ($CompletedInSlice.Count -gt 0)
    {
        Write-Stream ("resume: skipping {0} previously-completed subs in this slice" -f $CompletedInSlice.Count) 'DarkGray'
    }
    if ($ResumeFailedOnly -and $FailedAttempts.Count -gt 0)
    {
        Write-Stream ("resume-failed-only: prior FailedAttempts list has {0} entry(ies) for this stream" -f $FailedAttempts.Count) 'DarkGray'
    }
}
# Start from the parent's retry-list entries, so a failure here counts one more
# run on top of the earlier ones instead of starting again at one. Where this
# stream's own state file has the same subscription, the entry with more failed
# runs wins and the time only breaks a tie, so a clock moved back cannot undo a
# counted run (Merge-RecoveredFailedAttempts).
$Prior = @(@($PriorFailedAttempts) | Where-Object { $null -ne $_ })
if ($Prior.Count -gt 0)
{
    $FailedAttempts = @(Merge-RecoveredFailedAttempts -ExistingFailedAttempts $Prior -RecoveredFailedAttempts $FailedAttempts -CompletedIds @())
}

# ---- Build the inner-script passthrough --------------------------------------
$InventoryPassthrough = @{}
if ($DeviceLogin) { $InventoryPassthrough['DeviceLogin'] = $true }
if ($Obfuscate) { $InventoryPassthrough['Obfuscate'] = $true }
if ($SkipMetrics) { $InventoryPassthrough['SkipMetrics'] = $true }
if ($SkipConsumption) { $InventoryPassthrough['SkipConsumption'] = $true }
if ($IncludeNetworkResources) { $InventoryPassthrough['IncludeNetworkResources'] = $true }
if ($UseBatchMetrics) { $InventoryPassthrough['UseBatchMetrics'] = $true }
if ($UseBatchMetrics -and @($MetricsBatchPerCallSubscriptionIds).Count -gt 0) { $InventoryPassthrough['MetricsBatchPerCallSubscriptionIds'] = [string[]]$MetricsBatchPerCallSubscriptionIds }
if (-not [string]::IsNullOrEmpty($MetricsProgressFolder)) { $InventoryPassthrough['MetricsProgressFolder'] = $MetricsProgressFolder }
$InventoryPassthrough['ConcurrencyLimit'] = $ConcurrencyLimit
if (-not [string]::IsNullOrEmpty($ConsumptionWindowStart)) { $InventoryPassthrough['ConsumptionWindowStart'] = $ConsumptionWindowStart }
if (-not [string]::IsNullOrEmpty($ConsumptionWindowEnd)) { $InventoryPassthrough['ConsumptionWindowEnd'] = $ConsumptionWindowEnd }
if (@($Service | Where-Object { $_ }).Count -gt 0) { $InventoryPassthrough['Service'] = [string[]]@($Service | Where-Object { $_ }) }
if (-not [string]::IsNullOrEmpty($ObfuscationDictionary)) { $InventoryPassthrough['ObfuscationDictionary'] = $ObfuscationDictionary }

# ---- Per-sub iteration -------------------------------------------------------
#
# This is the same shape as the wrapper's existing loop: invoke the inner
# script via `&`, capture $Global:ResourceCount / $Global:Consumption* afterward,
# and record a per-sub status row for the wrapper to aggregate.

$ResourceCounts = @()
# Plain string array. We never call .Add() on this — only `+=`, which creates a
# new array each time. Cheaper than fighting [List[T]]::new() constructor
# overload resolution against an empty PowerShell array argument.
$Completed = @($CompletedIds)
$FailedSubs = @()
$StreamFailuresWarned = $false
# Subs this stream skipped on -Resume as completed (its own file of this run
# lists them). None today: the parent's pre-filter gives a stream only subs not
# done, and this file is new each run. A sub skipped here would count as done
# only through that same file of this run with its report record (the parent's
# merge rule), and its report would be carried.
$SkippedSubs = @()
# Subs this stream collected without a zip being written; reported in the
# summary so the parent takes them off the unified completed list.
$NoReportSubs = @()
# The report zip of every subscription this stream collected that wrote one,
# complete or not: the parent builds the consolidated zip from these.
$RunReports = @()
# Subs this stream collected with metrics or consumption left incomplete; they
# are in the retry list, and the summary names them so the parent also takes
# them off the unified completed list.
$IncompleteSubs = @()
# Subs this stream did not collect because write-ahead state could not be
# saved or network loss stopped the stream.
$NotAttemptedSubs = @()

# The inner script's $Global:ConsumptionRecordCount / $Global:ConsumptionFailedSubs
# are *running totals*: ResourceInventory.ps1 only nil-initializes them once and
# then accumulates with += across every subscription it processes in this
# worker's scope. Reset them to known-zero state up-front so the worker reads
# the entire-slice running total once after the loop, instead of summing
# per-iteration snapshots (which would double-count: 100, 300, 600 for three
# 100-record subs).
$Global:ConsumptionRecordCount = 0
$Global:ConsumptionFailedSubs = @()

# This process is one stream of a parallel run: a network pause stops only
# this stream (Wait-RdaNetworkRecovery says so in its log line).
$Global:RdaStreamProcess = $true

# Per-subscription metrics-phase auth health. ResourceInventory.ps1 appends to
# $Global:MetricsFailedSubs (in this worker's scope, since it is invoked via `&`)
# for each sub whose metrics phase was skipped because no usable Azure
# context/token could be established. Reset up-front so a stale value cannot leak
# in; read once after the slice loop and reported in the summary JSON.
$Global:MetricsFailedSubs = @()

# VM sizes read this run, and the holds and wait budget of the VM size lookup
# (Get-RdaVmSizeSkus). Reset up-front so a hold from an earlier run in the same
# session cannot skip this run's lookups.
$Global:RdaVmSizeSkuCache = @{}

# Per-subscription collector failures (#22). ResourceInventory.ps1 appends to
# $Global:CollectorFailures (in this worker's scope, since it is invoked via `&`)
# each time one of the Services/*/*.ps1 collectors throws for a subscription.
# Same reset/aggregate/report lifecycle as $Global:MetricsFailedSubs above.
$Global:CollectorFailures = @()

$PairCount = [Math]::Min($SubscriptionIds.Count, $SubscriptionNames.Count)
# Set once this stream's sign-in ran out (Get-RdaSignInLoss, in the catch
# below), with why ($StreamSignInKind); $SignInCheck bounds the token checks of
# this stream's failed subscriptions (New-RdaSignInCheckState).
$StreamSignInLost = $false
$StreamSignInKind = $null
$SignInCheck = New-RdaSignInCheckState
# When the time limit of the run is over ($null without one), and whether this
# stream has started a subscription (see the loop).
$StreamTimeLimitEnd = if ($TimeLimitEnd) { [datetime]::Parse($TimeLimitEnd, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) } else { $null }
if ($null -ne $StreamTimeLimitEnd) { $InventoryPassthrough['MetricsTimeLimitEnd'] = $StreamTimeLimitEnd }
$OneStarted = $false
$TimeLimitSaid = $false
# The subscription collected just before, when some of its data is missing, as in a sequential run.
$IncompleteBefore = $null
for ($i = 0; $i -lt $PairCount; $i++)
{
    $SubId = $SubscriptionIds[$i]
    $SubName = $SubscriptionNames[$i]

    if ($Resume -and ($Completed -contains $SubId))
    {
        Write-Stream ("skipping (already completed): {0} ({1})" -f $SubName, $SubId) 'DarkGray'
        $SkippedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName }
        continue
    }

    # Azure could not be reached for the whole wait (Wait-RdaNetworkRecovery):
    # the rest of the slice is not started, so each does not wait 10 minutes
    # more. Like a sub whose state could not be saved, it is named and nothing is
    # counted for it; -Resume collects it.
    if ($Global:RdaNetworkDown)
    {
        $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = 'not collected: Azure could not be reached, so this stream stopped; to go on, run the command the run prints at its end'; Network = $true }
        continue
    }

    # The sign-in ran out and cannot be renewed without a person (the catch
    # below): the rest of the slice is not started, since each would fail the
    # same way. Named with the fixed reason, which the parent reads, and why
    # (SignIn); nothing is counted for it; -Resume collects it.
    if ($StreamSignInLost)
    {
        $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = (Get-RdaSignInLostReason); SignIn = [string]$StreamSignInKind }
        continue
    }

    # The time limit of the run is over: the rest of the slice is not started, but
    # each stream collects at least one subscription, as a sequential run does.
    # The parent names it as not collected; nothing is counted for it.
    if ($OneStarted -and $null -ne $StreamTimeLimitEnd -and [datetime]::UtcNow -ge $StreamTimeLimitEnd)
    {
        if (-not $TimeLimitSaid) { Write-Stream (Get-TimeLimitLine -Minutes $TimeLimitMinutes) 'Yellow'; $TimeLimitSaid = $true }
        $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = 'not collected: the time limit of the run was over'; TimeLimit = $true }
        continue
    }
    $OneStarted = $true

    # Write-ahead count (fail-safe rule, see the wrapper): one more failed run of
    # the sub is written to this stream's state file, and read back, before it
    # is collected; only a good result takes it away, and a failure only sets
    # the reason. If the file does not hold it, the sub is not collected this
    # run (NotAttempted: the parent counts nothing for it and names it).
    $Undo = @{ Failed = $FailedAttempts; Completed = $Completed; Reports = $Reports }
    $FailedAttempts = Add-FailedAttempt -Existing $FailedAttempts -Id $SubId -Name $SubName -Reason 'its collection started and no result was saved'
    $WantCount = Get-FailedAttemptCount -Entry @($FailedAttempts | Where-Object { $_.Id -eq $SubId })[0]
    $Completed = @($Completed | Where-Object { $_ -ne $SubId })
    $Reports = @($Reports | Where-Object { $null -ne $_ -and [string]$_.Id -ne $SubId })
    Write-StreamState -Path $StreamStateFile -Completed @($Completed) -FailedAttempts $FailedAttempts -Reports $Reports
    $Back = Read-StreamState -Path $StreamStateFile -RunId $RunId
    $BackEntry = @($Back.Failed | Where-Object { $null -ne $_ -and [string]$_.Id -eq $SubId })
    if ($BackEntry.Count -eq 0 -or (Get-FailedAttemptCount -Entry $BackEntry[0]) -ne $WantCount)
    {
        Write-Stream ("ERROR: could not save this stream's state before collecting {0}, so it is not collected this run" -f $SubName) 'Red'
        $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = "its stream could not save its state before collecting it, so it was not collected; free disk space or fix the folder, then run again" }
        # Not collected, so nothing about it changes (a later save of this
        # file must not carry its count or drop its completion).
        $FailedAttempts = $Undo.Failed
        $Completed = $Undo.Completed
        $Reports = $Undo.Reports
        continue
    }

    Write-Stream ("processing ({0} of {1}): {2} ({3})" -f ($i + 1), $PairCount, $SubName, $SubId) 'Cyan'

    try
    {
        # ResourceInventory.ps1 ends without `exit` when it succeeds, and that
        # leaves $LASTEXITCODE as it was: the `exit 1` of an earlier
        # subscription in this stream would mark this one failed.
        $global:LASTEXITCODE = 0
        # Cleared too, so a run that ends before naming its zip cannot leave
        # the previous subscription's zip as its own.
        $Global:ZipOutputFile = $null
        # Counted before the call, so Get-IncompleteDataReason sees only what this call appends.
        $MetricsGapsBefore = @($Global:MetricsFailedSubs | Where-Object { $null -ne $_ }).Count
        $ConsumptionGapsBefore = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count
        $CollectorGapsBefore = @($Global:CollectorFailures | Where-Object { $null -ne $_ }).Count
        & (Join-Path $ScriptRoot 'ResourceInventory.ps1') -TenantID $TenantID -SubscriptionID $SubId @InventoryPassthrough -RunAllSubs
        # Only treat as failure if the inner script set a non-zero exit code.
        # Some completion paths in ResourceInventory.ps1 leave $LASTEXITCODE
        # unset ($null), and PowerShell's `-ne 0` returns $true against $null,
        # which would spuriously fail every successful sub.
        if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw "Script exited with code $LASTEXITCODE" }

        # Capture inner-script globals while we are still in the same scope.
        # ResourceInventory.ps1 is invoked via `&` so its $Global:ResourceCount lives
        # in this stream worker's scope. The inner script resets $Global:ResourceCount
        # to 0 at the start of every invocation.
        $ResCount = if ($null -ne $Global:ResourceCount) { $Global:ResourceCount } else { 0 }
        # Network rows the inner script left out of the pull (reset by it on
        # every run; $null when its count query failed).
        # Read with Get-Variable: an inner run that stopped before it set them
        # leaves them unset, which strict mode would stop on.
        $SkipRaw = Get-Variable -Name SkippedResourceCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $SkipTypes = Get-Variable -Name SkippedResourceTypes -Scope Global -ValueOnly -ErrorAction SilentlyContinue
        $SkipCount = if ($null -ne $SkipRaw) { [long]$SkipRaw } else { [long]0 }
        # Zip: the report zip this run wrote, which the wrapper's output
        # verification looks for.
        $ResourceCounts += [pscustomobject]@{ Name = $SubName; Id = $SubId; Count = $ResCount; Skipped = $SkipCount; Zip = $Global:ZipOutputFile }

        # Narration only, as in the wrapper: a failed write must not turn the
        # success into a failure (the subscription would be listed as both).
        try
        {
            $CountMessage = Get-RdaResourceCountMessage -Collected $ResCount -Skipped $SkipRaw -SkippedByType $SkipTypes
            if ($CountMessage.Kind -eq 'Empty')
            {
                Write-Stream ("WARNING: '{0}' returned 0 resources (it passed the up-front role check, so it is an empty subscription)" -f $SubName) 'Yellow'
            }
            else
            {
                Write-Stream ("done: {0} - {1}" -f $SubName, $CountMessage.Text) 'Green'
            }
        }
        catch
        {
            # Its own guard, as in the wrapper.
            $NarrationError = $_.Exception.Message
            try { Write-Verbose ("Could not write the completion line: {0}" -f $NarrationError) }
            catch { $null = $_ }
        }

        # Record the zip this run wrote, replacing any earlier record for the sub.
        $NewReport = New-CompletedReportRecord -InventoryRoot $InventoryRoot -Id $SubId -Name $SubName -ZipPath $Global:ZipOutputFile -Obfuscated ([bool]$Obfuscate) -NoMetrics ([bool]$SkipMetrics) -NoMarketplace (Test-MarketplaceNotOffered -Id $SubId)
        if ($null -ne $NewReport)
        {
            $Reports = @(@($Reports | Where-Object { $null -ne $_ -and [string]$_.Id -ne $SubId }) + $NewReport)
            $RunReports = @(@($RunReports) + $NewReport)
        }
        $IncompleteReason = Get-IncompleteDataReason -MetricsEntries $Global:MetricsFailedSubs -MetricsBefore $MetricsGapsBefore -ConsumptionEntries $Global:ConsumptionFailedSubs -ConsumptionBefore $ConsumptionGapsBefore -CollectorEntries $Global:CollectorFailures -CollectorBefore $CollectorGapsBefore
        # A run whose network wait gave up while it was collected, and that still wrote
        # its report, is incomplete, with the same rule as the sequential run
        # (Get-NetworkStopIncompleteReason).
        $IncompleteReason = Get-NetworkStopIncompleteReason -IncompleteReason $IncompleteReason -ReportWritten ($null -ne $NewReport)
        $IncompleteBefore = if ($null -ne $IncompleteReason) { $SubId } else { $null }

        if ($null -eq $NewReport -and (Test-RdaNetworkDown))
        {
            # Stopped by network loss before it wrote a report: not collected, as the
            # rest of the slice is, so its outcome row is a NotAttempted one, not a
            # count (its write-ahead count is set back below).
            $ResourceCounts = @($ResourceCounts | Where-Object { $null -ne $_ -and [string]$_.Id -ne $SubId })
            $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = 'not collected: Azure could not be reached while it was collected, so this stream stopped; to go on, run the command the run prints at its end'; Network = $true }
        }
        elseif ($null -eq $NewReport)
        {
            # The run left no zip, so there is no report a later -Resume could
            # carry: the sub is not completed. Named in the summary so the parent
            # also ends an earlier run's completion of it in the unified state.
            # It goes on the retry list as a failed run, as in the parent.
            $NoReportSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName }
            # The write-ahead step counted this failed run and took any earlier
            # completion out; only the reason is set.
            $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id $SubId -Name $SubName -Reason 'it left no report zip, so it is collected again'
            Write-StreamState -Path $StreamStateFile -Completed @($Completed) -FailedAttempts $FailedAttempts -Reports $Reports
        }
        elseif ($null -ne $IncompleteReason)
        {
            # Same as the parent's sequential branch: the report was written
            # without some of its metrics or consumption, so the sub goes into
            # the retry list instead of the completed list. The write-ahead step
            # counted this run; only the reason is set.
            Write-Stream ("{0} It stays in the retry list, so the command this run names at its end collects '{1}' again (after 3 failed runs in a row, only with -RetryLimitReached)." -f $IncompleteReason, $SubName) 'Yellow'
            $IncompleteSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = $IncompleteReason }
            $Reports = @($Reports | Where-Object { $null -ne $_ -and [string]$_.Id -ne $SubId })
            $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id $SubId -Name $SubName -Reason $IncompleteReason
            Write-StreamState -Path $StreamStateFile -Completed @($Completed) -FailedAttempts $FailedAttempts -Reports $Reports
        }
        else
        {
            # The good result and its report are saved in this file, so the
            # write-ahead count goes with it: a parent cut off before its merge
            # leaves a completion the start-up fold takes (#38), and a sub this
            # stream did not finish keeps its count (#68).
            $Completed += $SubId
            $FailedAttempts = Remove-FailedAttempt -Existing $FailedAttempts -Id $SubId
            Write-StreamState -Path $StreamStateFile -Completed @($Completed) -FailedAttempts $FailedAttempts -Reports $Reports
            # Its metrics are in a report this file names, so the kept answers go.
            if (-not [string]::IsNullOrEmpty($MetricsProgressFolder)) { Remove-RdaMetricsProgress -Folder $MetricsProgressFolder -SubscriptionId $SubId }
        }
    }
    catch
    {
        $ErrRecord = $_
        # The time limit of the run ended its metrics between two batches: not a
        # failure, as in a sequential run. The parent names it as not collected.
        if (Test-RdaTimeLimitStop -ErrorRecord $ErrRecord)
        {
            Write-Stream (Get-TimeLimitSubscriptionLine -Minutes $TimeLimitMinutes -Name $SubName) 'Yellow'
            $TimeLimitSaid = $true
            $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = 'not collected: the time limit of the run was over'; TimeLimit = $true }
            $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $Undo.Failed -Id $SubId -DropNew
            Write-StreamState -Path $StreamStateFile -Completed @($Completed) -FailedAttempts $FailedAttempts -Reports $Reports
            continue
        }
        Write-Stream ("ERROR processing {0}: {1}" -f $SubName, $ErrRecord.Exception.Message) 'Red'

        # Build a structured failure record. Append to a per-stream failures log
        # so per-sub diagnostic detail survives even when many subs fail in one
        # stream. Mirrors the parent wrapper's diag-log shape.
        $DiagLines = @()
        $DiagLines += "==== Failure for subscription: $SubName ($SubId) [$Tag] ===="
        $DiagLines += "Timestamp: $(Get-Date -Format 'o')"
        $DiagLines += "Message:   $($ErrRecord.Exception.Message)"
        $DiagLines += "Type:      $($ErrRecord.Exception.GetType().FullName)"
        $Inner = $ErrRecord.Exception.InnerException
        $Depth = 0
        while ($null -ne $Inner -and $Depth -lt 5)
        {
            $DiagLines += "Inner[$Depth] Type:    $($Inner.GetType().FullName)"
            $DiagLines += "Inner[$Depth] Message: $($Inner.Message)"
            $Inner = $Inner.InnerException
            $Depth++
        }
        if ($null -ne $ErrRecord.InvocationInfo)
        {
            $DiagLines += "ScriptName:    $($ErrRecord.InvocationInfo.ScriptName)"
            $DiagLines += "Line:          $($ErrRecord.InvocationInfo.ScriptLineNumber)"
            $DiagLines += "PositionMsg:   $($ErrRecord.InvocationInfo.PositionMessage)"
        }
        $DiagLines += "StackTrace:"
        $DiagLines += $ErrRecord.ScriptStackTrace
        if ($null -ne $ErrRecord.Exception.StackTrace)
        {
            $DiagLines += "ExceptionStackTrace:"
            $DiagLines += $ErrRecord.Exception.StackTrace
        }
        $DiagLines += ""

        try { $DiagLines | ForEach-Object { Hide-RdaProxySignIn -Text ([string]$_) } | ConvertTo-RdaMaskedLine | Out-File -LiteralPath $StreamFailuresPath -Append -Encoding utf8 }
        catch
        {
            if (-not $StreamFailuresWarned) { Write-Stream ('WARNING: the log {0} could not be written in full ({1}). The console names each failure too. This is said once.' -f $StreamFailuresPath, $_.Exception.Message) 'Yellow' }
            $StreamFailuresWarned = $true
        }

        # Stopped because Azure could not be reached for the whole network wait:
        # named as not collected, as the rest of the slice is, so the parent does
        # not count a failed run for it either (its count is set back below).
        # A sign-in that ran out and cannot be renewed without a person (a token
        # check made here is refused for that: Get-RdaSignInLoss, kept to a bounded
        # cost by $SignInCheck): this stream starts no further subscription (the
        # top of the loop) and says so once. The sign-in stopped this sub, not
        # the sub itself, so it is a NotAttempted row with the fixed reason the
        # parent reads and why (SignIn), as the rest of the slice is, and its
        # write-ahead count is taken back: an entry it had keeps its count, with
        # its own error and the sign-in's reason, and a new one is taken off.
        # Kept in the summary and the retry list: with tokens in a -Obfuscate run.
        $FailureReason = Protect-RdaText -Text (Hide-RdaProxySignIn -Text $ErrRecord.Exception.Message)
        $Loss = Get-RdaSignInLoss -Tenant $TenantID -State $SignInCheck
        if ($null -ne $Loss)
        {
            $StreamSignInLost = $true
            $StreamSignInKind = $Loss.Kind
            $FailureReason = Get-RdaSignInLostReason -Failure $FailureReason
            Write-Stream (Get-RdaSignInLostLine -Tenant $TenantID -Kind $Loss.Kind -DeviceLogin ([bool]$DeviceLogin) -Stream) 'Red'
        }
        if ($Global:RdaNetworkDown)
        {
            $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = 'not collected: Azure could not be reached while it was collected, so this stream stopped; to go on, run the command the run prints at its end'; Network = $true }
        }
        elseif ($null -ne $Loss)
        {
            # SignInStopped: the next run collects this one last, and after it the one before it when that one lacks data.
            $NotAttemptedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = (Get-RdaSignInLostReason); SignIn = [string]$Loss.Kind; SignInStopped = $true }
            foreach ($Row in @($IncompleteSubs | Where-Object { $null -ne $IncompleteBefore -and $null -ne $_ -and $_.Id -eq $IncompleteBefore })) { $Row | Add-Member -NotePropertyName SignInStopped -NotePropertyValue $true -Force }
        }
        else
        {
            $FailedSubs += [pscustomobject]@{ Id = $SubId; Name = $SubName; Reason = $FailureReason }
        }
        $IncompleteBefore = $null
        # Persist the failure to the per-stream state file. The parent
        # wrapper will fold these entries into the unified FailedAttempts
        # list when it merges per-stream state at run end. Persisting on
        # every failure (rather than only at end-of-stream) means a worker
        # that is killed mid-slice still surfaces its partial failure
        # history to the next -ResumeFailedOnly invocation.
        # The write-ahead step counted this failed run; only the reason is set.
        $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts `
            -Id $SubId -Name $SubName -Reason $FailureReason
        if ($null -ne $Loss -and -not $Global:RdaNetworkDown) { $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $Undo.Failed -Id $SubId -DropNew }
        # The write-ahead step already took any earlier completion of it out,
        # so the file and the summary do not list it as both.
        Write-StreamState -Path $StreamStateFile -Completed @($Completed) -FailedAttempts $FailedAttempts -Reports $Reports
    }

    # Azure could not be reached for the whole network wait while this sub was
    # collected: the network stopped it, not the sub, so the write-ahead count
    # is taken back (Wait-RdaNetworkRecovery says no attempt is counted). It
    # stays on the retry list with its reason.
    if ($Global:RdaNetworkDown -and $Completed -notcontains $SubId)
    {
        # Its incomplete row says so, so the parent does not count the run again
        # as a failure this file does not hold.
        foreach ($Row in @($IncompleteSubs | Where-Object { $null -ne $_ -and [string]$_.Id -eq $SubId })) { $Row | Add-Member -NotePropertyName Network -NotePropertyValue $true -Force }
        $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $Undo.Failed -Id $SubId
        Write-StreamState -Path $StreamStateFile -Completed @($Completed) -FailedAttempts $FailedAttempts -Reports $Reports
    }
}

# ---- Per-stream summary ------------------------------------------------------
#
# Single JSON file the parent wrapper aggregates across all streams.
#
# Read the consumption totals from the inner-script globals once, here, after
# the entire slice has been processed. The inner script accumulates these
# across all subs in this worker's scope (see the reset at the top of the
# loop), so a single read at the end gives the correct slice total without
# the per-iteration double-counting trap.
$ConsumptionTotal = if ($null -ne $Global:ConsumptionRecordCount) { [int]$Global:ConsumptionRecordCount } else { 0 }
$ConsumptionFailedSubs = if ($null -ne $Global:ConsumptionFailedSubs) { @($Global:ConsumptionFailedSubs) } else { @() }
$MetricsFailedSubs = if ($null -ne $Global:MetricsFailedSubs) { @($Global:MetricsFailedSubs) } else { @() }
$CollectorFailures = if ($null -ne $Global:CollectorFailures) { @($Global:CollectorFailures) } else { @() }
# One row per Id, Name, Message and SubscriptionId (the '(auth)' sign-in
# row's own subscription), first seen kept, in order: the rows are objects,
# and Select-Object -Unique sees two of them as one.
$SeenConsumptionFailure = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$ConsumptionFailedSubs = @($ConsumptionFailedSubs | Where-Object { $SeenConsumptionFailure.Add(('{0}|{1}|{2}|{3}' -f $_.Id, $_.Name, $_.Message, $_.SubscriptionId)) })

$Summary = [pscustomobject]@{
    RunId                  = $RunId
    StreamId               = $StreamId
    Tenant                 = $TenantID
    Status                 = if ($FailedSubs.Count -eq 0) { 'ok' } else { 'partial-failure' }
    SubsProcessed          = $PairCount
    Completed              = @($Completed)
    Failed                 = $FailedSubs
    Skipped                = @($SkippedSubs)
    NoReport               = @($NoReportSubs)
    Incomplete             = @($IncompleteSubs)
    RunReports             = @($RunReports)
    NotAttempted           = @($NotAttemptedSubs)
    ResourceCounts         = $ResourceCounts
    ConsumptionRecords     = $ConsumptionTotal
    # Every entry (one per subscription). Not Select-Object -Unique: it treats any
    # two of these objects as equal, which would keep only the first.
    ConsumptionFailedSubs  = @($ConsumptionFailedSubs)
    MetricsFailedSubs      = @($MetricsFailedSubs)
    CollectorFailures      = @($CollectorFailures)
    ProxySignIn            = Test-NetworkStopProxySignIn
    # What the masked screen of a -Obfuscate stream left out, for the parent's count.
    Masked                 = if ($Obfuscate) { Get-RdaMaskTotal } else { $null }
}
try
{
    # Throws when the summary is not whole on the disk, so the worker does not
    # say "complete" with exit 0 over an empty or cut one.
    Write-RdaTextFile -Path $StreamSummaryPath -Text ($Summary | ConvertTo-Json -Depth 6)
}
catch
{
    Write-Stream ("FATAL: could not write stream summary to {0}: {1}" -f $StreamSummaryPath, $_.Exception.Message) 'Red'
    Exit-RdaProcess -Code 1
}

# Count only this slice's subscriptions, as the resume line above does: on
# -Resume the state file can list completions of earlier slices too.
$SucceededInSlice = @($Completed | Where-Object { $SubscriptionIds -contains $_ }).Count
Write-Stream ("complete: {0}/{1} succeeded, {2} failed" -f $SucceededInSlice, $PairCount, $FailedSubs.Count) 'Green'
# Not a plain exit: a given-up Azure call can keep this process open (see Exit-RdaProcess).
Exit-RdaProcess -Code 0
