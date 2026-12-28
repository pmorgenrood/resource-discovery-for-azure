param (
    [Parameter(Mandatory = $true)]
    [string]$TenantID,
    [switch]$DeviceLogin,
    [switch]$Obfuscate,
    [switch]$SkipMetrics,
    [switch]$SkipConsumption,
    # Forwarded. Also pull the network types no collector reads (virtual
    # networks, NSGs, NICs and the like). Off by default to save time and
    # memory; network costs come from the consumption data either way.
    [switch]$IncludeNetworkResources,
    # Forwarded. Collect metrics with the Azure Monitor batch API (one request
    # for up to 50 resources of one subscription, region and type) instead of
    # one request per resource. Off by default. Asks before registering the
    # Microsoft.Insights resource provider where it is missing (see README).
    [Alias('UseMetricsBatch')]
    [switch]$UseBatchMetrics,
    [switch]$Resume,
    # Retry only the subscriptions that failed on a previous run: the script
    # processes exactly the failures recorded in the resume-state file and
    # nothing else. Handy for troubleshooting - when a large run finishes with
    # a few failures (e.g. transient throttling or an auth blip on specific
    # subs), use this to re-run just those without walking the whole tenant
    # again. (A run without it, or with -Resume, continues an interrupted run -
    # that covers both failures and subscriptions not yet reached.) If there are
    # no recorded failures, prints "Nothing to retry", names any subscription an
    # interrupted run never reached, and exits 2: the state file is kept until a
    # run ends clean, so with every subscription completed the run's
    # consolidated zip is still owed. With no unfinished run to retry (no resume
    # state file), it stops with exit 1 and starts nothing. Works with
    # -ParallelStreams; the failed-only filter is applied before the
    # subscriptions are split across streams.
    [switch]$ResumeFailedOnly,
    # Start a new run even when an unfinished one could be continued: every
    # subscription is collected again, and the unfinished run's completed list
    # is dropped once this run starts collecting. Without it a run continues the
    # unfinished run (as -Resume does), unless, with neither -Resume nor
    # -ResumeFailedOnly, that run started more than -ResumeMaxAgeDays days ago or
    # its recorded start time cannot be read or is more than a day ahead
    # (Resolve-RunStart). Cannot be combined with -Resume or -ResumeFailedOnly.
    [switch]$Fresh,
    [switch]$IncludeDisabled,

    # Accepted so existing command lines keep working; it changes nothing.
    # Skipping is the default: the wrapper checks up front that the signed-in
    # identity can read every in-scope subscription (its role assignments and
    # Azure's effective permissions), SKIPS each one it cannot read (listed
    # with the reason right after the check and again at the end of the run)
    # and collects the rest. When none is readable the run stops with exit 1.
    [switch]$AllowPartialAccess,

    # DEPRECATED / no-op: the aggregate "main" HTML summary (run-wide totals, a
    # per-subscription table with links to each per-sub report, and run-health
    # banners) is now produced on EVERY run and folded into the consolidated
    # AllSubscriptions zip as MainSummary.html, so the single bundle the customer
    # receives is self-contained. This switch is retained only for backward
    # compatibility with existing callers/scripts and has no effect.
    [switch]$MainSummary,

    # Also parse each per-subscription inventory to render a run-wide by-service
    # breakdown (donut + top-services bar chart) in the MainSummary. Slightly
    # slower on very large tenants (one JSON parse per subscription).
    [switch]$Detailed,

    # Forwarded to ResourceInventory.ps1's -ConcurrencyLimit. Default of 6 matches
    # the inner script's own default. The inner script uses this as the throttle
    # for its metrics-collection runspace pool (Get-AzMetric calls in
    # Extension/Metrics.ps1). Tenants with metric-heavy subscriptions (many VMs,
    # SQL DBs, Storage Accounts, Scale Sets, Container Registries) bottleneck on
    # this phase; raising the limit to 12-24 typically cuts that phase 30-50%
    # without hitting Azure Monitor's 12,000 reads/hour/subscription ceiling.
    # Don't go above ~24 in a single tenant - tenant-scoped Resource Graph
    # rate limits start to bite.
    #
    # When OMITTED, this is AUTO-TUNED from the host's CPU/RAM (see
    # Get-RecommendedParallelism in Functions/RunAllSubscriptions.Functions.ps1):
    # typically 2x vCPU bounded to [6,16]. The 6 here is only the fallback the
    # auto path clamps to; passing -ConcurrencyLimit explicitly always overrides
    # auto-tuning.
    [int]$ConcurrencyLimit = 6,

    # Number of parallel "streams" that process subscriptions concurrently.
    # When OMITTED, this is AUTO-TUNED from the host's CPU/RAM (see
    # Get-RecommendedParallelism in Functions/RunAllSubscriptions.Functions.ps1):
    # small boxes run sequentially (1), larger boxes scale to one stream per
    # ~2 vCPUs (RAM-capped), never above 6. Passing -ParallelStreams explicitly
    # always overrides auto-tuning; pass 1 to force sequential. Each stream is a
    # separate `pwsh` background process with its own Az PowerShell context
    # and its own resume-state file (.resume-state-<key>-stream-<N>.json),
    # so they cannot race on the shared Az static state or the resume file.
    # The wrapper splits the eligible subscriptions left to process (on -Resume,
    # those no earlier run completed) into N approximately equal chunks at the
    # start and assigns one chunk per stream.
    #
    # Practical guidance (plan for 2.3 GB of memory per stream, plus 2 GB for
    # the operating system):
    #   1   = sequential (lowest memory, easiest to debug). Cloud Shell
    #         (3.5 GB RAM / 2 vCPU): two large subscriptions at the same time
    #         do not fit in its memory.
    #   2   = local laptop / VM with 8 GB RAM and 4+ vCPUs.
    #   3-4 = local laptop / VM with 16 GB RAM and 6 to 8 vCPUs.
    #   5   = 16 GB RAM and 10+ vCPUs.
    #   6   = 32 GB RAM and 12+ vCPUs.
    #
    # Tenant-scoped Azure Resource Graph rate limits (~15 req/sec/tenant) are
    # the hard ceiling - more than ~6 parallel streams in one tenant will
    # start to throttle and provide no further wall-time benefit.
    [int]$ParallelStreams = 1,

    # How many days after its start an unfinished run is still continued by a
    # run with neither -Resume nor -ResumeFailedOnly; an older one, or one whose
    # recorded start time cannot be read or is more than a day ahead, makes such
    # a run start a new run instead (-Resume continues it anyway, with a
    # warning). Metrics and costs each cover the 31 days before collection, so
    # the default of 7 keeps
    # those of every subscription of one run overlapping by at least 24 days.
    # After the parameters above, so their positions stay as they were.
    [ValidateRange(1, 31)]
    [int]$ResumeMaxAgeDays = 7,

    # Collect only this subscription (its id, a GUID), with the same checks,
    # report, zip and summary as a run on a tenant that holds only it. The run
    # stops with exit 1, before it collects anything, when the id is not a GUID,
    # when Get-AzSubscription does not list it for -TenantID, or when it is not
    # Enabled (unless -IncludeDisabled). Its resume state is its own (a file
    # named for the tenant, this subscription and the names of a -Service run),
    # so it never changes what a run of the whole tenant has completed or has
    # left to retry, and a run of the whole tenant never changes it. The run lock is the tenant's, so it
    # never runs at the same time as another run of the same tenant.
    # After -ResumeMaxAgeDays, so the positions of the parameters above stay.
    [string]$SubscriptionID,

    # Run only the checks a run makes before it collects, then stop: PowerShell
    # 7.2 or later and the Az modules (with the same install offers), the
    # Az.Accounts version, that Az.Accounts loads, the sign-in, that the tenant lists the
    # subscriptions (with -SubscriptionID: that one, and that it is Enabled
    # unless -IncludeDisabled), that no other run holds the tenant's run lock
    # and that the run could start from its resume state, and that the
    # signed-in identity can read them (with usage access unless
    # -SkipConsumption), and prints the Metrics: line
    # (when the count can be made), about how many Azure Monitor requests the
    # run would send (no line with -SkipMetrics), before 'Every check passed'.
    # Exits 0 after 'Every check passed', or 1 naming the
    # check that failed (a setup check, PowerShell 7.2 to the Az.Accounts load,
    # stops with its own message, as in a run). It writes no report, zip,
    # transcript, resume state or run lock, and creates nothing in the
    # inventory folder. After -SubscriptionID, so the positions of the
    # parameters above stay.
    [switch]$PreflightOnly,

    # On a run that continues the unfinished run (with or without -Resume, or
    # with -ResumeFailedOnly), also collect the subscriptions past the retry
    # limit (Retry Limit Reached: failed 3 runs in a row), which such a run
    # otherwise leaves out. The completed subscriptions are kept, so only what
    # is not done yet is collected; a run without -ResumeFailedOnly also
    # carries their reports into its consolidated zip (a -ResumeFailedOnly
    # run carries none, as always, and a later run that continues builds it).
    # It lifts the limit for this run only: a subscription that fails again
    # counts one more failed run and a later run without it leaves it out
    # again. A run that starts a new run collects every
    # subscription anyway, so there it changes nothing. After -PreflightOnly,
    # so the positions of the parameters above stay.
    [switch]$RetryLimitReached,

    # Forwarded. Collect only these collectors (the file names of
    # Services/*/*.ps1, in any letter case, for example AVD) in every
    # subscription the run collects; AVD also collects the AVD user counts
    # (AVDUsers). A name that is no collector stops the run with exit 1 before
    # it signs in. The run keeps its own resume state (a file named for the
    # tenant, these names and the subscription of a -SubscriptionID run), so it
    # never marks a subscription completed for a run of every collector, nor
    # continues one. Resource discovery, metrics and consumption are not
    # narrowed: pass -SkipMetrics -SkipConsumption for an inventory-only run. With -Obfuscate it needs -SubscriptionID and
    # -ObfuscationDictionary, so its tokens are the ones that subscription's
    # earlier masked report holds. After -RetryLimitReached, so the positions of
    # the parameters above stay.
    [string[]]$Service,

    # Forwarded, with -Obfuscate and -SubscriptionID only: the
    # ObfuscationDictionary_*.json of that subscription's earlier masked run,
    # so this run reuses its tokens and its rows join the earlier report's.
    # The run stops with exit 1 before it signs in when the file is missing, is
    # not such a dictionary, or holds no id of the subscription. After
    # -Service, so the positions of the parameters above stay.
    [string]$ObfuscationDictionary,

    # A time limit for the whole run, in minutes from its start; none when not
    # given. Once it is over the run starts no new subscription: one whose metrics
    # are being collected ends after the batch in work, any other is finished, the
    # report is made of what the run has, and the run ends with exit code 2, keeps
    # its resume state and prints the command that goes on. Each run, and each
    # parallel stream, collects at least one subscription or saves a batch of its
    # metrics, so runs that end this way one after another do come to the end. No
    # wait is cut short. Last, so the positions of the parameters above stay.
    [ValidateRange(1, 2147483647)]
    [int]$TimeLimitMinutes
)

# This script runs with its own error preference, the PowerShell default. A
# session, a profile or a calling script that sets $ErrorActionPreference to
# 'Stop' would otherwise turn an error this script only shows into the end of
# the script, before its own exit: no exit code of the run, and a process that
# stays open when an Azure call given up earlier still waits. An -ErrorAction
# typed on this script's own command line sets the same preference, so it has
# no effect on this script's own errors either: the run's exit code says how
# the run went.
# shortcut: a script that dot-sources this one keeps this setting afterwards
# (as with ResourceInventory.ps1); upgrade to setting the caller's value back
# at each end of this script if a caller that dot-sources it needs its own.
$ErrorActionPreference = 'Continue'
# And without the strict mode of a session or a calling script: there an empty
# list or a value that is not there is an error, which PowerShell otherwise reads
# as nothing. The caller keeps its own setting.
Set-StrictMode -Off
# The same for a session whose $InformationPreference is 'Stop' or 'Inquire':
# each line this script prints is an information record, so the first one
# would end the script, or the session would ask before each line. Those two
# values become 'Continue' here; any other value stays.
if ($InformationPreference -in 'Stop', 'Inquire') { $InformationPreference = 'Continue' }
# The progress bar of each subscription is a Write-Progress call: under a
# session whose $ProgressPreference is 'Stop' the first one would end the
# script before its own exit, and a call given up earlier would keep the
# process open. Those two values become 'Continue' here too; any other value
# stays. This sets the script's own value, which is the session's value when
# the script is started with pwsh -File or dot-sourced in the session itself.
# Compress-Archive, a function of a module, meets the session's value and not
# this one: the step that builds the consolidated zip sets that one for itself.
if ($ProgressPreference -in 'Stop', 'Inquire') { $ProgressPreference = 'Continue' }
# And for a session's defaults ($PSDefaultParameterValues) of the four common
# parameters that ForEach-Object -Parallel refuses (-ErrorAction,
# -WarningAction, -InformationAction, -PipelineVariable): such a default ends
# the access check with an error, and one for -ErrorAction also reaches each
# command here that is not given -ErrorAction itself. This script takes its own
# copy of the session's defaults without the entries for those four; the other
# defaults stay. Which entries are for one of them: what follows the last
# colon of an entry's key, without the spaces and quote marks around it, is
# taken as a pattern for a parameter's name or short name, in any letter case
# and for any command. An entry whose pattern fits one of the four is left out
# whole, also when it fits other parameters too. A caller that runs this
# script with & keeps its own table; a script that dot-sources this one keeps
# the copy, as above.
if ($PSDefaultParameterValues -is [System.Collections.IDictionary])
{
    $OwnDefaults = @{}
    foreach ($DefaultKey in @($PSDefaultParameterValues.Keys))
    {
        $DefaultName = ([string]$DefaultKey) -replace '(?s)^.*:' -replace '^[\s''"\u2018-\u201E]+|[\s''"\u2018-\u201E]+$'
        if (-not (@('ErrorAction', 'ea', 'WarningAction', 'wa', 'InformationAction', 'infa', 'PipelineVariable', 'pv') -like $DefaultName))
        {
            $OwnDefaults[$DefaultKey] = $PSDefaultParameterValues[$DefaultKey]
        }
    }
    $PSDefaultParameterValues = $OwnDefaults
}

# ---------------------------------------------------------------------------
# PowerShell 7 bootstrap. This MUST run before the dot-source below: the helper
# files this script loads declare "#requires -Version 7.2", which Windows
# PowerShell 5.1 cannot load. Rather than fail with a blunt version error, this
# block (written in the 5.1 + 7 common language subset, so 5.1 reaches it
# instead of choking at parse time) re-launches the run under PowerShell 7,
# installing it first with consent if it is missing. On PS7+ it is a no-op and
# the script continues normally.
#
# KEEP THIS BLOCK FREE OF PS7-ONLY SYNTAX (no ternary ? :, no ?? / ??=, no
# && / ||, no ForEach-Object -Parallel). Adding any of those makes 5.1 fail to
# parse the whole script, and this bootstrap never runs.
# ---------------------------------------------------------------------------
# A script folder whose path holds a wildcard character ([ ] * ?, the last two
# allowed in folder names on Linux and macOS) cannot be used: the collector
# (ResourceInventory.ps1) finds its own files and its Services/*.ps1 with
# wildcard paths, so it would fail, or load the scripts of another folder the
# pattern matches. Stopped here, before PowerShell 7, the Azure CLI or the Az
# modules are offered or installed and before any file is read or written
# (Windows PowerShell 5.1 syntax, like the block below).
if ($PSScriptRoot.IndexOfAny([char[]]'[]*?') -ge 0)
{
    Write-Host ("ERROR: The script folder {0} has [ ] * or ? in its path, which this tool cannot run from. Move the folder to a path without them and run again." -f $PSScriptRoot) -ForegroundColor Red
    exit 1
}
# -ObfuscationDictionary and a masked -Service run need each other and
# -SubscriptionID (the reasons are in the messages). These checks read only the
# parameters, so they come here, before PowerShell 7 or any Az module is
# offered or installed and before any file is read or written (Windows
# PowerShell 5.1 syntax, like the block below). The dictionary file itself and
# the -Service names are checked once the functions are loaded, still before
# the Az modules are looked for.
$EarlyServiceNamed = @(@($Service) | ForEach-Object { ([string]$_).Split(',') } | Where-Object { $_.Trim().Length -gt 0 }).Count -gt 0
$EarlyDictionaryProblem = $null
if ($PSBoundParameters.ContainsKey('ObfuscationDictionary') -and -not $Obfuscate) { $EarlyDictionaryProblem = 'it needs -Obfuscate: there are no tokens to reuse without it' }
elseif ($PSBoundParameters.ContainsKey('ObfuscationDictionary') -and -not $PSBoundParameters.ContainsKey('SubscriptionID')) { $EarlyDictionaryProblem = 'it needs -SubscriptionID: each subscription''s masked run wrote its own dictionary, so a run that reuses one collects that subscription only' }
if ($null -ne $EarlyDictionaryProblem)
{
    Write-Host ("ERROR: -ObfuscationDictionary cannot be used: {0}. The run stopped before creating or writing any file (exit 1)." -f $EarlyDictionaryProblem) -ForegroundColor Red
    Write-Host '  Next: pass -Obfuscate -SubscriptionID <id> -ObfuscationDictionary <the ObfuscationDictionary_*.json in that subscription''s report folder of the earlier masked run>.' -ForegroundColor Yellow
    exit 1
}
if ($Obfuscate -and $EarlyServiceNamed -and -not $PSBoundParameters.ContainsKey('ObfuscationDictionary'))
{
    Write-Host 'ERROR: -Obfuscate with -Service needs -SubscriptionID and -ObfuscationDictionary: without the earlier masked run''s dictionary the run would give every resource new tokens, and its rows would not join the earlier report''s. The run stopped before creating or writing any file (exit 1).' -ForegroundColor Red
    Write-Host '  Next: run one command per subscription: -Obfuscate -Service <names> -SubscriptionID <id> -ObfuscationDictionary <the ObfuscationDictionary_*.json in that subscription''s report folder of the earlier masked run>.' -ForegroundColor Yellow
    exit 1
}
if ($PSVersionTable.PSVersion.Major -lt 7)
{
    # Windows PowerShell drops an empty native argument, so an empty
    # -SubscriptionID would reach PowerShell 7 with no value. Stop here, first,
    # before any offer to install PowerShell 7, with the message PowerShell 7
    # gives for it.
    if ($PSBoundParameters.ContainsKey('SubscriptionID') -and [string]::IsNullOrWhiteSpace($SubscriptionID))
    {
        Write-Host ("ERROR: -SubscriptionID '{0}' cannot be used: it is empty. The run stopped before creating or writing any file (exit 1)." -f $SubscriptionID) -ForegroundColor Red
        exit 1
    }

    Write-Host ("Detected Windows PowerShell {0}. This tool requires PowerShell 7.2 or later." -f $PSVersionTable.PSVersion) -ForegroundColor Yellow

    # The path of a found 'pwsh' when its major version is 7 or more, else nothing.
    # Require major >= 7: a lingering PowerShell 6 'pwsh' on PATH would also fail
    # the version guard above and could re-exec into itself in a loop.
    # A PowerShell that came as an MSIX package (winget, Microsoft Store) is found
    # as a link with no file version (0.0.0.0). That one is asked: 'pwsh -Version'
    # prints 'PowerShell 7.6.0' and ends
    # (https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_pwsh).
    # One that does not start, prints something else or gives no answer within
    # 15 seconds counts as not found.
    function Get-FoundPowerShell7
    {
        param($Command)
        if (-not $Command -or $Command.CommandType -ne 'Application') { return }
        $Major = 0
        if ($Command.Version) { $Major = $Command.Version.Major }
        if ($Major -eq 0)
        {
            $Asked = $null
            try
            {
                $StartInfo = New-Object System.Diagnostics.ProcessStartInfo
                $StartInfo.FileName = $Command.Source
                $StartInfo.Arguments = '-Version'
                $StartInfo.UseShellExecute = $false
                $StartInfo.CreateNoWindow = $true
                $StartInfo.RedirectStandardOutput = $true
                $Asked = [System.Diagnostics.Process]::Start($StartInfo)
                $Answer = $Asked.StandardOutput.ReadToEndAsync()
                if ($Answer.Wait(15000) -and $Answer.Result -match '^\s*PowerShell (\d{1,4})\.\d+\.\d+') { $Major = [int]$Matches[1] }
            }
            catch { $Major = 0 }
            finally
            {
                if ($Asked)
                {
                    try { if (-not $Asked.WaitForExit(1000)) { $Asked.Kill() } } catch { $null = $_ }
                    $Asked.Dispose()
                }
            }
        }
        if ($Major -ge 7) { $Command.Source }
    }

    # The path of PowerShell 7, looked for on the PATH and in its usual folders, else nothing.
    function Find-PowerShell7
    {
        $OnPath = Get-FoundPowerShell7 (Get-Command pwsh -ErrorAction SilentlyContinue)
        if ($OnPath) { return $OnPath }
        foreach ($ProgramFolder in @($env:ProgramFiles, [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')))
        {
            if (-not $ProgramFolder) { continue }
            $PwshCandidate = Join-Path $ProgramFolder 'PowerShell\7\pwsh.exe'
            if (Test-Path -LiteralPath $PwshCandidate) { return $PwshCandidate }
        }
    }

    # True when this window runs with administrator rights.
    function Test-ElevatedWindow
    {
        $Principal = New-Object System.Security.Principal.WindowsPrincipal([System.Security.Principal.WindowsIdentity]::GetCurrent())
        $Principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    $PwshPath = Find-PowerShell7

    if (-not $PwshPath)
    {
        $ManualInstallHint = '  Invoke-Expression "& { $(Invoke-RestMethod https://aka.ms/install-powershell.ps1) } -UseMSI"'
        $IsInteractive = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected

        if (-not $IsInteractive)
        {
            Write-Host "PowerShell 7 (pwsh) was not found, and this is a non-interactive session, so I will not prompt to install it." -ForegroundColor Red
            Write-Host "Install PowerShell 7 and re-run. For example:" -ForegroundColor Yellow
            Write-Host $ManualInstallHint -ForegroundColor Yellow
            exit 1
        }

        Write-Host ""
        $InstallAnswer = Read-Host "PowerShell 7 is not installed. Install it now? [y/N]"
        if ($InstallAnswer -notmatch '^(y|yes)$')
        {
            Write-Host "Not installing. Install PowerShell 7 manually and re-run:" -ForegroundColor Yellow
            Write-Host $ManualInstallHint -ForegroundColor Yellow
            exit 1
        }

        # winget first: it installs PowerShell 7 from a window without
        # administrator rights. It asks the person itself when it needs a yes to
        # any terms, so its text goes straight to the screen.
        $WingetCode = $null
        $Winget = Get-Command winget -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($Winget)
        {
            Write-Host "Installing PowerShell 7 with winget. If winget asks a question, answer it here." -ForegroundColor Cyan
            try
            {
                & $Winget.Source install --id Microsoft.PowerShell --source winget
                $WingetCode = $LASTEXITCODE
            }
            catch
            {
                Write-Host ("winget did not start: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
            }
            $PwshPath = Find-PowerShell7
        }

        # winget's codes after which no other installer starts
        # (https://github.com/microsoft/winget-cli/blob/HEAD/doc/windows/package-manager/winget/returnCodes.md).
        # A no of the person or of a company policy, or winget was stopped. The
        # last three are not on that page: cancelled inside winget, a no to
        # Windows' question for administrator rights, Ctrl+C.
        $WingetRefused = @(0x8A150005, 0x8A15003A, 0x8A150041, 0x8A150042, 0x8A150046, 0x8A15006A, 0x8A150077, 0x8A15010C, 0x8A15010F, 0x8A15C00B, 0x80004004, 0x800704C7, 0xC000013A)
        if (-not $PwshPath -and $WingetRefused -contains $WingetCode)
        {
            Write-Host "winget was cancelled, blocked by a policy or not given a yes, so nothing was installed." -ForegroundColor Yellow
            Write-Host "Install PowerShell 7 by hand, then run the same command again:" -ForegroundColor Yellow
            Write-Host $ManualInstallHint -ForegroundColor Yellow
            exit 1
        }

        # Windows must restart to finish the install or before it can start.
        $WingetRestart = @(0x8A150109, 0x8A15010A, 0x8A15010B)
        if (-not $PwshPath -and $WingetRestart -contains $WingetCode)
        {
            Write-Host "winget says that Windows must restart. Restart Windows, then run the same command again." -ForegroundColor Yellow
            exit 1
        }

        # Success (0), or a PowerShell that is installed already: no update
        # applies, not newer, version unknown, already installed, pinned, another
        # install type, another or a higher version, no upgrade supported.
        $WingetInstalled = @(0, 0x8A15002B, 0x8A15004F, 0x8A150050, 0x8A150061, 0x8A150068, 0x8A15008E, 0x8A15010D, 0x8A15010E, 0x8A150114)

        # Without winget, or when it failed, Microsoft's own install script.
        if (-not $PwshPath -and $WingetInstalled -notcontains $WingetCode)
        {
            if ($null -ne $WingetCode) { Write-Host ("winget ended with code 0x{0:X8}." -f $WingetCode) -ForegroundColor Yellow }

            # A quiet install needs a window with administrator rights. In any
            # other window the setup window opens, and Windows asks for them.
            $InstallOptions = @{ UseMSI = $true }
            if (Test-ElevatedWindow)
            {
                $InstallOptions.Quiet = $true
                Write-Host "Installing PowerShell 7 with the official Microsoft installer. No setup window opens..." -ForegroundColor Cyan
            }
            else
            {
                Write-Host "Installing PowerShell 7 with the official Microsoft installer. Its setup window opens after the download: follow its steps." -ForegroundColor Cyan
                Write-Host "Windows then asks whether the installer may make changes: answer Yes." -ForegroundColor Cyan
            }
            try
            {
                $InstallScript = Invoke-RestMethod -Uri 'https://aka.ms/install-powershell.ps1'
                $InstallBlock = [ScriptBlock]::Create($InstallScript)
                & $InstallBlock @InstallOptions
            }
            catch
            {
                Write-Host ("Automatic install failed: {0}" -f $_.Exception.Message) -ForegroundColor Red
                Write-Host "Install PowerShell 7 manually from https://aka.ms/powershell-release then re-run." -ForegroundColor Yellow
                exit 1
            }
            $PwshPath = Find-PowerShell7
        }

        if (-not $PwshPath)
        {
            Write-Host "PowerShell 7 is still not found." -ForegroundColor Yellow
            Write-Host "If the installer finished: close this window, open PowerShell 7 (pwsh) and run the same command again." -ForegroundColor Yellow
            Write-Host "If it was refused or failed: install PowerShell 7 by hand, then run the same command again:" -ForegroundColor Yellow
            Write-Host $ManualInstallHint -ForegroundColor Yellow
            exit 1
        }
    }

    # Rebuild the original invocation as CLI tokens so `pwsh -File` binds them to
    # this script's param() exactly as supplied: switches become a bare -Name,
    # valued params become -Name Value.
    $ForwardArgs = @()
    foreach ($BoundParam in $PSBoundParameters.GetEnumerator())
    {
        $BoundValue = $BoundParam.Value
        if ($BoundValue -is [System.Management.Automation.SwitchParameter])
        {
            if ($BoundValue.IsPresent)
            {
                $ForwardArgs += ('-' + $BoundParam.Key)
            }
        }
        elseif ($BoundValue -is [array])
        {
            # A list (-Service AVD,VirtualMachines): 'pwsh -File' passes one
            # text per value, so the names go as one text split by commas,
            # which the run splits again (Select-RdaServiceCollector).
            $ForwardArgs += ('-' + $BoundParam.Key)
            $ForwardArgs += ($BoundValue -join ',')
        }
        else
        {
            $ForwardArgs += ('-' + $BoundParam.Key)
            $ForwardArgs += [string]$BoundValue
        }
    }

    Write-Host ("Re-launching under PowerShell 7: {0}" -f $PwshPath) -ForegroundColor Cyan
    & $PwshPath -NoLogo -NoProfile -File $PSCommandPath @ForwardArgs
    exit $LASTEXITCODE
}

# PowerShell 7.2 or later: the Az modules this tool needs do not load on
# PowerShell 7.0 or 7.1. Checked here, before the helper files load (their
# #Requires line would stop the run with PowerShell's own message, which gives
# no upgrade command). The same check, word for word, is at the top of
# ResourceInventory.ps1. This script has no #Requires line: PowerShell applies
# one before any line runs, so neither this message nor the Windows PowerShell
# 5.1 re-launch above could run. Windows PowerShell 5.1 syntax, like the block
# above.
if ($PSVersionTable.PSVersion.Major -lt 7 -or ($PSVersionTable.PSVersion.Major -eq 7 -and $PSVersionTable.PSVersion.Minor -lt 2))
{
    Write-Host ('ERROR: This tool needs PowerShell 7.2 or later. This is PowerShell {0}. The run stopped before creating or writing any file (exit 1).' -f $PSVersionTable.PSVersion) -ForegroundColor Red
    if ($PSVersionTable.Platform -ne 'Unix')
    {
        if ($PSVersionTable.PSVersion.Major -lt 7) { Write-Host '  Install PowerShell 7 (it installs next to Windows PowerShell): winget install --id Microsoft.PowerShell --source winget' -ForegroundColor Yellow }
        else { Write-Host '  Upgrade it: winget upgrade --id Microsoft.PowerShell' -ForegroundColor Yellow }
    }
    elseif ([string]$PSVersionTable.OS -like 'Darwin*') { Write-Host '  Upgrade it: brew update && brew upgrade powershell' -ForegroundColor Yellow }
    else
    {
        Write-Host '  Upgrade it on Ubuntu or Debian: sudo apt-get update && sudo apt-get install -y powershell' -ForegroundColor Yellow
        Write-Host '  Upgrade it on Red Hat Enterprise Linux: sudo dnf upgrade -y powershell' -ForegroundColor Yellow
    }
    Write-Host '  Other ways to install it: https://learn.microsoft.com/powershell/scripting/install/installing-powershell' -ForegroundColor Yellow
    Write-Host '  Then open the new PowerShell (pwsh) and run the same command again.' -ForegroundColor Yellow
    exit 1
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

# Shared cross-cutting helpers (Write-RdaProgress). Same dot-source pattern.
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
# No masked screen until this run starts its own (Start-RdaMaskedScreen).
$script:RdaMaskedScreen = $null
# Read while this is still the top of the call stack: whether a Ctrl+C stop, or
# a given-up Azure call, may set the exit code of (or end) this pwsh process
# (see Test-RdaOwnsProcessExit).
$WrapperOwnsProcessExit = Test-RdaOwnsProcessExit -IsStartupScript (@(Get-PSCallStack).Count -eq 1) -ScriptPath $PSCommandPath -ProcessArguments ([Environment]::GetCommandLineArgs())
# Whether the end of the run may end this pwsh process at once when a given-up
# Azure call would keep it open (Exit-RdaProcess): as its startup script, or
# under a `pwsh -Command` that runs only this script (Get-RdaCommandLineKind),
# which would end the process right after it anyway.
$WrapperEndsProcess = $WrapperOwnsProcessExit -or ((Get-RdaCommandLineKind -ScriptPath $PSCommandPath -ProcessArguments ([Environment]::GetCommandLineArgs())) -eq 'ScriptOnly')
# From here on a Ctrl+C prints one line and gives exit code 130, wherever the run is
# (Start-RdaStopNotice). Each stage below sets its own line.
Start-RdaStopNotice -ScriptPath $PSCommandPath -OwnsProcess $WrapperOwnsProcessExit -Line (Get-WrapperStoppedLine -Stage Start)
# A run in a session that ran the tool before must not start with that run's
# network marked down or its VM size lists.
Reset-RdaNetworkState
# Nor with the stream marker of an earlier stream run: this is no stream process.
$Global:RdaStreamProcess = $false

# Turn off the Windows console QuickEdit mode as early as possible so a stray
# click in the window cannot suspend the run mid-output (the "stuck until I
# pressed Enter" freeze). No-ops on non-Windows / non-interactive / redirected
# sessions and never throws. See Disable-ConsoleQuickEdit for details.
Disable-ConsoleQuickEdit

$RunStartTime = Get-Date
# When the time limit of the run is over (-TimeLimitMinutes), $null without one,
# in UTC, so a change to or from summer time does not move it. The subscriptions
# that were not collected for it ({ Id; Name }): no failed run is counted for
# them, and a run that continues this one collects them.
$TimeLimitEnd = if ($PSBoundParameters.ContainsKey('TimeLimitMinutes')) { [datetime]::UtcNow.AddMinutes($TimeLimitMinutes) } else { $null }
$TimeLimitSubscriptions = @()
# This run's id. It is in each stream summary's file name and in the summary
# the stream writes, so when two runs share one inventory root, each removes,
# reads and accepts only its own stream summaries.
$RunId = [guid]::NewGuid().ToString()
$FailedSubscriptions = @()
# Set when a write of the resume state file fails (Save-CompletedSubscriptionIds, Update-ResumeStateRetryList,
# Write-StartOfRunId), and cleared by a save of the whole state that reaches the disk.
$ResumeStateSaveFailed = $false
# Set when a parallel run could write the records only its stream summaries
# hold neither to the resume state nor to a stream resume state file of their
# own (Write-StreamSummaryUnsaved): a run that continues this one can then skip
# one of them that a resume state file still lists as completed, so the advice
# at the end names only a new run with -Fresh.
$StreamRecordsUnsaved = $false
# The subscriptions collected this run without a report zip being written
# ({ Id; Name }), named when the per-subscription output check finds the gap.
$NoReportSubs = @()

# Run-wide consumption health: the record total, and a list of { Name, Id, Message }
# objects for subscriptions whose consumption could not be collected ('(auth)' when
# the whole phase was skipped). ResourceInventory.ps1 (sequential run) and the
# per-stream aggregation below (parallel run) only ever add to them, and a PowerShell
# window keeps its globals between runs, so start every run from zero. Otherwise a
# second run in the same window reports the first run's failures and records as its own.
$Global:ConsumptionRecordCount = 0
$Global:ConsumptionFailedSubs = @()
# The same failures for RunSummary.log: { Name; Id } for each subscription.
$FailedSubscriptionDetail = @()
# The subscriptions a sequential run did not collect because Azure could not be
# reached for the whole network wait ({ Id; Name; Reason }, as a stream's
# NotAttempted): the one being collected and every one after it. Not failed:
# no failed run is counted for them, and -Resume collects them.
$NotAttemptedSubscriptions = @()
# The subscriptions whose report was written while Azure could not be reached for
# the whole network wait ({ Id; Name }, a sequential run's and each stream's
# Network incomplete rows): kept, but incomplete, so the run exits 3 (5 with a
# collector failure) and names them under Stopped By Network.
$NetworkStopKept = @()
# Set when a proxy that asks for a sign-in stopped a stream (Get-NetworkStopTime).
$StreamProxySignIn = $false
$NetworkStopReason = 'not collected: Azure could not be reached, so the run stopped; to go on, run the command this run prints at its end'
# The subscriptions not collected because the sign-in ran out and could not be
# renewed without a person (Get-RdaSignInLoss), { Id; Name; Reason; SignIn }: in
# a sequential run the one whose collection met it and every one after it, and
# a stream's NotAttempted rows with that reason. Nothing is counted for them, and
# -Resume collects them once the operator signed in again. $SignInLost is set
# once a sequential run has met it. The one whose collection met it gets its
# write-ahead count back: an entry it had keeps its count, with its own error
# and that reason (Get-RdaSignInLostReason), and a new one is taken off again.
# $SignInLossKind is why (Get-RdaSignInLostKind), from this run or a stream, for
# the advice at the end; $SignInCheck bounds the token checks of the run's failed
# subscriptions (New-RdaSignInCheckState).
$SignInStopSubscriptions = @()
$SignInLost = $false
$SignInLossKind = $null
$SignInCheck = New-RdaSignInCheckState
$SignInLostReason = Get-RdaSignInLostReason
# The checked Failed rows of the stream summaries ({ Id; Name; Reason }), for
# the resume state when a stream could not write its own.
$StreamSummaryFailed = @()
# The ids of their checked success rows (ResourceCounts), for the same reason.
$StreamSummaryCompletedIds = @()
# Streams whose summary file is missing or could not be read: { StreamId;
# SubCount; Reason = 'Missing' or 'Unreadable' }. Their subscriptions are not
# confirmed (exit 2), but they are not counted or named as failed
# subscriptions: the end of the run names them as not confirmed, from the
# streams' entries in $StreamSummaries (set in the parallel branch).
$UnreadableStreamSummaries = @()
$StreamSummaries = @()

# Per-subscription metrics-phase auth health, aggregated across the whole run.
# This is the metrics counterpart to $Global:ConsumptionFailedSubs and works the
# same way: a list of { Name, Id, Message } objects, one per subscription whose
# metrics phase was skipped because Azure auth was unavailable (no valid
# context/token) even though the user did NOT pass -SkipMetrics.
#   - Sequential run: ResourceInventory.ps1 appends entries directly (it runs in
#     this wrapper's scope).
#   - Parallel run: each stream worker collects its own list and reports it in
#     its summary JSON; the aggregation loop below concatenates them, so the
#     run-level list names every affected subscription regardless of which
#     stream processed it.
# The final summary reads this list to print which subscriptions had metrics
# skipped, and to set the non-zero wrapper exit code. Empty list = no problem.
$Global:MetricsFailedSubs = @()

# The VM size lookup's sizes, holds and wait budget (Get-RdaVmSizeSkus). The
# sequential path runs in this session, so a hold left by an earlier run here
# (a -Resume after a throttled run) must not skip this run's lookups.
$Global:RdaVmSizeSkuCache = @{}

# Per-subscription collector failures (#22), aggregated across the whole run.
# Same pattern and lifecycle as $Global:MetricsFailedSubs above: a list of
# { Id, Module, Message } objects, one per (subscription, collector) pair
# where a Services/*/*.ps1 collector threw and was caught by
# ResourceInventory.ps1's circuit breaker.
#   - Sequential run: ResourceInventory.ps1 appends entries directly (it runs
#     in this wrapper's scope).
#   - Parallel run: each stream worker collects its own list and reports it
#     in its summary JSON; the aggregation loop below concatenates them.
$Global:CollectorFailures = @()

# The consumption counterparts: ResourceInventory.ps1 only sets them when they
# are $null and then adds to them, and the stream aggregation below adds to
# them too. Reset here, so a run in the same PowerShell session as an earlier
# one does not report that run's consumption failure (exit 3) or add its
# record count to this run's.
$Global:ConsumptionFailedSubs = @()
$Global:ConsumptionRecordCount = 0

# The tenant's subscription list ResourceInventory.ps1 -RunAllSubs keeps for
# the rest of this process (see LoginSession). Cleared here so a second run in
# the same PowerShell session lists the subscriptions again.
Remove-Variable -Name RdaTenantSubscriptionCache -Scope Global -ErrorAction SilentlyContinue

# Read by Exit-Wrapper at every exit, so they are set before the first one (the
# checks below and -PreflightOnly exit before the transcript is started), and a
# run under Set-StrictMode never reads one unset. Whether the wrapper transcript
# was started (below).
$WrapperTranscriptStarted = $false
# The startup fold of per-stream state fills these (see there); until then they
# are empty, so an exit before it has nothing to clean up.
$FoldedStreamFiles = @()
$FoldedRecordIds = @()
# Set once the run id is known; from then on Exit-Wrapper names another run's
# per-stream state files left on disk (Write-OtherRunStreamStateLine).
$OtherRunLineReady = $false

# The inventory folder (resume state, consolidated output, transcript). Only
# the path here, so the check below and -PreflightOnly read the same folder as a
# run; the folder is created below, after -PreflightOnly has stopped.
$InventoryRoot = if ($PSVersionTable.Platform -eq 'Unix') { "$HOME/InventoryReports" } else { "C:\InventoryReports" }

# A -Obfuscate run prints tokens, in the commands it names too, so -TenantID and
# -SubscriptionID take the token of an earlier masked run of this machine as well
# as the real value (Resolve-RdaTypedToken). A text of the form of a token that
# no names file holds is never an Azure id, so the run stops: before it creates or
# writes any file, and never as a run of every subscription.
$TypedTenant = Resolve-RdaTypedToken -Value $TenantID -InventoryRoot $InventoryRoot -Kind 'Tenant', 'Host', 'Other id'
$TypedSubscription = Resolve-RdaTypedToken -Value $SubscriptionID -InventoryRoot $InventoryRoot
foreach ($Typed in @(@{ Name = 'TenantID'; Answer = $TypedTenant }, @{ Name = 'SubscriptionID'; Answer = $TypedSubscription }))
{
    if ($null -ne $Typed.Answer.Problem)
    {
        Write-Host ("ERROR: -{0} '{1}' cannot be used: {2}. The run stopped before creating or writing any file (exit 1)." -f $Typed.Name, $Typed.Answer.Value, $Typed.Answer.Problem) -ForegroundColor Red
        Write-Host '  Next: use the machine of that masked run, or pass the real id.' -ForegroundColor Yellow
        Exit-Wrapper -Code 1
    }
    if ($Typed.Answer.Known) { $PSBoundParameters[$Typed.Name] = $Typed.Answer.Value }
}
$TenantID = $TypedTenant.Value
if ($TypedSubscription.Known) { $SubscriptionID = $TypedSubscription.Value }

# -SubscriptionID must be a subscription id (a GUID). Checked here, before the
# run creates or writes any file, so a mistyped id never starts a run. Given
# but empty is a mistake too, never a run of the whole tenant.
$OneSubscription = $PSBoundParameters.ContainsKey('SubscriptionID')
if ($OneSubscription)
{
    $SubscriptionIdProblem = Get-SubscriptionIdProblem -Value $SubscriptionID
    if ($null -ne $SubscriptionIdProblem)
    {
        Write-Host ("ERROR: -SubscriptionID '{0}' cannot be used: {1}. The run stopped before creating or writing any file (exit 1)." -f $SubscriptionID, $SubscriptionIdProblem) -ForegroundColor Red
        Write-Host "  Next: pass the subscription's id, as 'Get-AzSubscription -TenantId <tenant>' lists it, or leave -SubscriptionID out to collect every subscription." -ForegroundColor Yellow
        Exit-Wrapper -Code 1
    }
    $SubscriptionID = $SubscriptionID.Trim().ToLowerInvariant()
}

# -Service must name collectors (Select-RdaServiceCollector: the file names of
# Services/*/*.ps1, in any letter case; AVD also picks AVDUsers). Checked
# here, before the run creates or writes any file or signs in, so a mistyped
# name never starts a run over every subscription. From here $Service holds
# the names asked for, each once, and is empty without -Service.
if ($PSBoundParameters.ContainsKey('Service'))
{
    $CollectorNames = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Services') -Filter '*.ps1' -File -Recurse | ForEach-Object { $_.BaseName } | Sort-Object -Unique)
    $ServicePick = Select-RdaServiceCollector -Names $CollectorNames -Service $Service
    if ($ServicePick.Requested.Count -eq 0 -or $ServicePick.Unmatched.Count -gt 0)
    {
        $Why = if ($ServicePick.Requested.Count -eq 0) { 'it names no collector' } else { 'these names are no collector: {0}' -f ($ServicePick.Unmatched -join ', ') }
        Write-Host ("ERROR: -Service cannot be used: {0}. The run stopped before creating or writing any file (exit 1)." -f $Why) -ForegroundColor Red
        Write-Host ("  Next: pass collector names, split by commas. Valid names: {0}." -f ($CollectorNames -join ', ')) -ForegroundColor Yellow
        Exit-Wrapper -Code 1
    }
    $Service = [string[]]$ServicePick.Requested
    Write-Host ("-Service: every subscription the run collects gets only these collectors: {0}." -f ($ServicePick.Selected -join ', ')) -ForegroundColor Cyan
}
else
{
    $Service = [string[]]@()
}

# A masked -Service run adds rows to an earlier masked report, so its tokens
# must be that report's: it reuses the ObfuscationDictionary_*.json of the
# subscription's earlier run (-ObfuscationDictionary). Each subscription's run
# wrote its own dictionary, so such a run takes one subscription
# (-SubscriptionID); those needs are checked at the top of this script. Here
# the file itself, before any file is written, an Az module is offered or the
# run signs in.
if ($PSBoundParameters.ContainsKey('ObfuscationDictionary'))
{
    $DictionaryProblem = Get-ObfuscationDictionaryProblem -Path $ObfuscationDictionary -SubscriptionID $SubscriptionID
    if ($null -ne $DictionaryProblem)
    {
        Write-Host ("ERROR: -ObfuscationDictionary cannot be used: {0}. The run stopped before creating or writing any file (exit 1)." -f $DictionaryProblem) -ForegroundColor Red
        Write-Host '  Next: pass -Obfuscate -SubscriptionID <id> -ObfuscationDictionary <the ObfuscationDictionary_*.json in that subscription''s report folder of the earlier masked run>.' -ForegroundColor Yellow
        Exit-Wrapper -Code 1
    }
    # The full path: the stream worker and the inner script read it from their own folder.
    $ObfuscationDictionary = (Resolve-Path -LiteralPath $ObfuscationDictionary).ProviderPath
}
else
{
    $ObfuscationDictionary = ''
}

# The tenant key names this tenant's run lock and the resume state files of a
# run of the whole tenant (Get-TenantFileKey; a -SubscriptionID or -Service
# run's resume state files are named the same way from its own key,
# Get-ResumeStateScope). Without a key of 12 hex characters every tenant would
# share the same names, so the run stops here, before it creates or writes any
# file (the inventory folder, the transcript, the lock or a state file). The key
# is the SHA-256 of the text, so one that comes out right for -TenantID as given
# comes out right for the tenant id a domain name resolves to below.
$TenantKeyProblem = $null
try
{
    $TenantKeyCheck = [string](Get-TenantFileKey -Tenant $TenantID)
    if ([string]::IsNullOrEmpty($TenantKeyCheck)) { $TenantKeyProblem = 'it came out empty' }
    elseif ($TenantKeyCheck -cnotmatch '^[0-9a-f]{12}$') { $TenantKeyProblem = 'it is not 12 hex characters' }
}
catch
{
    $TenantKeyProblem = $_.Exception.Message
}
if ($null -ne $TenantKeyProblem)
{
    Write-Host ("ERROR: Could not work out the tenant key that names this tenant's files in the inventory folder on PowerShell {0}: {1}. The run stopped before creating or writing any file." -f $PSVersionTable.PSVersion, $TenantKeyProblem) -ForegroundColor Red
    Exit-Wrapper -Code 1
}

# ---------------------------------------------------------------------------
# Az PowerShell module bootstrap. The wrapper (Connect-AzAccount, Get-AzSubscription)
# and the inner script (Get-AzMetric, consumption) all require the Az module.
# It comes after the checks of -SubscriptionID, -Service and
# -ObfuscationDictionary above, so a command they stop is never offered an
# install, and nothing is installed or written for it.
# Detect it, and if missing offer to install it when interactive, or fail loud
# when non-interactive - the same pre-flight treatment as PowerShell 7.
#
# Why the verify step (below) matters: an earlier version installed Az from
# INSIDE the inventory run, mid-collection. That produced a half-installed module
# whose manifests were present (so a naive Get-Module -ListAvailable looked fine)
# but whose bundled MSAL/Azure.Core assemblies were missing - so the run limped on
# for ~an hour and silently produced zero consumption records. The safe pattern,
# used here, is: install BEFORE any Az call, then VERIFY by actually importing
# Az.Accounts (which loads those assemblies) and fail loud if it cannot load.
#
# 5.1 + 7 common syntax subset (only executes under 7, but must parse under 5.1).
# ---------------------------------------------------------------------------
# This tool only calls cmdlets from four Az submodules (Accounts / Compute /
# Monitor / Billing - the same set the ResourceInventory.ps1 preflight validates),
# so install and check ONLY those, NOT the full `Az` rollup. Installing `Az` pulls
# in ~80 submodules (hundreds of DLLs) and takes several minutes plus a 20-40s
# import on every run; the slim set installs in a fraction of the time and cannot
# cause "command not found" because nothing outside these four is ever called.
# Check per-submodule (a slim install has no `Az` meta-module, so the old
# Get-Module -Name Az check would have false-negatived a perfectly good install).
#
# Az.Accounts must also be the supported version or newer (the number lives in
# Functions/AzModules.Functions.ps1): an older Az.Accounts on disk counts as
# missing here and is installed at the supported version or newer; an older
# Az.Accounts already loaded in this session stops the run with advice to open
# a new session, since it cannot be replaced in a running one.
$AzModulesFunctionsFile = Join-Path $PSScriptRoot 'Functions/AzModules.Functions.ps1'
if (-not (Test-Path -LiteralPath $AzModulesFunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $AzModulesFunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $AzModulesFunctionsFile

$RequiredAzSubModules = @('Az.Accounts', 'Az.Compute', 'Az.Monitor', 'Az.Billing')
# -SubModule: the wrapper loads only Az.Accounts, but each subscription's run
# loads the others. A submodule whose manifest pins an older Az.Accounts would
# stop every one of those runs, so it stops the run here, once, before any
# subscription (SubModulePinned), and an older Az.Accounts loaded with one
# names it (LoadedTooOld).
$AzAccountsCheck = Test-RdaAzAccountsVersion -SubModule $RequiredAzSubModules
if ($AzAccountsCheck.Status -in @('LoadedTooOld', 'SubModulePinned'))
{
    foreach ($AzAccountsLine in $AzAccountsCheck.Messages)
    {
        Write-Host $AzAccountsLine -ForegroundColor Red
    }
    exit 1
}
$MissingAzSubModules = @($RequiredAzSubModules | Where-Object {
        if ($_ -eq 'Az.Accounts') { $AzAccountsCheck.Status -ne 'Ok' }
        else { $null -eq (Get-Module -Name $_ -ListAvailable -ErrorAction SilentlyContinue | Select-Object -First 1) }
    })
if ($MissingAzSubModules.Count -gt 0)
{
    $AzModuleManualHint = ('  Install-Module -Name {0} -Repository PSGallery -Force -AllowClobber -SkipPublisherCheck -Scope CurrentUser' -f ($RequiredAzSubModules -join ','))
    $AzModuleInteractive = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected

    if ($AzAccountsCheck.Status -ne 'Ok')
    {
        foreach ($AzAccountsLine in $AzAccountsCheck.Messages)
        {
            Write-Host $AzAccountsLine -ForegroundColor Yellow
        }
    }

    if (-not $AzModuleInteractive)
    {
        Write-Host ("Required Az submodule(s) not found or too old ({0}), and this is a non-interactive session, so I will not prompt to install them." -f ($MissingAzSubModules -join ', ')) -ForegroundColor Red
        Write-Host "Install them and re-run:" -ForegroundColor Yellow
        Write-Host $AzModuleManualHint -ForegroundColor Yellow
        exit 1
    }

    Write-Host ""
    $AzModuleAnswer = Read-Host ("These Az submodules are required but not installed or too old: {0}. Install them now (into your user scope)? [y/N]" -f ($MissingAzSubModules -join ', '))
    if ($AzModuleAnswer -notmatch '^(y|yes)$')
    {
        Write-Host "Not installing. Install them and re-run:" -ForegroundColor Yellow
        Write-Host $AzModuleManualHint -ForegroundColor Yellow
        exit 1
    }

    Write-Host ("Installing the required Az submodules into your user scope: {0} ..." -f ($MissingAzSubModules -join ', ')) -ForegroundColor Cyan
    try
    {
        # First-time PowerShellGet use on a fresh box would otherwise interrupt
        # with a "NuGet provider is required, install it now?" prompt. Bootstrap
        # the provider non-interactively so the install cannot hang on it.
        # (-Force on Install-Module below suppresses the untrusted-PSGallery prompt.)
        $null = Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser -ErrorAction SilentlyContinue
        # Install only the missing required submodules, not the full Az rollup;
        # Az.Accounts at the supported version or newer.
        Install-RdaAzSubModule -Name $MissingAzSubModules
    }
    catch
    {
        Write-Host ("Az submodule install failed: {0}" -f (Hide-RdaProxySignIn -Text $_.Exception.Message)) -ForegroundColor Red
        Write-Host "Install them manually then re-run:" -ForegroundColor Yellow
        Write-Host $AzModuleManualHint -ForegroundColor Yellow
        Write-Host ('  ' + (Get-RdaAzAccountsInstallCommand)) -ForegroundColor Yellow
        exit 1
    }

    # Check once more after the install: no second install, no loop. If the
    # install did not give a supported Az.Accounts, or a submodule it put
    # first pins an older one, stop with the command.
    $AzAccountsCheck = Test-RdaAzAccountsVersion -SubModule $RequiredAzSubModules
    if ($AzAccountsCheck.Status -ne 'Ok')
    {
        foreach ($AzAccountsLine in $AzAccountsCheck.Messages)
        {
            Write-Host $AzAccountsLine -ForegroundColor Red
        }
        exit 1
    }
}

# Verify the module actually LOADS, not just that its manifest is on disk. This
# catches the half-installed state (manifest present, bundled MSAL/Azure.Core
# assemblies missing) here - with a clear repair message - rather than an hour
# into the run as a silent empty-consumption result. Runs whether we just
# installed Az or found it preinstalled.
try
{
    # -MinimumVersion: a plain import takes the first copy in PSModulePath
    # order, which can be older than the one the check above saw.
    Import-Module Az.Accounts -MinimumVersion (Get-RdaAzAccountsMinimumVersion) -ErrorAction Stop
}
catch
{
    Write-Host ("The Az PowerShell module is present but failed to load: {0}" -f $_.Exception.Message) -ForegroundColor Red
    Write-Host "This usually indicates a broken/partial install (manifest present but bundled assemblies missing or unloadable)." -ForegroundColor Yellow
    Write-Host "Repair it, then re-run:" -ForegroundColor Yellow
    Write-Host "  Get-Module Az* -ListAvailable | Uninstall-Module -Force" -ForegroundColor Yellow
    Write-Host "  Install-Module -Name Az.Accounts,Az.Compute,Az.Monitor,Az.Billing -Repository PSGallery -Force -AllowClobber -SkipPublisherCheck -Scope CurrentUser" -ForegroundColor Yellow
    exit 1
}

# Check the copy that actually loaded. With PowerShell's own Import-Module
# this cannot fail: the check above stopped on an older loaded copy, and
# -MinimumVersion loads 5.5.4 or newer or throws into the catch. It guards a
# session where Import-Module is a function that drops -MinimumVersion (one
# a profile defines, for example), which Tests/AzAccountsVersion.Tests.ps1
# covers. The printed advice is the way out; nothing retries. -SubModule, as
# above: a submodule that pins an older Az.Accounts stops the run here, once,
# not in every subscription's run.
$AzAccountsCheck = Test-RdaAzAccountsVersion -SubModule $RequiredAzSubModules
if ($AzAccountsCheck.Status -ne 'Ok')
{
    foreach ($AzAccountsLine in $AzAccountsCheck.Messages)
    {
        Write-Host $AzAccountsLine -ForegroundColor Red
    }
    exit 1
}

# -PreflightOnly: the checks a run makes before it collects, and nothing else.
# PowerShell 7, the Az modules, the Az.Accounts version and its load have
# passed above (each failure there exits 1 with its own message). Here: the
# tenant, the run lock and how the run would start from its resume state and
# per-stream state files (read only), the sign-in, the subscription list (and
# -SubscriptionID), and read access for what the run would collect. It runs
# before the inventory folder is created, before the transcript, the run lock
# and any write of the resume state, so it creates, writes, moves or removes
# nothing in the inventory folder. It does not run the consumption data check
# (which reads usage values) or the free-space and write probes of the
# inventory folder (the write probe writes a file there). Every failure exits
# 1, naming the check; a pass exits 0.
if ($PreflightOnly)
{
    # The private copy of the resume state (below) is removed however the
    # preflight ends: an exit, an error that ends the script, or Ctrl+C.
    $PfCopy = $null
    try
    {
        Write-Host 'Preflight only: running the checks of a run, then stopping. Nothing is collected or written to the inventory folder.' -ForegroundColor Cyan
        # Tokens would lead back to no name: the file that holds the names is not written here.
        if ($Obfuscate) { Write-Host '  This check writes no file, so its lines show real names and ids, with -Obfuscate too. Do not share them.' -ForegroundColor Yellow }
        Write-Host ('  PowerShell {0}: ok.' -f $PSVersionTable.PSVersion) -ForegroundColor Green
        Write-Host ('  Az modules ({0}), Az.Accounts {1} loaded: ok.' -f ($RequiredAzSubModules -join ', '), (@(Get-Module -Name Az.Accounts | Sort-Object Version -Descending)[0].Version)) -ForegroundColor Green
        $PfDone = { param([int]$Code) Exit-Wrapper -Code $Code }
        $PreflightFailed = { param([string]$Check) Write-Host ('Preflight failed: {0}. Nothing was collected or written to the inventory folder (exit 1).' -f $Check) -ForegroundColor Red; & $PfDone 1 }
        try { $TenantID = Resolve-TenantId -Value $TenantID }
        catch
        {
            Write-Host ("ERROR: {0}" -f (Hide-RdaProxySignIn -Text $_.Exception.Message)) -ForegroundColor Red
            if (Test-RdaNetworkDown)
            {
                Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red
                & $PreflightFailed 'Azure could not be reached for the tenant lookup'
            }
            & $PreflightFailed 'the tenant'
        }
        # What a run checks before it signs in, read only: another run's lock on
        # this tenant in the inventory folder, and how the run would start from its
        # resume state (Resolve-RunStart: switches that cannot go together, settings
        # that differ from the unfinished run's). Nothing is created, moved or
        # written; with no inventory folder there is no lock or state to read.
        $PfRoot = $InventoryRoot
        foreach ($PfLockPath in @((Get-RunLockLegacyPath -InventoryRoot $PfRoot -Tenant $TenantID), (Get-RunLockPath -InventoryRoot $PfRoot -Tenant $TenantID)))
        {
            if (-not (Test-Path -LiteralPath $PfLockPath -PathType Leaf)) { continue }
            $PfLock = Read-RunLock -Path $PfLockPath
            if (-not $PfLock.Exists) { continue }
            Write-RunLockHeldMessage -Request ([pscustomobject]@{ Acquired = $false; Path = $PfLockPath; Held = $PfLock; Holder = (Get-RunLockHolder -Lock $PfLock); Problem = $null }) -Tenant $TenantID
            & $PreflightFailed 'the run lock'
        }
        $PfStateKey = Get-ResumeStateScope -Tenant $TenantID -SubscriptionID $(if ($OneSubscription) { $SubscriptionID } else { '' }) -Service $Service
        # A run of the whole tenant first renames the state files an earlier
        # version named with the tenant id (Move-LegacyResumeStateFiles), then
        # reads the state. To read exactly what it would, the preflight copies the
        # resume state files into a private folder outside the inventory folder,
        # renames them there the same way, and reads that copy; the inventory folder
        # itself is only read. The copy is removed at every end of the preflight.
        $PfStateRoot = $PfRoot
        if (-not $OneSubscription -and $Service.Count -eq 0 -and (Test-Path -LiteralPath $PfRoot -PathType Container))
        {
            $PfLegacyPattern = '^\.resume-state-{0}(-stream-\d+)?\.json$' -f [regex]::Escape($TenantID.Trim())
            $PfStateFiles = @(Get-ChildItem -LiteralPath $PfRoot -Filter '.resume-state-*' -File -Force -ErrorAction SilentlyContinue)
            if (@($PfStateFiles | Where-Object { $_.Name -match $PfLegacyPattern }).Count -gt 0)
            {
                $PfCopy = Join-Path ([System.IO.Path]::GetTempPath()) ('rda-preflight-' + [guid]::NewGuid().ToString('N'))
                $null = New-Item -ItemType Directory -Path $PfCopy -Force
                # Readable by this user only: the copy names subscriptions and reports.
                # (On Windows the temp folder is the user's own.)
                if (-not $IsWindows)
                {
                    try { [System.IO.File]::SetUnixFileMode($PfCopy, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
                    catch { & chmod 700 $PfCopy }
                }
                foreach ($PfFile in $PfStateFiles) { Copy-Item -LiteralPath $PfFile.FullName -Destination (Join-Path $PfCopy $PfFile.Name) -Force }
                Write-Host '  A run would first rename the resume state files an earlier version named with the tenant id; this check reads a copy renamed the same way:' -ForegroundColor Yellow
                $null = Move-LegacyResumeStateFiles -InventoryRoot $PfCopy -Tenant $TenantID
                $PfStateRoot = $PfCopy
            }
        }
        $PfStateFile = Get-ResumeStatePath -InventoryRoot $PfStateRoot -Tenant $PfStateKey
        $PfView = Get-RunStartView -InventoryRoot $PfStateRoot -ResumeStateFile $PfStateFile -Key $PfStateKey -Resume ([bool]$Resume) -ResumeFailedOnly ([bool]$ResumeFailedOnly) -Fresh ([bool]$Fresh) -Settings (Get-RunDataSettings -Obfuscate ([bool]$Obfuscate) -SkipMetrics ([bool]$SkipMetrics) -SkipConsumption ([bool]$SkipConsumption) -IncludeDisabled ([bool]$IncludeDisabled) -IncludeNetworkResources ([bool]$IncludeNetworkResources)) -MaxAgeDays $ResumeMaxAgeDays -OneSubscription:$OneSubscription
        $PfStart = $PfView.RunStart
        # Resolve-RunStart words its lines for a run; here they say what a run would do.
        foreach ($Line in @($PfStart.Lines)) { Write-Host ('  A run would say: ' + ($Line.Text -replace 'This run stops here \(exit 1\), before it signs in, collects anything or writes the resume state', 'A run stops here (exit 1)')) -ForegroundColor $Line.Colour }
        if ($PfStart.Mode -eq 'Stop') { & $PreflightFailed 'how the run would start' }
        Write-Host '  Run lock and run start: ok.' -ForegroundColor Green
        try { Connect-RdaWrapperSession -TenantID $TenantID -DeviceLogin:$DeviceLogin }
        catch
        {
            if (Test-RdaNetworkDown)
            {
                Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red
                & $PreflightFailed 'Azure could not be reached for the sign-in'
            }
            Write-Host (Get-RdaWrapperSignInErrorLine -Message (Hide-RdaProxySignIn -Text $_.Exception.Message)) -ForegroundColor Red
            Write-RdaTypedTokenLine -Parameter '-TenantID' -Typed $TypedTenant -Obfuscate ([bool]$Obfuscate) -InventoryRoot $InventoryRoot
            & $PreflightFailed 'the sign-in'
        }
        Write-Host ('  Sign-in to tenant {0}: ok.' -f $TenantID) -ForegroundColor Green
        # Bounded, with the network wait (Invoke-RdaBoundedAzCall); its warnings and
        # errors are read as -WarningVariable and -ErrorVariable read them.
        $PfWarnings = [System.Collections.Generic.List[object]]::new()
        $PfErrors = [System.Collections.Generic.List[object]]::new()
        $PfListFailed = $false
        $PfAll = try { @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Parameters @{ TenantId = $TenantID } -Warnings $PfWarnings -Errors $PfErrors -Activity 'the subscription list' -HostUri (Get-RdaSignInUri) | Where-Object { $null -ne $_ }) }
        catch { $PfListFailed = $true; $PfErrors.Add($_); @() }
        if (Test-RdaNetworkDown)
        {
            Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red
            & $PreflightFailed 'Azure could not be reached for the subscription list'
        }
        $PfProblems = @(@($PfWarnings) + @($PfErrors) | Where-Object { $_ } | ForEach-Object { Hide-RdaProxySignIn -Text ([string]$_) })
        if ($PfAll.Count -eq 0)
        {
            Write-Host ("ERROR: Get-AzSubscription {1} for tenant {0}." -f $TenantID, $(if ($PfListFailed) { 'failed' } else { 'returned no subscriptions' })) -ForegroundColor Red
            foreach ($Problem in $PfProblems) { Write-Host ("  - {0}" -f $Problem) -ForegroundColor Red }
            Write-RdaTypedTokenLine -Parameter '-TenantID' -Typed $TypedTenant -Obfuscate ([bool]$Obfuscate) -InventoryRoot $InventoryRoot
            & $PreflightFailed 'the subscription list'
        }
        if ($OneSubscription)
        {
            $PfPick = Select-OneSubscription -Subscriptions $PfAll -SubscriptionID $SubscriptionID -IncludeDisabled ([bool]$IncludeDisabled) -Tenant $TenantID -ListingProblems $PfProblems
            if ($PfPick.Stop)
            {
                # The pick's lines speak of a run; here only the check stops.
                foreach ($Line in @($PfPick.Lines)) { Write-Host ($Line.Text -replace ', so this run stopped before collecting anything \(exit 1\)', '') -ForegroundColor $Line.Colour }
                Write-RdaTypedTokenLine -Parameter '-SubscriptionID' -Typed $TypedSubscription -Obfuscate ([bool]$Obfuscate) -InventoryRoot $InventoryRoot
                & $PreflightFailed 'the subscription'
            }
            $PfScope = @($PfPick.Subscription)
            Write-Host ('  Subscription {0} ({1}) is listed and {2}: ok.' -f $PfScope[0].Name, $PfScope[0].Id, $PfScope[0].State) -ForegroundColor Green
        }
        else
        {
            $PfScope = if ($IncludeDisabled) { $PfAll } else { @($PfAll | Where-Object { $_.State -eq 'Enabled' }) }
            if ($PfScope.Count -eq 0)
            {
                Write-Host ("ERROR: None of the {0} subscription(s) the tenant lists is Enabled. To check them anyway, run the same command with -IncludeDisabled." -f $PfAll.Count) -ForegroundColor Red
                & $PreflightFailed 'the subscription list'
            }
            Write-Host ('  Subscriptions listed: {0}, of which {1} in scope: ok.' -f $PfAll.Count, $PfScope.Count) -ForegroundColor Green
        }
        # The run checks access only for the subscriptions it would collect: a run
        # that continues the unfinished run leaves out those it completed,
        # -ResumeFailedOnly takes only the retry list, and both leave out those
        # past the retry limit unless -RetryLimitReached. The same lists are read here, the per-stream state
        # files of an interrupted parallel run folded in, without changing them.
        $PfContinues = $PfStart.Mode -eq 'Continue'
        $PfResume = $PfContinues -and ($Resume -or -not $ResumeFailedOnly)
        if ($PfContinues -or $ResumeFailedOnly)
        {
            # The lists after the per-stream state files of an interrupted parallel
            # run are folded in, as the run folds them (Get-PreflightRunLists).
            $PfLists = Get-PreflightRunLists -InventoryRoot $PfStateRoot -ResumeStateFile $PfStateFile -Key $PfStateKey -View $PfView -Resume ([bool]$Resume) -ResumeFailedOnly ([bool]$ResumeFailedOnly)
            $PfCompleted = @($PfLists.Completed)
            $PfFailed = @($PfLists.Failed)
            foreach ($PfName in @($PfLists.Skipped)) { Write-Host ('  A run would move the per-stream state file {0} aside (it cannot be read) and leave out what it lists.' -f $PfName) -ForegroundColor Yellow }
            foreach ($PfName in @($PfLists.OtherRun)) { Write-Host ('  A run would move the per-stream state file {0} aside (another run wrote it) and use nothing of it.' -f $PfName) -ForegroundColor Yellow }
            foreach ($PfName in @($PfLists.WrongShape)) { Write-Host ('  A run would move the resume state file {0} aside (it is not the right shape) and leave out what it lists.' -f $PfName) -ForegroundColor Yellow }
            if ($ResumeFailedOnly -and @($PfLists.WrongShape).Count -gt 0)
            {
                # As the run: its retry list is not complete, so it stops before retrying anything.
                Write-Host '  A -ResumeFailedOnly run would stop there (exit 1): its retry list is not complete. Run the same command without -ResumeFailedOnly, with -Resume.' -ForegroundColor Red
                & $PreflightFailed 'how the run would start'
            }
            $PfBefore = $PfScope.Count
            if ($ResumeFailedOnly)
            {
                $PfFailedIds = @($PfFailed | ForEach-Object { [string]$_.Id })
                $PfScope = @($PfScope | Where-Object { $PfFailedIds -contains [string]$_.Id })
            }
            if (($PfResume -or $ResumeFailedOnly) -and -not $RetryLimitReached)
            {
                $PfLimitedIds = @(Get-RetryLimitedAttempts -FailedAttempts $PfFailed | ForEach-Object { [string]$_.Id })
                $PfScope = @($PfScope | Where-Object { $PfLimitedIds -notcontains [string]$_.Id })
            }
            if ($PfResume) { $PfScope = @($PfScope | Where-Object { $PfCompleted -notcontains [string]$_.Id }) }
            # With -RetryLimitReached none is left out for the retry limit.
            $PfWhyFewer = if ($RetryLimitReached) { 'the unfinished run completed the others, or -ResumeFailedOnly leaves them out' } else { 'the unfinished run completed the others, they are past the retry limit, or -ResumeFailedOnly leaves them out' }
            if ($PfScope.Count -ne $PfBefore) { Write-Host ('  The run would collect {0} of these {1} subscription(s) ({2}); only those are checked.' -f $PfScope.Count, $PfBefore, $PfWhyFewer) -ForegroundColor Cyan }
        }
        if ($PfScope.Count -eq 0 -and $ResumeFailedOnly)
        {
            # The run would retry nothing and end with exit 2. Fail-safe rule: the
            # preflight names the cause only and leaves the next step to that run,
            # which works it out from the whole state (entries it drops as gone or
            # not enabled, a listing with warnings, an unfinished run past
            # -ResumeMaxAgeDays, a consolidated zip owed) and prints it; the
            # preflight reads too little to name it right in every case. Only
            # the cause this switch removes is named with the switch.
            $PfWhy = if (@($PfFailed | Where-Object { $null -ne $_ }).Count -eq 0) { 'its retry list is empty' }
            elseif ($RetryLimitReached) { 'none of the subscriptions on its retry list is in this run''s subscription set' }
            else { 'none of the subscriptions on its retry list is in this run''s subscription set, or each is past the retry limit (-RetryLimitReached collects those past the limit)' }
            Write-Host ('  A -ResumeFailedOnly run would retry nothing, so it would end with exit 2: {0}. It collects nothing and names the run to go on with; run it without -PreflightOnly to see that.' -f $PfWhy) -ForegroundColor Red
            & $PreflightFailed 'the retry list'
        }
        if ($PfScope.Count -eq 0)
        {
            Write-Host '  Nothing is left for the run to collect, so no access check is needed.' -ForegroundColor Green
            Write-Host 'Every check passed.' -ForegroundColor Green
            & $PfDone 0
        }
        if ($ResumeFailedOnly) { Write-Host '  A -ResumeFailedOnly run also checks each subscription an earlier run skipped as not readable; this check leaves them out.' -ForegroundColor Cyan }
        Write-Host ("Verifying subscription access up front for {0} subscription(s)..." -f $PfScope.Count) -ForegroundColor Cyan
        $PfProbed = @(Test-SubscriptionRoleAccessAll -Subscriptions $PfScope -IncludeUsage:(-not $SkipConsumption))
        if (Test-RdaNetworkDown)
        {
            Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red
            & $PreflightFailed 'Azure could not be reached'
        }
        $PfDecision = Resolve-AccessPreflight -Probed $PfProbed
        if (@($PfDecision.Inaccessible).Count -gt 0)
        {
            Write-PreflightOnlyAccessFailure -Decision $PfDecision
            & $PreflightFailed 'read access'
        }
        Write-AccessPreflightReport -Decision $PfDecision -ScopeCount $PfScope.Count
        # The run's line on its Azure Monitor requests, for the subscriptions it would collect.
        if (-not $SkipMetrics)
        {
            Write-RdaMetricsEstimate -SubscriptionIds @($PfScope | ForEach-Object { [string]$_.Id }) -MetricsScript (Join-Path $PSScriptRoot 'Extension/Metrics.ps1') -UseBatchMetrics ([bool]$UseBatchMetrics) -CheckOnly $true
        }
        Write-Host 'Every check passed.' -ForegroundColor Green
        # After an Azure call that was given up the exit ends the process directly, and the finally below does not run.
        if ($null -ne $PfCopy -and (Test-Path -LiteralPath $PfCopy)) { Remove-Item -LiteralPath $PfCopy -Recurse -Force -ErrorAction SilentlyContinue }
        & $PfDone 0
    }
    finally
    {
        if ($null -ne $PfCopy -and (Test-Path -LiteralPath $PfCopy)) { Remove-Item -LiteralPath $PfCopy -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# From here a -Obfuscate run prints and logs tokens in place of real names and
# ids. Without that filter the run would print the real ones, so it does not start.
if ($Obfuscate)
{
    try { Start-RdaMaskedScreen -ToolFolder $PSScriptRoot -KeepPath $InventoryRoot }
    catch
    {
        $script:RdaMaskedScreen = $null
        Write-Host ("ERROR: -Obfuscate cannot be used: the part that masks the screen and the logs did not load on PowerShell {0}: {1}. The run stopped before creating or writing any file (exit 1)." -f $PSVersionTable.PSVersion, $_.Exception.Message) -ForegroundColor Red
        Exit-Wrapper -Code 1
    }
    # A Ctrl+C from here on is in the transcript of the masked run too.
    Set-RdaStopNotice -Line (Get-WrapperStoppedLine -Stage Start)
    # The token the person typed is this run's token too, from the first line that names it.
    if ($TypedSubscription.IsToken -and $TypedSubscription.Name) { Add-RdaMaskedSubscription -Subscriptions ([pscustomobject]@{ Id = $TypedSubscription.Value; Name = $TypedSubscription.Name }) -Typed $TypedSubscription }
}

# Inventory root (used for resume state, consolidated output, and the wrapper
# transcript). Computed up front so the transcript can be started before
# anything else writes to the host.
$InventoryRoot = if ($PSVersionTable.Platform -eq 'Unix') { "$HOME/InventoryReports" } else { "C:\InventoryReports" }
# A folder whose path holds [ ] * or ? (the last two allowed in folder names
# on Linux and macOS) cannot be used: PowerShell reads them as a wildcard,
# and the zip step (Compress-Archive) fails on such a path. Stopped
# here, before anything is written.
if ($InventoryRoot.IndexOfAny([char[]]'[]*?') -ge 0)
{
    Write-Host ("ERROR: The inventory folder {0} has [ ] * or ? in its path, which this script cannot use. Set HOME to a folder without them and run again." -f $InventoryRoot) -ForegroundColor Red
    # Exit-Wrapper reads it; no transcript has started yet.
    $WrapperTranscriptStarted = $false
    Exit-Wrapper -Code 1
}
if (-not (Test-Path -LiteralPath $InventoryRoot -PathType Container))
{
    try { New-Item -Path $InventoryRoot -ItemType Directory -Force | Out-Null }
    catch { Write-Verbose ("InventoryRoot create failed at {0}: {1}" -f $InventoryRoot, $_.Exception.Message) }
}
# The report folders already there when this run starts: never this run's,
# whatever the clock says (a clock moved back could date an old one after this
# run's start), so MainSummary.html does not list an old folder.
$PreRunReportDirs = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-ChildItem -LiteralPath $InventoryRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }), [System.StringComparer]::OrdinalIgnoreCase)

# Wrapper-level transcript.
#
# ResourceInventory.ps1 already records a per-subscription transcript inside
# each subscription's output folder. That captures everything inside a single
# sub's run, but it does not capture the wrapper's own output: tenant
# resolution, the auth gate's decisions, resume-state messages, the
# Processing/Completed/ERROR cross-iteration narration, the consolidation
# step, or the final summary. For multi-subscription runs that bookkeeping is
# the most useful diagnostic signal of all - which sub failed, why, what came
# before, and how the wrapper proceeded.
#
# This transcript runs at the wrapper level for every invocation (single sub
# or many) and lands at:
#   <InventoryRoot>/RunAllSubscriptions_transcript_<timestamp>.txt
# It also catches everything Write-Host'd by the inner script into the same
# console session, so the file is a complete record of one wrapper invocation.
# Start-Transcript is idempotent in the sense that we Stop it on every exit
# path via Exit-Wrapper.
# The time in a file name of the run is written in the invariant culture: the
# Gregorian date on every host (th-TH would write the Buddhist year, ar-SA a
# Hijri date). Get-Date -Format follows the host's calendar.
$WrapperTranscriptStarted = $false
$WrapperTranscriptStem = "RunAllSubscriptions_transcript_{0}" -f (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss', [cultureinfo]::InvariantCulture)
$WrapperTranscriptFile = Join-Path $InventoryRoot ($WrapperTranscriptStem + '.txt')
$WrapperTranscriptReserved = $false
try
{
    # Never another run's transcript of the same second (New-RunOutputFile).
    $WrapperTranscriptFile = New-RunOutputFile -Directory $InventoryRoot -Stem $WrapperTranscriptStem -Extension '.txt'
    $WrapperTranscriptReserved = $true
    Start-Transcript -LiteralPath $WrapperTranscriptFile -UseMinimalHeader -Force | Out-Null
    $WrapperTranscriptStarted = $true
    Write-Host ("Wrapper transcript: {0}" -f $WrapperTranscriptFile) -ForegroundColor DarkGray
}
catch
{
    # Non-fatal. If transcript fails to start (rare - usually permissions or
    # an already-running transcript on this host), the run continues without
    # one rather than aborting.
    Write-Host ("WARNING: Could not start wrapper transcript at {0}: {1}" -f $WrapperTranscriptFile, $_.Exception.Message) -ForegroundColor Yellow
    # The name this run reserved holds no transcript: nothing is left under it.
    if ($WrapperTranscriptReserved) { Remove-Item -LiteralPath $WrapperTranscriptFile -Force -ErrorAction SilentlyContinue }
}
# What a masked run shows, and the files that keep the real names.
if ($Obfuscate) { Write-Host 'Masked run (-Obfuscate): this screen and all logs show tokens, not real names or ids. The real names stay on this machine, in InventoryReports: PrivateNames_*.csv, ObfuscationDictionary_*.json, .resume-state-*, .run-lock-*, .rda-stream-*. Do not share those files.' -ForegroundColor Yellow }




Invoke-PreFlightChecks -InventoryRoot $InventoryRoot

# A parallel run that was killed (for example when its terminal window was
# closed) leaves its Az context snapshots, each an Azure token cache, in its
# temporary folder, and one of an earlier version in the inventory folder
# (Get-AzContextSnapshotFolders). Remove the ones whose run has ended on this
# machine; name the ones this machine cannot judge.
foreach ($Folder in @(Get-AzContextSnapshotFolders -InventoryRoot $InventoryRoot))
{
    $OrphanedSnapshots = Remove-OrphanedAzContextSnapshot -InventoryRoot $Folder -OwnOnly:($Folder -ne $InventoryRoot)
    if ($OrphanedSnapshots.Removed -gt 0)
    {
        Write-Host ("Removed {0} Az context snapshot file(s) that an earlier parallel run left in {1}; the process on this machine that wrote them has ended (each held an Azure token cache)." -f $OrphanedSnapshots.Removed, $Folder) -ForegroundColor Yellow
    }
    foreach ($Failure in $OrphanedSnapshots.Failed)
    {
        Write-Host ("WARNING: could not remove the Az context snapshot at {0}: {1}. It holds an Azure token cache; remove it with: {2}" -f $Failure.Path, $Failure.Message, (Get-RemoveFileCommand -Path $Failure.Path)) -ForegroundColor Yellow
    }
    foreach ($Kept in $OrphanedSnapshots.Unknown)
    {
        $Why = if ($Kept.Reason -eq 'OtherMachine') { "it was written by a run on another machine ($(Get-RunLockShownHost -Name $Kept.MachineName))" } else { 'its name does not say which run wrote it' }
        Write-Host ("Kept the Az context snapshot {0}: {1}, so this run cannot tell whether it is still in use. It holds an Azure token cache; if no run is using it, remove it with: {2}" -f $Kept.Path, $Why, (Get-RemoveFileCommand -Path $Kept.Path)) -ForegroundColor Yellow
    }
}


try
{
    $TenantID = Resolve-TenantId -Value $TenantID
}
catch
{
    Write-Host ("ERROR: {0}" -f (Hide-RdaProxySignIn -Text $_.Exception.Message)) -ForegroundColor Red
    if (Test-RdaNetworkDown) { Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red }
    Exit-Wrapper -Code 1
}
Add-RdaMaskedTenant -TenantID $TenantID -InventoryRoot $InventoryRoot

# One run at a time for this tenant in this inventory folder: two runs would
# share the resume state file and the per-stream state files below and
# overwrite each other's progress. The lock is taken here, before any resume
# state is read or written, and released by Exit-Wrapper on the early exits
# and at the normal end below. A run that ends any other way (Ctrl+C, an
# error that ends the script) releases it once its clean-up has finished:
# the heartbeat sees the command has ended, or the process exits (see
# Start-RunLockHeartbeat). A run that finds a lock stops here with exit 1,
# whoever wrote it; the message says who holds it and what to do
# (Write-RunLockHeldMessage).
$RunLockPath = Get-RunLockPath -InventoryRoot $InventoryRoot -Tenant $TenantID
# The lock of an earlier version of this tool, named with the tenant id, is
# honoured as a lock: never moved or taken over (Get-RunLockLegacyPath).
$LegacyLockPath = Get-RunLockLegacyPath -InventoryRoot $InventoryRoot -Tenant $TenantID
$LegacyLock = if (Test-Path -LiteralPath $LegacyLockPath) { Read-RunLock -Path $LegacyLockPath } else { $null }
if ($null -ne $LegacyLock -and $LegacyLock.Exists)
{
    Write-RunLockHeldMessage -Request ([pscustomobject]@{ Acquired = $false; Path = $LegacyLockPath; Held = $LegacyLock; Holder = (Get-RunLockHolder -Lock $LegacyLock); Problem = $null }) -Tenant $TenantID
    $RunLock = $null
    Exit-Wrapper -Code 1
}
$RunLock = Request-RunLock -Path $RunLockPath -RunStartTime $RunStartTime
if (-not $RunLock.Acquired)
{
    Write-RunLockHeldMessage -Request $RunLock -Tenant $TenantID
    $RunLock = $null
    Exit-Wrapper -Code 1
}
if (-not (Start-RunLockHeartbeat -Lock $RunLock)) { Exit-Wrapper -Code 1 }
# This run's own key (Get-RunLockRunKey): it names the files only this run uses
# (the stream summaries, the per-stream failure logs, the bundle staging folder).
$RunKey = Get-RunLockRunKey -InvocationId ([string]$RunLock.Record['InvocationId'])
if ([string]::IsNullOrEmpty($RunKey)) { $RunKey = [guid]::NewGuid().ToString('N').Substring(0, 8) }
# One line the transcript keeps: which lock this run holds, and the process and
# run key a later run's stop message names for it. The lock's name holds the
# tenant key, not the tenant id (Get-TenantFileKey).
Write-Host ('Run lock: {0} (this run: process {1}, run {2})' -f (Split-Path -Path $RunLockPath -Leaf), $PID, $RunKey) -ForegroundColor DarkGray

# Resume state helpers. The file names hold the hash of the run's key (below,
# Get-TenantFileKey), never the tenant id; files an earlier version named with
# the tenant id are moved to these names, or aside when a name is taken, once,
# now that this run holds the lock (Move-LegacyResumeStateFiles).
#
# A run with -SubscriptionID keeps its resume state under its own key, the
# tenant and that subscription (Get-ResumeStateScope): its resume state file and
# per-stream state files are its own, so it never reads, changes, merges or
# removes those of a run of the whole tenant, nor they its own. Without
# -SubscriptionID or -Service the key is the tenant. The run lock above stays
# the tenant's for both, so the two never run at the same time in this folder.
# The files an earlier version named with the tenant id belong to a run of the
# whole tenant, so only such a run moves them.
# A -Service run keeps its own resume state the same way (key: the tenant, the
# subscription of a -SubscriptionID run, and the -Service names), so it never
# marks a subscription completed for a run of every collector, nor continues one.
$ResumeScope = Get-ResumeStateScope -Tenant $TenantID -SubscriptionID $(if ($OneSubscription) { $SubscriptionID } else { '' }) -Service $Service
$ResumeStateFile = Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $ResumeScope
if (-not $OneSubscription -and $Service.Count -eq 0) { $null = Move-LegacyResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $TenantID }

# How this run starts (Resolve-RunStart): it continues the unfinished run the
# resume state file holds, as -Resume does, or starts a new one when there is
# none, with -Fresh, or, with neither -Resume nor -ResumeFailedOnly, when that
# run started more than -ResumeMaxAgeDays days ago or its recorded start time
# cannot be read or is more than a day ahead. A run whose settings differ from
# the unfinished run's stops here with exit 1, as do -Fresh with -Resume or -ResumeFailedOnly
# and -ResumeFailedOnly with no unfinished run: before it signs in, collects
# anything or writes the resume state (the transcript and this run's lock are
# written before, as by every run). Taken after the run lock, so a second run at the same time
# never reads a state the first one is writing. From here on $Resume is true
# for a run that continues (unless it is -ResumeFailedOnly, which keeps its own
# path) and false for one that starts a new run, so the rest of the run does
# what -Resume, or a run without it, did before.
$RunDataSettings = Get-RunDataSettings -Obfuscate ([bool]$Obfuscate) -SkipMetrics ([bool]$SkipMetrics) -SkipConsumption ([bool]$SkipConsumption) -IncludeDisabled ([bool]$IncludeDisabled) -IncludeNetworkResources ([bool]$IncludeNetworkResources)
# The switches a printed retry or new-run command carries: these settings, and
# -DeviceLogin when this run signed in that way. -DeviceLogin changes only how
# a run signs in, so it is not one of the settings a continuing run must keep.
# A -SubscriptionID run's commands carry its -SubscriptionID too, so each one
# goes on with that run's own resume state, never a run of the whole tenant.
# A -Service run's commands carry its -Service, and a seeded run's its
# -ObfuscationDictionary, so each goes on with that run's own resume state.
$RetryCommandSettings = Get-RetryCommandSettings -Settings $RunDataSettings -DeviceLogin ([bool]$DeviceLogin) -SubscriptionID $(if ($OneSubscription) { $SubscriptionID } else { '' }) -Service $Service -ObfuscationDictionary $ObfuscationDictionary
# Printed commands keep the metrics method; it is not a run-data setting (the
# records are the same either way), so a resumed run may change it.
if ($UseBatchMetrics) { $RetryCommandSettings['UseBatchMetrics'] = $true }
# The time limit too, so a command copied from the screen runs as this run did.
if ($null -ne $TimeLimitEnd) { $RetryCommandSettings['TimeLimitMinutes'] = $TimeLimitMinutes }
# What the resume state and the per-stream state files say about the
# unfinished run, and how this run starts from it (Get-RunStartView, read
# only; -PreflightOnly reads it the same way).
$RunStartView = Get-RunStartView -InventoryRoot $InventoryRoot -ResumeStateFile $ResumeStateFile -Key $ResumeScope -Resume ([bool]$Resume) -ResumeFailedOnly ([bool]$ResumeFailedOnly) -Fresh ([bool]$Fresh) -Settings $RunDataSettings -MaxAgeDays $ResumeMaxAgeDays -OneSubscription:$OneSubscription
$StoredRun = $RunStartView.StoredRun
$RunStart = $RunStartView.RunStart
foreach ($Line in @($RunStart.Lines)) { Write-Host $Line.Text -ForegroundColor $Line.Colour }
# The lines above speak of this run's own resume state: for a -SubscriptionID
# run, that one subscription's, never the whole tenant's.
if ($OneSubscription) { Write-Host ('-SubscriptionID: this run collects only subscription {0} and keeps its own resume state ({1}); the resume state of a run of the whole tenant is neither read nor changed.' -f $SubscriptionID, (Split-Path -Path $ResumeStateFile -Leaf)) -ForegroundColor DarkGray }
if ($Service.Count -gt 0) { Write-Host ('-Service: this run keeps its own resume state ({0}); the resume state of a run of every collector is neither read nor changed.' -f (Split-Path -Path $ResumeStateFile -Leaf)) -ForegroundColor DarkGray }
if ($RunStart.Mode -eq 'Stop') { Exit-Wrapper -Code $RunStart.ExitCode }
$Resume = ($RunStart.Mode -eq 'Continue' -and ($Resume -or -not $ResumeFailedOnly))
# -RetryLimitReached acts only on a run that continues the unfinished run; a new
# run collects every subscription, so say it changes nothing there.
if ($RetryLimitReached -and $RunStart.Mode -ne 'Continue') { Write-Host ('-RetryLimitReached: this run starts a new run, which collects {0}, so the switch changes nothing.' -f $(if ($OneSubscription) { 'the subscription' } else { 'every subscription' })) -ForegroundColor DarkGray }
# The cost window of this run: the one the unfinished run recorded when this
# run continues a file that holds one it can use, so one consolidated zip has
# one cost window even when the run is continued on a later day; otherwise the
# one computed now (Get-ConsumptionWindow). Passed to the up-front check and to
# every ResourceInventory.ps1 this run starts.
$ConsumptionWindow = Get-ConsumptionWindow
$ContinuesRecord = $RunStart.Mode -eq 'Continue' -and $RunStart.Reason -notin 'legacy', 'stream-only', 'wrong-shape'
if ($ContinuesRecord -and $null -ne $StoredRun.Window) { $ConsumptionWindow = $StoredRun.Window }
# This run's record (New-ResumeRunRecord): its run id, start time, settings and
# cost window, built once here and written by every write of the resume state
# (Save-CompletedSubscriptionIds, Update-ResumeStateRetryList and
# Write-StartOfRunId read $RunRecord), so no write of this run pairs its lists
# with another run's record. A new run's in-memory completed lists are emptied
# once they are read (below), so its first write holds nothing completed. Until
# then the file is left as it is: a new run that stops before it writes the
# state leaves the earlier run's state, id and per-stream files as they were.
$StoredRunId = if ($StoredRun.RecordSource -eq 'stream') { [string]$StoredRun.RunId } else { [string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $ResumeScope) }
$RunRecord = New-ResumeRunRecord -Start $RunStart -StoredRun $StoredRun -StoredRunId $StoredRunId -StartedAt $RunStartTime -Settings $RunDataSettings -Window $ConsumptionWindow
# The real names of a -Obfuscate run's tokens, in the file of this run's id: a run
# that goes on after a stop goes on in the same file, with the same tokens.
# The reasons that the unfinished run left on its retry list are shown again below.
$HideStoredReason = [bool]$Obfuscate -and -not (Test-RdaPrivateName -InventoryRoot $InventoryRoot -RunId $StoredRunId)
Start-RdaPrivateName -InventoryRoot $InventoryRoot -RunId $RunRecord.RunId
# The record is written right before collection starts (Write-StartOfRunId) by
# the first of the three ways the run collects.
$RunRecordPending = $true
# A run that starts over for the age of the unfinished run holds that run's state
# until it begins to collect: while this is set, nothing is written into the resume
# state file (Save-CompletedSubscriptionIds, Update-ResumeStateRetryList) and the
# per-stream files stay, so a stop before that leaves the unfinished run whole for
# -Resume. Start-RunCollection ends the hold.
$EarlierRunHeld = $RunStart.Mode -eq 'New' -and $RunStart.Reason -eq 'too-old'








# Authenticate, but only if needed.
#
# In environments like Azure Cloud Shell the shell already has a valid Az
# PowerShell session for the signed-in user, and signing in again from the
# wrapper would produce a redundant browser/device-code prompt every run.
# Connect-RdaWrapperSession (Functions/Common.Functions.ps1) reuses a sign-in
# that is on -TenantID and can still acquire a token silently, otherwise signs
# in once and checks the token again. When that sign-in gives no usable token
# it throws and the run stops here with exit 1, instead of prompting again or
# collecting an empty inventory.
try
{
    Connect-RdaWrapperSession -TenantID $TenantID -DeviceLogin:$DeviceLogin
}
catch
{
    # The network wait gave up during the token check (Test-RdaNetworkDown): the
    # run stops as at an up-front check, with no sign-in made.
    if (Test-RdaNetworkDown) { Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red }
    else
    {
        Write-Host (Get-RdaWrapperSignInErrorLine -Message (Hide-RdaProxySignIn -Text $_.Exception.Message)) -ForegroundColor Red
        Write-RdaTypedTokenLine -Parameter '-TenantID' -Typed $TypedTenant -Obfuscate ([bool]$Obfuscate) -InventoryRoot $InventoryRoot
    }
    Exit-Wrapper -Code 1
}

# Get all Azure subscriptions.
#
# Get-AzSubscription emits warnings (rather than throwing) when token
# acquisition for a tenant fails - typically due to CA/MFA gating. In that
# state the cmdlet returns no subscriptions, which would otherwise cause
# this wrapper to report "All subscriptions processed!" with an empty
# inventory. Capture warnings and treat zero-results-with-warnings as a
# loud failure instead of a silent one.
# Bounded, with the network wait (Invoke-RdaBoundedAzCall); its warnings and
# errors are read as -WarningVariable and -ErrorVariable read them. An error that
# ends the call stops the run through Exit-Wrapper, which ends a process that is
# the tool's own even when a call given up earlier still waits (in a caller's
# process the script ends and the process stays the caller's); the errors the
# call went on past are written with Write-Error.
# The list can need a new token, so the wait asks the sign-in address too (-HostUri).
$SubWarnings = [System.Collections.Generic.List[object]]::new()
$SubErrors = [System.Collections.Generic.List[object]]::new()
$AllSubscriptions = try { Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Parameters @{ TenantId = $TenantID } -Warnings $SubWarnings -Errors $SubErrors -Activity 'the subscription list' -HostUri (Get-RdaSignInUri) }
catch
{
    # The network wait gave up while the list was read: the run stops as at an
    # up-front check. Any other error stops the run with its cause.
    if (Test-RdaNetworkDown) { Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red }
    else
    {
        Write-Host ("ERROR: Get-AzSubscription failed for tenant {0}: {1}" -f $TenantID, (Hide-RdaProxySignIn -Text $_.Exception.Message)) -ForegroundColor Red
        Write-RdaTypedTokenLine -Parameter '-TenantID' -Typed $TypedTenant -Obfuscate ([bool]$Obfuscate) -InventoryRoot $InventoryRoot
    }
    Exit-Wrapper -Code 1
}
# Each subscription's token, before a line names it.
Add-RdaMaskedSubscription -Subscriptions @($AllSubscriptions) -Typed $TypedSubscription
foreach ($ListError in $SubErrors)
{
    if ($ListError -is [System.Management.Automation.ErrorRecord]) { Write-Error -ErrorRecord $ListError } else { Write-Error -Message ([string]$ListError) }
}
if ($null -eq $AllSubscriptions) { $AllSubscriptions = @() }
$AllSubscriptions = @($AllSubscriptions)

if ($AllSubscriptions.Count -eq 0)
{
    Write-Host ("ERROR: Get-AzSubscription returned no subscriptions for tenant {0}." -f $TenantID) -ForegroundColor Red
    if ($SubWarnings.Count -gt 0)
    {
        Write-Host "Underlying warnings:" -ForegroundColor Red
        foreach ($w in $SubWarnings) { Write-Host ("  - {0}" -f (Hide-RdaProxySignIn -Text ([string]$w))) -ForegroundColor Red }
        Write-Host "This typically indicates the cached session cannot acquire a token (Conditional Access / MFA), or the signed-in identity has no access to any subscription in this tenant." -ForegroundColor Yellow
        Write-Host "Try re-running with -DeviceLogin, or sign out and sign back in to the requested tenant." -ForegroundColor Yellow
    }
    else
    {
        Write-Host "The signed-in identity may have no subscriptions in this tenant. Verify with 'Get-AzSubscription -TenantId <id>' interactively." -ForegroundColor Yellow
    }
    Write-RdaTypedTokenLine -Parameter '-TenantID' -Typed $TypedTenant -Obfuscate ([bool]$Obfuscate) -InventoryRoot $InventoryRoot
    Exit-Wrapper -Code 1
}

# Filter out non-Enabled subscriptions by default. Disabled / Warned / Deleted
# subscriptions return little-to-no data from Resource Graph and most ARM
# data-plane calls, so processing them produces near-empty per-subscription
# reports while still costing wall-clock time (which matters for environments
# like Azure Cloud Shell where the session has a hard maximum lifetime).
# Pass -IncludeDisabled to inventory every subscription regardless of state.
#
# With -SubscriptionID the list is cut to that one subscription first
# (Select-OneSubscription), so from here on the run is the run of a tenant that
# holds only it: the access check, the collection, the consolidated zip, the
# summary and its report coverage all see that one. A subscription the list
# does not hold, or one that is not Enabled without -IncludeDisabled, stops the
# run here with exit 1, before it writes the resume state or collects anything.
if ($OneSubscription)
{
    $OnePick = Select-OneSubscription -Subscriptions $AllSubscriptions -SubscriptionID $SubscriptionID -IncludeDisabled ([bool]$IncludeDisabled) -Tenant $TenantID -ListingProblems @(@($SubWarnings) + @($SubErrors) | Where-Object { $_ } | ForEach-Object { Hide-RdaProxySignIn -Text ([string]$_) })
    foreach ($Line in @($OnePick.Lines)) { Write-Host $Line.Text -ForegroundColor $Line.Colour }
    if ($OnePick.Stop)
    {
        Write-RdaTypedTokenLine -Parameter '-SubscriptionID' -Typed $TypedSubscription -Obfuscate ([bool]$Obfuscate) -InventoryRoot $InventoryRoot
        # An earlier run of this subscription may have left its own resume
        # state; no run of the whole tenant reads or removes it.
        if (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf)
        {
            Write-Host ("  This subscription's resume state file {0} is kept for the next run of this command. If the subscription is gone for good, remove it with: {1}" -f $ResumeStateFile, (Get-RemoveFileCommand -Path $ResumeStateFile)) -ForegroundColor Yellow
        }
        Exit-Wrapper -Code 1
    }
    $AllSubscriptions = @($OnePick.Subscription)
}
if ($IncludeDisabled)
{
    $Subscriptions = $AllSubscriptions
    $Excluded = @()
}
else
{
    $Subscriptions = @($AllSubscriptions | Where-Object { $_.State -eq 'Enabled' })
    $Excluded = @($AllSubscriptions | Where-Object { $_.State -ne 'Enabled' })
}
# Every visible subscription is in one of the two lists. An error in the lines above leaves some in neither,
# and the run would go on without them, or with none, so it stops before it writes a state or collects anything.
if ($Subscriptions.Count + $Excluded.Count -ne $AllSubscriptions.Count)
{
    Write-Host ("ERROR: The list of subscriptions could not be sorted by state: {0} visible, {1} sorted. Look for an error above. Nothing was collected (exit 1)." -f $AllSubscriptions.Count, ($Subscriptions.Count + $Excluded.Count)) -ForegroundColor Red
    Exit-Wrapper -Code 1
}

Write-Host ("Subscriptions visible: {0}" -f $AllSubscriptions.Count) -ForegroundColor Cyan
if ($Excluded.Count -gt 0)
{
    $ByState = $Excluded | Group-Object -Property State | ForEach-Object { ('{0}: {1}' -f $_.Name, $_.Count) }
    # Whether this run leaves a resume state file is not known yet, so the
    # command that works either way (Get-RunGoOnCommand).
    $IncludeHow = Get-RunGoOnCommand -Switches '-IncludeDisabled' -StateKept $true -ResumeFailedOnly ([bool]$ResumeFailedOnly)
    Write-Host ("Excluded {0} non-Enabled subscription(s) [{1}]. To inventory them anyway, {2}." -f $Excluded.Count, ($ByState -join ', '), $IncludeHow) -ForegroundColor Yellow
}
Write-Host ("Subscriptions to process: {0}" -f $Subscriptions.Count) -ForegroundColor Cyan

# The run id of the resume state file first, before its shape check below: a
# -Resume or -ResumeFailedOnly run keeps the id of the run it resumes even when
# that file is moved aside for its shape, so the startup fold still recovers
# that run's per-stream files. Only a text value is taken (Get-ResumeStateRunId),
# and nothing else from the file. From here Exit-Wrapper names another run's
# per-stream state files, also at the stop for a resume state file that cannot
# be moved aside.
$RunId = [string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $ResumeScope)
# A run that continues from the record of per-stream state files (no resume
# state file) uses their run id, so the startup fold reads them.
if ($StoredRun.RecordSource -eq 'stream' -and $RunStart.Mode -eq 'Continue') { $RunId = [string]$StoredRun.RunId }
$OtherRunLineReady = $true

# The resume state file's shape is checked here, once, before anything else reads
# it (Move-WrongShapeResumeStateFile). A file that is valid JSON but not the right
# shape is moved aside, so neither this run nor a later one uses its completed
# list or retry list; a file that cannot be moved aside stops the run (exit 1).
# Per-stream state files are checked where they are read. A run that moves one
# aside is not a clean run.
$WrongShapeStateFiles = @(Move-WrongShapeResumeStateFile -Path $ResumeStateFile -Kind Main -ResumeFailedOnly:$ResumeFailedOnly)
# Per-stream files the end-of-run merge finds wrong-shaped and cannot move aside:
# left alone, and the run ends with exit 1 once it is finished.
$StreamStateNotMoved = @()

# Always seed $CompletedIds from the existing state file. -Resume only
# controls whether we *use* that list to skip subscriptions; reading it
# either way ensures the per-iteration writes below append to existing
# state instead of overwriting it.
# @() keeps it an array: an empty or one-id result comes back from the
# function as $null or a bare string, and `+=` on a string joins the next id
# onto it. Where-Object drops the null entry that a state file saved after a
# failed first subscription can hold.
$CompletedIds = @(Get-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope | Where-Object { $_ })
# Always seed $FailedAttempts the same way. Read on every run so the writes
# below preserve any existing failure history; -ResumeFailedOnly is what
# uses it to filter the subscription list.
$FailedAttempts = @(Get-FailedAttempts -Path $ResumeStateFile -Tenant $ResumeScope)
if ($HideStoredReason) { Clear-RdaStoredReason -Entries $FailedAttempts }
# Lines below name entries of it that the subscription list does not hold any more.
Add-RdaMaskedSubscription -Subscriptions $FailedAttempts
# The report zip each completed subscription recorded (New-CompletedReportRecord).
# A -Resume run carries these into the consolidated zip for the subscriptions it
# skips; every save below writes them back.
$CompletedReports = Get-CompletedReports -Path $ResumeStateFile -Tenant $ResumeScope
# The subscriptions an earlier access check skipped as not readable, so
# -ResumeFailedOnly does not name them as never collected. Updated after this
# run's access check below.
$NotReadableIds = @(Get-NotReadableSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope)
# The subscriptions a state file written before CompletedReports existed lists as
# completed (see the -Resume block below). Read now, before the fold of per-stream
# state can rewrite the file with the key.
$IdsWithoutReports = if (Test-ResumeStateWithoutReports -Path $ResumeStateFile -Tenant $ResumeScope) { @($CompletedIds) } else { @() }

# The run id ties the per-stream state files to the run that wrote them. A new
# run (Resolve-RunStart chose New: no unfinished run, -Fresh, or, with neither
# -Resume nor -ResumeFailedOnly, an unfinished run past -ResumeMaxAgeDays or
# whose start time cannot be read or is more than a day ahead) starts a new one
# ($RunRecord.RunId) and writes it into the resume state file right before it
# starts collecting, after every setup stop (Write-StartOfRunId, at the start of
# the sequential loop, of the one-subscription path and of the parallel
# streams); until then $RunId is the id the file holds, so a run that stops
# before collecting leaves the earlier run's id and a later run that continues
# that run still uses that run's per-stream files. A run that continues the
# unfinished run, with or without -Resume, and -ResumeFailedOnly keep the id
# the file holds (none for a file written before run ids existed, whose
# per-stream files carry none either). Every save of the resume state writes
# $RunId (Save-CompletedSubscriptionIds) and each stream gets it. The startup
# fold and the end-of-run merge use only the per-stream files that carry this
# run's id (Test-StreamStateRunId); a file of another run is moved aside where
# the run begins to collect (Move-OtherRunStreamStateFilesOrStop). A failed write does
# not stop the run; its warning says that a later run may not see this run's
# results (it continues the earlier run's state), so the next run should start
# with -Fresh.
# The id was read before the shape check of the resume state file (above). A
# new run ($Resume is false from here, and -ResumeFailedOnly is never one)
# reads it again: a file moved aside for its shape takes its id with it, so a
# later run that continues finds none, and until this run writes its new id its
# early exits compare with that.
if (-not ($Resume -or $ResumeFailedOnly)) { $RunId = [string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $ResumeScope) }
# The per-stream files of a held run are that run's own, also with no resume state file.
if ($EarlierRunHeld -and $StoredRun.RecordSource -eq 'stream') { $RunId = [string]$StoredRun.RunId }
# A new run starts with nothing completed (see $RunRecord above); the retry
# list and its counts are kept.
if ($RunRecord.NewRun) { $CompletedIds = @(); $CompletedReports = @() }

# Fold in any per-stream resume-state left by an earlier parallel run: one that
# was stopped before its end-of-run merge, or one that kept its stream files
# because the unified resume state could not be written.
# A parallel run persists each stream's Completed/FailedAttempts to its own
# .resume-state-<key>-stream-<N>.json and only merges them into the unified
# file at end-of-run. If that run was killed before the merge (Ctrl+C, SIGKILL,
# Cloud Shell timeout), or the merge could not be saved, the failures live ONLY
# in the per-stream files while the unified file is stale. Without this, -ResumeFailedOnly reads the unified file,
# sees no failures, and wrongly reports "Nothing to retry" - silently dropping
# the retry set. Read the per-stream files here so BOTH -Resume (skip-completed)
# and -ResumeFailedOnly (retry list) see the full picture, write what they hold
# into the unified file; the files read here are removed once the unified file
# on disk holds their records (else when the run clears the state, see the
# clean-run clean-up below), and the end-of-run merge of a parallel run removes
# the ones it reads.
# A new run ($Resume and $ResumeFailedOnly both false here) collects every
# subscription and writes its own state, so the files of an earlier interrupted
# run are stale and are removed too. Safe on non-interrupted runs: a cleanly-finished parallel run
# deletes its per-stream files, so this finds none. Runs at startup before any
# stream is launched, so it cannot race live streams. A file that cannot be read
# is moved aside with a warning (Move-UnreadableStreamStateFile) and its records
# are not used.
$FoldedStreamFiles = @()
$FoldedRecordIds = @()
$StreamFilesLeft = @()
$UnreadableStreamFiles = @()
# The per-stream files renamed aside because they hold a list this version does
# not keep (Move-UntrackedStreamStateFiles); such a run is not a clean run.
$UnusedListStreamFiles = [System.Collections.Generic.List[object]]::new()
# Per-stream files the end-of-run merge could not read and could not move
# aside: the run ends with exit 1 in place of 0 and 3-5.
$StreamStateNotMoved = @()
# Per-stream files the end-of-run merge read but kept: their records did not
# reach the resume state on disk, or they could not be removed. They keep the
# resume state, so the next -Resume folds them in again, and the run ends with
# exit 2.
$LeftStreamFiles = @()
# Set when the end-of-run merge could not read a per-stream file: the state it
# saved keeps none of this run's subscriptions as completed and must be kept.
$RunEndUnreadable = $false
# The readable per-stream files that another run wrote (Test-StreamStateRunId),
# as the fold of a run that continues finds them: nothing of them is taken, and
# they are moved aside where the run begins to collect
# (Move-OtherRunStreamStateFilesOrStop). A start that stops before that leaves
# them under their names. Its exit names them (Exit-Wrapper) once the run id
# has been read ($OtherRunLineReady, set after the list of subscriptions); a
# start that stops sooner names none.
$OtherRunStreamFiles = @()
if ($Resume -or $ResumeFailedOnly)
{
    $StrandedStreamFiles = @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope)
    if ($StrandedStreamFiles.Count -gt 0)
    {
        $StrandedCompleted = @()
        $StrandedFailed = @()
        $StrandedReports = @()
        # A file that cannot be read (it cannot be parsed, parses to nothing,
        # is not an object with a Completed list, or is not in the shape
        # Write-StreamState writes: Read-StreamResumeStateFile) is moved aside
        # (Move-UnreadableStreamStateFile); when one cannot be moved aside the
        # run stops after this loop with exit 1, before any record is saved.
        $UnreadableNotMoved = @()
        # A file that cannot be opened (locked, no access) stops the run here,
        # before any write (Read-StreamResumeStateText), and before any file is
        # folded: a stop after a file was folded would let the early exit
        # remove it (Exit-Wrapper) before its records reach the resume state.
        foreach ($StreamFile in $StrandedStreamFiles) { $null = Read-StreamResumeStateText -Path $StreamFile.FullName }
        foreach ($StreamFile in $StrandedStreamFiles)
        {
            $Obj = Read-StreamResumeStateFile -Path $StreamFile.FullName
            if ($null -eq $Obj -or -not $Obj.PSObject.Properties['Completed'])
            {
                Write-Verbose ("Could not read stranded stream resume file {0}" -f $StreamFile.FullName)
                $Unreadable = Move-UnreadableStreamStateFile -File $StreamFile -ResumeFailedOnly:$ResumeFailedOnly
                if ($Unreadable.NotMoved) { $UnreadableNotMoved += $Unreadable }
                else { $UnreadableStreamFiles = @(@($UnreadableStreamFiles | Where-Object { $null -ne $_ }) + $Unreadable) }
                continue
            }
            if (-not (Test-StreamStateRunId -State $Obj -RunId $RunId)) { $OtherRunStreamFiles += $StreamFile; continue }
            $FoldedStreamFiles = @(@($FoldedStreamFiles | Where-Object { $null -ne $_ }) + $StreamFile)
            if ($null -ne $Obj.Completed) { $StrandedCompleted += @($Obj.Completed) }
            # An older file has no FailedAttempts list (read under strict mode too).
            # Its null entries ([null] is written for an empty list) are no failure.
            if ($Obj.PSObject.Properties['FailedAttempts'] -and $null -ne $Obj.FailedAttempts) { if ($HideStoredReason) { Clear-RdaStoredReason -Entries $Obj.FailedAttempts }; $StrandedFailed += @($Obj.FailedAttempts | Where-Object { $null -ne $_ }) }
            if ($Obj.PSObject.Properties['Reports'] -and $null -ne $Obj.Reports) { $StrandedReports += @($Obj.Reports) }
            # The ids this file holds records for: an early exit (Exit-Wrapper)
            # removes a folded file that is still on disk only once the resume
            # state on disk holds every one of them.
            $FoldedRecordIds += @(Get-StreamStateRecordIds -State $Obj)
        }
        if ($UnreadableNotMoved.Count -gt 0)
        {
            # Nothing was folded: the stop keeps every per-stream file, so an
            # early exit does not delete the files already read.
            $FoldedStreamFiles = @(); $FoldedRecordIds = @()
            Stop-WrongShapeStateNotMoved -Files $UnreadableNotMoved -ResumeFailedOnly:$ResumeFailedOnly
        }
        # A subscription a per-stream file lists as failed is not completed,
        # whatever the unified file or another (older) stream file recorded:
        # the files carry no completion time, so the failure wins (the worst
        # case is one more collection), and its old report is not carried.
        $StrandedFailedIds = @($StrandedFailed | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
        $CompletedIds = @($CompletedIds | Where-Object { $StrandedFailedIds -notcontains [string]$_ })
        $CompletedReports = @($CompletedReports | Where-Object { $null -ne $_ -and $StrandedFailedIds -notcontains [string]$_.Id })
        $StrandedCompleted = @($StrandedCompleted | Where-Object { $StrandedFailedIds -notcontains [string]$_ })
        $StrandedReports = @($StrandedReports | Where-Object { $null -ne $_ -and $StrandedFailedIds -notcontains [string]$_.Id })
        if ($StrandedCompleted.Count -gt 0)
        {
            $CompletedIds = @($CompletedIds + $StrandedCompleted | Sort-Object -Unique)
            # After the unified file's own records, so the interrupted run's newer report wins.
            $CompletedReports = @(@($CompletedReports) + @($StrandedReports))
        }
        # Per sub the entry with the most failed runs wins (a count only grows,
        # so a clock moved back cannot undo one: Merge-RecoveredFailedAttempts),
        # and a sub that later succeeded in another stream is dropped.
        $FailedAttempts = Merge-RecoveredFailedAttempts -ExistingFailedAttempts $FailedAttempts -RecoveredFailedAttempts $StrandedFailed -CompletedIds $CompletedIds
        if ($StrandedCompleted.Count -gt 0 -or @($StrandedFailed).Count -gt 0)
        {
            Write-Host ("Recovered per-stream state from an interrupted parallel run: {0} completed, {1} failed subscription record(s)." -f $StrandedCompleted.Count, @($StrandedFailed).Count) -ForegroundColor Cyan
        }
        # Heal the unified file immediately so even a re-interrupted run keeps
        # the recovered picture. Saved whenever a file was read, also one with no
        # record: the state in memory is reconciled above (Merge-RecoveredFailedAttempts).
        if ($FoldedStreamFiles.Count -gt 0)
        {
            Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
            # Once the file on disk holds their records (read back whole), the
            # folded files go: left, every later -Resume or -ResumeFailedOnly
            # would fold them in again, and their old failure would win over a
            # newer completion, so a -ResumeFailedOnly that cannot clear the
            # state would collect the same subscription on every run (#68). One
            # that cannot be removed stays folded, and the clean-run clean-up
            # tries it again.
            if (Test-ResumeStateSaved -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports)
            {
                # A file holding a list this version does not keep is renamed
                # aside, not deleted, as at the end of the run.
                $Untracked = Move-UntrackedStreamStateFiles -Files @($FoldedStreamFiles | Where-Object { $null -ne $_ -and (Test-Path -LiteralPath $_.FullName) })
                foreach ($Item in @($Untracked.Moved)) { $UnusedListStreamFiles.Add($Item) }
                # One that cannot be renamed stays folded, so the clean-run clean-up tries it again.
                $NotMovedFiles = @($FoldedStreamFiles | Where-Object { $null -ne $_ -and @($Untracked.NotMoved) -contains $_.FullName })
                $FoldedStreamFiles = @(foreach ($StreamFile in @($FoldedStreamFiles | Where-Object { $null -ne $_ -and @($Untracked.Left) -contains $_.FullName }))
                    {
                        try { Remove-Item -LiteralPath $StreamFile.FullName -Force -ErrorAction Stop }
                        catch { Write-Host ("WARNING: Could not remove the per-stream state file {0}: {1}. Its records are saved; a later run removes it." -f $StreamFile.Name, $_.Exception.Message) -ForegroundColor Yellow }
                        if (Test-Path -LiteralPath $StreamFile.FullName) { $StreamFile }
                    }) + $NotMovedFiles
            }
        }
    }
}
else
{
    # Stale: see above. This run collects every subscription, but it can stop
    # before it reaches one (an access or consumption check, Ctrl+C), and it
    # adds to the unified file rather than starting it again: so each retry
    # entry a stale file holds is merged into the unified file first, as at the
    # start of -Resume (the newer entry wins, so its count and reason are kept,
    # and it ends the completion an older run recorded), and -Resume or
    # -ResumeFailedOnly still collects that subscription. A stale file that
    # cannot be read is moved aside (Move-UnreadableStreamStateFile), as at the
    # start of -Resume. A file that cannot be moved aside or removed, or a
    # state that cannot be saved, stops the run. While the unfinished run is held
    # ($EarlierRunHeld) the entries are merged in memory only and the files stay:
    # Start-RunCollection saves the one and removes the other.
    $StaleFailed = @()
    foreach ($StreamFile in @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope))
    {
        # A file that cannot be opened stops the run here too (Read-StreamResumeStateText).
        $StreamText = Read-StreamResumeStateText -Path $StreamFile.FullName
        try
        {
            $Obj = $StreamText | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $Obj -or $Obj -isnot [System.Management.Automation.PSCustomObject] -or -not $Obj.PSObject.Properties['Completed']) { throw 'the file is empty or is not a per-stream resume state' }
            if ($Obj.PSObject.Properties['FailedAttempts'] -and $null -ne $Obj.FailedAttempts) { if ($HideStoredReason) { Clear-RdaStoredReason -Entries $Obj.FailedAttempts }; $StaleFailed += @($Obj.FailedAttempts | Where-Object { $null -ne $_ }) }
        }
        catch
        {
            # Moved aside as at the start of -Resume (Move-UnreadableStreamStateFile):
            # its records are not used; one that cannot be moved aside stops the run.
            $Unreadable = Move-UnreadableStreamStateFile -File $StreamFile
            if ($Unreadable.NotMoved)
            {
                Write-Host ("ERROR: Could not read the per-stream resume state file {0} of an earlier run, and could not move it aside: {1}. Rename or delete it, then run again. Nothing was collected (exit 1)." -f $StreamFile.FullName, $Unreadable.Reason) -ForegroundColor Red
                Exit-Wrapper -Code 1
            }
            $UnreadableStreamFiles = @(@($UnreadableStreamFiles | Where-Object { $null -ne $_ }) + $Unreadable)
            continue
        }
    }
    $StaleFailed = @($StaleFailed | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) })
    if ($StaleFailed.Count -gt 0)
    {
        $StaleFailedIds = @($StaleFailed | ForEach-Object { [string]$_.Id } | Sort-Object -Unique)
        $CompletedIds = @($CompletedIds | Where-Object { $StaleFailedIds -notcontains [string]$_ })
        $CompletedReports = @($CompletedReports | Where-Object { $null -ne $_ -and $StaleFailedIds -notcontains [string]$_.Id })
        # The most failed runs win, as in the -Resume fold.
        $FailedAttempts = Merge-RecoveredFailedAttempts -ExistingFailedAttempts $FailedAttempts -RecoveredFailedAttempts $StaleFailed -CompletedIds $CompletedIds
        # A new run holds no completed list and a record it has not written yet
        # (Write-StartOfRunId): only the retry entries are merged into the state
        # on disk, so a stop before collecting keeps the earlier run's completed
        # list, reports and run record.
        $StaleSave = @{ Ids = $CompletedIds; Reports = $CompletedReports }
        if ($RunRecord.NewRun)
        {
            $StaleSave = @{
                Ids           = @(Get-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope | Where-Object { $_ -and $StaleFailedIds -notcontains [string]$_ })
                Reports       = @(Get-CompletedReports -Path $ResumeStateFile -Tenant $ResumeScope | Where-Object { $null -ne $_ -and $StaleFailedIds -notcontains [string]$_.Id })
                KeepStoredRun = $true
            }
        }
        Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -FailedAttempts $FailedAttempts @StaleSave
        $StaleSave.Remove('KeepStoredRun')
        if (-not $EarlierRunHeld -and -not (Test-ResumeStateSaved -Path $ResumeStateFile -Tenant $ResumeScope -FailedAttempts $FailedAttempts @StaleSave))
        {
            Write-Host ("ERROR: The resume state file {0} could not be written with the retry entries of the per-stream files of an earlier run, so they are kept. Free disk space or fix the folder, then run again. Nothing was collected (exit 1)." -f $ResumeStateFile) -ForegroundColor Red
            Exit-Wrapper -Code 1
        }
    }
    foreach ($StreamFile in @(if (-not $EarlierRunHeld) { Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope }))
    {
        try { Remove-Item -LiteralPath $StreamFile.FullName -Force -ErrorAction Stop }
        catch
        {
            # Left, a later -Resume would fold its old records in.
            Write-Host ("ERROR: Could not remove the per-stream resume state file {0} of an earlier run: {1}. Remove it, then run again. Nothing was collected (exit 1)." -f $StreamFile.FullName, $_.Exception.Message) -ForegroundColor Red
            Exit-Wrapper -Code 1
        }
    }
}

if ($Resume)
{
    # A state file written by a version without CompletedReports records no report
    # zip for its completed subscriptions, so none of them could be carried into
    # this run's consolidated zip. Collect those again instead of skipping them;
    # this run saves their records, so the next -Resume skips them as usual.
    $RecollectIds = @()
    # @(): an empty list assigned from the if/else above reads as $null.
    if (@($IdsWithoutReports).Count -gt 0)
    {
        $RecordedReports = Get-LatestCompletedReports -Reports $CompletedReports
        $RecollectIds = @($IdsWithoutReports | Where-Object { -not $RecordedReports.ContainsKey([string]$_) })
        $CompletedIds = @($CompletedIds | Where-Object { $RecollectIds -notcontains $_ })
    }
    if ($RecollectIds.Count -gt 0)
    {
        Write-Host ("Resume mode: the resume state was written by an older version, so {0} subscription(s) will be collected again for the bundle to hold their reports." -f $RecollectIds.Count) -ForegroundColor Cyan
    }
    if ($CompletedIds.Count -gt 0)
    {
        Write-Host ("Resume mode: {0} previously completed subscription(s) will be skipped." -f $CompletedIds.Count) -ForegroundColor Cyan
    }
    elseif ($RecollectIds.Count -eq 0 -and -not (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf))
    {
        Write-Host "Resume mode: no previous state found; processing all subscriptions." -ForegroundColor Cyan
    }
}
elseif ($ResumeFailedOnly)
{
    # Only while the file is there: a run that read the per-stream state files of an unfinished run and could
    # not write the resume state file holds completed subscriptions too.
    if ($CompletedIds.Count -gt 0 -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf))
    {
        Write-Host ("Note: resume state file exists at {0} ({1} previously completed). Pass -Resume to skip them." -f $ResumeStateFile, $CompletedIds.Count) -ForegroundColor Yellow
    }
}

# The start line of a run that continues the unfinished run: when it started,
# how many of the subscriptions in scope are done and past the retry limit, and
# its settings (Get-RunContinueLine). A new run said so above.
if ($RunStart.Mode -eq 'Continue' -and $RunStart.Reason -ne 'wrong-shape' -and -not ($ResumeFailedOnly -and $WrongShapeStateFiles.Count -gt 0))
{
    $InScopeIds = @($Subscriptions | ForEach-Object { [string]$_.Id })
    $DoneCount = @($InScopeIds | Where-Object { $CompletedIds -contains $_ }).Count
    $PastLimitCount = @(Get-RetryLimitedAttempts -FailedAttempts $FailedAttempts | Where-Object { $InScopeIds -contains [string]$_.Id }).Count
    Write-Host (Get-RunContinueLine -Info $StoredRun -Settings $RunDataSettings -Done $DoneCount -Total $InScopeIds.Count -PastRetryLimit $PastLimitCount -ResumeFailedOnly:$ResumeFailedOnly) -ForegroundColor Cyan
}

# A -Resume run that moved the resume state file aside says what it uses
# instead: nothing (it starts fresh), or only per-stream state folded in above.
if ($Resume -and -not $ResumeFailedOnly -and @($WrongShapeStateFiles | Where-Object { $_.Kind -eq 'Main' }).Count -gt 0)
{
    Write-WrongShapeResumeLine -UsesStreamState (@($CompletedIds | Where-Object { $_ }).Count -gt 0 -or @($FailedAttempts | Where-Object { $_ }).Count -gt 0)
}

# -ResumeFailedOnly retries only the retry list. A state file moved aside above
# for its shape took its part of that list with it, so the list is not complete:
# stop before any work, rather than retry part of it or exit 0 with nothing done.
if ($ResumeFailedOnly -and $WrongShapeStateFiles.Count -gt 0)
{
    Write-Host "ResumeFailedOnly: stopped before retrying anything (exit 1). The retry list is not complete: a resume state file was not the right shape (see the warning above)." -ForegroundColor Red
    foreach ($File in $WrongShapeStateFiles)
    {
        Write-Host ("  {0}: moved aside to {1}; its records are not used." -f $File.Name, $File.MovedTo) -ForegroundColor Yellow
    }
    Write-Host "  Next: run the same command without -ResumeFailedOnly, with -Resume. It collects every subscription the remaining state does not list as completed." -ForegroundColor Yellow
    Exit-Wrapper -Code 1
}

# -ResumeFailedOnly narrows the eligible-subscription list to only those that
# have a FailedAttempts entry from a prior run. This is the targeted-retry
# workflow: a run had a handful of failures, the operator wants to re-run
# JUST those instead of walking the whole tenant again with -Resume.
#
# Filter happens here, BEFORE the -Resume "skip completed" check below, because
# in failed-only mode the resume list is the authority on what to do; the
# completed list is only checked to defend against a sub that succeeded on a
# previous retry but whose FailedAttempts entry was not yet pruned (shouldn't
# happen if the catch/success paths are correct, but cheap to defend).
# A retry-list entry for a subscription the signed-in identity no longer sees
# at all (deleted, moved to another tenant) can never be retried or counted, so
# it would keep the resume state forever. Every run drops it, with or without
# -Resume (a run without it reads and writes the same retry list), before the
# entries past the retry limit are worked out, so a gone one is never owed.
# The same for one this run leaves out of scope: a subscription that is not
# enabled, without -IncludeDisabled. No run with these settings can retry it
# (a run that continues this one must keep them), and a new run keeps the retry
# list, so its entry would keep the state on every run; the line names the
# command that collects it. A disabled subscription is still listed by
# Get-AzSubscription, so -IncludeDisabled retries it. A listing that came back
# with warnings or errors can leave out a subscription that is only hidden for
# now, so then no entry is dropped for not being listed, and the warnings and
# errors are printed; one listed as not enabled is still taken off.
$DroppedGoneEntries = $false
$KeptNotListedIds = @()
# The ids dropped here, kept out of the per-stream records merged later too.
$GoneIds = @()
# The warnings and errors of the listing, each once; none when it came back clean.
$ListingProblems = @(@($SubWarnings) + @($SubErrors) | Where-Object { $_ } | ForEach-Object {
        $Text = if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } elseif ($_ -is [System.Management.Automation.WarningRecord]) { $_.Message } else { [string]$_ }
        # An Az notice of a coming breaking change says nothing about the
        # list, so it does not hold back a drop.
        if ($_ -isnot [System.Management.Automation.ErrorRecord] -and [string]$Text -match '(?i)breaking change') { return }
        # The first line, at most 300 characters: what to fix, not the whole record.
        $Line = @((Hide-RdaProxySignIn -Text ([string]$Text)) -split "`r?`n" | Where-Object { $_.Trim() })[0]
        if ($null -eq $Line) { $Line = '' }
        # Before the cut: half a name is no name the filter of a -Obfuscate run knows.
        $Line = Protect-RdaText -Text $Line
        if ($Line.Length -gt 300) { $Line = $Line.Substring(0, 300) + '...' }
        $Line.Trim()
    } | Where-Object { $_ } | Select-Object -Unique)
if (@($FailedAttempts | Where-Object { $null -ne $_ }).Count -gt 0)
{
    $VisibleIds = @($AllSubscriptions | ForEach-Object { [string]$_.Id })
    $InScopeIds = @($Subscriptions | ForEach-Object { [string]$_.Id })
    $GoneAttempts = @($FailedAttempts | Where-Object { $null -ne $_ -and $VisibleIds -notcontains [string]$_.Id })
    $OutOfScopeAttempts = @($FailedAttempts | Where-Object { $null -ne $_ -and $VisibleIds -contains [string]$_.Id -and $InScopeIds -notcontains [string]$_.Id })
    if ($GoneAttempts.Count -gt 0 -and $ListingProblems.Count -gt 0)
    {
        Write-Host ("Kept on the retry list: {0} subscription(s) not in the subscription list ({1}), because Get-AzSubscription returned warnings or errors, so the list may be incomplete:" -f $GoneAttempts.Count, (@($GoneAttempts | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id }) -join ', ')) -ForegroundColor Yellow
        foreach ($Problem in @($ListingProblems | Select-Object -First 5)) { Write-Host ("  - {0}" -f $Problem) -ForegroundColor Yellow }
        if ($ListingProblems.Count -gt 5) { Write-Host ("  - ... and {0} more" -f ($ListingProblems.Count - 5)) -ForegroundColor Yellow }
        $KeptNotListedIds = @($GoneAttempts | ForEach-Object { [string]$_.Id })
        $GoneAttempts = @()
    }
    if ($GoneAttempts.Count -gt 0 -or $OutOfScopeAttempts.Count -gt 0)
    {
        foreach ($Gone in $GoneAttempts)
        {
            Write-Host ("Dropped from the retry list: {0} ({1}) is no longer visible to the signed-in identity, so no run can retry it." -f $Gone.Name, $Gone.Id) -ForegroundColor Yellow
        }
        foreach ($Out in $OutOfScopeAttempts)
        {
            $SubState = [string](@($AllSubscriptions | Where-Object { [string]$_.Id -eq [string]$Out.Id })[0].State)
            Write-Host ("Taken off the retry list: {0} ({1}) is {2}, and this run leaves out subscriptions that are not enabled (no -IncludeDisabled), so no run with these settings can retry it. To collect it, {3}." -f $Out.Name, $Out.Id, $SubState, (Get-RunGoOnCommand -Switches '-IncludeDisabled' -StateKept $true -ResumeFailedOnly ([bool]$ResumeFailedOnly))) -ForegroundColor Yellow
        }
        $GoneIds = @(@($GoneAttempts) + @($OutOfScopeAttempts) | ForEach-Object { [string]$_.Id })
        $FailedAttempts = @($FailedAttempts | Where-Object { $null -ne $_ -and $GoneIds -notcontains [string]$_.Id })
        # The write carries this run's record ($RunRecord), a new run's included.
        Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
        $DroppedGoneEntries = $true
    }
}

# A subscription the resume state records only as skipped by the access check
# as not readable ($NotReadableIds, on no retry list) that the listing does not
# show is taken off that record with a line, also when the listing came back
# with warnings or errors (the line says so): the record only says that an
# earlier run skipped it, so a later run that lists it treats it as any
# subscription no run has collected. One still on the retry list stays on
# the record as long as its entry is kept.
$ListedIds = @($AllSubscriptions | ForEach-Object { [string]$_.Id })
$OnRetryIds = @($FailedAttempts | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
$GoneNotReadable = @($NotReadableIds | Where-Object { $_ -and $ListedIds -notcontains [string]$_ -and $OnRetryIds -notcontains [string]$_ } | ForEach-Object { [string]$_ })
if ($GoneNotReadable.Count -gt 0)
{
    foreach ($Gone in $GoneNotReadable)
    {
        if ($ListingProblems.Count -gt 0) { Write-Host ("Dropped from the list of subscriptions skipped as not readable: {0} is not in this run's subscription listing, and Get-AzSubscription returned warnings or errors, so the listing may be incomplete. A later run that lists it treats it as any subscription no run has collected." -f $Gone) -ForegroundColor Yellow }
        else { Write-Host ("Dropped from the list of subscriptions skipped as not readable: {0} is no longer visible to the signed-in identity, so no run can check it again." -f $Gone) -ForegroundColor Yellow }
    }
    # The warnings and errors of the listing, as under the line of the entries kept on the retry list (which
    # printed them already when it printed).
    if ($ListingProblems.Count -gt 0 -and $KeptNotListedIds.Count -eq 0)
    {
        foreach ($Problem in @($ListingProblems | Select-Object -First 5)) { Write-Host ("  - {0}" -f $Problem) -ForegroundColor Yellow }
        if ($ListingProblems.Count -gt 5) { Write-Host ("  - ... and {0} more" -f ($ListingProblems.Count - 5)) -ForegroundColor Yellow }
    }
    $NotReadableIds = @($NotReadableIds | Where-Object { $_ -and $GoneNotReadable -notcontains [string]$_ })
    # The write carries this run's record ($RunRecord), a new run's included. A write that fails is named by
    # the early end of a -ResumeFailedOnly run, as for a retry entry dropped above ($DroppedGoneEntries).
    Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -NotReadable $NotReadableIds
    $DroppedGoneEntries = $true
}

# Every subscription this run answers for, before any is left out: at the end each must have an outcome (see
# $NoOutcome). A name of its own: under pwsh -File the inner script replaces $Subscriptions.
$ScopeSubscriptions = @($Subscriptions)

if ($ResumeFailedOnly)
{
    if ($FailedAttempts.Count -eq 0)
    {
        Write-Host "ResumeFailedOnly: no failed subscriptions in resume state. Nothing to retry." -ForegroundColor Green
        if (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) { Write-Host ("If you expected failures here, verify {0} has a non-empty FailedAttempts array." -f $ResumeStateFile) -ForegroundColor DarkGray }
        # After an interrupted run the state still lists what completed, so name
        # the subscriptions it never reached. Without a state file (a clean run
        # deleted it) there is nothing to name.
        # Exit 2 while that list is not empty: work remains that this mode does
        # not do, so the run is not reported as a success (a -Resume collects it).
        # The state file is kept until a run ends clean, so while it is there
        # with every subscription completed, that run has not ended clean: its
        # consolidated zip is owed (it was lost, never built, or the run was
        # ended before it), and this mode does not build one. Exit 2 then too;
        # exit 0 only when there is no state file left and no save of the state
        # failed, so nothing is owed.
        # A save of the resume state that failed in this run, with no later save
        # that worked and no state file there ($StateNotSaved): the run read the
        # per-stream state files of an unfinished run and could not write the
        # resume state file, so the state it holds is in no such file. It names
        # the subscriptions no run has reached as well, and ends with exit 2.
        $NotReachedIds = @()
        $StateKept = Test-Path -LiteralPath $ResumeStateFile -PathType Leaf
        $StateNotSaved = $ResumeStateSaveFailed -and -not $StateKept
        if ($StateKept -or $StateNotSaved)
        {
            $NotReached = @(Get-NotCollectedSubscriptions -Eligible $Subscriptions -CompletedIds $CompletedIds -NotReadableIds $NotReadableIds)
            $NotReachedIds = @($NotReached | Where-Object { $null -ne $_ })
            Write-NotCollectedSummary -NotCollected $NotReached -ResumeStateFile $ResumeStateFile -StateNotSaved:$StateNotSaved
            if ($NotReachedIds.Count -eq 0 -and $StateKept)
            {
                Write-Host ("Not finished: the run has not ended clean (the resume state file {0} is kept), so its consolidated zip is owed. This mode retries only the retry list and does not build one." -f $ResumeStateFile) -ForegroundColor Yellow
                # Which run comes next: one without either switch starts a new run
                # when the unfinished run is past -ResumeMaxAgeDays (or its start
                # time cannot be read or is more than a day ahead), so then -Resume.
                # What it collects again: the completed subscriptions whose report the state does not
                # record (a file written by an earlier version) cannot be carried.
                # What a run that continues this one does with each completed
                # subscription: carries its report when the state records one;
                # collects it again when the state was written by an earlier
                # version without report records ($IdsWithoutReports); otherwise
                # it cannot carry it and ends with exit 2, so the way on is a
                # new run. Which run continues: one without either switch, or
                # -Resume past -ResumeMaxAgeDays or with a start time that cannot
                # be read or is more than a day ahead (a run without either switch would start a
                # new run then).
                $Recorded = Get-LatestCompletedReports -Reports $CompletedReports
                $NoRecord = @($CompletedIds | Where-Object { $_ -and -not $Recorded.ContainsKey([string]$_) })
                $Recollect = @($NoRecord | Where-Object { @($IdsWithoutReports) -contains $_ })
                $Uncarried = @($NoRecord | Where-Object { @($IdsWithoutReports) -notcontains $_ })
                $Aged = $null -ne $StoredRun -and $RunStart.Reason -notin 'legacy', 'stream-only' -and $null -ne (Get-ResumeRunAgeProblem -Info $StoredRun -MaxAgeDays $ResumeMaxAgeDays)
                if ($Uncarried.Count -gt 0)
                {
                    Write-Host ("  Next: {0}. The resume state records no report for {1} completed subscription(s), so a run that continues this one stops with exit 2 before the consolidated zip and puts them back on the retry list, and the run after it collects only them; a new run collects every subscription again." -f (Get-RunGoOnCommand -StateKept $true -ResumeFailedOnly $true), $Uncarried.Count) -ForegroundColor Yellow
                }
                else
                {
                    $NextRun = if ($Aged) { 'run the same command without -ResumeFailedOnly, with -Resume (the unfinished run is past -ResumeMaxAgeDays, or its start time cannot be read or is more than a day ahead, so a run without either switch would start a new run)' } else { 'run the same command without -ResumeFailedOnly' }
                    $Effect = if ($Recollect.Count -gt 0) { 'It collects again the {0} subscription(s) whose report the resume state does not record (it was written by an earlier version), puts every report into a new consolidated zip and clears the state once it ends clean.' -f $Recollect.Count } else { 'It collects no completed subscription again, puts their reports into a new consolidated zip and clears the state once it ends clean.' }
                    Write-Host ("  Next: {0}. {1}" -f $NextRun, $Effect) -ForegroundColor Yellow
                }
            }
        }
        # A drop above (of either list) that did not reach a save leaves the dropped entries in
        # the file, and every later -ResumeFailedOnly run would drop them again:
        # say so, with the way out. The state is kept either way (exit 2 above).
        $DropNotSaved = $DroppedGoneEntries -and $ResumeStateSaveFailed -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf)
        if ($DropNotSaved)
        {
            $StateLeaf = Split-Path -Path $ResumeStateFile -Leaf
            Write-Host ("ERROR: The resume state file {0} could not be written, so it still lists the entries dropped above, and every -ResumeFailedOnly run would drop them again. Fix the cause (for example, free up disk space), then run again, or delete the resume state files {1} and {2} in the inventory folder to start over." -f $ResumeStateFile, $StateLeaf, ($StateLeaf -replace '\.json$', '-stream-*.json')) -ForegroundColor Red
        }
        # The line a run that retried its list ends with while it names one under Not Collected.
        if ($NotReachedIds.Count -gt 0) { Write-Host ('Exit code 2: {0} subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list.' -f $NotReachedIds.Count) -ForegroundColor Yellow }
        # The other causes of exit 2 here, one line each, as at the end of a run.
        elseif ($StateKept) { Write-Host 'Exit code 2: the run has not ended clean, so its consolidated zip is owed (see Not finished above); this mode does not build one.' -ForegroundColor Yellow }
        if ($DropNotSaved) { Write-Host 'Exit code 2: the resume state file could not be written, so it still lists the entries dropped above (see the ERROR above).' -ForegroundColor Yellow }
        if ($UnreadableStreamFiles.Count -gt 0) { Write-Host ('Exit code 2: {0} per-stream resume state file(s) could not be read, so the records they hold were not used.' -f $UnreadableStreamFiles.Count) -ForegroundColor Yellow }
        # A save of the resume state that failed, with no later save that worked and no state file there.
        if ($StateNotSaved) { Write-Host 'Exit code 2: a save of the resume state failed in this run and no later save worked (see the WARNING above); this mode builds no consolidated zip.' -ForegroundColor Yellow }
        # A per-stream state file that could not be read may hold failures
        # (named above): the run is not clean while it is there. Nor is a run
        # whose last save of the resume state failed.
        Exit-Wrapper -Code $(if ($StateKept -or $UnreadableStreamFiles.Count -gt 0 -or $DropNotSaved -or $ResumeStateSaveFailed) { 2 } else { 0 })
    }
    $FailedIds = @($FailedAttempts | ForEach-Object { $_.Id })
    $BeforeCount = $Subscriptions.Count
    # Kept for the resume-state cleanup at the end, which names any of these that
    # no run has completed. Copied here because in the sequential path the inner
    # script can replace $Subscriptions.
    $EligibleBeforeRetryFilter = @($Subscriptions)
    $Subscriptions = @($Subscriptions | Where-Object { $FailedIds -contains $_.Id })
    Write-Host ("ResumeFailedOnly: filtered to {0} previously-failed subscription(s) (was {1})." -f $Subscriptions.Count, $BeforeCount) -ForegroundColor Cyan
    if ($Subscriptions.Count -eq 0)
    {
        # Entries of subscriptions that are gone or not enabled were taken off
        # the retry list above, so the entries left are those a subscription
        # list with warnings or errors left out (kept above, $KeptNotListedIds).
        # The retry list still holds them (the state is kept), so this is not a
        # success: exit 2. Name the way on, as the not-listed advice of the
        # retry-limit summary does, instead of silently processing nothing.
        $NextRun = if (@(Get-RetryLimitedAttempts -FailedAttempts $FailedAttempts).Count -gt 0) { Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $RetryCommandSettings } else { Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings }
        Write-Host ("WARNING: FailedAttempts list contained IDs but none are visible in the current subscription set, so nothing is retried. When the subscription list came back with warnings or errors (printed above), fix those until 'Get-AzSubscription -TenantId {0}' lists the tenant without them, then run: {1}. If they are gone for good, delete the resume state files {2} in the inventory folder to drop them; that also forgets every completion and other retry entry; then run the same command without -ResumeFailedOnly: it starts a new run that collects every subscription." -f $TenantID, $NextRun, (Get-ResumeStateFileNames -Scope $ResumeScope)) -ForegroundColor Yellow
        Write-Host ('Exit code 2: none of the {0} subscription(s) on the retry list is in the current subscription set (see the WARNING above), so nothing was retried and the resume state is kept.' -f $FailedAttempts.Count) -ForegroundColor Yellow
        Exit-Wrapper -Code 2
    }
}

# A subscription past the retry limit (Get-RetryLimitedAttempts) is not
# collected by a run that continues the unfinished run (with or without -Resume)
# or by -ResumeFailedOnly, unless the run has -RetryLimitReached; a new run
# still collects it. Its entry stays on the retry list, so the summary keeps
# listing it as incomplete and the count goes on if a later run fails it again.
# So -RetryLimitReached never loops by itself: each run that collects such a
# subscription again is one the user started with it.
$SkippedForRetryLimit = @()
if (($Resume -or $ResumeFailedOnly) -and @($FailedAttempts | Where-Object { $null -ne $_ }).Count -gt 0)
{
    $EligibleIds = @($Subscriptions | ForEach-Object { [string]$_.Id })
    $SkippedForRetryLimit = @(Get-RetryLimitedAttempts -FailedAttempts $FailedAttempts | Where-Object { $EligibleIds -contains [string]$_.Id })
    if ($RetryLimitReached)
    {
        foreach ($Limited in $SkippedForRetryLimit)
        {
            Write-Host ("Past the retry limit, in this run's scope (-RetryLimitReached): {0} ({1}) failed {2} runs in a row; last reason: {3}." -f $Limited.Name, $Limited.Id, (Get-FailedAttemptCount -Entry $Limited), $Limited.Reason) -ForegroundColor Cyan
        }
        $SkippedForRetryLimit = @()
    }
    foreach ($Limited in $SkippedForRetryLimit)
    {
        Write-Host ("Not retried: {0} ({1}) failed {2} runs in a row; last reason: {3}. A run that continues this one, with or without -Resume, does not collect it without -RetryLimitReached; to try it again, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed), or start a new run with -Fresh (it collects everything this run covers again)." -f $Limited.Name, $Limited.Id, (Get-FailedAttemptCount -Entry $Limited), $Limited.Reason) -ForegroundColor Yellow
    }
    if ($SkippedForRetryLimit.Count -gt 0)
    {
        $SkippedLimitIds = @($SkippedForRetryLimit | ForEach-Object { [string]$_.Id })
        $Subscriptions = @($Subscriptions | Where-Object { $SkippedLimitIds -notcontains [string]$_.Id })
        if ($ResumeFailedOnly -and $Subscriptions.Count -eq 0)
        {
            Write-Host "ResumeFailedOnly: nothing left to retry; the subscriptions on the retry list are past the retry limit (named above)." -ForegroundColor Green
            # As when the retry list is empty: name the subscriptions no run has
            # reached. Those past the limit are on the retry list, so not among them.
            $LimitNotCollected = @(Get-NotCollectedSubscriptions -Eligible $EligibleBeforeRetryFilter -CompletedIds $CompletedIds -RetryIds @($FailedAttempts | Where-Object { $_ } | ForEach-Object { [string]$_.Id }) -NotReadableIds $NotReadableIds | Where-Object { $null -ne $_ })
            Write-NotCollectedSummary -NotCollected $LimitNotCollected -ResumeStateFile $ResumeStateFile
            # Their reports are missing, so exit 2 (the advice above says how to
            # try them again); the state is kept, so the limit is not forgotten.
            Write-Host ('Exit code 2: {0} subscription(s) on the retry list are past the retry limit and were not retried (see Not retried above).' -f $SkippedForRetryLimit.Count) -ForegroundColor Yellow
            if ($LimitNotCollected.Count -gt 0) { Write-Host ('Exit code 2: {0} subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list.' -f $LimitNotCollected.Count) -ForegroundColor Yellow }
            Exit-Wrapper -Code 2
        }
    }
}

# ---------------------------------------------------------------------------
# Up-front role check. Before ANY per-subscription work, verify from the
# signed-in identity's roles that it can read every in-scope subscription
# (Test-SubscriptionRoleAccessAll in Functions/Common.Functions.ps1: its role
# assignments and Azure's caller-permissions answer, combined). Azure Resource
# Graph returns 0 rows (not a 403) for a subscription the identity cannot read,
# so a permission gap is otherwise invisible until the report comes back
# silently missing subscriptions. A subscription that fails is skipped: it is
# listed with the reason and the fix right after the check, and again at the
# end of the run (Write-SkippedSubscriptionSummary). When none of the checked
# subscriptions is readable the run stops with exit 1. -AllowPartialAccess is
# accepted and changes nothing. On -Resume only the subscriptions this run will
# actually process (not already-completed ones) are checked; when the resume
# state records some subscriptions in scope as completed, the run does not
# stop even if none of the checked ones is readable: it skips them as above
# and finishes with nothing left to collect, with one stream (see
# $NothingLeftToCollect below). A subscription skipped because its check could
# not finish, or because the two answers disagree, also stays on the retry list
# (Add-RoleCheckRetryAttempts). Runs once in the parent, before
# the sequential/parallel split, so it gates both. The records
# are kept for the end-of-run 0-resource labels.
$AccessProbed = @()
$AccessDecision = $null
# The subscriptions this check put on the retry list, counted as a failed run
# once the run starts collecting (Add-RoleCheckRunCount, with Write-StartOfRunId).
$RoleCheckAdded = @()
$ScopeForProbe = if ($Resume) { @($Subscriptions | Where-Object { -not ($CompletedIds -contains $_.Id) }) } else { @($Subscriptions) }
# -ResumeFailedOnly collects only the retry list. A subscription an earlier run of this series skipped as not
# readable is on no list, so its role is checked here too: still not readable, it is skipped and named as in any
# run; readable, it is named under Not Collected (at the end, or before the stop below), and a run that continues
# this one without -ResumeFailedOnly collects it; one whose check gives no clear answer is skipped and named
# under Not Collected too. This run does not collect it, so it counts for no verdict of the
# check: the counts of the check's lines, the stop with exit code 1 and the retry list are of this run's own
# subscriptions ($OwnProbeIds).
$CompletedInScope = @($Subscriptions).Count - $ScopeForProbe.Count
$OwnProbeIds = @($ScopeForProbe | ForEach-Object { [string]$_.Id })
if ($ResumeFailedOnly) { $ScopeForProbe = @($ScopeForProbe) + @($EligibleBeforeRetryFilter | Where-Object { $null -ne $_ -and $NotReadableIds -contains [string]$_.Id -and $CompletedIds -notcontains [string]$_.Id -and $FailedIds -notcontains $_.Id }) }
if ($ScopeForProbe.Count -gt 0)
{
    Write-Host ("Verifying subscription access up front for {0} subscription(s)..." -f $OwnProbeIds.Count) -ForegroundColor Cyan
    $AccessProbed = @(Test-SubscriptionRoleAccessAll -Subscriptions $ScopeForProbe -IncludeUsage:(-not $SkipConsumption))
    # A check the network ended is no access verdict: the run stops here and its
    # resume state stays as it is on disk.
    if (Test-RdaNetworkDown)
    {
        Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red
        Exit-Wrapper -Code 1
    }
    # The subscriptions left out of the check are the completed ones (-Resume only).
    $AccessDecision = Resolve-AccessPreflight -Probed @($AccessProbed | Where-Object { $null -ne $_ -and $OwnProbeIds -contains [string]$_.Id }) -CompletedCount $CompletedInScope
    Write-AccessPreflightReport -Decision $AccessDecision -ScopeCount $OwnProbeIds.Count -Resume:$Resume -ResumeFailedOnly:$ResumeFailedOnly
    # A subscription skipped because the check could not finish, or because the
    # two answers disagree while a role change takes effect, stays on the retry
    # list, also when the run stops here, so the state is kept. Its failed run
    # is counted only when the run starts collecting (Add-RoleCheckRunCount), so
    # a start that stops while it sets up counts none, and the retry limit ends the
    # retries of one that fails every run unless a run has -RetryLimitReached
    # (Add-RoleCheckRetryAttempts). Only this run's own: one it checked but does
    # not collect is not put on it.
    $RoleCheckRetry = Add-RoleCheckRetryAttempts -FailedAttempts $FailedAttempts -CompletedIds $CompletedIds -Decision $AccessDecision
    $RoleCheckAdded = @($RoleCheckRetry.Added)
    # One it checked but does not collect that the check does not find readable is named in a block of its own,
    # so the counts of the lines above are of this run's own subscriptions. One with no read role is skipped, and
    # listed at the end of the run with the others. One whose check gave no clear answer may be readable, so it
    # is not listed as not readable: Not Collected names it (at the end, or before the stop below).
    $OtherSkipped = @($AccessProbed | Where-Object { $null -ne $_ -and $OwnProbeIds -notcontains [string]$_.Id -and $_.State -ne 'Readable' })
    if ($OtherSkipped.Count -gt 0)
    {
        Write-Host ("  Skipped by an earlier run and still not readable by the signed-in identity, or its role check gave no clear answer (this run does not collect them): {0}" -f $OtherSkipped.Count) -ForegroundColor Yellow
        foreach ($Other in $OtherSkipped) { Write-Host ("    - {0} ({1}) - {2}" -f $Other.Name, $Other.Id, $(if ([string]::IsNullOrEmpty([string]$Other.Reason)) { 'not readable' } else { [string]$Other.Reason })) -ForegroundColor Yellow }
        $null = Write-AccessRemedyLines -Inaccessible $OtherSkipped -Lead '  To include them:' -ReRun 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume' -Colour Yellow
        $OtherNoRole = @($OtherSkipped | Where-Object { @('Unknown', 'Disagree') -notcontains [string]$_.State })
        $AccessDecision.Inaccessible = @(@($AccessDecision.Inaccessible) + $OtherNoRole)
        $AccessDecision.InaccessibleIds = @(@($AccessDecision.InaccessibleIds) + @($OtherNoRole | ForEach-Object { $_.Id }))
    }
    # A subscription on the retry list that this check finds with no read role
    # is taken off it, as one with no read role is never put on it: no run can
    # retry it until the role is granted, and a retry entry would keep the
    # resume state, so every later run would continue this one and carry its
    # reports for as long as the role is missing. The run lists it with the
    # subscriptions skipped as not readable; once the role is granted, the next
    # run collects it. A new run that stops here takes nothing off: it collected
    # nothing, so it leaves the earlier run's state as it was (a later run checks
    # the role again).
    $NoRole = if ($RunRecord.NewRun -and $AccessDecision.ShouldBlock) { [pscustomobject]@{ Removed = @(); FailedAttempts = $RoleCheckRetry.FailedAttempts } } else { Remove-NoRoleRetryAttempts -FailedAttempts $RoleCheckRetry.FailedAttempts -Decision $AccessDecision }
    if ($NoRole.Removed.Count -gt 0) { $RoleCheckRetry.FailedAttempts = $NoRole.FailedAttempts }
    if ($RoleCheckRetry.Added.Count -gt 0 -or $NoRole.Removed.Count -gt 0)
    {
        $FailedAttempts = $RoleCheckRetry.FailedAttempts
        $CompletedIds = $RoleCheckRetry.CompletedIds
        # The write carries this run's record ($RunRecord), a new run's included.
        Update-ResumeStateRetryList -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts
    }
    # Each entry taken off is named once the file no longer lists it: after the save above, at a stop after the
    # save of the stop below, and in a run that goes on once more after the save of the record of subscriptions
    # skipped as not readable, which writes the retry list too. A write that failed printed its WARNING and
    # left the entry in the file, so no line says it is off the list then. An entry is named at most once in a
    # run ($TakenOffNamed). While the unfinished run is held ($EarlierRunHeld), this run's list is the one in memory.
    $TakenOffNamed = @{}
    $SayTakenOff = {
        if ($NoRole.Removed.Count -eq 0) { return }
        $StillListedIds = @(try
            {
                $Saved = if ($EarlierRunHeld) { [pscustomobject]@{ TenantID = $ResumeScope; FailedAttempts = @($FailedAttempts) } } else { Get-Content -LiteralPath $ResumeStateFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
                if ([string]$Saved.TenantID -ne $ResumeScope) { throw 'another key' }
                @($Saved.FailedAttempts) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id }
            }
            catch { $NoRole.Removed | ForEach-Object { [string]$_.Id } })
        foreach ($Entry in @($NoRole.Removed | Where-Object { $StillListedIds -notcontains [string]$_.Id -and -not $TakenOffNamed.ContainsKey([string]$_.Id) }))
        {
            Write-Host ("Taken off the retry list: {0} ({1}): the signed-in identity has no read role on it, so no run can retry it. {2} the role is granted, {3}." -f $Entry.Name, $Entry.Id, $(if ($AccessDecision.ShouldBlock) { 'Once' } else { 'It is listed with the subscriptions skipped as not readable; once' }), $(if ($ResumeFailedOnly) { 'the same command without -ResumeFailedOnly, with -Resume, collects it' } else { 'the next run collects it' })) -ForegroundColor Yellow
            $TakenOffNamed[[string]$Entry.Id] = $true
        }
    }
    if ($AccessDecision.ShouldBlock)
    {
        if ($ResumeFailedOnly)
        {
            # One this -ResumeFailedOnly run checked but does not collect, and did not find without a read role,
            # is taken off the record of subscriptions skipped as not readable and named, as at the end of a
            # run, so a later -ResumeFailedOnly run names it too.
            $StopNotCollected = @($ScopeForProbe | Where-Object { $null -ne $_ -and $OwnProbeIds -notcontains [string]$_.Id -and @($AccessDecision.InaccessibleIds) -notcontains $_.Id })
            if ($StopNotCollected.Count -gt 0)
            {
                $StopIds = @($StopNotCollected | ForEach-Object { [string]$_.Id })
                $RecordAtStop = @($NotReadableIds | Where-Object { $_ -and $StopIds -notcontains [string]$_ })
                # The write carries this run's record ($RunRecord).
                Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -NotReadable $RecordAtStop
            }
            & $SayTakenOff
            Write-NotCollectedSummary -NotCollected $StopNotCollected -ResumeStateFile $ResumeStateFile
        }
        else { & $SayTakenOff }
        Exit-Wrapper -Code 1
    }
    & $SayTakenOff
    if ($AccessDecision.Inaccessible.Count -gt 0)
    {
        $Subscriptions = @($Subscriptions | Where-Object { $AccessDecision.InaccessibleIds -notcontains $_.Id })
    }
}

# The retry-list entries this run does not collect: their subscription is not
# in its set after every start-up filter (for example a disabled subscription
# without -IncludeDisabled). While one is still on the retry list at the end,
# the run is not a success (exit 2). One the up-front role check skipped is not
# counted here: it stays on the retry list and is named under Pending Retries
# with the fix (Write-PendingRetrySkippedSummary).
$RunSubscriptionIds = @($Subscriptions | ForEach-Object { [string]$_.Id })
# Counted here for the summaries at the end. Under pwsh -File this script's top
# level is the global scope, so $Subscriptions is $Global:Subscriptions, which
# ResourceInventory.ps1 sets to every subscription of the tenant.
$EligibleCount = $RunSubscriptionIds.Count
# Only a subscription the tenant still lists counts: one that is gone cannot be
# collected by any run, so it would keep every run at exit 2.
$ListedSubscriptionIds = @($AllSubscriptions | ForEach-Object { [string]$_.Id })
# Retry-list entries of subscriptions this run's listing does not show: no run
# can collect them while it does not, so they are named apart (Not Listed), not
# as owed and not as pending.
$RetryNotListed = @($FailedAttempts | Where-Object { $null -ne $_ -and $ListedSubscriptionIds -notcontains [string]$_.Id })
$RoleCheckSkippedIds = @(if ($null -ne $AccessDecision) { @($AccessDecision.InaccessibleIds) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ } })
$RetryNotInRunIds = @($FailedAttempts | Where-Object { $null -ne $_ -and $RunSubscriptionIds -notcontains [string]$_.Id -and $ListedSubscriptionIds -contains [string]$_.Id -and $RoleCheckSkippedIds -notcontains [string]$_.Id } | ForEach-Object { [string]$_.Id })

# -UseBatchMetrics only: the metrics batch API needs the Microsoft.Insights
# resource provider registered on each subscription. Read its state on every
# subscription this run collects, and offer once to register it where it is
# missing (Invoke-RdaInsightsProviderPreflight). Nothing is registered without
# a "y"; a subscription left unregistered has its metrics collected with one
# request per resource, so the run goes on either way.
# The subscriptions left unregistered are handed to every inner run, which keeps
# them on the per-resource path for this whole run, even if the provider gets
# registered meanwhile; the next run reads the state again.
$MetricsBatchPerCallIds = @()
$InsightsScope = @($RunSubscriptionIds | Where-Object { -not ($Resume -and $CompletedIds -contains $_) })
if ($UseBatchMetrics -and -not $SkipMetrics -and $InsightsScope.Count -gt 0)
{
    $MetricsBatchPerCallIds = @((Invoke-RdaInsightsProviderPreflight -SubscriptionIds $InsightsScope).NotRegistered)
}

# ---------------------------------------------------------------------------
# Up-front consumption data check. Consumption was REQUESTED unless
# -SkipConsumption was passed, and a run without usage values writes a report with no
# usage data, so before any inventory or metrics work every subscription
# this run will process must return at least one usage row with a quantity
# above zero for the billing phase's own window (Invoke-ConsumptionDataCheck in
# Functions/Common.Functions.ps1). Zero rows, all-zero rows, a permission
# error, or an error that persists after retries stops the run with exit 1,
# listing every failing subscription and the fix. Subscriptions with no
# resources in Resource Graph are not checked (no usage to read).
#
# Runs AFTER the role check above, so a failure here is about consumption
# data, not about reading the subscription; on a refusal the role check's usage
# verdict for each failing subscription is printed with the fix
# (Write-UsageRoleReport). The role check records are passed in: a
# subscription that returns no usage above zero passes with a warning
# (outcome NoUsage, listed again in the summary) only when its role
# assignments AND Azure's caller permissions both grant the usage permission
# at the subscription or above; otherwise it stops the run as above.
# Subscriptions the role check skipped are not checked. On -Resume only the
# subscriptions this run will process are checked.
#
# The window is computed once, at the start of the run, and passed to every ResourceInventory.ps1
# this run starts (-ConsumptionWindowStart/-ConsumptionWindowEnd in
# $InventoryPassthrough and the parallel workers' arguments), so a
# subscription collected after midnight still collects the window checked
# here.
# A run that continues an unfinished run uses the cost window that run recorded
# at its start, so one consolidated zip has one cost window even when the run
# is continued on a later day. A file that holds none this run can use (written
# before runs recorded it, or not two dates) gets today's, recorded for the runs
# after this one; the line says so. A file that was not the right shape was
# moved aside above, and the run uses today's window, as -Resume did.
if ($ContinuesRecord)
{
    if ($null -ne $StoredRun.Window)
    {
        Write-Host ("Cost window: {0}, recorded when the run started." -f (Format-ConsumptionWindow -Window $ConsumptionWindow)) -ForegroundColor DarkGray
    }
    else
    {
        Write-Host ("WARNING: The resume state file holds no cost window this run can use ({0}), so this run uses today's: {1}. Subscriptions collected earlier in the run may cover other days." -f $StoredRun.WindowProblem, (Format-ConsumptionWindow -Window $ConsumptionWindow)) -ForegroundColor Yellow
    }
}
$ConsumptionCheck = $null
$ConsumptionCheckScope = if ($Resume) { @($Subscriptions | Where-Object { -not ($CompletedIds -contains $_.Id) }) } else { @($Subscriptions) }
if (-not $SkipConsumption -and $ConsumptionCheckScope.Count -gt 0)
{
    $ConsumptionCheck = Invoke-ConsumptionDataCheck -Subscriptions $ConsumptionCheckScope -RoleCheck $AccessProbed -Window $ConsumptionWindow
    if (Test-RdaNetworkDown)
    {
        Write-Host (Get-RdaUpFrontNetworkStopLine) -ForegroundColor Red
        Exit-Wrapper -Code 1
    }
    $ConsumptionReportArgs = @{ Result = $ConsumptionCheck }
    # The run stops here, so the resume state file stays as it is on disk now:
    # with one there, the next run would continue it with its settings
    # (Get-RunGoOnCommand).
    $StateLeft = (-not [string]::IsNullOrEmpty([string]$ResumeStateFile)) -and [bool](Test-Path -LiteralPath $ResumeStateFile -PathType Leaf)
    $SkipHow = Get-RunGoOnCommand -Switches '-SkipConsumption' -StateKept ([bool]$StateLeft) -ResumeFailedOnly ([bool]$ResumeFailedOnly)
    $ConsumptionReportArgs.SkipConsumptionLine = if ($StateLeft) { '  3. Or {0} to inventory without consumption data: the resume state file {1} is kept, and a run that continues it keeps its settings.' -f $SkipHow, (Split-Path -Path $ResumeStateFile -Leaf) } else { '  3. Or {0} to inventory without consumption data.' -f $SkipHow }
    Write-ConsumptionDataCheckReport @ConsumptionReportArgs
    Write-UsageRoleReport -ConsumptionResult $ConsumptionCheck -RoleCheck $AccessProbed
    if ($ConsumptionCheck.ShouldBlock)
    {
        Exit-Wrapper -Code 1
    }
    # Asked here once: the ResourceInventory.ps1 runs of this run do not ask again.
    Write-MarketplaceRightReport -Subscriptions $ConsumptionCheckScope -Window $ConsumptionWindow
}

# Keep the subscriptions the access check above skipped as not readable in the
# resume state, so a later -ResumeFailedOnly run does not name them as never
# collected (the run that skipped them lists them). A subscription this run did
# not check keeps the earlier answer. The state is written only when the list
# changed, or when an entry the role check took off the retry list is still in
# the file (the save of the role check failed, so no line has named it yet):
# this save writes the retry list too.
if ($ScopeForProbe.Count -gt 0)
{
    $NotReadableBefore = (@($NotReadableIds | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique) -join ',')
    $CheckedIds = @($ScopeForProbe | ForEach-Object { [string]$_.Id })
    $SkippedNotReadable = @(if ($null -ne $AccessDecision) { @($AccessDecision.InaccessibleIds) | Where-Object { $_ } })
    $NotReadableIds = @(@($NotReadableIds | Where-Object { $_ -and $CheckedIds -notcontains [string]$_ }) + $SkippedNotReadable | ForEach-Object { [string]$_ } | Sort-Object -Unique)
    $TakenOffNotNamed = @($NoRole.Removed | Where-Object { $null -ne $_ -and -not $TakenOffNamed.ContainsKey([string]$_.Id) }).Count -gt 0
    if (($NotReadableIds -join ',') -ne $NotReadableBefore -or $TakenOffNotNamed)
    {
        # The write carries this run's record ($RunRecord).
        Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -NotReadable $NotReadableIds
        # This save writes the retry list too: an entry the role check took off that its own save could not
        # take out of the file is named now.
        if ($NoRole.Removed.Count -gt 0) { & $SayTakenOff }
    }
}

# ---------------------------------------------------------------------------
# Auto-tune parallelism to the host (dummy-proof defaults).
#
# When the operator does not pass -ParallelStreams / -ConcurrencyLimit, size them
# from the detected CPU/RAM so an out-of-the-box run does the sensible thing on
# this machine - e.g. a small 2 vCPU / 4 GB box runs sequentially, which is
# faster there than two streams fighting over the cores. Advanced users keep
# full control: any value passed explicitly is honored as-is and only the omitted
# one is auto-filled. $PSBoundParameters is a reliable "did the operator set
# this?" test here because the PS7 relaunch above forwards only bound params.
# The existing clamp to the eligible subscription count still applies below.
$AutoTune = Get-RecommendedParallelism
$StreamsAuto = -not $PSBoundParameters.ContainsKey('ParallelStreams')
$ConcurrencyAuto = -not $PSBoundParameters.ContainsKey('ConcurrencyLimit')
if ($StreamsAuto) { $ParallelStreams = $AutoTune.Streams }
if ($ConcurrencyAuto) { $ConcurrencyLimit = $AutoTune.Concurrency }

$RamLabel = if ($AutoTune.RamGB -gt 0) { '{0} GB RAM' -f $AutoTune.RamGB } else { 'RAM undetected' }
$StreamsSrc = if ($StreamsAuto) { 'auto' } else { 'explicit' }
$ConcurrencySrc = if ($ConcurrencyAuto) { 'auto' } else { 'explicit' }
Write-Host ("Host: {0} vCPU / {1}." -f $AutoTune.VCpu, $RamLabel) -ForegroundColor DarkGray
# On -Resume with nothing left to collect (the role check skipped every
# subscription left to check, and the others were completed by an earlier
# run), use one stream: nothing is left to split across streams, and the
# sequential loop skips and carries the completed subscriptions. When this run
# clears the resume state, it also deletes the per-stream state files an
# interrupted parallel run left (see the clean-up below).
$NothingLeftToCollect = $Resume -and $null -ne $AccessDecision -and $AccessDecision.ReadableCount -eq 0 -and $AccessDecision.CompletedCount -gt 0
# The retry entries of this run's subscriptions whose last run did not start
# their stream because it could not load the Az.Accounts module or its Az
# context snapshot (marked NotCounted, see Add-FailedAttempt): that run is not
# counted toward the retry limit, so streams that fail the same way on every run
# would never end. One stream needs neither (the run collects in this process,
# which signed in), so this run uses one: each of them then completes, or fails
# a counted run.
$RunSubIds = @($Subscriptions | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
$SnapshotNotLoaded = @($FailedAttempts | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['NotCounted'] -and $_.NotCounted -eq $true -and $RunSubIds -contains [string]$_.Id })
if ($NothingLeftToCollect -and $ParallelStreams -gt 1)
{
    $StreamsAsked = if ($StreamsAuto) { 'the {0} chosen automatically' -f $ParallelStreams } else { 'the {0} passed' -f $ParallelStreams }
    Write-Host ("Parallelism: -ParallelStreams 1 (nothing is left to collect, so one stream instead of {0}), -ConcurrencyLimit {1} ({2})." -f $StreamsAsked, $ConcurrencyLimit, $ConcurrencySrc) -ForegroundColor DarkGray
    $ParallelStreams = 1
    $StreamsSrc = 'nothing left to collect'
}
elseif ($SnapshotNotLoaded.Count -gt 0 -and $ParallelStreams -gt 1)
{
    $StreamsAsked = if ($StreamsAuto) { 'the {0} chosen automatically' -f $ParallelStreams } else { 'the {0} passed' -f $ParallelStreams }
    Write-Host ("Parallelism: -ParallelStreams 1 (the last run's stream could not load the Az.Accounts module or its Az context snapshot for {0} subscription(s) on the retry list, so one stream instead of {1}; this covers all of this run's subscriptions, also when -ParallelStreams was passed, because one stream needs neither), -ConcurrencyLimit {2} ({3})." -f $SnapshotNotLoaded.Count, $StreamsAsked, $ConcurrencyLimit, $ConcurrencySrc) -ForegroundColor DarkGray
    $ParallelStreams = 1
    $StreamsSrc = 'snapshot not loaded on the last run'
}
else
{
    Write-Host ("Parallelism: -ParallelStreams {0} ({1}), -ConcurrencyLimit {2} ({3}). Pass either flag to override." -f $ParallelStreams, $StreamsSrc, $ConcurrencyLimit, $ConcurrencySrc) -ForegroundColor DarkGray
}

# The folder that keeps this run's metric answers while they are collected, so
# that a run that was stopped goes on with them; it is named with the run id, so
# only a run that continues this one reads it.
$MetricsProgressFolder = Get-RdaMetricsProgressPath -InventoryRoot $InventoryRoot -Key (Get-TenantFileKey -Tenant $ResumeScope) -RunId $RunRecord.RunId

# About how many Azure Monitor requests the metrics step will send for the
# subscriptions this run collects (those the Microsoft.Insights preflight above
# reads), and for a big estate a suggestion of -UseBatchMetrics. One line; it
# changes nothing, asks nothing and registers nothing, and a count that cannot
# be made only leaves the line out (Write-RdaMetricsEstimate).
if (-not $SkipMetrics)
{
    Write-RdaMetricsEstimate -SubscriptionIds $InsightsScope -MetricsScript (Join-Path $PSScriptRoot 'Extension/Metrics.ps1') -UseBatchMetrics ([bool]$UseBatchMetrics) -PerCallSubscriptionIds $MetricsBatchPerCallIds -MetricsProgressFolder $MetricsProgressFolder
}

# Build passthrough hashtable for optional switches
$InventoryPassthrough = @{}
if ($DeviceLogin) { $InventoryPassthrough['DeviceLogin'] = $true }
if ($Obfuscate) { $InventoryPassthrough['Obfuscate'] = $true }
if ($SkipMetrics) { $InventoryPassthrough['SkipMetrics'] = $true }
if ($SkipConsumption) { $InventoryPassthrough['SkipConsumption'] = $true }
if ($IncludeNetworkResources) { $InventoryPassthrough['IncludeNetworkResources'] = $true }
if ($UseBatchMetrics) { $InventoryPassthrough['UseBatchMetrics'] = $true }
if ($UseBatchMetrics -and $MetricsBatchPerCallIds.Count -gt 0) { $InventoryPassthrough['MetricsBatchPerCallSubscriptionIds'] = [string[]]$MetricsBatchPerCallIds }
if (-not $SkipMetrics -and -not [string]::IsNullOrEmpty($MetricsProgressFolder)) { $InventoryPassthrough['MetricsProgressFolder'] = $MetricsProgressFolder }
if ($null -ne $TimeLimitEnd) { $InventoryPassthrough['MetricsTimeLimitEnd'] = $TimeLimitEnd }
if ($Service.Count -gt 0) { $InventoryPassthrough['Service'] = [string[]]$Service }
if (-not [string]::IsNullOrEmpty($ObfuscationDictionary)) { $InventoryPassthrough['ObfuscationDictionary'] = $ObfuscationDictionary }
# Always forward ConcurrencyLimit so the operator can tune metrics-phase
# throttling end-to-end from a single param instead of editing the inner
# script's default. Defaults to 6 (the inner script's existing default), so
# behavior is unchanged for runs that don't pass it.
$InventoryPassthrough['ConcurrencyLimit'] = $ConcurrencyLimit
if ($PSBoundParameters.ContainsKey('Debug')) { $InventoryPassthrough['Debug'] = $true }
# The consumption window of the up-front check above, for every subscription.
$ConsumptionWindowArgs = ConvertTo-ConsumptionWindowArgument -Window $ConsumptionWindow
$InventoryPassthrough['ConsumptionWindowStart'] = $ConsumptionWindowArgs.ConsumptionWindowStart
$InventoryPassthrough['ConsumptionWindowEnd'] = $ConsumptionWindowArgs.ConsumptionWindowEnd


# Loop through each subscription and run ResourceInventory
$SkippedCount = 0
# The subscriptions this -Resume run skipped because an earlier run completed
# them ({ Id, Name }). Their recorded reports are carried into this run's
# consolidated zip (see Get-ResumeCarriedReports below).
$SkippedSubscriptions = @()
$DiagFile = $null
# Whether the run has said that this log cannot be written (Write-FailuresLogWarning).
$DiagFileWarned = $false
# The report zips the output check finds after the collection; the
# consolidated zip build reads them, also when that check does not run.
$ActualSubZips = @()
# Per-subscription resource counts collected for the final summary so the user
# can see at a glance which subscriptions came back empty (the most common
# explanation is that the signed-in identity does not have Reader on the
# subscription, but it can also legitimately mean the subscription is empty).
$SubResourceCounts = @()
# The report zip of every subscription this run collected that wrote one
# (complete or not): the consolidated zip and the summaries are built from
# these and the carried reports only (Get-RunReportZipItems).
$RunReports = @()
# The report records of the subscriptions of a stream whose summary is missing
# or could not be read, from that stream's own state file (the end-of-run
# merge): their zips are selected by these records, as no success row names
# them. The output check and the consolidated zip select by records only, never
# by time, so a zip another run writes in the same folder is never taken.
$UnconfirmedStreamReports = @()

# A new run (Resolve-RunStart chose New, so $Resume is false here and
# -ResumeFailedOnly is not set): first the shape of the per-stream
# state file of each stream it will use (more than one stream: set by
# -ParallelStreams, or chosen for this host). Each stream writes its own file
# without reading it, so one that is not the right shape is moved aside here, or,
# if it cannot be, the run stops here (Move-WrongShapeResumeStateFile), before it
# writes any resume state. Files of other stream numbers are checked by the
# end-of-run merge; on -Resume and -ResumeFailedOnly the startup fold checked
# every per-stream file. The new run id is written later, right before
# collection begins (Write-StartOfRunId), so a run stopped by this check keeps
# the earlier run's id and its per-stream files stay that run's for a later
# -Resume. Files of a held run stay as they are (Start-RunCollection removes them).
if (-not ($Resume -or $ResumeFailedOnly -or $EarlierRunHeld))
{
    $PlannedStreamCount = if ($ParallelStreams -le 1) { 1 } else { [Math]::Min($ParallelStreams, $Subscriptions.Count) }
    if ($PlannedStreamCount -ge 2)
    {
        for ($S = 0; $S -lt $PlannedStreamCount; $S++)
        {
            $OwnStreamFile = Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $ResumeScope -Stream $S
            $Moved = Move-WrongShapeResumeStateFile -Path $OwnStreamFile -Kind Stream
            if ($Moved) { $WrongShapeStateFiles += $Moved }
        }
    }
}

# The failed-run count of each retry-list entry as this run starts collecting.
# The write-ahead step counts one more run before a subscription is collected,
# and a good result takes the entry away; a zip that is then gone before the
# consolidated zip is built puts the subscription back with that count (the
# output check below), so a zip that goes missing on every run reaches the
# retry limit instead of starting again at 1.
$CollectStartAttemptCounts = @{}
foreach ($StartEntry in @($FailedAttempts | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) }))
{
    $CollectStartAttemptCounts[[string]$StartEntry.Id] = Get-FailedAttemptCount -Entry $StartEntry
}

# With no subscription to collect (none is enabled), a run that holds the unfinished
# run ends here: it has nothing to put in that run's place, so it replaces nothing.
if ($EarlierRunHeld -and @($Subscriptions).Count -eq 0)
{
    Write-Host 'This run has no subscription to collect, so it ends here and writes nothing into the resume state: the unfinished run is kept as it was. Once one of its subscriptions is enabled again, the same command with -Resume and that run''s settings continues it.' -ForegroundColor Yellow
    if ($RetryNotListed.Count -gt 0) { Write-Host ('Exit code 2: {0} subscription(s) on the retry list are not in this run''s subscription listing (see Kept on the retry list above).' -f $RetryNotListed.Count) -ForegroundColor Yellow; Exit-Wrapper -Code 2 }
    Write-Host 'Exit code 0: nothing to collect.' -ForegroundColor Yellow
    Exit-Wrapper -Code 0
}

# A run that continues one whose sign-in ran out collects the subscriptions it ran out
# on after all others, with one stream and with several (Get-CollectLastSubscriptionIds).
if (-not $RunRecord.NewRun)
{
    $CollectLastIds = @(Get-CollectLastSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope)
    if ($CollectLastIds.Count -gt 0) { $Subscriptions = @(Get-CollectOrder -Subscriptions $Subscriptions -LastIds $CollectLastIds) }
}

Set-RdaStopNotice -Folder $InventoryRoot -Line (Get-WrapperStoppedLine -Stage Collecting -InventoryRoot $InventoryRoot -MaxAgeDays $ResumeMaxAgeDays)
if ($ParallelStreams -le 1)
{
    # === SEQUENTIAL PATH (default) ============================================
    # Original behavior, unchanged. Selected when -ParallelStreams 1 or unset.
    # Another run's per-stream files are moved aside first; then the new run
    # id, right before collecting (see the run id note above).
    Move-OtherRunStreamStateFilesOrStop -Files $OtherRunStreamFiles
    if ($RunRecordPending) { $RunRecordPending = $false; $RunId = [string]$RunRecord.RunId; $FailedAttempts = Start-RunCollection -Path $ResumeStateFile -Tenant $ResumeScope -Record $RunRecord -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -RoleCheckAdded $RoleCheckAdded }
    $SubTotal = @($Subscriptions).Count
    $SubIndex = 0
    # Whether this run has started a subscription (see the time limit below).
    $OneStarted = $false
    # The subscription collected just before, when some of its data is missing: a sign-in
    # that ran out while its metrics or consumption were collected shows only at the next one.
    $IncompleteBefore = $null
    foreach ($Sub in $Subscriptions)
    {
        $SubIndex++
        # Unified progress reporter: interactive bar + non-interactive line. Counts
        # every subscription (including resume-skipped ones) so the position in the
        # list is accurate. See Write-RdaProgress in Functions/Common.Functions.ps1.
        Write-RdaProgress -Activity 'Processing subscriptions' -CurrentItem $Sub.Name -Index $SubIndex -Total $SubTotal
        if ($Resume -and ($CompletedIds -contains $Sub.Id))
        {
            Write-Host ("Skipping (already completed): {0} ({1})" -f $Sub.Name, $Sub.Id) -ForegroundColor DarkGray
            $SkippedCount++
            $SkippedSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name }
            continue
        }

        # Azure could not be reached for the whole network wait
        # (Wait-RdaNetworkRecovery): the rest is not started, as in a parallel
        # stream, so none of it waits 10 minutes more or has a failed run
        # counted. Named as not collected; -Resume collects them.
        if ($Global:RdaNetworkDown)
        {
            $NotAttemptedSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name; Reason = $NetworkStopReason }
            continue
        }

        # The sign-in ran out and cannot be renewed without a person (the catch
        # below): the rest is not started, since each would fail the same way.
        # Nothing is counted for them; -Resume collects them.
        if ($SignInLost)
        {
            $SignInStopSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name; Reason = $SignInLostReason }
            continue
        }

        # The time limit of the run is over: the rest is not started, but at least
        # one subscription is, so a run always comes further than the one before.
        # Before the count below, so no failed run is counted for them.
        if ($OneStarted -and $null -ne $TimeLimitEnd -and [datetime]::UtcNow -ge $TimeLimitEnd)
        {
            if ($TimeLimitSubscriptions.Count -eq 0) { Write-Host (Get-TimeLimitLine -Minutes $TimeLimitMinutes) -ForegroundColor Yellow }
            $TimeLimitSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name }
            continue
        }
        $OneStarted = $true

        # Write-ahead count (fail-safe rule): one more failed run is saved and
        # read back before the sub is collected (Save-WriteAheadAttempt); only a
        # good result takes it away (Remove-FailedAttempt below) and a failure
        # only sets the reason. A count that cannot be saved stops the run here.
        # The list before it, for a run the network stops (below).
        $FailedBeforeWriteAhead = $FailedAttempts
        $WriteAhead = Save-WriteAheadAttempt -Path $ResumeStateFile -Tenant $ResumeScope -Id $Sub.Id -Name $Sub.Name -CompletedIds $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
        if (-not $WriteAhead.Saved)
        {
            Write-Host ("ERROR: The resume state file {0} could not be saved with one more failed run of {1} before collecting it, so it is not collected and the run stops here (exit 2). Free disk space or fix the folder, then run again." -f $ResumeStateFile, $Sub.Name) -ForegroundColor Red
            Exit-Wrapper -Code 2
        }
        $CompletedIds = $WriteAhead.CompletedIds
        $FailedAttempts = $WriteAhead.FailedAttempts
        $CompletedReports = $WriteAhead.Reports

        Write-Host "Processing subscription: $($Sub.Name) ($($Sub.Id))" -ForegroundColor Cyan

        # Set at the end of the try and at the start of the catch. When the
        # finally finds it unset, the try was stopped by Ctrl+C.
        $SubscriptionHandled = $false
        # Whether this sub's run kept a report, for a stop by network loss (below).
        $NewReport = $null
        $SubThrew = $false
        try
        {
            # ResourceInventory.ps1 ends without `exit` when it succeeds, and
            # that leaves $LASTEXITCODE as it was: an earlier subscription's
            # `exit 1`, or a native command run in this session before the
            # wrapper started, would mark this subscription failed.
            $global:LASTEXITCODE = 0
            # Cleared too, so a run that ends before naming its zip cannot
            # leave the previous subscription's zip as its own.
            $Global:ZipOutputFile = $null
            # Counted before the call, so Get-IncompleteDataReason sees only what this call appends.
            $MetricsGapsBefore = @($Global:MetricsFailedSubs | Where-Object { $null -ne $_ }).Count
            $ConsumptionGapsBefore = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count
            $CollectorGapsBefore = @($Global:CollectorFailures | Where-Object { $null -ne $_ }).Count
            & (Join-Path $PSScriptRoot "ResourceInventory.ps1") -TenantID $TenantID -SubscriptionID $Sub.Id @InventoryPassthrough -RunAllSubs
            # Only treat as failure if the inner script set a non-zero exit code.
            # Some completion paths leave $LASTEXITCODE unset ($null), and
            # PowerShell's `-ne 0` returns $true against $null - which would
            # spuriously fail every successful sub.
            if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw "Script exited with code $LASTEXITCODE" }

            # Capture the per-subscription resource count from the inner script.
            # ResourceInventory.ps1 invokes via `& <path>` so its $Global:ResourceCount
            # lives in this wrapper's scope. The inner script resets that variable
            # to 0 at the start of every invocation, so the count after return
            # accurately reflects the subscription that just finished.
            $ResCount = if ($null -ne $Global:ResourceCount) { $Global:ResourceCount } else { 0 }
            # Network rows the inner script left out of the pull (reset by it
            # on every run; $null when its count query failed).
            # Read with Get-Variable: an inner run that stopped before it set them
            # leaves them unset, which strict mode would stop on.
            $SkipRaw = Get-Variable -Name SkippedResourceCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue
            $SkipTypes = Get-Variable -Name SkippedResourceTypes -Scope Global -ValueOnly -ErrorAction SilentlyContinue
            $SkipCount = if ($null -ne $SkipRaw) { [long]$SkipRaw } else { [long]0 }
            # Zip: the report zip this run wrote, which the output
            # verification looks for.
            $SubResourceCounts += [pscustomobject]@{
                Name    = $Sub.Name
                Id      = $Sub.Id
                Count   = $ResCount
                Skipped = $SkipCount
                Zip     = $Global:ZipOutputFile
            }

            $CountMessage = Get-RdaResourceCountMessage -Collected $ResCount -Skipped $SkipRaw -SkippedByType $SkipTypes
            # Narration only: a write that fails here (as when the transcript's
            # folder is gone) must not turn the success recorded above into a
            # failure in the catch below.
            try
            {
                if ($CountMessage.Kind -eq 'Empty')
                {
                    # Loud yellow signal so this stands out in the per-iteration narration
                    # and in the wrapper transcript. Read access is not the cause: a
                    # subscription the identity cannot read is skipped by the up-front
                    # role check before it is collected, so Resource Graph lists no
                    # resource in this one.
                    Write-Host ("WARNING: Subscription '{0}' returned 0 resources. It passed the up-front role check, so Resource Graph lists no resource in it (an empty subscription). Verify with: (Invoke-AzRestMethod -Method POST -Path '/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01' -Payload '{{""subscriptions"":[""{1}""],""query"":""resources | summarize count()""}}').Content" -f $Sub.Name, $Sub.Id) -ForegroundColor Yellow
                }
                else
                {
                    # 'NetworkOnly' (only skipped network types) is not a warning.
                    Write-Host $CountMessage.Text -ForegroundColor DarkGreen
                }

                Write-Host "Completed subscription: $($Sub.Name)" -ForegroundColor Green
            }
            catch
            {
                # The note goes to the same broken output under -Verbose, so
                # it gets its own guard.
                $NarrationError = $_.Exception.Message
                try { Write-Verbose ("Could not write the completion lines: {0}" -f $NarrationError) }
                catch { $null = $_ }
            }

            # Mark complete and persist immediately so a mid-run sign-out is recoverable.
            # If the sub was previously in FailedAttempts (i.e. this is a retry that
            # finally succeeded), remove its entry so the resume-state file reflects
            # current truth.
            $StateChanged = $false
            # Record the zip this run wrote, replacing any earlier record for the sub.
            $NewReport = New-CompletedReportRecord -InventoryRoot $InventoryRoot -Id $Sub.Id -Name $Sub.Name -ZipPath $Global:ZipOutputFile -Obfuscated ([bool]$Obfuscate) -NoMetrics ([bool]$SkipMetrics) -NoMarketplace (Test-MarketplaceNotOffered -Id $Sub.Id)
            if ($null -ne $NewReport) { $RunReports = @(@($RunReports) + $NewReport) }
            $IncompleteReason = Get-IncompleteDataReason -MetricsEntries $Global:MetricsFailedSubs -MetricsBefore $MetricsGapsBefore -ConsumptionEntries $Global:ConsumptionFailedSubs -ConsumptionBefore $ConsumptionGapsBefore -CollectorEntries $Global:CollectorFailures -CollectorBefore $CollectorGapsBefore
            # A run whose network wait gave up while it was collected, and that still wrote its
            # report, is incomplete, as a stream names it.
            $IncompleteReason = Get-NetworkStopIncompleteReason -IncompleteReason $IncompleteReason -ReportWritten ($null -ne $NewReport)
            $IncompleteBefore = if ($null -ne $IncompleteReason) { [string]$Sub.Id } else { $null }
            if ($null -ne $NewReport -and (Test-RdaNetworkDown)) { $NetworkStopKept += [pscustomobject]@{ Id = [string]$Sub.Id; Name = [string]$Sub.Name } }
            if ($null -eq $NewReport -and (Test-RdaNetworkDown))
            {
                # No report and the network lost: named Not Collected below, as a
                # stream names it, and not a run that left no zip. Its count row
                # goes, as in a stream, so the output check does not look for its zip.
                $SubResourceCounts = @($SubResourceCounts | Where-Object { $null -ne $_ -and [string]$_.Id -ne $Sub.Id })
                $StateChanged = $false
            }
            elseif ($null -eq $NewReport)
            {
                # The run left no zip, so there is no report a later -Resume could
                # carry: the sub is not completed (the write-ahead step already
                # took any earlier completion out and counted this failed run, so
                # the retry limit ends a sub that keeps leaving no zip; a run with
                # -RetryLimitReached tries it again).
                $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id $Sub.Id -Name $Sub.Name -Reason 'it left no report zip, so it is collected again'
                $NoReportSubs += [pscustomobject]@{ Id = [string]$Sub.Id; Name = [string]$Sub.Name }
                $StateChanged = $true
            }
            elseif ($null -ne $IncompleteReason)
            {
                # The report was written without some of its metrics or consumption,
                # so the sub is not completed: it goes into the retry list, and an
                # earlier run's completion of it ends here, so both -Resume and
                # -ResumeFailedOnly collect it again. It is not a failed subscription.
                # The write-ahead step counted this run; only the reason is set.
                Write-Host ("{0} It stays in the retry list, so the command this run names at its end collects '{1}' again (after 3 failed runs in a row, only with -RetryLimitReached)." -f $IncompleteReason, $Sub.Name) -ForegroundColor Yellow
                $CompletedIds = @($CompletedIds | Where-Object { $_ -ne $Sub.Id })
                $CompletedReports = @($CompletedReports | Where-Object { $null -ne $_ -and [string]$_.Id -ne $Sub.Id })
                $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id $Sub.Id -Name $Sub.Name -Reason $IncompleteReason
                $StateChanged = $true
            }
            else
            {
                $CompletedIds += $Sub.Id
                $CompletedReports = @(@($CompletedReports) + $NewReport)
                $StateChanged = $true
                $FailedAttempts = Remove-FailedAttempt -Existing $FailedAttempts -Id $Sub.Id
            }
            if ($StateChanged)
            {
                Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                # Its metrics are in a report the state names, so the kept answers go.
                if (-not [string]::IsNullOrEmpty($MetricsProgressFolder) -and -not $ResumeStateSaveFailed -and $CompletedIds -contains $Sub.Id) { Remove-RdaMetricsProgress -Folder $MetricsProgressFolder -SubscriptionId $Sub.Id }
            }
            $SubscriptionHandled = $true
        }
        catch
        {
            $SubscriptionHandled = $true
            # The time limit of the run ended its metrics between two batches: not a
            # failure. It is named with the subscriptions the run does not start, and
            # its write-ahead count is taken back (an entry it had keeps its count).
            if (Test-RdaTimeLimitStop -ErrorRecord $_)
            {
                Write-Host (Get-TimeLimitSubscriptionLine -Minutes $TimeLimitMinutes -Name $Sub.Name) -ForegroundColor Yellow
                $TimeLimitSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name }
                $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $FailedBeforeWriteAhead -Id $Sub.Id -DropNew
                Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                continue
            }
            $SubThrew = $true
            # Noted as failed first, so an error while the text below is made cannot lose
            # it; taken back below when the network or the sign-in stopped it.
            $FailedBefore = $FailedSubscriptions
            $FailedDetailBefore = $FailedSubscriptionDetail
            $FailedSubscriptions += $Sub.Name
            $FailedSubscriptionDetail += [pscustomobject]@{ Name = $Sub.Name; Id = $Sub.Id }
            # Surface the full exception chain so failures (e.g. report/JSON write
            # errors, OOM in long CloudShell runs, file-handle leaks) are
            # diagnosable instead of being summarised to a single line. See #16.
            $ErrRecord = $_
            Write-Host ("ERROR processing subscription {0}: {1}" -f $Sub.Name, (Hide-RdaProxySignIn -Text ([string]$ErrRecord))) -ForegroundColor Red

            $DiagLines = @()
            $DiagLines += "==== Failure for subscription: $($Sub.Name) ($($Sub.Id)) ===="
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

            # Environment snapshot — useful when CloudShell runs out of memory or disk
            try
            {
                $Proc = Get-Process -Id $PID
                $DiagLines += "Process WorkingSet (MB):  $([math]::Round($Proc.WorkingSet64 / 1MB, 1))"
                $DiagLines += "Process PrivateMemory (MB): $([math]::Round($Proc.PrivateMemorySize64 / 1MB, 1))"
            }
            catch { Write-Verbose ("Process snapshot failed: {0}" -f $_.Exception.Message) }

            try
            {
                $InventoryRoot = if ($PSVersionTable.Platform -eq 'Unix') { "$HOME/InventoryReports" } else { "C:\InventoryReports" }
                if (Test-Path -LiteralPath $InventoryRoot)
                {
                    $RootDrive = (Get-Item -LiteralPath $InventoryRoot).PSDrive
                    if ($RootDrive)
                    {
                        $DiagLines += "Free disk on $($RootDrive.Name): (MB): $([math]::Round($RootDrive.Free / 1MB, 1))"
                    }
                }
            }
            catch { Write-Verbose ("Disk snapshot failed: {0}" -f $_.Exception.Message) }

            $DiagLines += ""

            # Write to a per-run failures file so we don't lose the detail when many subs fail.
            if ($null -eq $DiagFile)
            {
                $InventoryRoot = if ($PSVersionTable.Platform -eq 'Unix') { "$HOME/InventoryReports" } else { "C:\InventoryReports" }
                if (-not (Test-Path -LiteralPath $InventoryRoot))
                {
                    try { New-Item -ItemType Directory -Path $InventoryRoot -Force | Out-Null }
                    catch { Write-Verbose ("InventoryRoot create failed at {0}: {1}" -f $InventoryRoot, $_.Exception.Message) }
                }
                $DiagFile = Join-Path $InventoryRoot ("RunAllSubscriptions_failures_{0}_{1}.log" -f (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss-fff', [cultureinfo]::InvariantCulture), [guid]::NewGuid().ToString().Substring(0, 4))
            }
            try { $DiagLines | ForEach-Object { Hide-RdaProxySignIn -Text ([string]$_) } | ConvertTo-RdaMaskedLine | Out-File -LiteralPath $DiagFile -Append -Encoding utf8 }
            catch { $DiagFileWarned = Write-FailuresLogWarning -Path $DiagFile -Reason $_.Exception.Message -Said $DiagFileWarned }

            # A sign-in that ran out and cannot be renewed without a person: a
            # token check made here is refused for that (Get-RdaSignInLoss, which
            # $SignInCheck keeps to a bounded cost). The run collects no more
            # subscriptions (the top of the loop) and says so once. The sign-in
            # stopped this sub, not the sub itself, so it is named under Sign-In
            # Ran Out with the ones after it, not as failed, and its write-ahead
            # count is taken back: an entry it had keeps its count, with its own
            # error and the sign-in's reason, and a new one is taken off again.
            # Unset while the check runs, so a Ctrl+C in it is still a Ctrl+C (the finally).
            # Kept on the retry list and printed at the end: with tokens in a -Obfuscate run.
            $FailureReason = Protect-RdaText -Text (Hide-RdaProxySignIn -Text $ErrRecord.Exception.Message)
            $SubscriptionHandled = $false
            $Loss = Get-RdaSignInLoss -Tenant $TenantID -State $SignInCheck
            $SubscriptionHandled = $true
            if ($null -ne $Loss)
            {
                $SignInLost = $true
                $SignInLossKind = $Loss.Kind
                $FailureReason = Get-RdaSignInLostReason -Failure $FailureReason
                Write-Host (Get-RdaSignInLostLine -Tenant $TenantID -Kind $Loss.Kind -DeviceLogin ([bool]$DeviceLogin)) -ForegroundColor Red
                $SignInStopSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name; Reason = $FailureReason; SignIn = [string]$Loss.Kind }
            }

            # The write-ahead step already took any earlier completion of this
            # sub out, so a later -Resume collects it again. Stopped by the
            # network: named as not collected below instead.
            if ($Global:RdaNetworkDown -or $null -ne $Loss)
            {
                $FailedSubscriptions = $FailedBefore
                $FailedSubscriptionDetail = $FailedDetailBefore
            }
            # Persist the failure to the resume-state file so a future run with
            # -ResumeFailedOnly can target it. Use the exception message as the
            # Reason so the operator can see at a glance why each sub failed
            # without opening the diag log.
            # The write-ahead step counted this failed run; only the reason is set.
            $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts `
                -Id $Sub.Id -Name $Sub.Name `
                -Reason $FailureReason
            if ($null -ne $Loss) { $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $FailedBeforeWriteAhead -Id $Sub.Id -DropNew }
            # The next run collects this one last, and after it the one before it when that one lacks data.
            $SignInStopped = @(if ($null -ne $Loss) { [string]$Sub.Id; $IncompleteBefore })
            $IncompleteBefore = $null
            Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -SignInStopped $SignInStopped
        }
        finally
        {
            if (-not $SubscriptionHandled) { Exit-WrapperInterrupted -InventoryRoot $InventoryRoot -OwnsProcessExit $WrapperOwnsProcessExit -MaxAgeDays $ResumeMaxAgeDays }
        }

        # Azure could not be reached for the whole network wait while this sub
        # was collected: the network stopped it, not the sub, so the write-ahead
        # count is taken back (Wait-RdaNetworkRecovery says no attempt is
        # counted). It stays on the retry list with its reason. A run that
        # kept its report is incomplete (above); one that kept none, or
        # failed, is named as not collected, as a stream names them.
        if ((Test-RdaNetworkDown) -and $CompletedIds -notcontains $Sub.Id)
        {
            if ($SubThrew -or $null -eq $NewReport) { $NotAttemptedSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name; Reason = $NetworkStopReason } }
            $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $FailedBeforeWriteAhead -Id $Sub.Id
            Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
        }

        Write-Host "-----------------------------------" -ForegroundColor Gray
    }

    Write-RdaProgress -Activity 'Processing subscriptions' -Completed

}
else
{
    # === PARALLEL-STREAMS PATH ================================================
    #
    # Each "stream" is a separate `pwsh` background job (Start-Job runs the
    # provided ScriptBlock in a fresh process). Process-level isolation is
    # what makes this safe: the inner script's `Set-AzContext -Subscription`
    # call (in the consumption phase) mutates *process-global* Az PowerShell
    # state, so two streams running in the same process would race each
    # other's contexts and silently cross-contaminate consumption data.
    # A separate process per stream sidesteps that entirely.
    #
    # Each stream owns:
    #   - Its own slice of the eligible subscription list (round-robin split).
    #   - Its own resume-state file at
    #     $InventoryRoot/.resume-state-<key>-stream-<N>.json (<key>: the key of
    #     the run's resume state files, made from Get-ResumeStateScope), so
    #     concurrent state writes cannot race.
    #   - Its own per-stream summary JSON (.rda-stream-<run key>-<N>-summary.json)
    #     which the parent aggregates at the end.
    #   - Its own per-stream failures log (RunAllSubscriptions_failures_*_stream-<N>.log).
    #
    # All streams share:
    #   - The parent's Az context, which the parent writes with Save-AzContext
    #     to one snapshot file per stream and each stream reads with
    #     Import-AzContext. This is the only way to avoid an interactive
    #     sign-in prompt in each child process. A stream deletes its snapshot
    #     as soon as it has read it; see the snapshot write below.
    #
    # Output is interleaved (each stream prints its own lines, prefixed
    # `[stream-N]`). The final summary is consolidated from the per-stream
    # summary JSON files.

    # On -Resume, leave out what an earlier run completed before the streams
    # are counted and sliced, as the sequential loop does. A stream worker
    # knows only its own per-stream state file, which the end-of-run merge
    # folds in and deletes, and the one-subscription path below has no resume
    # check of its own, so left to them every subscription is collected again.
    $PendingSubscriptions = @()
    foreach ($Sub in $Subscriptions)
    {
        if ($Resume -and ($CompletedIds -contains $Sub.Id))
        {
            Write-Host ("Skipping (already completed): {0} ({1})" -f $Sub.Name, $Sub.Id) -ForegroundColor DarkGray
            $SkippedCount++
            # Recorded as the sequential loop does, so the end of the run carries
            # its earlier report into the consolidated zip (the streams never see it).
            $SkippedSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name }
            continue
        }
        $PendingSubscriptions += $Sub
    }

    $StreamCount = [Math]::Min($ParallelStreams, $PendingSubscriptions.Count)
    Write-Host ""
    if ($StreamCount -ge 2)
    {
        Write-Host ("Parallel-streams mode: {0} streams across {1} subscription(s) to process" -f $StreamCount, $PendingSubscriptions.Count) -ForegroundColor Cyan
        if ($ParallelStreams -gt $PendingSubscriptions.Count)
        {
            Write-Host ("Note: -ParallelStreams {0} clamped to {1} (one stream per subscription is the practical limit)." -f $ParallelStreams, $StreamCount) -ForegroundColor DarkGray
        }
        Write-Host "Each stream is a separate pwsh background job with its own Az context and resume-state file." -ForegroundColor DarkGray
        Write-Host ""
    }

    if ($StreamCount -le 1)
    {
        # User asked for parallel but only one (or zero) sub is left to
        # process. Process it inline using the same per-sub logic the
        # sequential branch uses, instead of bailing and asking the user to
        # re-run. The move of another run's files and the new run id first, as
        # in the sequential path.
        Move-OtherRunStreamStateFilesOrStop -Files $OtherRunStreamFiles
        if ($RunRecordPending) { $RunRecordPending = $false; $RunId = [string]$RunRecord.RunId; $FailedAttempts = Start-RunCollection -Path $ResumeStateFile -Tenant $ResumeScope -Record $RunRecord -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -RoleCheckAdded $RoleCheckAdded }
        if ($PendingSubscriptions.Count -eq 0)
        {
            Write-Host "Nothing left to process: every eligible subscription was completed by an earlier run." -ForegroundColor Green
        }
        else
        {
            Write-Host "Only one subscription to process; running sequentially." -ForegroundColor Yellow
        }
        # At most one: a loop, so its catch can leave it as in the sequential branch.
        foreach ($Sub in $PendingSubscriptions)
        {
            # Write-ahead count, as in the sequential branch.
            $FailedBeforeWriteAhead = $FailedAttempts
            $WriteAhead = Save-WriteAheadAttempt -Path $ResumeStateFile -Tenant $ResumeScope -Id $Sub.Id -Name $Sub.Name -CompletedIds $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
            if (-not $WriteAhead.Saved)
            {
                Write-Host ("ERROR: The resume state file {0} could not be saved with one more failed run of {1} before collecting it, so it is not collected and the run stops here (exit 2). Free disk space or fix the folder, then run again." -f $ResumeStateFile, $Sub.Name) -ForegroundColor Red
                Exit-Wrapper -Code 2
            }
            $CompletedIds = $WriteAhead.CompletedIds
            $FailedAttempts = $WriteAhead.FailedAttempts
            $CompletedReports = $WriteAhead.Reports
            Write-Host "Processing subscription: $($Sub.Name) ($($Sub.Id))" -ForegroundColor Cyan
            # Same Ctrl+C check as the sequential branch above.
            $SubscriptionHandled = $false
            $NewReport = $null
            $SubThrew = $false
            try
            {
                # Cleared first, as in the sequential branch above.
                $global:LASTEXITCODE = 0
                $Global:ZipOutputFile = $null
                # Same as the sequential branch: counted before the call.
                $MetricsGapsBefore = @($Global:MetricsFailedSubs | Where-Object { $null -ne $_ }).Count
                $ConsumptionGapsBefore = @($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }).Count
                $CollectorGapsBefore = @($Global:CollectorFailures | Where-Object { $null -ne $_ }).Count
                & (Join-Path $PSScriptRoot "ResourceInventory.ps1") -TenantID $TenantID -SubscriptionID $Sub.Id @InventoryPassthrough -RunAllSubs
                # Same null-guard as the sequential branch above.
                if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw "Script exited with code $LASTEXITCODE" }
                $ResCount = if ($null -ne $Global:ResourceCount) { $Global:ResourceCount } else { 0 }
                # Read with Get-Variable: an inner run that stopped before it set them
                # leaves them unset, which strict mode would stop on.
                $SkipRaw = Get-Variable -Name SkippedResourceCount -Scope Global -ValueOnly -ErrorAction SilentlyContinue
                $SkipTypes = Get-Variable -Name SkippedResourceTypes -Scope Global -ValueOnly -ErrorAction SilentlyContinue
                $SkipCount = if ($null -ne $SkipRaw) { [long]$SkipRaw } else { [long]0 }
                $SubResourceCounts += [pscustomobject]@{ Name = $Sub.Name; Id = $Sub.Id; Count = $ResCount; Skipped = $SkipCount; Zip = $Global:ZipOutputFile }
                $CountMessage = Get-RdaResourceCountMessage -Collected $ResCount -Skipped $SkipRaw -SkippedByType $SkipTypes
                # Narration only, as in the sequential branch: a failed write
                # must not turn the success into a failure.
                try
                {
                    if ($CountMessage.Kind -eq 'Empty')
                    {
                        Write-Host ("WARNING: '{0}' returned 0 resources." -f $Sub.Name) -ForegroundColor Yellow
                    }
                    else
                    {
                        Write-Host $CountMessage.Text -ForegroundColor DarkGreen
                    }
                }
                catch
                {
                    # Its own guard, as in the sequential branch.
                    $NarrationError = $_.Exception.Message
                    try { Write-Verbose ("Could not write the completion line: {0}" -f $NarrationError) }
                    catch { $null = $_ }
                }
                $NewReport = New-CompletedReportRecord -InventoryRoot $InventoryRoot -Id $Sub.Id -Name $Sub.Name -ZipPath $Global:ZipOutputFile -Obfuscated ([bool]$Obfuscate) -NoMetrics ([bool]$SkipMetrics) -NoMarketplace (Test-MarketplaceNotOffered -Id $Sub.Id)
                $IncompleteReason = Get-IncompleteDataReason -MetricsEntries $Global:MetricsFailedSubs -MetricsBefore $MetricsGapsBefore -ConsumptionEntries $Global:ConsumptionFailedSubs -ConsumptionBefore $ConsumptionGapsBefore -CollectorEntries $Global:CollectorFailures -CollectorBefore $CollectorGapsBefore
                # The same rule for a run the network stopped as the sequential branch.
                $IncompleteReason = Get-NetworkStopIncompleteReason -IncompleteReason $IncompleteReason -ReportWritten ($null -ne $NewReport)
                if ($null -ne $NewReport -and (Test-RdaNetworkDown)) { $NetworkStopKept += [pscustomobject]@{ Id = [string]$Sub.Id; Name = [string]$Sub.Name } }
                if ($null -ne $NewReport) { $CompletedReports = @(@($CompletedReports) + $NewReport); $RunReports = @(@($RunReports) + $NewReport) }
                if ($null -eq $NewReport -and (Test-RdaNetworkDown))
                {
                    # No report and the network lost: named Not Collected below, as
                    # in the sequential branch; only its count row goes.
                    $SubResourceCounts = @($SubResourceCounts | Where-Object { $null -ne $_ -and [string]$_.Id -ne $Sub.Id })
                }
                elseif ($null -eq $NewReport)
                {
                    # Same as the sequential branch: a run that left no zip does not
                    # complete the sub (counted by the write-ahead step).
                    $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id $Sub.Id -Name $Sub.Name -Reason 'it left no report zip, so it is collected again'
                    $NoReportSubs += [pscustomobject]@{ Id = [string]$Sub.Id; Name = [string]$Sub.Name }
                    Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                }
                elseif ($null -ne $IncompleteReason)
                {
                    # Same as the sequential branch: metrics or consumption left
                    # incomplete puts the sub in the retry list, not the completed
                    # list (the write-ahead step counted this run; only the reason is set).
                    Write-Host ("{0} It stays in the retry list, so the command this run names at its end collects '{1}' again (after 3 failed runs in a row, only with -RetryLimitReached)." -f $IncompleteReason, $Sub.Name) -ForegroundColor Yellow
                    $CompletedReports = @($CompletedReports | Where-Object { $null -ne $_ -and [string]$_.Id -ne $Sub.Id })
                    $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id $Sub.Id -Name $Sub.Name -Reason $IncompleteReason
                    Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                }
                else
                {
                    $CompletedIds += $Sub.Id
                    $FailedAttempts = Remove-FailedAttempt -Existing $FailedAttempts -Id $Sub.Id
                    Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                    # Same as the sequential branch.
                    if (-not [string]::IsNullOrEmpty($MetricsProgressFolder) -and -not $ResumeStateSaveFailed) { Remove-RdaMetricsProgress -Folder $MetricsProgressFolder -SubscriptionId $Sub.Id }
                }
                $SubscriptionHandled = $true
            }
            catch
            {
                $SubscriptionHandled = $true
                # The time limit of the run, as in the sequential branch.
                if (Test-RdaTimeLimitStop -ErrorRecord $_)
                {
                    Write-Host (Get-TimeLimitSubscriptionLine -Minutes $TimeLimitMinutes -Name $Sub.Name) -ForegroundColor Yellow
                    $TimeLimitSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name }
                    $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $FailedBeforeWriteAhead -Id $Sub.Id -DropNew
                    Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                    continue
                }
                $SubThrew = $true
                # Noted as failed first, so an error while the text below is made cannot lose
                # it; taken back below when the network or the sign-in stopped it.
                $FailedBefore = $FailedSubscriptions
                $FailedDetailBefore = $FailedSubscriptionDetail
                $FailedSubscriptions += $Sub.Name
                $FailedSubscriptionDetail += [pscustomobject]@{ Name = $Sub.Name; Id = $Sub.Id }
                # Match the sequential branch's diagnostic detail so users do not
                # get a degraded error report when -ParallelStreams collapses to a
                # single subscription. Mirrors the catch handler around line 615.
                $ErrRecord = $_
                Write-Host ("ERROR processing subscription {0}: {1}" -f $Sub.Name, (Hide-RdaProxySignIn -Text ([string]$ErrRecord))) -ForegroundColor Red
                $DiagLines = @()
                $DiagLines += "==== Failure for subscription: $($Sub.Name) ($($Sub.Id)) ===="
                $DiagLines += "Timestamp: $(Get-Date -Format 'o')"
                $DiagLines += "Message:   $($ErrRecord.Exception.Message)"
                $DiagLines += "Type:      $($ErrRecord.Exception.GetType().FullName)"
                $DiagLines += "StackTrace:"
                $DiagLines += $ErrRecord.ScriptStackTrace
                $DiagLines += ""
                if ($null -eq $DiagFile)
                {
                    $DiagFile = Join-Path $InventoryRoot ("RunAllSubscriptions_failures_{0}_{1}.log" -f (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss-fff', [cultureinfo]::InvariantCulture), [guid]::NewGuid().ToString().Substring(0, 4))
                }
                try { $DiagLines | ForEach-Object { Hide-RdaProxySignIn -Text ([string]$_) } | ConvertTo-RdaMaskedLine | Out-File -LiteralPath $DiagFile -Append -Encoding utf8 }
                catch { $DiagFileWarned = Write-FailuresLogWarning -Path $DiagFile -Reason $_.Exception.Message -Said $DiagFileWarned }
                # As in the sequential branch: a sign-in that ran out is said once,
                # adds its reason to the sub's own error, names the sub under
                # Sign-In Ran Out and takes its write-ahead count back; a Ctrl+C
                # during the check is still a Ctrl+C.
                $FailureReason = Protect-RdaText -Text (Hide-RdaProxySignIn -Text $ErrRecord.Exception.Message)
                $SubscriptionHandled = $false
                $Loss = Get-RdaSignInLoss -Tenant $TenantID -State $SignInCheck
                $SubscriptionHandled = $true
                if ($null -ne $Loss)
                {
                    $SignInLost = $true
                    $SignInLossKind = $Loss.Kind
                    $FailureReason = Get-RdaSignInLostReason -Failure $FailureReason
                    Write-Host (Get-RdaSignInLostLine -Tenant $TenantID -Kind $Loss.Kind -DeviceLogin ([bool]$DeviceLogin)) -ForegroundColor Red
                    $SignInStopSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name; Reason = $FailureReason; SignIn = [string]$Loss.Kind }
                }
                # Same as the sequential branch: the write-ahead step already took
                # any earlier completion out, and a network stop is named below.
                if ($Global:RdaNetworkDown -or $null -ne $Loss)
                {
                    $FailedSubscriptions = $FailedBefore
                    $FailedSubscriptionDetail = $FailedDetailBefore
                }
                # Mirror the sequential branch: persist failure to the
                # resume-state file so -ResumeFailedOnly works even for the
                # single-sub-collapses-to-inline corner case.
                $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts `
                    -Id $Sub.Id -Name $Sub.Name `
                    -Reason $FailureReason
                if ($null -ne $Loss) { $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $FailedBeforeWriteAhead -Id $Sub.Id -DropNew }
                Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -SignInStopped @(if ($null -ne $Loss) { [string]$Sub.Id })
            }
            finally
            {
                if (-not $SubscriptionHandled) { Exit-WrapperInterrupted -InventoryRoot $InventoryRoot -OwnsProcessExit $WrapperOwnsProcessExit -MaxAgeDays $ResumeMaxAgeDays }
            }
            # As in the sequential branch: a run the network stopped is not counted,
            # and is named as not collected only when it kept no report or failed.
            if ((Test-RdaNetworkDown) -and $CompletedIds -notcontains $Sub.Id)
            {
                if ($SubThrew -or $null -eq $NewReport) { $NotAttemptedSubscriptions += [pscustomobject]@{ Id = $Sub.Id; Name = $Sub.Name; Reason = $NetworkStopReason } }
                $FailedAttempts = Restore-FailedAttemptCount -Existing $FailedAttempts -Before $FailedBeforeWriteAhead -Id $Sub.Id
                Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
            }
        }
        # Skip the parallel orchestration entirely; fall through to the
        # post-processing (consolidation, summary) below.
        $StreamCount = 0
    }
    if ($StreamCount -ge 2)
    {
        # A stream summary an interrupted earlier run left
        # (.rda-stream-<N>-summary.json) would be read as this run's when the
        # new stream ends without writing one. Every one this run uses is
        # removed here, before the sign-in snapshot is written and before any
        # stream starts; one that cannot be removed stops the run here, before
        # it collects anything (exit 1).
        for ($S = 0; $S -lt $StreamCount; $S++)
        {
            $StaleSummary = Join-Path $InventoryRoot (".rda-stream-{0}-summary.json" -f $S)
            if (Test-Path -LiteralPath $StaleSummary -PathType Leaf)
            {
                try { Remove-Item -LiteralPath $StaleSummary -Force -ErrorAction Stop }
                catch
                {
                    Write-Host ("ERROR: Could not remove the stream summary {0} an earlier run left: {1}. Remove it, then run again. Nothing was collected (exit 1)." -f $StaleSummary, $_.Exception.Message) -ForegroundColor Red
                    Exit-Wrapper -Code 1
                }
            }
        }

        # A stream's summary file name holds the stream number and this run's
        # id, so another run's summaries are never at these paths. Anything
        # that is there all the same would be read as this run's when this
        # run's stream writes none, so each is removed before any stream
        # starts; one that cannot be removed stops the run here, before
        # anything is collected or any state changes. Only this run's names
        # are touched.
        for ($S = 0; $S -lt $StreamCount; $S++)
        {
            $OldSummaryPath = Join-Path $InventoryRoot (".rda-stream-{0}-{1}-summary.json" -f $RunKey, $S)
            try
            {
                if (Test-Path -LiteralPath $OldSummaryPath -PathType Leaf) { Remove-Item -LiteralPath $OldSummaryPath -Force -ErrorAction Stop }
                if (Test-Path -LiteralPath $OldSummaryPath) { throw 'it is not a file' }
            }
            catch
            {
                Write-Host ("ERROR: could not remove the old stream summary {0}: {1}" -f $OldSummaryPath, $_.Exception.Message) -ForegroundColor Red
                Write-Host "This run could read it as its own stream's summary. Remove it by hand, then run again." -ForegroundColor Yellow
                # A setup stop before any stream starts: exit 1, as for the
                # context snapshot and worker script stops below.
                Write-Host "Exit code 1: an old stream summary could not be removed; no subscription was collected and no consolidated zip was made." -ForegroundColor Yellow
                Exit-Wrapper -Code 1
            }
        }

        # Each stream signs in by importing a snapshot of the parent's Az
        # context, so it does not prompt. The snapshot holds a token cache with
        # a refresh token, so on disk it is kept as short and as private as
        # possible:
        #   - one file per stream, written just before that stream's job is
        #     started, and created readable by this user only (mode 600 on
        #     Linux and macOS, an owner-only access list on Windows);
        #   - its name holds this process's id and start time, so a later run
        #     can tell that the run that wrote it has ended;
        #   - a stream reads its file only once, at start-up, and deletes it
        #     straight after (Run-AllSubscriptions.Stream.ps1);
        #   - the `finally` below deletes any file still there, as its first
        #     step, before the job cleanup, which can wait about a minute;
        #   - the next run deletes the files of a run that was killed.

        # Everything from here until the matching `finally` is the orchestration
        # body. The `finally` guarantees the Az context snapshots are wiped
        # AND that any background jobs are cleaned up, which is the primary
        # reason for this try/finally structure.
        # Declared outside the try so the finally can always see them.
        $Jobs = @()
        $StreamSummaries = @()
        $AzContextSnapshots = @()
        $SnapshotContent = $null
        $SnapshotsOwnerOnly = $true
        # The finally reads these to tell a Ctrl+C while the streams run (exit
        # 130) from an error (rethrown as before) and from the end of the
        # streams (the cleanup only).
        $StreamsStarted = $false
        $StreamsFinished = $false
        $OrchestrationError = $null
        try
        {
            $WorkerScript = Join-Path $PSScriptRoot 'Run-AllSubscriptions.Stream.ps1'
            if (-not (Test-Path -LiteralPath $WorkerScript -PathType Leaf))
            {
                Write-Host ("ERROR: parallel worker script not found at {0}." -f $WorkerScript) -ForegroundColor Red
                Write-Host "Make sure Run-AllSubscriptions.Stream.ps1 is present alongside Run-AllSubscriptions.ps1, or re-run without -ParallelStreams." -ForegroundColor Yellow
                Exit-Wrapper -Code 1
            }
            $StreamsStarted = $true

            # The move of another run's files, after the worker check. The new
            # run id is written in the loop below.
            Move-OtherRunStreamStateFilesOrStop -Files $OtherRunStreamFiles

            # Round-robin split: sub 0 -> stream 0, sub 1 -> stream 1, ..., sub N -> stream (N % StreamCount).
            # This balances the slices regardless of how subscription sizes vary,
            # and keeps slices roughly the same length even when the total
            # subscription count is not evenly divisible by StreamCount.
            $Slices = @()
            for ($i = 0; $i -lt $StreamCount; $i++)
            {
                $Slices += , (New-Object 'System.Collections.Generic.List[object]')
            }
            for ($i = 0; $i -lt $PendingSubscriptions.Count; $i++)
            {
                $Slices[$i % $StreamCount].Add($PendingSubscriptions[$i])
            }

            # Build per-stream output paths up front so we know where to look later.
            for ($S = 0; $S -lt $StreamCount; $S++)
            {
                $SliceList = $Slices[$S]
                $SliceIds = @($SliceList | ForEach-Object { $_.Id })
                $SliceNames = @($SliceList | ForEach-Object { $_.Name })

                # Named with this run's key, so a run for another tenant in the
                # same folder never reads or removes them.
                $SummaryPath = Join-Path $InventoryRoot (".rda-stream-{0}-{1}-summary.json" -f $RunKey, $S)
                $FailuresPath = Join-Path $InventoryRoot ("RunAllSubscriptions_failures_{0}_{1}_stream-{2}.log" -f (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss', [cultureinfo]::InvariantCulture), $RunKey, $S)

                # The subscriptions this stream will run: under -Resume the
                # worker skips those in its own resume file's Completed list
                # (read here before it starts, as the worker reads it; a file
                # it cannot read skips none). This is the count named as not
                # confirmed when the stream's summary is missing or unreadable.
                $PriorDone = @()
                $StreamStatePath = Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $ResumeScope -Stream $S
                if ($Resume -and (Test-Path -LiteralPath $StreamStatePath -PathType Leaf))
                {
                    try
                    {
                        $StreamState = Get-Content -LiteralPath $StreamStatePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                        if ($null -ne $StreamState.Completed) { $PriorDone = @($StreamState.Completed) }
                    }
                    catch { Write-Verbose ("Could not read stream resume file {0}: {1}" -f $StreamStatePath, $_.Exception.Message) }
                }

                # Its summary must hold a row (ResourceCounts or Failed) for
                # each of them to be taken as this run's.
                $ExpectedIds = @($SliceIds | Where-Object { $PriorDone -notcontains $_ })
                $StreamSummaries += [pscustomobject]@{
                    StreamId     = $S
                    SummaryPath  = $SummaryPath
                    FailuresPath = $FailuresPath
                    SubCount     = $ExpectedIds.Count
                    ExpectedIds  = $ExpectedIds
                    # The slice, for a stream that ends without a summary.
                    Subs         = @($SliceList | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name } })
                }

                Write-Host ("[stream-{0}] queued: {1} subscription(s)" -f $S, $SliceList.Count) -ForegroundColor DarkCyan

                # This stream's Az context snapshot. It is written just before
                # the job starts, below. The path is recorded now, so the
                # `finally` also deletes a file whose write failed part-way.
                $SnapshotPath = New-AzContextSnapshotPath -InventoryRoot (Get-AzContextSnapshotFolder -InventoryRoot $InventoryRoot)
                $AzContextSnapshots += $SnapshotPath

                # Write the snapshot. The first is written by Save-AzContext;
                # the others get the same bytes.
                try
                {
                    $Snapshot = Save-StreamAzContextSnapshot -Path $SnapshotPath -Content $SnapshotContent
                }
                catch
                {
                    Write-Host ("ERROR: could not snapshot Az context for stream workers: {0}" -f (Hide-RdaProxySignIn -Text $_.Exception.Message)) -ForegroundColor Red
                    Write-Host "Re-run with -ParallelStreams 1 to use the sequential code path." -ForegroundColor Yellow
                    Exit-Wrapper -Code 1
                }
                $SnapshotContent = $Snapshot.Content
                if (-not $Snapshot.OwnerOnly -and $SnapshotsOwnerOnly)
                {
                    $SnapshotsOwnerOnly = $false
                    Write-Host ("WARNING: could not make the Az context snapshots in {0} readable by this user only. Each holds an Azure token cache until its stream has read it." -f (Split-Path -Parent $SnapshotPath)) -ForegroundColor Yellow
                }

                # The new run id, once, after the first snapshot is written and
                # right before the first stream starts (see the run id note
                # above): a stop before this leaves an earlier run's state whole.
                if ($RunRecordPending) { $RunRecordPending = $false; $RunId = [string]$RunRecord.RunId; $FailedAttempts = Start-RunCollection -Path $ResumeStateFile -Tenant $ResumeScope -Record $RunRecord -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -RoleCheckAdded $RoleCheckAdded }

                # Pass arguments to the worker via a single hashtable so the worker
                # script's named parameters bind correctly. Start-Job's -FilePath
                # mode passes ArgumentList positionally which collides with our
                # named-parameter contract. Switches are only included when they
                # are set, since switch parameters bind correctly from a splatted
                # hashtable when present with value $true.
                # The stream worker names its state file from the run's key:
                # the tenant, or the ResumeScope a -Service run passes below. A
                # -SubscriptionID run never gets here: with one subscription
                # left it runs inline (StreamCount is 1 at most).
                $WorkerArgs = @{
                    TenantID           = $TenantID
                    RunId              = $RunId
                    StreamId           = [string]$S
                    InventoryRoot      = $InventoryRoot
                    ScriptRoot         = $PSScriptRoot
                    AzContextPath      = $SnapshotPath
                    StreamSummaryPath  = $SummaryPath
                    StreamFailuresPath = $FailuresPath
                    SubscriptionIds    = $SliceIds
                    # The retry-list entries for this slice, so a stream that fails
                    # a subscription adds one run to its count (Add-FailedAttempt).
                    PriorFailedAttempts = @($FailedAttempts | Where-Object { $null -ne $_ -and $SliceIds -contains [string]$_.Id })
                    SubscriptionNames  = $SliceNames
                    ConcurrencyLimit   = $ConcurrencyLimit
                    ConsumptionWindowStart = $ConsumptionWindowArgs.ConsumptionWindowStart
                    ConsumptionWindowEnd   = $ConsumptionWindowArgs.ConsumptionWindowEnd
                    # The run's record, which the stream writes into its state file.
                    RunRecordJson      = (ConvertTo-Json -InputObject $RunRecord.Info -Depth 4 -Compress)
                }
                if ($Resume) { $WorkerArgs.Resume = $true }
                if ($ResumeFailedOnly) { $WorkerArgs.ResumeFailedOnly = $true }
                if ($DeviceLogin) { $WorkerArgs.DeviceLogin = $true }
                # A masked stream gets the tokens of its tenant and subscriptions, and reads and adds
                # to this run's names file, so every stream uses the same tokens.
                if ($Obfuscate)
                {
                    $WorkerArgs.Obfuscate = $true
                    $WorkerArgs.PrivateNamesPath = [string]$RdaMaskedScreen.NamesPath
                    $WorkerArgs.TenantToken = [string]$RdaMaskedScreen.TokenOf($TenantID)
                    $WorkerArgs.SubscriptionTokens = [string[]]@($SliceIds | ForEach-Object { [string]$RdaMaskedScreen.TokenOf([string]$_) })
                }
                if ($SkipMetrics) { $WorkerArgs.SkipMetrics = $true }
                if ($SkipConsumption) { $WorkerArgs.SkipConsumption = $true }
                if ($IncludeNetworkResources) { $WorkerArgs.IncludeNetworkResources = $true }
                if ($UseBatchMetrics) { $WorkerArgs.UseBatchMetrics = $true }
                if (-not [string]::IsNullOrEmpty($MetricsProgressFolder)) { $WorkerArgs.MetricsProgressFolder = $MetricsProgressFolder }
                if ($UseBatchMetrics -and $MetricsBatchPerCallIds.Count -gt 0) { $WorkerArgs.MetricsBatchPerCallSubscriptionIds = [string[]]$MetricsBatchPerCallIds }
                # A -Service run: its collectors, and the key of its own resume
                # state, which names the stream's state file.
                if ($Service.Count -gt 0) { $WorkerArgs.Service = [string[]]$Service; $WorkerArgs.ResumeScope = $ResumeScope }
                if ($null -ne $TimeLimitEnd) { $WorkerArgs.TimeLimitMinutes = $TimeLimitMinutes; $WorkerArgs.TimeLimitEnd = $TimeLimitEnd.ToString('o', [cultureinfo]::InvariantCulture) }
                if (-not [string]::IsNullOrEmpty($ObfuscationDictionary)) { $WorkerArgs.ObfuscationDictionary = $ObfuscationDictionary }

                # Named after its stream: the job's Id is not the stream number.
                $Jobs += Start-Job -Name ('stream-{0}' -f $S) -ScriptBlock {
                    param($WorkerScript, $WorkerArgs)
                    & $WorkerScript @WorkerArgs
                } -ArgumentList @($WorkerScript, $WorkerArgs)
            }
            $SnapshotContent = $null

            # Stream output back to the user as it arrives. Receive-Job is
            # non-blocking when called against a still-running job; without this
            # loop the wrapper would appear frozen until every stream completed.
            Write-Host ""
            Write-Host "All streams launched. Streaming output (lines prefixed [stream-N]):" -ForegroundColor Green
            Write-Host ""
            Write-Host ("Note: per-stream tags only prefix the wrapper's narration. The inner script's") -ForegroundColor DarkGray
            Write-Host ("Write-Host/Write-Log output is unprefixed and will interleave across streams.") -ForegroundColor DarkGray
            Write-Host ""
            # Receive-Job prints what a stream printed past this script's print
            # commands, so in a -Obfuscate run it goes through Write-RdaRelayed: the
            # parent's own transcript holds the lines, and what a stream did not
            # print itself (an error of the job) is masked.
            $ShowJobOutput = if ($null -ne (Get-RdaMaskedScreen)) { { Add-RdaJobWarning -Jobs $Jobs; $Jobs | Receive-Job *>&1 | Write-RdaRelayed -FromJob } } else { { $Jobs | Receive-Job } }
            # Initial drain handles the case where every stream crashes immediately
            # (jobs reach Completed state in <1500 ms, so the loop predicate would
            # otherwise be false on first check and we'd skip output streaming).
            # Drain output once before the polling loop, in case all streams
            # finished synchronously between Start-Job and our first poll
            # (jobs reach Completed state in <1500 ms, so the loop predicate would
            # otherwise be false on first check and we'd skip output streaming).
            & $ShowJobOutput
            # Explicit count check is safer than truthiness on the Where-Object
            # result: when zero jobs match, Where-Object returns $null which is
            # falsy, but when one matches it returns a single non-array object
            # whose truthiness varies by PowerShell edition. @(...).Count is
            # always an integer.
            # Wait until every job has finished, not only while one is Running:
            # a job that waits on a prompt is Blocked until the Receive-Job below
            # shows the prompt, and ending the wait then loses the rest of that
            # stream. A job whose worker process dies stays Running until
            # PowerShell fails it (about 60 seconds later on PowerShell 7.6), and
            # is then reported as a stream with no summary.
            $FinishedJobStates = @('Completed', 'Failed', 'Stopped')
            while (@($Jobs | Where-Object { $FinishedJobStates -notcontains [string]$_.State }).Count -gt 0)
            {
                & $ShowJobOutput
                Start-Sleep -Milliseconds 1500
            }
            # Drain anything still buffered after all jobs reached terminal state.
            & $ShowJobOutput
            $StreamsFinished = $true

            # Capture exit codes and any errors from the jobs themselves before removing.
            foreach ($j in $Jobs)
            {
                if ($j.State -ne 'Completed')
                {
                    Write-Host ("[{0}] job ended in state {1}" -f $j.Name, $j.State) -ForegroundColor Yellow
                }
            }
            # Job cleanup is in the `finally` block below so it runs even if any
            # exception was raised during Receive-Job polling or aggregation.

            # Aggregate per-stream summaries into the wrapper's existing
            # accumulators so the consolidated summary at end-of-run looks the
            # same shape as a sequential run.
            $StreamFailedIds = @()
            # The same subs as given in the summaries (Id, Name, Reason), for the
            # retry list when a stream's own state file cannot be read.
            $StreamFailedEntries = @()
            # The subs a stream was collecting when its sign-in ran out, then those it
            # collected just before with data missing: the next run collects them last.
            $StreamSignInStopped = @()
            $StreamSignInIncomplete = @()
            $StreamNoReportIds = @()
            $StreamIncompleteIds = @()
            # The subs of a stream that did not start, for the retry list below.
            $StreamNotStarted = @()
            # The subs of a stream that ended without a summary (it crashed, or
            # its summary cannot be read), for the retry list below.
            $StreamUnfinished = @()
            # The subs a stream did not collect because it could not save their
            # write-ahead count first: named, nothing counted for them.
            $StreamNotAttemptedIds = @()
            foreach ($S in $StreamSummaries)
            {
                # Each stream is read on its own: a throw while one is read
                # makes that stream not confirmed, and the next stream is
                # still read, so no stream's subscriptions drop out of every
                # list. $Recorded is set once the stream is in a list.
                $Recorded = $false
                try
                {
                    if (-not (Test-Path -LiteralPath $S.SummaryPath -PathType Leaf))
                    {
                        # As for a summary that cannot be read: the stream's
                        # subscriptions are not confirmed, not failed.
                        $UnreadableStreamSummaries += [pscustomobject]@{ StreamId = $S.StreamId; SubCount = $S.SubCount; Reason = 'Missing' }
                        $Recorded = $true
                        if ($S.PSObject.Properties['Subs']) { $StreamUnfinished += @($S.Subs | Where-Object { $null -ne $_ }) }
                        Write-Host ("[stream-{0}] WARNING: no summary file at {1} - the stream did not finish cleanly" -f $S.StreamId, $S.SummaryPath) -ForegroundColor Yellow
                        continue
                    }
                    try
                    {
                        $StreamSummary = Get-Content -LiteralPath $S.SummaryPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                    }
                    catch
                    {
                        $UnreadableStreamSummaries += [pscustomobject]@{ StreamId = $S.StreamId; SubCount = $S.SubCount; Reason = 'Unreadable' }
                        $Recorded = $true
                        if ($S.PSObject.Properties['Subs']) { $StreamUnfinished += @($S.Subs | Where-Object { $null -ne $_ }) }
                        Write-Host ("[stream-{0}] ERROR: could not parse summary file {1}: {2}" -f $S.StreamId, $S.SummaryPath, $_.Exception.Message) -ForegroundColor Red
                        continue
                    }
                    # Read, but taken as this run's summary of the stream only
                    # when Resolve-StreamSummary accepts it: a JSON object that
                    # names this run and this stream, has exactly one row
                    # for every subscription the stream ran this time and
                    # none for any other, and holds in
                    # every field the aggregation reads the shape the worker
                    # writes. Anything else ('{}', 'null', a list, another
                    # run's or stream's, too few, repeated or other rows,
                    # a bad value) is
                    # treated as a summary that cannot
                    # be read: not confirmed. Only its checked values are used
                    # below.
                    $Read = Resolve-StreamSummary -Summary $StreamSummary -RunId $RunId -StreamId $S.StreamId -ExpectedIds $S.ExpectedIds -InventoryRoot $InventoryRoot
                    if (-not $Read.Accepted)
                    {
                        $UnreadableStreamSummaries += [pscustomobject]@{ StreamId = $S.StreamId; SubCount = $S.SubCount; Reason = 'Unreadable' }
                        $Recorded = $true
                        if ($S.PSObject.Properties['Subs']) { $StreamUnfinished += @($S.Subs | Where-Object { $null -ne $_ }) }
                        Write-Host ("[stream-{0}] ERROR: summary file {1} is not this run's summary of stream {0}: {2}" -f $S.StreamId, $S.SummaryPath, $Read.Reason) -ForegroundColor Red
                        continue
                    }

                    # All of the stream's values are added together, after
                    # they are all read.
                    if ($Obfuscate) { Add-RdaStreamMaskTotal -Summary $StreamSummary }
                    $SubResourceCounts += @($Read.ResourceCounts)
                    $StreamSummaryCompletedIds += @($Read.ResourceCounts | ForEach-Object { [string]$_.Id })
                    foreach ($f in @($Read.Failed))
                    {
                        $FailedSubscriptions += ("{0} (stream-{1}: {2})" -f $f.Name, $S.StreamId, $f.Reason)
                        $FailedSubscriptionDetail += [pscustomobject]@{ Name = $f.Name; Id = $f.Id }
                        $StreamSummaryFailed += $f
                    }
                    # The subs this stream attempted and failed this run, for the
                    # merge of per-stream state below. A stream that did not start
                    # lists its whole slice as failed but attempted none of it.
                    if ($Read.Status -ne 'failed-to-start')
                    {
                        $StreamFailedIds += @($Read.Failed | ForEach-Object { $_.Id })
                        $StreamFailedEntries += @($Read.Failed)
                    }
                    else
                    {
                        # Not collected this run either: each goes on the retry
                        # list (below), so -ResumeFailedOnly retries it. The cause
                        # is the stream's, not the subscription's, so its count
                        # of failed runs stays as it was. Whatever step stopped
                        # the stream (it did not load the Az.Accounts module,
                        # 'module', or its Az context snapshot, 'autosave' or
                        # 'import'), its subscriptions are marked as not counted,
                        # so a new entry starts at 0, the run says so, and the
                        # next run uses one stream, which needs neither.
                        $StreamNotStarted += @($Read.Failed | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) -and [string]$_.Id -ne '<unknown>' } |
                                ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name; Reason = [string]$_.Reason; NotCounted = $true } })
                    }
                    # The subs this stream did not collect; nothing is counted for
                    # them (they keep the entry they had). Stopped by network loss
                    # (Network): nothing went wrong with the subscription, so it
                    # is named under Not Collected, as in a sequential run, and
                    # -Resume collects it. Not saved before collection: the stream
                    # itself failed, so it is named as failed.
                    foreach ($n in @($Read.NotAttempted))
                    {
                        if ($n.SignInStopped -eq $true) { $StreamSignInStopped += [string]$n.Id }
                        $StreamNotAttemptedIds += [string]$n.Id
                        if ($n.Network -eq $true)
                        {
                            $NotAttemptedSubscriptions += [pscustomobject]@{ Id = [string]$n.Id; Name = [string]$n.Name; Reason = [string]$n.Reason }
                            continue
                        }
                        # Not collected because the time limit of the run was over (TimeLimit).
                        if ($n.TimeLimit -eq $true)
                        {
                            $TimeLimitSubscriptions += [pscustomobject]@{ Id = [string]$n.Id; Name = [string]$n.Name }
                            continue
                        }
                        # Not collected because the stream's sign-in ran out (its reason
                        # is the fixed one), the one whose collection met it included:
                        # named under Sign-In Ran Out, as in a sequential run, and
                        # -Resume collects it.
                        if ([string]$n.Reason -ceq $SignInLostReason)
                        {
                            $SignInStopSubscriptions += [pscustomobject]@{ Id = [string]$n.Id; Name = [string]$n.Name; Reason = [string]$n.Reason; SignIn = $(if ($null -ne $n.PSObject.Properties['SignIn']) { [string]$n.SignIn } else { '' }) }
                            continue
                        }
                        $FailedSubscriptions += ("{0} (stream-{1}: {2})" -f $n.Name, $S.StreamId, $n.Reason)
                        $FailedSubscriptionDetail += [pscustomobject]@{ Name = $n.Name; Id = $n.Id }
                    }
                    # The subs this stream collected this run without a zip being written.
                    $StreamNoReportIds += @($Read.NoReport | ForEach-Object { $_.Id })
                    $NoReportSubs += @($Read.NoReport | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name } })
                    # The report zip of each subscription this stream collected
                    # that wrote one, complete or not.
                    $RunReports = @(@($RunReports) + @($Read.RunReports))
                    # The subs this stream collected this run with metrics or
                    # consumption left incomplete, with their reason, for the
                    # retry list when the stream's own state file cannot be read.
                    $StreamIncompleteIds += @($Read.Incomplete | ForEach-Object { $_.Id })
                    $StreamFailedEntries += @($Read.Incomplete)
                    if ($Read.ProxySignIn) { $StreamProxySignIn = $true }
                    $StreamSignInIncomplete += @($Read.Incomplete | Where-Object { $null -ne $_ -and $_.SignInStopped -eq $true } | ForEach-Object { [string]$_.Id })
                    # Kept reports the network stop left incomplete (Network), as in a sequential run.
                    $NetworkStopKept += @($Read.Incomplete | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Network'] -and $_.Network -eq $true } | ForEach-Object { [pscustomobject]@{ Id = [string]$_.Id; Name = [string]$_.Name } })
                    # Each stream skips (on -Resume) the subs its own state file lists
                    # as completed, so only the stream knows which ones it skipped.
                    foreach ($k in @($Read.Skipped)) { $SkippedSubscriptions += [pscustomobject]@{ Id = $k.Id; Name = $k.Name } }
                    if ($null -ne $Read.ConsumptionRecords)
                    {
                        if ($null -eq $Global:ConsumptionRecordCount) { $Global:ConsumptionRecordCount = 0 }
                        $Global:ConsumptionRecordCount = [int]$Global:ConsumptionRecordCount + $Read.ConsumptionRecords
                    }
                    if (@($Read.ConsumptionFailedSubs).Count -gt 0)
                    {
                        if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
                        $Global:ConsumptionFailedSubs += @($Read.ConsumptionFailedSubs)
                    }
                    if (@($Read.MetricsFailedSubs).Count -gt 0)
                    {
                        if ($null -eq $Global:MetricsFailedSubs) { $Global:MetricsFailedSubs = @() }
                        $Global:MetricsFailedSubs += @($Read.MetricsFailedSubs)
                    }
                    if (@($Read.CollectorFailures).Count -gt 0)
                    {
                        if ($null -eq $Global:CollectorFailures) { $Global:CollectorFailures = @() }
                        $Global:CollectorFailures += @($Read.CollectorFailures)
                    }
                    $Recorded = $true

                    # Surface stream-level failures (failed-to-start, etc.) so the
                    # wrapper transcript distinguishes "the whole stream broke" from
                    # "the stream ran fine but some subs in it failed". Per-sub
                    # failures are folded into $FailedSubscriptions above.
                    if ($Read.Status -and $Read.Status -ne 'ok' -and $Read.Status -ne 'partial-failure')
                    {
                        $ReasonText = if ($Read.StatusReason) { $Read.StatusReason } else { '(no reason given)' }
                        Write-Host ("[stream-{0}] stream status: {1} - {2}" -f $S.StreamId, $Read.Status, $ReasonText) -ForegroundColor Red
                    }

                    # If a stream wrote a failures log, add it to the wrapper's diag-file
                    # accumulator so the final summary surfaces the path. The wrapper's
                    # existing $DiagFile was nullable; using a single concatenated log
                    # avoids breaking that contract.
                    if ((Test-Path -LiteralPath $S.FailuresPath -PathType Leaf) -and ((Get-Item -LiteralPath $S.FailuresPath).Length -gt 0))
                    {
                        if ($null -eq $DiagFile)
                        {
                            $DiagFile = Join-Path $InventoryRoot ("RunAllSubscriptions_failures_{0}_{1}.log" -f (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss-fff', [cultureinfo]::InvariantCulture), [guid]::NewGuid().ToString().Substring(0, 4))
                        }
                        try
                        {
                            Get-Content -LiteralPath $S.FailuresPath -Raw | Out-File -LiteralPath $DiagFile -Append -Encoding utf8
                        }
                        catch
                        {
                            $DiagFileWarned = Write-FailuresLogWarning -Path $DiagFile -Reason $_.Exception.Message -Said $DiagFileWarned
                        }
                    }
                }
                catch
                {
                    # Its values were not added: not confirmed. After they
                    # were added, only a console line or the failures log
                    # was lost, and the stream stays confirmed.
                    $ReadError = $_.Exception.Message
                    if (-not $Recorded)
                    {
                        $UnreadableStreamSummaries += [pscustomobject]@{ StreamId = $S.StreamId; SubCount = $S.SubCount; Reason = 'Unreadable' }
                        if ($S.PSObject.Properties['Subs']) { $StreamUnfinished += @($S.Subs | Where-Object { $null -ne $_ }) }
                        try { Write-Host ("[stream-{0}] ERROR: could not read the summary of stream {0}: {1}" -f $S.StreamId, $ReadError) -ForegroundColor Red }
                        catch { $null = $_ }
                    }
                    else
                    {
                        try { Write-Host ("[stream-{0}] WARNING: after its results were read: {1}" -f $S.StreamId, $ReadError) -ForegroundColor Yellow }
                        catch { $null = $_ }
                    }
                }
            }

            # Saved before the merge below, which can stop the run; every later save keeps the list.
            $StreamSignInStopped = @($StreamSignInStopped + $StreamSignInIncomplete)
            if ($StreamSignInStopped.Count -gt 0) { Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -SignInStopped $StreamSignInStopped }

            # When parallel streams have completed (clean or otherwise), merge each
            # stream's resume-state file into the unified resume-state file so a
            # subsequent -Resume run picks up correctly. The unified file is also
            # what the existing "clean run -> remove resume state" logic below
            # will look at.
            # Discover every per-stream resume file on disk for this tenant. See
            # Get-StreamResumeStateFiles for why this is a full-disk scan rather
            # than an iteration over 0..($StreamCount-1).
            $AllStreamFiles = @(Get-RunStreamStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope -RunId $RunId)
            $AllCompletedFromStreams = @()
            $AllFailedFromStreams = @()
            $ReadStreamFiles = @()
            $RunEndUnreadable = $false
            $AllReportsFromStreams = @()
            # As at the start: a file that cannot be opened stops the run,
            # before the stream resume state files are merged and before any
            # of them is removed (the finally below still removes the context
            # snapshot and the jobs). Some rows of the stream summaries are
            # held nowhere else (a stream that failed to start, or whose state
            # write failed), so those rows are first written to the resume
            # state: the next run's -ResumeFailedOnly retries those failures
            # too. When that write fails, they are written to a stream resume
            # state file of their own (Save-StreamSummaryOnlyState), which the
            # next run's start reads, so its -ResumeFailedOnly retries them
            # all the same. The summaries are removed only once one of those
            # writes worked (or there was nothing to write). When both failed,
            # they are kept and the stop names each subscription whose record
            # is in no file, and how to run it again. The file that could not
            # be opened is kept, and the next run's start stops on it until
            # it can be read.
            # The text of each file, by its place in $AllStreamFiles.
            $StreamTexts = [object[]]::new($AllStreamFiles.Count)
            $UnopenedStreamFiles = @()
            for ($i = 0; $i -lt $AllStreamFiles.Count; $i++)
            {
                try { $StreamTexts[$i] = Get-Content -LiteralPath $AllStreamFiles[$i].FullName -Raw -ErrorAction Stop }
                catch { $UnopenedStreamFiles += [pscustomobject]@{ Path = $AllStreamFiles[$i].FullName; Reason = $_.Exception.Message } }
            }
            if ($UnopenedStreamFiles.Count -gt 0)
            {
                $SummaryOnly = Select-StreamSummaryOnlyRows -StreamTexts $StreamTexts -SummaryCompletedIds $StreamSummaryCompletedIds -SummaryFailed $StreamSummaryFailed
                $SummarySaved = $false
                $HasSummaryOnly = $SummaryOnly.CompletedIds.Count -gt 0 -or $SummaryOnly.Failed.Count -gt 0
                if ($HasSummaryOnly)
                {
                    if ($SummaryOnly.CompletedIds.Count -gt 0)
                    {
                        $CompletedIds = @($CompletedIds + $SummaryOnly.CompletedIds | Sort-Object -Unique)
                    }
                    $SummaryFailedAttempts = @()
                    foreach ($f in $SummaryOnly.Failed)
                    {
                        $SummaryFailedAttempts += @(Add-FailedAttempt -Existing @($FailedAttempts | Where-Object { $_ -and $_.Id -eq $f.Id }) -Id $f.Id -Name $f.Name -Reason $f.Reason)
                    }
                    # Each entry counts one more run on top of its own: the
                    # higher count wins, so a clock moved back cannot undo it.
                    $FailedAttempts = Merge-RecoveredFailedAttempts -ExistingFailedAttempts $FailedAttempts -RecoveredFailedAttempts $SummaryFailedAttempts -CompletedIds $CompletedIds
                    $SummarySaved = Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports -PassThru
                }
                $SummaryStateFile = $null
                if ($HasSummaryOnly -and -not $SummarySaved)
                {
                    # The resume state could not be written: the rows go to a
                    # stream resume state file of their own, which every later
                    # run's start reads (see Save-StreamSummaryOnlyState).
                    $SummaryStateFile = Save-StreamSummaryOnlyState -InventoryRoot $InventoryRoot -Tenant $ResumeScope -RunId $RunId -RunRecord $RunRecord -CompletedIds $SummaryOnly.CompletedIds -FailedAttempts $SummaryFailedAttempts
                }
                if ($HasSummaryOnly -and -not $SummarySaved -and -not $SummaryStateFile)
                {
                    # The summaries are the only record of these rows: kept.
                    $Unsaved = @(foreach ($f in $SummaryOnly.Failed) { [pscustomobject]@{ Name = [string]$f.Name; Id = [string]$f.Id; Outcome = 'failed' } })
                    $Unsaved += @(foreach ($Id in $SummaryOnly.CompletedIds) { [pscustomobject]@{ Name = [string](@($Subscriptions | Where-Object { [string]$_.Id -eq $Id }) | Select-Object -First 1).Name; Id = $Id; Outcome = 'worked' } })
                    Stop-StreamResumeStateUnopened -Unopened $UnopenedStreamFiles -InventoryRoot $InventoryRoot -Unsaved $Unsaved -KeptSummaries @($StreamSummaries | ForEach-Object { $_.SummaryPath } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
                }
                Remove-StreamSummaryFiles -StreamSummaries $StreamSummaries
                Stop-StreamResumeStateUnopened -Unopened $UnopenedStreamFiles -InventoryRoot $InventoryRoot -SummarySaved:$SummarySaved -SummaryStateFile ([string]$SummaryStateFile)
            }

            # The rows of the stream summaries that no stream resume state
            # file holds (a stream that failed to start, or whose state write
            # failed). Should the resume state not be written below, they are
            # written to a stream resume state file of their own before the
            # stream summaries are removed.
            $SummaryOnly = Select-StreamSummaryOnlyRows -StreamTexts $StreamTexts -SummaryCompletedIds $StreamSummaryCompletedIds -SummaryFailed $StreamSummaryFailed
            foreach ($StreamFile in $AllStreamFiles)
            {
                $Obj = Read-StreamResumeStateFile -Path $StreamFile.FullName
                if ($null -eq $Obj -or -not $Obj.PSObject.Properties['Completed'])
                {
                    # Its records are not used, so none of this run's
                    # subscriptions counts as completed and a later -Resume
                    # collects them all (see $RunEndUnreadable below). Moved aside with a
                    # warning, not deleted. One that cannot be moved aside ends
                    # the run with exit 1 (below).
                    $RunEndUnreadable = $true
                    $Unreadable = Move-UnreadableStreamStateFile -File $StreamFile -AtRunEnd
                    $UnreadableStreamFiles = @(@($UnreadableStreamFiles | Where-Object { $null -ne $_ }) + $Unreadable)
                    if ($Unreadable.NotMoved) { $StreamStateNotMoved += $Unreadable }
                    continue
                }
                $ReadStreamFiles += $StreamFile
                if ($null -ne $Obj.Completed)
                {
                    $AllCompletedFromStreams += @($Obj.Completed)
                }
                # The report zip each stream recorded per completed sub.
                if ($Obj.PSObject.Properties['Reports'] -and $null -ne $Obj.Reports)
                {
                    $AllReportsFromStreams += @($Obj.Reports)
                }
                # Per-stream files written by workers also carry their
                # FailedAttempts entries. Merge by Id so the unified
                # state file reflects every stream's failures, with the
                # most-recent attempt's Reason/LastFailedAt winning when
                # the same sub appears in multiple streams (which would
                # only happen across re-runs with different slicing).
                # An older file has no FailedAttempts list.
                if ($Obj.PSObject.Properties['FailedAttempts'] -and $null -ne $Obj.FailedAttempts)
                {
                    $AllFailedFromStreams += @($Obj.FailedAttempts | Where-Object { $null -ne $_ })
                }
            }
            if ($AllCompletedFromStreams.Count -gt 0)
            {
                $CompletedIds = @($CompletedIds + $AllCompletedFromStreams | Sort-Object -Unique)
            }
            # The same stream still names a subscription that worked in its
            # summary's success rows. Its id goes in the completed set too, so
            # its old failure entry is cleared and -ResumeFailedOnly does not
            # run it again. A success row is this run's outcome for that id.
            $SummaryCompletedIds = @($StreamSummaryCompletedIds | Where-Object { $_ -and $AllCompletedFromStreams -notcontains $_ })
            if ($SummaryCompletedIds.Count -gt 0)
            {
                $CompletedIds = @($CompletedIds + $SummaryCompletedIds | Sort-Object -Unique)
            }
            # Last, so a report a stream recorded this run replaces an earlier one.
            $CompletedReports = @(@($CompletedReports) + @($AllReportsFromStreams))
            # A stream whose summary is missing or could not be read names no
            # zip in a success row, so its subscriptions' zips are selected by
            # the records its own state file holds (this tenant's file).
            $UnconfirmedIds = @($StreamUnfinished | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
            $UnconfirmedStreamReports = @($AllReportsFromStreams | Where-Object { $null -ne $_ -and $_ -isnot [string] -and $_ -isnot [ValueType] -and $_.PSObject.Properties['Id'] -and $UnconfirmedIds -contains [string]$_.Id })
            # A sub a stream failed this run is not completed, even when an earlier
            # run completed it: take it off the list and drop its report record,
            # as the sequential branch does, so the merge below keeps the
            # failure and a later -Resume collects the sub again. The same goes for
            # a sub a stream collected this run without a zip being written, and
            # for one whose metrics or consumption were left incomplete.
            $FailedThisRun = @($StreamFailedIds | Where-Object { $_ })
            # A sub of a stream that did not start was not collected either, so an
            # earlier completion of it ends too (a new run can slice a
            # completed sub): a later run that continues this one collects it
            # instead of carrying an old report.
            $NotStartedIds = @($StreamNotStarted | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
            # A sub of a stream that ended without a summary, which its own state
            # file does not list as completed this run, was not collected either.
            $StreamFileCompletedIds = @($AllCompletedFromStreams | Where-Object { $_ } | ForEach-Object { [string]$_ })
            $Unfinished = @($StreamUnfinished | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace([string]$_.Id) -and $StreamFileCompletedIds -notcontains [string]$_.Id })
            $NotCompletedThisRun = @(@($FailedThisRun) + @($StreamNoReportIds | Where-Object { $_ }) + @($StreamIncompleteIds | Where-Object { $_ }) + @($NotStartedIds) + @($Unfinished | ForEach-Object { [string]$_.Id }))
            if ($NotCompletedThisRun.Count -gt 0)
            {
                $CompletedIds = @($CompletedIds | Where-Object { $NotCompletedThisRun -notcontains $_ })
                $CompletedReports = @($CompletedReports | Where-Object { $null -ne $_ -and $NotCompletedThisRun -notcontains [string]$_.Id })
            }
            if ($RunEndUnreadable)
            {
                # Fail-safe: a file that cannot be read may hold this run's
                # failure of a subscription that an earlier run, or a file an
                # earlier run left, lists as completed. Which stream's records
                # were lost is not known, so none of this run's subscriptions
                # keeps a completion and -Resume collects them all again.
                $ThisRunIds = @($Slices | ForEach-Object { $_ } | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
                $CompletedIds = @($CompletedIds | Where-Object { $ThisRunIds -notcontains [string]$_ })
            }
            # Reconcile failed attempts from all streams against the unified list.
            # The parent's count per sub before this run: a stream counts one more
            # failed run before it collects a sub (write-ahead), so an entry with
            # more failed runs than this is this run's (the clock is not read).
            $PriorAttempts = @{}
            foreach ($P in @($FailedAttempts | Where-Object { $null -ne $_ })) { $PriorAttempts[[string]$P.Id] = Get-FailedAttemptCount -Entry $P }
            # Per sub the entry with the most failed runs wins (a stream's
            # write-ahead count over the parent's entry, whatever the clocks
            # say: Merge-RecoveredFailedAttempts), and a completion drops it.
            $FailedAttempts = Merge-RecoveredFailedAttempts -ExistingFailedAttempts $FailedAttempts -RecoveredFailedAttempts $AllFailedFromStreams -CompletedIds $CompletedIds
            # A stream that did not start wrote no state, so its subs are added
            # here, after the merge, which drops entries of completed subs. The
            # stream's cause (it did not load the Az.Accounts module or its Az
            # context snapshot) is not the subscription's, so an entry already
            # there keeps its count of failed runs, and a new one starts at 0;
            # each is marked as not counted (Add-FailedAttempt -NotCounted). A name
            # the stream did not have is taken from the run's list.
            foreach ($NotStarted in @($StreamNotStarted | Where-Object { $null -ne $_ }))
            {
                $NotStartedId = [string]$NotStarted.Id
                $NotStartedName = [string]$NotStarted.Name
                if ($NotStartedName -eq '<unknown>') { $NotStartedName = [string](@($Subscriptions | Where-Object { [string]$_.Id -eq $NotStartedId }) | Select-Object -First 1).Name }
                $Before = @($FailedAttempts | Where-Object { $null -ne $_ -and [string]$_.Id -eq $NotStartedId }) | Select-Object -First 1
                $FailedAttempts = Add-FailedAttempt -Existing $FailedAttempts -Id $NotStartedId -Name $NotStartedName -Reason ([string]$NotStarted.Reason) -NotCounted:([bool]$NotStarted.NotCounted)
                if ($null -ne $Before)
                {
                    # Get-FailedAttemptCount: a count of 0 (an entry that was
                    # never counted) stays 0; an entry with no count is 1.
                    $Kept = Get-FailedAttemptCount -Entry $Before
                    foreach ($Entry in @($FailedAttempts | Where-Object { $null -ne $_ -and [string]$_.Id -eq $NotStartedId })) { $Entry.Attempts = $Kept }
                }
            }
            # Each sub of a stream that ended without a summary goes on the retry
            # list, unless its stream's own file already recorded this run's
            # failure of it (merged above). A stream starts from the parent's
            # entries for its slice and saves them as they are, so only an entry
            # it counted on from them this run (more failed runs than the
            # parent's entry: #68, whatever the clocks say) counts. A stream
            # saves and reads back one more failed run of a sub ahead of
            # collecting it (write-ahead), so when its own file of this run was
            # read, a sub that file holds no such count for was never reached:
            # its entry keeps its count (0 for a new one). When that file is
            # missing or could not be read, which subs it reached is not known,
            # so each counts one more failed run: a sub that ends its stream on
            # every run still reaches the retry limit.
            $FailedThisRunIds = @($AllFailedFromStreams | Where-Object {
                    $null -ne $_ -and (Get-FailedAttemptCount -Entry $_) -gt $(if ($PriorAttempts.ContainsKey([string]$_.Id)) { $PriorAttempts[[string]$_.Id] } else { 0 })
                } | ForEach-Object { [string]$_.Id })
            $ReadStreamPaths = @($ReadStreamFiles | ForEach-Object { [System.IO.Path]::GetFullPath($_.FullName) })
            $StreamFileReadIds = @(foreach ($StreamRow in @($StreamSummaries | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Subs'] }))
                {
                    if ($ReadStreamPaths -contains [System.IO.Path]::GetFullPath((Get-ResumeStatePath -InventoryRoot $InventoryRoot -Tenant $ResumeScope -Stream ([string]$StreamRow.StreamId)))) { @($StreamRow.Subs | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id }) }
                })
            foreach ($Lost in @($Unfinished | Where-Object { $FailedThisRunIds -notcontains [string]$_.Id }))
            {
                $LostReason = 'its stream ended without a summary (see the stream lines above)'
                if ($StreamFileReadIds -contains [string]$Lost.Id) { $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id ([string]$Lost.Id) -Name ([string]$Lost.Name) -Reason $LostReason -AtLeast 0 }
                else { $FailedAttempts = Add-FailedAttempt -Existing $FailedAttempts -Id ([string]$Lost.Id) -Name ([string]$Lost.Name) -Reason $LostReason }
            }
            # A sub a stream's summary lists as failed whose failure this run its
            # stream's own file does not hold (that file could not be read, or
            # holds only the parent's entry because a save did not reach the disk)
            # goes on the retry list here as one more failed run, so
            # -ResumeFailedOnly retries it and the count stays right.
            # An incomplete row of a run the network stopped (Network) is not counted:
            # its stream took its write-ahead count back on purpose.
            foreach ($FailedEntry in @($StreamFailedEntries | Where-Object { $null -ne $_ -and $FailedThisRunIds -notcontains [string]$_.Id -and -not ($_.PSObject.Properties['Network'] -and $_.Network -eq $true) }))
            {
                $EntryName = if ($FailedEntry.PSObject.Properties['Name']) { [string]$FailedEntry.Name } else { '' }
                $EntryReason = if ($FailedEntry.PSObject.Properties['Reason']) { [string]$FailedEntry.Reason } else { '' }
                $FailedAttempts = Add-FailedAttempt -Existing $FailedAttempts -Id ([string]$FailedEntry.Id) -Name $EntryName -Reason $EntryReason
            }
            $StreamStateSaved = $true
            if ($AllCompletedFromStreams.Count -gt 0 -or $AllFailedFromStreams.Count -gt 0 -or $SummaryCompletedIds.Count -gt 0 -or $RunEndUnreadable -or $NotCompletedThisRun.Count -gt 0)
            {
                Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                # Read back: Save-CompletedSubscriptionIds only warns when its
                # write fails, and the per-stream files may then hold the only
                # copy of their records. Each retry entry is compared whole, the
                # completed list as a set, and the reports (Test-ResumeStateSaved).
                $StreamStateSaved = Test-ResumeStateSaved -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
            }
            # When the resume state could not be written, the rows only the
            # stream summaries hold are kept in no stream resume state file,
            # so they go to one of their own: the start of every later run
            # reads it, as it reads the kept stream resume state files. Should
            # that write fail too, the stream summaries are kept and the
            # warning names each subscription whose record they alone hold.
            # Else the summaries are removed.
            $SummaryStateFile = $null
            $HasSummaryOnly = $SummaryOnly.CompletedIds.Count -gt 0 -or $SummaryOnly.Failed.Count -gt 0
            $KeepSummaries = $false
            if (-not $StreamStateSaved -and $HasSummaryOnly)
            {
                $SummaryOnlyFailedIds = @($SummaryOnly.Failed | ForEach-Object { [string]$_.Id })
                $SummaryOnlyAttempts = @($FailedAttempts | Where-Object { $_ -and $SummaryOnlyFailedIds -contains [string]$_.Id })
                $SummaryStateFile = Save-StreamSummaryOnlyState -InventoryRoot $InventoryRoot -Tenant $ResumeScope -RunId $RunId -RunRecord $RunRecord -CompletedIds $SummaryOnly.CompletedIds -FailedAttempts $SummaryOnlyAttempts
                if ($SummaryStateFile)
                {
                    # Its own guard, as the warnings below: the console can be gone.
                    try { Write-Host ("WARNING: the resume state could not be written, so the records held only in the stream summaries were written to the stream resume state file {0}; the next run reads it at its start." -f $SummaryStateFile) -ForegroundColor Yellow }
                    catch { $null = $_ }
                }
                else
                {
                    $KeepSummaries = $true
                    $StreamRecordsUnsaved = $true
                    $Unsaved = @(foreach ($f in $SummaryOnly.Failed) { [pscustomobject]@{ Name = [string]$f.Name; Id = [string]$f.Id; Outcome = 'failed' } })
                    $Unsaved += @(foreach ($Id in $SummaryOnly.CompletedIds) { [pscustomobject]@{ Name = [string](@($Subscriptions | Where-Object { [string]$_.Id -eq $Id }) | Select-Object -First 1).Name; Id = $Id; Outcome = 'worked' } })
                    # Its own guard, as the warnings below: the console can be gone.
                    try { Write-StreamSummaryUnsaved -Unsaved $Unsaved -KeptSummaries @($StreamSummaries | ForEach-Object { $_.SummaryPath } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) }
                    catch { $null = $_ }
                }
            }
            # Clean up per-stream summary JSON files (the data is now folded into
            # the wrapper's accumulators and held in the resume state or a
            # stream resume state file). Per-stream failures logs are NOT
            # deleted - they are referenced from the merged $DiagFile via
            # Append above. The Az context snapshot cleanup lives in the
            # `finally` block below so it runs even on failure paths.
            if (-not $KeepSummaries)
            {
                Remove-StreamSummaryFiles -StreamSummaries $StreamSummaries
            }
            # Also delete per-stream resume files now that the unified file holds
            # the truth - this prevents drift if a future run uses a different
            # stream count. Only the files the merge loop above read are
            # deleted, whatever this run's -ParallelStreams value, and only once
            # the resume state on disk holds their records; one it could not
            # read was moved aside (or, when it could not be, left alone). A
            # file kept, or one that cannot be removed, keeps the resume state.
            if (-not $StreamStateSaved)
            {
                if ($ReadStreamFiles.Count -gt 0)
                {
                    Write-Host ("WARNING: The resume state file {0} does not hold every record of this run's per-stream files, so they are kept for the next run: {1}" -f $ResumeStateFile, (@($ReadStreamFiles | ForEach-Object { $_.FullName }) -join ', ')) -ForegroundColor Yellow
                    $LeftStreamFiles += @($ReadStreamFiles | ForEach-Object { $_.FullName })
                }
            }
            else
            {
                foreach ($StreamFile in $ReadStreamFiles)
                {
                    $PerStreamFile = $StreamFile.FullName
                    try { Remove-Item -LiteralPath $PerStreamFile -Force -ErrorAction Stop }
                    catch
                    {
                        Write-Host ("WARNING: Could not remove the per-stream resume state file {0}: {1}. Its records are saved; this run keeps the resume state and ends with exit 2. Remove it before the next run." -f $PerStreamFile, $_.Exception.Message) -ForegroundColor Yellow
                        $LeftStreamFiles += $PerStreamFile
                    }
                }
            }
            # The files folded in at startup are on disk until removed, so the
            # read above covered them too: they are done.
            $FoldedStreamFiles = @()
            $FoldedRecordIds = @()
        }
        catch
        {
            # Kept; the run stops after the cleanup below, through Exit-Wrapper.
            $OrchestrationError = $_
        }
        finally
        {
            # Unconditional cleanup of the Az context snapshots and background jobs.
            # Runs whether the orchestration succeeded, threw mid-aggregation, or
            # was interrupted via Ctrl+C while a child stream was still running.

            # 1. Az context snapshots, first: nothing below needs them, and the
            # job cleanup can wait for about a minute (Stop-Job waits that long
            # for a job whose worker process has already exited, as after a
            # Ctrl+C in a terminal); a run ended during that minute, for
            # example by closing the terminal window, would otherwise leave the
            # files. Each file holds a token cache with a refresh token, which
            # can get new access tokens after the ones in the file expire, so
            # it must not stay on disk. A stream normally deletes its own file
            # once read; this catches a stream that never got that far.
            # Best-effort: warn if the delete fails but do not propagate the
            # error - that would mask the real exit reason.
            foreach ($Failure in @(Remove-AzContextSnapshot -Path $AzContextSnapshots))
            {
                Write-Host ("WARNING: could not remove Az context snapshot at {0}: {1}" -f $Failure.Path, $Failure.Message) -ForegroundColor Yellow
                Write-Host ("  This file contains an Azure token cache; remove it with: {0}" -f (Get-RemoveFileCommand -Path $Failure.Path)) -ForegroundColor Yellow
            }

            # 2. Background jobs. If we threw before $jobs was declared, the
            # variable is null/empty and Remove-Job is a no-op. Each job is a
            # separate `pwsh` process holding the imported Az context in
            # memory; leaving them running after the parent exits would leak
            # both processes and authentication state.
            if ($null -ne $Jobs -and @($Jobs).Count -gt 0)
            {
                try
                {
                    # Stop any still-running jobs first so Remove-Job doesn't
                    # block waiting for them.
                    @($Jobs | Where-Object { $_.State -eq 'Running' }) | ForEach-Object {
                        try { Stop-Job -Job $_ -ErrorAction SilentlyContinue } catch {}
                    }
                    $Jobs | Remove-Job -Force -ErrorAction SilentlyContinue
                }
                catch
                {
                    Write-Host ("WARNING: could not fully clean up background jobs: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
                }
            }

            # 3. A Ctrl+C while the streams ran: the jobs are stopped and the
            # snapshots are gone, so end with exit 130. Each stream's resume
            # state stays on disk for -Resume, and Exit-Wrapper releases the
            # run lock. The per-stream state files this run folded in at
            # startup are not deleted on the way out: the streams have written
            # what they collected into those same files, which the resume
            # state file does not hold until the end-of-run merge.
            # A stream that has ended left its summary file. No later run reads it (its
            # name holds this run's id), and the stream's own resume state holds its rows.
            if ($StreamsStarted -and -not $StreamsFinished -and $null -eq $OrchestrationError)
            {
                Remove-StreamSummaryFiles -StreamSummaries $StreamSummaries
                $FoldedStreamFiles = @()
                $FoldedRecordIds = @()
                Exit-WrapperInterrupted -InventoryRoot $InventoryRoot -OwnsProcessExit $WrapperOwnsProcessExit -MaxAgeDays $ResumeMaxAgeDays
            }
        }
        # An error inside the orchestration stops the run with its cause, through
        # Exit-Wrapper: an error left to end the script would leave the process
        # open when a call given up earlier still waits.
        if ($null -ne $OrchestrationError)
        {
            # As at a Ctrl+C (step 3 above): once the streams have started, the
            # per-stream state files this run folded in at startup are not
            # deleted on the way out, since the streams write what they collect
            # into those same files.
            if ($StreamsStarted) { $FoldedStreamFiles = @(); $FoldedRecordIds = @() }
            Write-Host ("ERROR: The run stopped: {0}" -f (Hide-RdaProxySignIn -Text $OrchestrationError.Exception.Message)) -ForegroundColor Red
            Exit-Wrapper -Code 1
        }
    }
}

Set-RdaStopNotice -Folder $InventoryRoot -Line (Get-WrapperStoppedLine -Stage Collected -InventoryRoot $InventoryRoot)
Write-Host "All subscriptions processed!" -ForegroundColor Green

# A -Resume run skips the subscriptions an earlier run completed, but their
# reports still belong in this run's consolidated zip. Each one's recorded zip is
# carried in after Get-ResumeCarriedReports checks it; one that cannot be carried
# is named under the FAILED (earlier report not carried) banner at the end and
# sets exit code 2.
$CarriedReports = @()
$UncarriedSkipped = @()
if ($Resume -and @($SkippedSubscriptions).Count -gt 0)
{
    # The zips this run's own rows name: an earlier record that names one of
    # them is not carried, as one zip holds one subscription's report.
    $ClaimedByThisRun = @(@($SubResourceCounts | ForEach-Object { [string]$_.Zip }) + @(@($RunReports) + @($UnconfirmedStreamReports) | Where-Object { $null -ne $_ -and $_ -isnot [string] -and $_ -isnot [ValueType] -and $_.PSObject.Properties['Zip'] } | ForEach-Object { [string]$_.Zip }) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $ResumeCarry = Get-ResumeCarriedReports -SkippedSubscriptions $SkippedSubscriptions -Reports $CompletedReports -InventoryRoot $InventoryRoot -Obfuscated ([bool]$Obfuscate) -ClaimedZips $ClaimedByThisRun
    $CarriedReports = @($ResumeCarry.Carried)
    $UncarriedSkipped = @($ResumeCarry.Missing)
    if ($CarriedReports.Count -gt 0)
    {
        Write-Host ("Resume: carrying {0} report(s) of subscription(s) completed by an earlier run into the consolidated zip." -f $CarriedReports.Count) -ForegroundColor Cyan
        # When each carried report was written, so an old one is visible here.
        # There is no age limit; the age is read from the zip's last-write time.
        foreach ($Carried in $CarriedReports)
        {
            $ZipItem = Get-Item -LiteralPath $Carried.Zip -ErrorAction SilentlyContinue
            if ($null -eq $ZipItem)
            {
                Write-Host ("  - {0}: report date unknown" -f $Carried.Name) -ForegroundColor Cyan
                continue
            }
            $AgeDays = [int][math]::Max(0, [math]::Floor(((Get-Date).ToUniversalTime() - $ZipItem.LastWriteTimeUtc).TotalDays))
            Write-Host ("  - {0}: report written {1}, {2} day(s) ago" -f $Carried.Name, $ZipItem.LastWriteTime.ToString('yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture), $AgeDays) -ForegroundColor Cyan
        }
    }
}
$CarriedFolderNames = @($CarriedReports | ForEach-Object { $_.Folder })

# The phases skipped for sign-in and whether a collector failed. Every run has
# ended by here, so these are final; they are worked out before the output
# verification and read by the banners and exit code at the end. A metrics
# entry that only marks metrics incomplete is not a sign-in skip.
$AuthSkippedPhases = @()
if (@(@($Global:MetricsFailedSubs) | Where-Object { $null -ne $_ -and -not (Test-MetricsIncompleteEntry -Entry $_) }).Count -gt 0) { $AuthSkippedPhases += 'Metrics' }
$ConsumptionAuthSkipped = @(
    if ($null -ne $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs } else { @() }
) | Where-Object { $_.Id -eq '(auth)' }
if ($ConsumptionAuthSkipped.Count -gt 0) { $AuthSkippedPhases += 'Consumption' }
$AuthSkipped = $AuthSkippedPhases.Count -gt 0
# How the lines of a phase skipped for the sign-in (Metrics Auth Failures and
# FAILED (auth)) say to sign in again: a run with -DeviceLogin signs in with a
# device code, so they name that sign-in and not the switch.
$SignInAgainHow = if ($DeviceLogin) { 'Connect-AzAccount -Tenant {0} -UseDeviceAuthentication' -f $TenantID } else { 'Connect-AzAccount -Tenant {0}, or pass -DeviceLogin to sign in with a device code' -f $TenantID }
$CollectorsFailed = @($Global:CollectorFailures).Count -gt 0

# Whether a run that continues this one is safe (Get-ContinueUnsafe, one call
# in $ReadContinueUnsafe), read here, where every stream has ended, and again
# after each save of the resume state below (the earlier-report stop and the
# output verification), so each line from here on that names a way on reads the
# state that line follows. When it is not safe, each of them names only a new
# run with -Fresh ($FreshCommand), and RunSummary.log's guide and coverage
# reasons and MainSummary.html's coverage reasons do the same.
$ReadContinueUnsafe = { Get-ContinueUnsafe -StreamRecordsUnsaved $StreamRecordsUnsaved -ResumeStateSaveFailed $ResumeStateSaveFailed -ResumeStateFile $ResumeStateFile -Tenant $ResumeScope -CompletedIds $CompletedIds -Reports $CompletedReports -InventoryRoot $InventoryRoot }
$ContinueUnsafe = & $ReadContinueUnsafe
$FreshCommand = Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $RetryCommandSettings

# A subscription -Resume skipped as completed whose earlier report zip could not
# be carried would be missing from the consolidated zip: a verification gap, so
# the run stops with exit 2 before the consolidated zip is built (as for a
# report of this run that is missing, below). Each one is taken off the
# completed list and put on the retry list first, so the next run of the same
# command collects it again instead of stopping the same way. This run did not
# collect it, so no failed run is counted: an entry keeps its count, and a new
# one starts at 0. It is not marked as not counted (Add-FailedAttempt
# -NotCounted): that mark is for a stream that did not start, and makes the
# next run use one stream.
if (@($UncarriedSkipped).Count -gt 0)
{
    Write-Host ""
    Write-Host "============== FAILED (earlier report not carried) ==============" -ForegroundColor Red
    Write-Host ("{0} subscription(s) were skipped by -Resume as completed by an earlier run, but that run's report could not be carried into the consolidated zip:" -f @($UncarriedSkipped).Count) -ForegroundColor Red
    foreach ($U in @($UncarriedSkipped))
    {
        Write-Host ("  - {0} ({1}): {2}" -f $U.Name, $U.Id, $U.Reason) -ForegroundColor Red
        $CompletedIds = @($CompletedIds | Where-Object { [string]$_ -ne [string]$U.Id })
        $CompletedReports = @($CompletedReports | Where-Object { $null -ne $_ -and [string]$_.Id -ne [string]$U.Id })
        $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id ([string]$U.Id) -Name ([string]$U.Name) -Reason ('its earlier report could not be carried: {0}' -f $U.Reason) -AtLeast 0
    }
    Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
    # Read back: the save only warns when its write fails, and a state that
    # still lists these subscriptions as completed makes the next run of the
    # same command skip them again and stop the same way.
    $UncarriedStateSaved = Test-ResumeStateSaved -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
    # A per-stream state file (one folded in at startup, or one a stream of this
    # run wrote) that is still on disk lists
    # these subscriptions as completed: the next -Resume folds that in again
    # and skips them. Its completed records are taken out (the file is removed
    # when it cannot be rewritten); one that stays is named below.
    $StuckStreamFiles = @(Clear-StreamStateCompletions -Files @(Get-RunStreamStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope -RunId $RunId) -Ids @($UncarriedSkipped | ForEach-Object { [string]$_.Id }))
    $ContinueUnsafe = & $ReadContinueUnsafe
    # Each command carries the run's settings.
    if ($UncarriedStateSaved -and $ContinueUnsafe)
    {
        Write-Host ("No consolidated zip was made. They are back on the retry list, but {0}. Start a new run with -Fresh to collect every subscription again:" -f (Get-FreshOnlyReason)) -ForegroundColor Red
    }
    elseif ($UncarriedStateSaved -and $StuckStreamFiles.Count -gt 0)
    {
        Write-Host ("No consolidated zip was made. The per-stream state file(s) {0} still list them as completed and could not be changed (see the WARNING above), so they are not on the retry list: a run of the same command folds that in again, skips them and stops the same way. Remove the file(s) once the folder can be written, or start a new run with -Fresh to collect every subscription again:" -f (@($StuckStreamFiles | ForEach-Object { Split-Path -Path $_ -Leaf }) -join ', ')) -ForegroundColor Red
    }
    elseif ($UncarriedStateSaved)
    {
        Write-Host "No consolidated zip was made. They are back on the retry list, so the next run of the same command collects them again. Or start a new run with -Fresh to collect every subscription again:" -ForegroundColor Red
    }
    else
    {
        Write-Host ("No consolidated zip was made. The resume state file {0} could not be written (see the WARNING above), so they are not on the retry list: a run of the same command skips them as completed again and stops the same way. Fix the cause (for example, free up disk space), then start a new run with -Fresh to collect every subscription again:" -f $ResumeStateFile) -ForegroundColor Red
    }
    Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $RetryCommandSettings)) -ForegroundColor Red
    Write-Host "or collect each one listed above on its own with:" -ForegroundColor Red
    foreach ($U in @($UncarriedSkipped))
    {
        Write-Host ('  ' + (Get-DirectRunRetryCommand -TenantID $TenantID -SubscriptionID $U.Id -Settings $RetryCommandSettings)) -ForegroundColor Red
    }
    Write-Host "=================================================================" -ForegroundColor Red
}

# === Per-subscription output verification (hard-stop) ========================
#
# Hard-fail with exit code 2 (distinct from auth/runtime exit code 1) if a
# subscription that ran to completion this invocation has no zip among the
# per-subscription zips the consolidation step below will pick up.
#
# Why this matters. The consolidation step below takes this run's report
# zips by its own records. If a per-sub zip is missing for any reason - antivirus
# quarantine, Cloud Shell ephemeral-storage eviction between worker exit and
# wrapper consolidation, a worker that crashed after the inner script logged
# completion but before its zip flushed, an out-of-disk-space write that the
# inner script silently swallowed - the wrapper would silently consolidate
# the smaller set and tell the operator everything succeeded. Only someone who
# counts the reports in the archive would see that it is incomplete.
#
# Invariant. ResourceInventory.ps1 always writes a per-sub zip on a
# successful return, even when the sub holds zero resources (it still emits
# the empty-shape report). So every sub in $SubResourceCounts (appended to
# ONLY on the inner script's successful return path, both in the sequential
# branch and after streaming aggregation) must have its own zip: the one the
# inner script named ($Global:ZipOutputFile, carried as Zip). The check is
# by that path, not by count, so zips written by a failed subscription or by
# a stream whose summary is missing or unreadable cannot stand in for a
# missing one. Failed subs (in $FailedSubscriptions) are intentionally NOT
# checked - their zip-or-no-zip state is unreliable and the wrapper already
# surfaces them via the failure summary.
#
# An inventory root that is gone (evicted, or a mount that dropped) holds no
# zip, so it is checked too: every expected zip is then missing.
# On -Resume, the zips carried from an earlier run count on both sides: they
# were checked when carried and are added to the found set below.
#
# A stream whose summary is missing or unreadable has no success row, but its
# own state file holds a report record for each subscription it completed.
# Such a record names a zip this run's stream wrote, so each one is an expected
# row, checked like a success row: not only a record whose zip is gone now, as
# a zip that is there now can be gone when the zips are picked below, and that
# must be a gap too. A record counts when its id is one the stream completed,
# and each id and each path counts once: a second record for the same zip is
# a row whose zip is missing (one zip cannot stand in for two subscriptions).
# The counts of the lines below then include these rows.
$GoneRecordRows = @(Get-UnconfirmedReportRows -Records $UnconfirmedStreamReports -CompletedIds (Get-Variable -Name AllCompletedFromStreams -ValueOnly -ErrorAction SilentlyContinue) -SuccessIds @($SubResourceCounts | ForEach-Object { [string]$_.Id }) -InventoryRoot $InventoryRoot)
$VerifyRows = @(@($SubResourceCounts) + @($GoneRecordRows))
$UnconfirmedSubs = @(Get-UnconfirmedStreamSubscription -UnreadableStreams $UnreadableStreamSummaries -StreamSummaries $StreamSummaries)
# Each record row is an expected zip, like a success row, so the expected and
# found counts of the lines below count the same rows.
$ExpectedZipCount = @($SubResourceCounts).Count + $CarriedReports.Count + $GoneRecordRows.Count
# A gap stops the run with exit 2 before the consolidated zip is built. The
# missing reports are counted below only when the inventory folder is gone
# after this check (the consolidation step).
$MissingReports = @()
$MissingReportCount = 0
# Set when the inventory folder is gone at the end of a run that expected
# report zips (below the consolidation step).
$InventoryFolderGone = $false
if ($ExpectedZipCount -gt 0)
{
    $InventoryRootGone = -not (Test-Path -LiteralPath $InventoryRoot -PathType Container)
    # This run's own report zips, by its records (Get-RunReportZipItems), never
    # every zip written since the run started: a run for another tenant in the
    # same folder writes zips in that time too, and a share whose clock runs
    # behind gives this run's zips an earlier time.
    $ActualSubZips = @(Get-RunReportZipItems -InventoryRoot $InventoryRoot -Reports (@($RunReports) + @($UnconfirmedStreamReports)))
    $ActualSubZips = @(Join-CarriedReportZips -Zips $ActualSubZips -CarriedReports $CarriedReports)
    $ActualZipCount = $ActualSubZips.Count
    $PathComparer = if ($PSVersionTable.Platform -eq 'Unix') { [System.StringComparer]::Ordinal } else { [System.StringComparer]::OrdinalIgnoreCase }
    $FoundZipPaths = [System.Collections.Generic.HashSet[string]]::new($PathComparer)
    foreach ($Z in $ActualSubZips) { [void]$FoundZipPaths.Add([System.IO.Path]::GetFullPath($Z.FullName)) }
    $MissingZipSubs = @($VerifyRows | Where-Object { [string]::IsNullOrEmpty($_.Zip) -or -not $FoundZipPaths.Contains([System.IO.Path]::GetFullPath([string]$_.Zip)) })
    # One zip holds one subscription's report: a row (success, record or
    # carried, across every stream) that names a zip an earlier row of another
    # subscription names is a gap, even though that zip is found.
    $RepeatClaimRows = @(Get-RepeatReportZipClaims -Rows (@($VerifyRows) + @($CarriedReports)) -InventoryRoot $InventoryRoot)
    $MissingIdsSoFar = @($MissingZipSubs | ForEach-Object { [string]$_.Id })
    $MissingZipSubs = @($MissingZipSubs) + @($RepeatClaimRows | Where-Object { $MissingIdsSoFar -notcontains [string]$_.Id })
    if ($MissingZipSubs.Count -gt 0)
    {
        $MissingCount = $MissingZipSubs.Count
        $CarriedNote = if ($CarriedReports.Count -gt 0) { ', plus {0} carried from an earlier run' -f $CarriedReports.Count } else { '' }
        Write-Host ""
        Write-Host "ERROR: Per-subscription output verification failed." -ForegroundColor Red
        Write-Host ("  Expected zips: {0} (one per subscription that ran to completion this run{1})" -f $ExpectedZipCount, $CarriedNote) -ForegroundColor Red
        Write-Host ("  Found zips:    {0} (this run's report records{1})" -f $ActualZipCount, $CarriedNote) -ForegroundColor Red
        Write-Host ("  Gap:           {0} missing per-subscription zip(s)." -f $MissingCount) -ForegroundColor Red
        if ($InventoryRootGone)
        {
            Write-Host ("  The inventory folder {0} is gone, so every report under it is lost, with its resume state: the next run collects every subscription again." -f $InventoryRoot) -ForegroundColor Red
        }
        Write-Host ""
        Write-Host "Subscriptions whose inner script reported success this run but whose zip was not found:" -ForegroundColor Yellow
        foreach ($S in $MissingZipSubs)
        {
            # A record row has no resource count: its stream's summary is
            # missing or unreadable, so only its report record is known.
            if ($null -ne $S.PSObject.Properties['RepeatClaim'])
            {
                Write-Host ("  - {0} ({1}) [its zip is one another subscription's report also names]" -f $S.Name, $S.Id) -ForegroundColor Yellow
            }
            elseif ($null -ne $S.PSObject.Properties['FromRecord'])
            {
                Write-Host ("  - {0} ({1}) [report recorded by a stream whose summary could not be read]" -f $S.Name, $S.Id) -ForegroundColor Yellow
            }
            else
            {
                Write-Host ("  - {0} ({1}) [{2:N0} resources]" -f $S.Name, $S.Id, $S.Count) -ForegroundColor Yellow
            }
        }
        Write-Host ""
        Write-Host ("This run did not find out why a zip is missing. Check the free disk space for {0}, and the log of any antivirus or DLP product." -f $InventoryRoot) -ForegroundColor Yellow
        Write-Host ""
        # A subscription completed this run whose zip this run wrote (its own
        # report records) and is gone since is taken off the completed list and
        # put on the retry list, so the next -Resume collects it again instead
        # of failing to carry its report. One whose run wrote no zip, or left
        # incomplete (metrics or consumption), is on the retry list already.
        # When the inventory folder is gone, its resume state went with it.
        $GapStateSaved = $true
        $GapStuckStreamFiles = @()
        if (-not $InventoryRootGone)
        {
            $LatestReports = Get-LatestCompletedReports -Reports (@($RunReports) + @($UnconfirmedStreamReports))
            # A row whose zip another subscription's row also names is collected
            # again too, though the zip is on disk: kept as completed, the next
            # -Resume would carry one zip for both.
            # A record row with no zip is one Get-UnconfirmedReportRows made for a
            # second record on one zip.
            $RepeatClaimIds = @(@($RepeatClaimRows) + @($GoneRecordRows | Where-Object { [string]::IsNullOrEmpty($_.Zip) }) | ForEach-Object { [string]$_.Id })
            $GoneCompleted = @(foreach ($S in @(@($VerifyRows) + @($RepeatClaimRows | Where-Object { @($VerifyRows | ForEach-Object { [string]$_.Id }) -notcontains [string]$_.Id })))
                {
                    $Id = [string]$S.Id
                    if (-not ($CompletedIds -contains $Id)) { continue }
                    if ($RepeatClaimIds -contains $Id) { [pscustomobject]@{ Id = $Id; Name = [string]$S.Name; Reason = 'its report zip is one another subscription''s report also names' }; continue }
                    if (-not $LatestReports.ContainsKey($Id)) { continue }
                    $ZipProp = $LatestReports[$Id].PSObject.Properties['Zip']
                    if ($null -eq $ZipProp -or [string]::IsNullOrWhiteSpace([string]$ZipProp.Value)) { continue }
                    if (-not (Test-Path -LiteralPath (Join-Path $InventoryRoot ([string]$ZipProp.Value)) -PathType Leaf)) { [pscustomobject]@{ Id = $Id; Name = [string]$S.Name; Reason = 'its report zip was written and was gone before the consolidated zip was built' } }
                })
            foreach ($Gone in $GoneCompleted)
            {
                $CompletedIds = @($CompletedIds | Where-Object { $_ -ne [string]$Gone.Id })
                $CompletedReports = @($CompletedReports | Where-Object { $null -ne $_ -and [string]$_.Id -ne [string]$Gone.Id })
                # The write-ahead step counted this run before the good result
                # took the entry away: the entry comes back with that count
                # (one more than at the start of collecting), not with 1.
                $StartCount = if ($null -ne $CollectStartAttemptCounts -and $CollectStartAttemptCounts.ContainsKey([string]$Gone.Id)) { [int]$CollectStartAttemptCounts[[string]$Gone.Id] } else { 0 }
                $FailedAttempts = Set-FailedAttemptReason -Existing $FailedAttempts -Id ([string]$Gone.Id) -Name ([string]$Gone.Name) -Reason ([string]$Gone.Reason) -AtLeast ($StartCount + 1)
            }
            if ($GoneCompleted.Count -gt 0)
            {
                Save-CompletedSubscriptionIds -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                # Read back, as at the earlier-report stop: the save only warns when
                # its write fails, and a per-stream state file that still lists these
                # subscriptions as completed is folded in again by the next -Resume.
                $GapStateSaved = Test-ResumeStateSaved -Path $ResumeStateFile -Tenant $ResumeScope -Ids $CompletedIds -FailedAttempts $FailedAttempts -Reports $CompletedReports
                $GapStuckStreamFiles = @(Clear-StreamStateCompletions -Files @(Get-RunStreamStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope -RunId $RunId) -Ids @($GoneCompleted | ForEach-Object { [string]$_.Id }))
                $ContinueUnsafe = & $ReadContinueUnsafe
            }
        }
        Write-Host ("Resume State:            {0}" -f $ResumeStateFile) -ForegroundColor Yellow
        if (-not $InventoryRootGone -and -not $GapStateSaved)
        {
            Write-Host ("The resume state file {0} could not be written (see the WARNING above), so the subscriptions above are not on the retry list: a run with -Resume skips them as completed again. Fix the cause (for example, free up disk space), then start a new run with -Fresh:" -f $ResumeStateFile) -ForegroundColor Red
            Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $RetryCommandSettings)) -ForegroundColor Red
        }
        elseif (-not $InventoryRootGone -and $GapStuckStreamFiles.Count -gt 0)
        {
            Write-Host ("The per-stream state file(s) {0} still list the subscriptions above as completed and could not be changed (see the WARNING above), so a run with -Resume folds that in again and skips them. Remove the file(s) once the folder can be written, or start a new run with -Fresh:" -f (@($GapStuckStreamFiles | ForEach-Object { Split-Path -Path $_ -Leaf }) -join ', ')) -ForegroundColor Red
            Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Fresh' -Settings $RetryCommandSettings)) -ForegroundColor Red
        }
        elseif (-not $InventoryRootGone -and $ContinueUnsafe)
        {
            Write-Host ("Locate the missing per-sub directory under the inventory root and inspect why its zip is absent. Then start a new run: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow
        }
        else
        {
            Write-Host "Recover by either:" -ForegroundColor Yellow
            Write-Host "  - Locating the missing per-sub directory under the inventory root and inspecting why its zip is absent, OR" -ForegroundColor Yellow
            Write-Host "  - Re-running with -Resume to re-collect any unprocessed/missing subscription." -ForegroundColor Yellow
        }
        if ($WrapperTranscriptStarted)
        {
            Write-Host ("Wrapper Transcript:      {0}" -f $WrapperTranscriptFile) -ForegroundColor Yellow
        }
        # This stop comes before the summary, RunSummary.log (no zip is made)
        # and the FAILED banners, so the failed-subscription count and the
        # Exit code lines (with any 3-5 condition 2 hides) are printed here.
        # Count only: each failed subscription already has its ERROR line
        # above, or its stream's FATAL line when the stream did not start. A
        # stream with a missing or unreadable summary is not in this count;
        # its own line and the Exit code lines below name it.
        $GapSubscriptionsFailed = @($FailedSubscriptions | Where-Object { $null -ne $_ }).Count -gt 0
        if ($GapSubscriptionsFailed)
        {
            Write-Host ("Subscriptions Failed:    {0} (see the ERROR and FATAL lines above)" -f $FailedSubscriptions.Count) -ForegroundColor Red
        }
        Write-UnreadableStreamSummary -UnreadableStreams $UnreadableStreamSummaries -Unconfirmed $UnconfirmedSubs -ZipText 'no consolidated zip was made'
        Write-Host ""
        $GapConsumptionIncomplete = @(Get-ConsumptionIncompleteEntries -Entries $Global:ConsumptionFailedSubs).Count -gt 0
        $GapMetricsIncomplete = @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count -gt 0
        foreach ($ExitLine in @(Get-WrapperExitCodeSummary -AuthSkipped $AuthSkipped -CollectorsFailed $CollectorsFailed -SubscriptionsFailed $GapSubscriptionsFailed -UnreadableStreams $UnreadableStreamSummaries -VerificationGap $true -ReportMade $false -ConsumptionFailed $GapConsumptionIncomplete -MetricsIncomplete $GapMetricsIncomplete -MetricsEntries $Global:MetricsFailedSubs))
        {
            Write-Host $ExitLine -ForegroundColor Yellow
        }
        # A per-stream state file the end-of-run merge could not move aside is
        # named here too, with what to do; exit 2 keeps its code.
        if ($StreamStateNotMoved.Count -gt 0)
        {
            Stop-WrongShapeStateNotMoved -Files $StreamStateNotMoved -AfterCollection -NoExit -ResumeFailedOnly:$ResumeFailedOnly -FreshCommand $(if ($ContinueUnsafe) { $FreshCommand } else { '' }) -Reason $(if ($ContinueUnsafe) { Get-FreshOnlyReason } else { '' })
        }
        Exit-Wrapper -Code 2
    }
    elseif ($UncarriedSkipped.Count -gt 0)
    {
        Write-Host ("Per-subscription output verification: INCOMPLETE ({0} zip(s) found, but {1} subscription(s) skipped by -Resume have no earlier report to carry - see FAILED (earlier report not carried) above)" -f $ActualZipCount, $UncarriedSkipped.Count) -ForegroundColor Red
    }
    elseif ($CarriedReports.Count -gt 0)
    {
        # Record rows (a stream whose summary could not be read) are expected
        # zips too, so they are named here and the counts add up.
        $RecordNote = if ($GoneRecordRows.Count -gt 0) { ' + {0} recorded by a stream whose summary could not be read' -f $GoneRecordRows.Count } else { '' }
        Write-Host ("Per-subscription output verification: OK ({0} zip(s) match {1} successful sub(s) this run{3} + {2} carried from an earlier run)" -f $ActualZipCount, @($SubResourceCounts).Count, $CarriedReports.Count, $RecordNote) -ForegroundColor Green
    }
    else
    {
        Write-Host ("Per-subscription output verification: OK (each of the {0} successful sub(s) has its zip; {1} zip(s) found)" -f ($ExpectedZipCount - $GoneRecordRows.Count), $ActualZipCount) -ForegroundColor Green
    }
}

# A report that -Resume could not carry (FAILED (earlier report not carried)
# above) and no gap of this run's own: the same stop, with the Exit code lines.
if (@($UncarriedSkipped).Count -gt 0)
{
    $GapSubscriptionsFailed = @($FailedSubscriptions | Where-Object { $null -ne $_ }).Count -gt 0
    if ($GapSubscriptionsFailed)
    {
        Write-Host ("Subscriptions Failed:    {0} (see the ERROR and FATAL lines above)" -f $FailedSubscriptions.Count) -ForegroundColor Red
    }
    Write-UnreadableStreamSummary -UnreadableStreams $UnreadableStreamSummaries -Unconfirmed $UnconfirmedSubs -ZipText 'no consolidated zip was made'
    Write-Host ("Resume State:            {0}" -f $ResumeStateFile) -ForegroundColor Yellow
    if ($WrapperTranscriptStarted)
    {
        Write-Host ("Wrapper Transcript:      {0}" -f $WrapperTranscriptFile) -ForegroundColor Yellow
    }
    Write-Host ""
    $GapConsumptionIncomplete = @(Get-ConsumptionIncompleteEntries -Entries $Global:ConsumptionFailedSubs).Count -gt 0
    $GapMetricsIncomplete = @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count -gt 0
    foreach ($ExitLine in @(Get-WrapperExitCodeSummary -AuthSkipped $AuthSkipped -CollectorsFailed $CollectorsFailed -SubscriptionsFailed $GapSubscriptionsFailed -UnreadableStreams $UnreadableStreamSummaries -VerificationGap $true -ReportMade $false -ConsumptionFailed $GapConsumptionIncomplete -MetricsIncomplete $GapMetricsIncomplete -MetricsEntries $Global:MetricsFailedSubs))
    {
        Write-Host $ExitLine -ForegroundColor Yellow
    }
    if ($StreamStateNotMoved.Count -gt 0)
    {
        Stop-WrongShapeStateNotMoved -Files $StreamStateNotMoved -AfterCollection -NoExit -ResumeFailedOnly:$ResumeFailedOnly -FreshCommand $(if ($ContinueUnsafe) { $FreshCommand } else { '' }) -Reason $(if ($ContinueUnsafe) { Get-FreshOnlyReason } else { '' })
    }
    Exit-Wrapper -Code 2
}

# Consolidate per-subscription ZIPs into a single outer ZIP
$OuterZipFile = $null
# Set when the consolidated ZIP could not be built or was lost afterwards;
# named in the FAILED (consolidated zip) banner and gives exit code 2.
$BundleBuildError = $null
# Set when the inventory folder is gone at the end of a run that expected
# report zips; named after the run summary and gives exit code 2.
$InventoryFolderGone = $false
# Set when a checked zip could not take its name and is kept under its
# private name; the banner then says to rename it, not to run again.
$ZipKeptAs = $null

if (Test-Path -LiteralPath $InventoryRoot -PathType Container)
{
    # This run's own report zips, by its records (Get-RunReportZipItems): the
    # zip of each subscription this run collected that wrote one, and of a
    # stream whose summary is missing or could not be read, the records its
    # own state file holds. Never another run's zips written in the same time,
    # and the same set the output check above found.
    $SubZips = @(Get-RunReportZipItems -InventoryRoot $InventoryRoot -Reports (@($RunReports) + @($UnconfirmedStreamReports)))
    # Plus the zips carried from an earlier run on -Resume.
    $SubZips = @(Join-CarriedReportZips -Zips $SubZips -CarriedReports $CarriedReports)
    if ($SubZips.Count -gt 0)
    {
        # A run stopped (Ctrl+C, a killed process) while or after its
        # consolidated zip was built leaves it under its private name: it may be
        # cut short or never have passed its checks, and it holds copies of that
        # run's reports. Each one from before this run is named, so it is not
        # left unseen; it is not removed, as it can be the zip of a run still
        # going. (A zip a run kept there after its checks is named by that run,
        # with what to do.)
        foreach ($LeftZip in @(Get-ChildItem -LiteralPath $InventoryRoot -Filter 'rda-build-*.partial' -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $RunStartTime }))
        {
            Write-Host ("WARNING: {0} is a consolidated zip an earlier run did not finish. It may be incomplete or unchecked, and it holds copies of that run's reports (with real names unless that run used -Obfuscate). Delete it; do not share it. Only if that run said it kept this file after its checks, rename it to a .zip name to use it." -f $LeftZip.FullName) -ForegroundColor Yellow
        }
        # The Gregorian date on every host (the invariant culture).
        $Timestamp = (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss', [cultureinfo]::InvariantCulture)
        # The name it ships under: today's, or the next free one (-2, -3, ...)
        # when another run of the same second has it (Move-RunOutputFile, at
        # the last check below).
        $OuterZipStem = "AllSubscriptions_ResourcesReport_$Timestamp"
        $PartialZip = $null
        $PartialBuilt = $false
        # Read by the catch below; this build takes no name before its last check.
        $Reserved = $null
        try
        {
            Write-Host ("Compressing {0} per-subscription report(s) into a consolidated zip in {1}" -f $SubZips.Count, $InventoryRoot) -ForegroundColor Cyan
            # A report zip the output check found that is gone now (an antivirus
            # quarantine, storage evicted in between) would be left out without
            # a word: the zip is not built, and the run ends with exit 2.
            $GoneSinceCheck = @(@($ActualSubZips) | Where-Object { $null -ne $_ -and @($SubZips | ForEach-Object { $_.FullName }) -notcontains $_.FullName })
            if ($GoneSinceCheck.Count -gt 0) { throw ('{0} report zip(s) found by the output check are gone now: {1}. Start a new run with -Fresh to collect them again (a run that continues this one, with or without -Resume, and -ResumeFailedOnly skip the subscriptions this run completed)' -f $GoneSinceCheck.Count, (@($GoneSinceCheck | ForEach-Object { $_.FullName }) -join ', ')) }
            # Built, checked, given the run summary and checked again under a
            # name of its own in the same folder; it takes the name a run
            # ships only after the last check, so a run stopped part-way
            # leaves nothing under that name. The private name matches none of
            # the patterns the inventory folder is listed with, and has no
            # leading dot: Compress-Archive -Update does not find a hidden file.
            # shortcut: Compress-Archive reads -DestinationPath as a wildcard ([ ] *
            # ?), and -Update fails on a path with [ or ] even when escaped (pwsh
            # 7.4), so an inventory folder whose path holds any of them is stopped
            # at the start; build with System.IO.Compression when such a HOME must
            # be supported.
            $PartialZip = Join-Path $InventoryRoot ('rda-build-{0}.partial' -f [guid]::NewGuid().ToString('N'))
            # The progress bar of Compress-Archive follows the session's own
            # $ProgressPreference: Stop would end the zip step, and Inquire would
            # ask in it. The session gets its value back.
            $SessionProgress = $Global:ProgressPreference
            try
            {
                if ($SessionProgress -in 'Stop', 'Inquire') { $Global:ProgressPreference = 'Continue' }
                Compress-Archive -LiteralPath $SubZips.FullName -DestinationPath ([WildcardPattern]::Escape($PartialZip)) -ErrorAction Stop
            }
            finally { $Global:ProgressPreference = $SessionProgress }
            $ZipProblem = Get-ConsolidatedZipProblem -Path $PartialZip -SubZipNames $SubZips.Name
            if ($ZipProblem)
            {
                throw $ZipProblem
            }
            # The main summary, the fold and the last check below work on it.
            $OuterZipFile = $PartialZip
            $PartialBuilt = $true
        }
        catch
        {
            $BundleBuildError = "Could not build the consolidated zip in {0}: {1}" -f $InventoryRoot, $_.Exception.Message
            Write-Host ("ERROR: {0}" -f $BundleBuildError) -ForegroundColor Red
            # The name this run reserved (New-RunOutputFile created it, so no
            # other run writes it): nothing of it is left, whatever it holds.
            if ($null -ne $Reserved) { Remove-Item -LiteralPath $Reserved -Force -ErrorAction SilentlyContinue }
            # The main summary, the fold and the final check below all key on
            # $OuterZipFile, so none of them may point at the missing zip.
            $OuterZipFile = $null
        }
        finally
        {
            # Whatever a failed or stopped build left of it goes. One that
            # cannot be removed (held open, or not allowed) is named, as it
            # holds copies of the reports and may be cut short.
            if (-not $PartialBuilt -and $null -ne $PartialZip -and (Test-Path -LiteralPath $PartialZip))
            {
                Remove-Item -LiteralPath $PartialZip -Force -ErrorAction SilentlyContinue
                if (Test-Path -LiteralPath $PartialZip)
                {
                    if ($BundleBuildError) { $BundleBuildError += (" {0} could not be removed: delete it, do not share it." -f $PartialZip) }
                    Write-Host ("WARNING: {0} is the consolidated zip this run could not finish, and it could not be removed: delete it, do not share it." -f $PartialZip) -ForegroundColor Yellow
                }
            }
        }
    }
    else
    {
        Write-Host ("No per-subscription zip files found under {0} to consolidate." -f $InventoryRoot) -ForegroundColor Yellow
        # Every report zip the output check found is gone now: no consolidated zip.
        if (@($ActualSubZips).Count -gt 0) { $BundleBuildError = 'The {0} report zip(s) found by the output check are all gone now, so no consolidated zip was built. Start a new run with -Fresh to collect them again (a run that continues this one, with or without -Resume, and -ResumeFailedOnly skip the subscriptions this run completed).' -f @($ActualSubZips).Count }
    }
}
else
{
    Write-Host ("Inventory root not found at {0}. Nothing to consolidate." -f $InventoryRoot) -ForegroundColor Yellow
    # Every report zip the run expected went with the folder, so none of them is
    # in a consolidated zip (exit code 2 below).
    # The record rows of a stream with no readable summary are in the count:
    # their zips were found by the output check (it stops the run otherwise).
    if ($ExpectedZipCount -gt 0) { $MissingReportCount = $ExpectedZipCount; $InventoryFolderGone = $true }
}

# A run that has a report and no consolidated zip is not a success, also when none of the ends above said so.
# A run that rightly has nothing to collect has no report, so it keeps its code.
if ($null -eq $OuterZipFile -and $null -eq $BundleBuildError -and -not $InventoryFolderGone -and @(@($RunReports) + @($UnconfirmedStreamReports) + @($CarriedReports) | Where-Object { $null -ne $_ }).Count -gt 0)
{
    $BundleBuildError = 'This run has reports, but no consolidated zip was made of them (look for an error above).'
    Write-Host ("ERROR: {0}" -f $BundleBuildError) -ForegroundColor Red
}

# Aggregate "main" HTML summary across all per-subscription reports from
# THIS run. Built on EVERY run that produced a consolidated zip (it was
# previously opt-in via -MainSummary; that switch is now implied and the
# summary is always produced + folded into the bundle below). -Detailed
# still adds the run-wide by-service charts. Built purely from the on-disk
# per-sub artefacts (Inventory_*.json + sibling .html) scoped to
# $RunStartTime - no Azure calls. A failure here must never fail the run:
# the per-sub reports and the consolidated zip are already written, so any
# error is downgraded to a warning and $MainSummaryFile is left $null.
$MainSummaryFile = $null
# What the consolidated zip holds against the run: the report folders whose
# zip went into it, and each subscription visible to the tenant without a
# report in it, with the reason the run recorded (MainSummary.html, its HTML
# copies and RunSummary.log are built from these).
$ZipReportFolders = @()
$CoverageLines = @()
# A run turned the metrics off part way (Resolve-RunStart, MetricsOffSince in
# the run's record): the subscriptions whose report has no metrics, for the end
# of the run, RunSummary.log and MainSummary.html. Each one this run collected
# with -SkipMetrics whose report is not missing, and each report it carries that
# was collected so (Get-MetricsOffSubscriptions). None when the run collected
# with one setting throughout.
$MetricsOffAt = Get-RunMetricsOff -Values $RunRecord.Info
$MetricsOffSubs = @()
if ($null -ne $MetricsOffAt)
{
    $OffMissingIds = @($MissingReports | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
    $MetricsOffSubs = @(Get-MetricsOffSubscriptions -Collected @($SubResourceCounts | Where-Object { $null -ne $_ -and $OffMissingIds -notcontains [string]$_.Id }) -Carried $CarriedReports -Reports $CompletedReports -SkipMetrics ([bool]$SkipMetrics))
}
# The subscriptions whose report in the consolidated zip lacks their Marketplace
# usage, collected by this run or carried (Get-NoMarketplaceSubscriptions).
$ReportGoneIds = @($MissingReports | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
$NoMarketplaceSubs = @(Get-NoMarketplaceSubscriptions -Subscriptions (@($SubResourceCounts | Where-Object { $null -ne $_ -and $ReportGoneIds -notcontains [string]$_.Id }) + @($CarriedReports)) -Reports $CompletedReports)
if ($null -ne $OuterZipFile)
{
    $ZipReportFolders = @($SubZips | ForEach-Object { $_.Directory.Name } | Sort-Object -Unique)
    $MissingIds = @($MissingReports | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
    $InZipIds = @(@($SubResourceCounts | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id } | Where-Object { $MissingIds -notcontains $_ }) + @($CarriedReports | ForEach-Object { [string]$_.Id }))
    $ExcludedIds = @($Excluded | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
    $RoleSkippedIds = @(@($NotReadableIds) + @(if ($null -ne $AccessDecision) { $AccessDecision.InaccessibleIds }) | Where-Object { $_ } | ForEach-Object { [string]$_ })
    $ReportCoverage = Get-RunReportCoverage -Visible $AllSubscriptions -RunIds @($AllSubscriptions | Where-Object { $ExcludedIds -notcontains [string]$_.Id } | ForEach-Object { [string]$_.Id }) `
        -InZipIds $InZipIds -ReportsInZip $SubZips.Count -MissingReports $MissingReports -MissingReportCount $MissingReportCount `
        -NotReadableIds $RoleSkippedIds -RetryLimited @(Get-RetryLimitedAttempts -FailedAttempts $FailedAttempts) -FailedAttempts $FailedAttempts `
        -CompletedEarlierIds @(if ($ResumeFailedOnly) { Get-ZipOwedSubscriptionIds -CompletedIds $CompletedIds -InZipIds $InZipIds }) -FreshOnly:$ContinueUnsafe -ResumeFailedOnly:$ResumeFailedOnly
    $CoverageLines = @(Get-RunReportCoverageLines -Coverage $ReportCoverage -Obfuscated:$Obfuscate -Tokens (Get-RdaSubscriptionTokenMap -Subscriptions $AllSubscriptions))
}
$MainSummaryBuilt = $false
if ($null -ne $OuterZipFile)
{
    try
    {
        # The aggregate summary builder lives in a dot-sourced function
        # library (Functions/AllSubHtmlSummary.Functions.ps1), which also
        # holds the render helpers shared with Extension/Summary.ps1. A
        # missing file throws into the surrounding catch and downgrades to
        # a warning.
        $AllSubSummaryFunctions = Join-Path $PSScriptRoot 'Functions/AllSubHtmlSummary.Functions.ps1'
        if (-not (Test-Path -LiteralPath $AllSubSummaryFunctions -PathType Leaf))
        {
            throw "Main summary functions not found at '$AllSubSummaryFunctions'."
        }
        . $AllSubSummaryFunctions
        # Never another run's main summary of the same second (New-RunOutputFile).
        $MainSummaryFile = New-RunOutputFile -Directory $InventoryRoot -Stem ("MainSummary_{0}" -f (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss', [cultureinfo]::InvariantCulture)) -Extension '.html'
        # Source the version from Version.json rather than $Global:Version:
        # in parallel mode the inner script runs in child processes, so the
        # wrapper's $Global:Version is never set. Fall back to it (and then
        # blank) if the file can't be read.
        $MainVer = $Global:Version
        try
        {
            $VerObj = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Version.json') -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $MainVer = ('{0}.{1}.{2}' -f $VerObj.MajorVersion, $VerObj.MinorVersion, $VerObj.BuildVersion)
        }
        catch { Write-Verbose ("MainSummary: could not read Version.json: {0}" -f $_.Exception.Message) }
        New-RdaAllSubHtmlSummary -RunOutputDirectory $InventoryRoot -HtmlFile $MainSummaryFile -SinceTime $RunStartTime -IncludeFolders $CarriedFolderNames -ExcludeFolders @($PreRunReportDirs) `
            -ReportFolders $ZipReportFolders -CoverageLines $CoverageLines `
            -FailedSubscriptions $FailedSubscriptions `
            -ConsumptionFailedSubs $Global:ConsumptionFailedSubs `
            -MetricsFailedSubs $Global:MetricsFailedSubs `
            -MetricsOffSubs $MetricsOffSubs `
            -CollectorFailures $Global:CollectorFailures `
            -UnreadableStreams $UnreadableStreamSummaries `
            -TenantId $TenantID -Version $MainVer -PlatOS $PSVersionTable.OS `
            -Service $(if ($Service.Count -gt 0) { [string[]]$ServicePick.Selected } else { [string[]]@() }) `
            -Detailed:$Detailed -Obfuscated:$Obfuscate
        $MainSummaryBuilt = $true
    }
    catch
    {
        Write-Host ("WARNING: Could not build the main summary: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
    finally
    {
        # The name this run reserved (New-RunOutputFile): whatever a failed or
        # stopped build left under it is removed, so no empty or partial main
        # summary is left or added to the consolidated zip.
        if (-not $MainSummaryBuilt -and $null -ne $MainSummaryFile)
        {
            Remove-Item -LiteralPath $MainSummaryFile -Force -ErrorAction SilentlyContinue
            $MainSummaryFile = $null
        }
    }
}

# Retry-list entries this run did not collect because their subscription,
# still listed, was not in its set (see $RetryNotInRunIds): their reports are
# missing, so the run ends with exit 2 and says how to end that.
# The retry-list entries past the retry limit, listed as incomplete in the
# summary (Retry Limit Reached). They keep the state (every retry entry does),
# so the next -Resume or -ResumeFailedOnly run skips them again; those this run
# left out are owed, so the run ends with exit 2.
$RetryLimited = @(Get-RetryLimitedAttempts -FailedAttempts $FailedAttempts)
$RetryLimitedIds = @($RetryLimited | ForEach-Object { [string]$_.Id })
# Those past the limit that this run does not collect: those skipped at its
# start, those the access check skipped as not readable, and those outside this
# run's subscription set (one that a listing with warnings or errors did not
# show; one that is not enabled was taken off the list at the start). Read from
# the retry list at the end, so a role-check entry that the count at the start
# of collecting (Start-RunCollection) put past the limit is among them.
$RetryLimitedOwed = @($RetryLimited | Where-Object { $RunSubscriptionIds -notcontains [string]$_.Id })
# Those past the limit are named under Retry Limit Reached, not here.
$RetryOwedNotInRun = @($FailedAttempts | Where-Object { $null -ne $_ -and $RetryNotInRunIds -contains [string]$_.Id -and $RetryLimitedIds -notcontains [string]$_.Id })

# Clean up resume state on a fully successful run (all subs processed, no failures
# this run AND no pending retries from a prior run). Otherwise leave it so a
# future -Resume / -ResumeFailedOnly invocation can pick up where this stopped.
# -ResumeFailedOnly collects only the retry list, so an eligible subscription
# that is neither completed nor on the retry list (one an interrupted run never
# reached) is still owed: the state is kept, so a later -Resume collects it and
# still skips the completed ones. The summary below names them.
# -ResumeFailedOnly puts only the reports it collected into its consolidated
# zip, so the reports of the subscriptions completed earlier in the run are
# not in it (Get-ZipOwedSubscriptionIds). While one is owed, the state is kept
# and the run exits 2, and a run that continues this one carries them.
$NotCollected = @()
$ZipOwedIds = @()
if ($ResumeFailedOnly)
{
    $RetryListIds = @($FailedAttempts | Where-Object { $_ } | ForEach-Object { [string]$_.Id })
    $NotCollected = @(Get-NotCollectedSubscriptions -Eligible $EligibleBeforeRetryFilter -CompletedIds $CompletedIds -RetryIds $RetryListIds -NotReadableIds $NotReadableIds)
    $MissingRunIds = @(@($MissingReports) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
    $ZipOwedIds = @(Get-ZipOwedSubscriptionIds -CompletedIds $CompletedIds -InZipIds @(@($SubResourceCounts) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id } | Where-Object { $MissingRunIds -notcontains $_ }))
}
# The subscriptions with no outcome: not completed, no report, not named as failed, incomplete, skipped, not
# collected or past the retry limit. An error the run does not expect can leave one so. They are read from the
# records of the subscriptions, not from the flags the exit code is made of, and start as all of them, so an
# error here does not hide one. They are named under Not Collected, the state is kept and the code is 2.
$NoOutcome = @($ScopeSubscriptions)
$OutcomeIds = @(@($CompletedIds) + @(@($RunReports) + @($NoReportSubs) + @($UnconfirmedSubs) + @($FailedSubscriptionDetail) + @($NotAttemptedSubscriptions) + @($TimeLimitSubscriptions) + @($SignInStopSubscriptions) + @($RetryLimitedOwed) + @($NotCollected) + @(if ($null -ne $AccessDecision) { $AccessDecision.Inaccessible }) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id }))
$NoOutcome = @(Get-NotCollectedSubscriptions -Eligible $ScopeSubscriptions -CompletedIds $OutcomeIds -NotReadableIds $NotReadableIds)
# Whether a subscription is left that is on no retry list, so that only a run
# that continues this one collects it: one this -ResumeFailedOnly run left out
# ($NotCollected), one the network stop left uncollected that has no entry in
# the retry list (the one being collected when the wait gave up keeps its
# entry, and in a -ResumeFailedOnly run each of them is an entry), one the
# time limit left not started that has no entry either, one the
# lost sign-in left not started that has no entry either (named under Sign-In
# Ran Out), one with no outcome that has no entry either, or one that failed
# in a stream that could not save it, so it
# stands under Subscriptions Failed but is not on the list. While it holds,
# the summary below does not name -ResumeFailedOnly as a way on.
$OnRetryListIds = @($FailedAttempts | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id })
$FailedOffRetryList = @($FailedSubscriptionDetail | Where-Object { $null -ne $_ -and $OnRetryListIds -notcontains [string]$_.Id })
$NotReachedOffRetryList = @($NotAttemptedSubscriptions | Where-Object { $null -ne $_ -and $OnRetryListIds -notcontains [string]$_.Id })
$SignInStopOffRetryList = @($SignInStopSubscriptions | Where-Object { $null -ne $_ -and $OnRetryListIds -notcontains [string]$_.Id })
$TimeLimitOffRetryList = @($TimeLimitSubscriptions | Where-Object { $null -ne $_ -and $OnRetryListIds -notcontains [string]$_.Id })
$NoOutcomeOffRetryList = @($NoOutcome | Where-Object { $null -ne $_ -and $OnRetryListIds -notcontains [string]$_.Id })
$OnNoRetryList = $NotCollected.Count -gt 0 -or $NoOutcomeOffRetryList.Count -gt 0 -or $NotReachedOffRetryList.Count -gt 0 -or $TimeLimitOffRetryList.Count -gt 0 -or $SignInStopOffRetryList.Count -gt 0 -or $FailedOffRetryList.Count -gt 0
# Whether the end of the run prints the command with -Resume for what stopped it
# (the network, the lost sign-in, the time limit), for a subscription with no
# outcome or for the zip a
# -ResumeFailedOnly run owes. That command collects the retry list too and puts
# every report into the one zip, so Pending Retries and Subscriptions Failed
# then point to it and name no second one.
$ResumeCommandBelow = $NetworkStopKept.Count -gt 0 -or $NotAttemptedSubscriptions.Count -gt 0 -or $TimeLimitSubscriptions.Count -gt 0 -or $SignInStopSubscriptions.Count -gt 0 -or $NoOutcome.Count -gt 0 -or $ZipOwedIds.Count -gt 0
# Every entry keeps the state, those past the limit included: clearing the
# state would forget their count, so the next -Resume would collect them again
# from the first attempt and the limit would never end the cycle. They leave
# the state only when a run that collects them completes them (a new run, or
# one with -RetryLimitReached), or when they are no longer visible. ResourceInventory.ps1 run on its own does
# not read or write the state. The next -Resume or -ResumeFailedOnly run
# without -RetryLimitReached skips them again and ends with exit 2. The state
# is cleared, or kept, after the consolidated zip is built (below the summary).
$RetryOwedCount = @($FailedAttempts | Where-Object { $null -ne $_ }).Count

# Final summary
$Elapsed = (Get-Date) - $RunStartTime
Write-Host ""
Write-Host "================ Summary ================" -ForegroundColor Green
Write-Host ("Subscriptions Visible:   {0}" -f $AllSubscriptions.Count) -ForegroundColor Green
if ($Excluded.Count -gt 0)
{
    # Before the resume state is decided below, so the command that works
    # either way (Get-RunGoOnCommand).
    $IncludeHow = Get-RunGoOnCommand -Switches '-IncludeDisabled' -StateKept $true -ResumeFailedOnly ([bool]$ResumeFailedOnly)
    Write-Host ("Subscriptions Excluded:  {0} (non-Enabled; {1} to inventory them)" -f $Excluded.Count, $IncludeHow) -ForegroundColor Green
}
Write-Host ("Subscriptions Eligible:  {0}" -f $EligibleCount) -ForegroundColor Green
# In parallel mode the parent counts $SkippedCount as it builds the list it
# slices (the completed subscriptions it leaves out on -Resume).
if ($Resume)
{
    Write-Host ("Subscriptions Skipped:   {0} (already completed)" -f $SkippedCount) -ForegroundColor Green
}
Write-Host ("Subscriptions Processed: {0}" -f ($EligibleCount - $SkippedCount)) -ForegroundColor Green
# Subscriptions the up-front role check skipped (not readable), listed again
# so a report without them is not taken for a complete one.
# The way on it names is the one the lines below name for the same subscription, so the end of the run names one
# command for each: with -RetryLimitReached for one past the retry limit (Retry Limit Reached), with -Resume for one
# on the retry list (Pending Retries) and in a -ResumeFailedOnly run, which leaves them out.
Write-SkippedSubscriptionSummary -Decision $AccessDecision -FreshCommand $(if ($ContinueUnsafe) { $FreshCommand } else { '' }) -Reason $(if ($ContinueUnsafe) { Get-FreshOnlyReason } else { '' }) -ReRun $(if (@(@(if ($null -ne $AccessDecision) { $AccessDecision.InaccessibleIds }) | Where-Object { $RetryLimitedIds -contains [string]$_ }).Count -gt 0) { 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached' } elseif ($ResumeFailedOnly -or @(@(if ($null -ne $AccessDecision) { $AccessDecision.InaccessibleIds }) | Where-Object { @($FailedAttempts | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id }) -contains [string]$_ }).Count -gt 0) { 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume' } else { 're-run' })

# Surface the per-subscription resource-count result so the user does not have
# to scan individual transcripts to find subs that came back empty.
# A sub whose only resources are skipped network types (Skipped > 0) is not
# empty, so it is listed apart and not reported as empty.
$EmptySubs = @($SubResourceCounts | Where-Object { $_.Count -eq 0 -and -not ([long]$_.Skipped -gt 0) })
$NetworkOnlySubs = @($SubResourceCounts | Where-Object { $_.Count -eq 0 -and [long]$_.Skipped -gt 0 })
$NonEmptySubs = @($SubResourceCounts | Where-Object { $_.Count -gt 0 })
# Initialised here (not only inside the 0-resource branch below) so the
# run-summary finalization can read them unconditionally even when there
# were no empty subscriptions to classify. $NoAccessSubs stays empty: a
# subscription the identity cannot read is skipped by the up-front role check
# and never reaches this point.
$NoAccessSubs = @()
$GenuinelyEmptySubs = @()
$UnknownSubs = @()
if ($SubResourceCounts.Count -gt 0)
{
    $TotalRes = ($SubResourceCounts | Measure-Object -Property Count -Sum).Sum
    Write-Host ("Total Resources:         {0:N0} across {1} subscription(s)" -f $TotalRes, $NonEmptySubs.Count) -ForegroundColor Green
    $TotalSkipped = [long](($SubResourceCounts | ForEach-Object { [long]$_.Skipped } | Measure-Object -Sum).Sum)
    if ($TotalSkipped -gt 0)
    {
        Write-Host ("Network resources skipped: {0:N0} (network costs still come from the consumption data; -IncludeNetworkResources keeps them)" -f $TotalSkipped) -ForegroundColor DarkGreen
    }
    if ($NetworkOnlySubs.Count -gt 0)
    {
        Write-Host ("Subscriptions with only skipped network resources: {0}" -f $NetworkOnlySubs.Count) -ForegroundColor DarkGreen
        foreach ($e in $NetworkOnlySubs) { Write-Host ("    - {0} ({1}) - {2:N0} network resources skipped" -f $e.Name, $e.Id, [long]$e.Skipped) -ForegroundColor DarkGreen }
    }
}
if ($EmptySubs.Count -gt 0)
{
    # Every subscription this run processed passed the up-front role check, so
    # one that returned 0 resources is genuinely empty. Any the role check did
    # not cover are listed as undetermined rather than guessed at.
    $EmptySplit = Split-EmptySubscriptionsByRoleCheck -EmptySubscriptions $EmptySubs -RoleCheck $AccessProbed
    $GenuinelyEmptySubs = @($EmptySplit.Empty)
    $UnknownSubs = @($EmptySplit.Undetermined)

    Write-Host ""
    Write-Host ("Subscriptions with 0 resources: {0}" -f $EmptySubs.Count) -ForegroundColor Yellow

    if ($GenuinelyEmptySubs.Count -gt 0)
    {
        Write-Host ("  GENUINELY EMPTY ({0}) - the up-front role check found read access; the subscription has no resources:" -f $GenuinelyEmptySubs.Count) -ForegroundColor Yellow
        foreach ($e in $GenuinelyEmptySubs) { Write-Host ("    - {0} ({1})" -f $e.Name, $e.Id) -ForegroundColor Yellow }
        Write-Host "    No action needed - these are expected to be empty in the report." -ForegroundColor DarkGray
    }
    if ($UnknownSubs.Count -gt 0)
    {
        Write-Host ("  UNDETERMINED ({0}) - not covered by this run's up-front role check:" -f $UnknownSubs.Count) -ForegroundColor Yellow
        foreach ($e in $UnknownSubs) { Write-Host ("    - {0} ({1})" -f $e.Name, $e.Id) -ForegroundColor Yellow }
        if ($ContinueUnsafe) { Write-Host ("    Start a new run so the role check covers them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow }
        else { Write-Host "    Re-run for these subscriptions so the role check covers them." -ForegroundColor Yellow }
    }

    # Persist the per-subscription verdict to the diagnostic log so it
    # outlives the console/transcript and can be attached to a ticket or e-mail.
    # This is the durable record behind the on-screen labels above. Reuses the
    # run's $DiagFile if one already exists (e.g. from a failure), otherwise
    # creates one.
    if ($null -eq $DiagFile)
    {
        $DiagFile = Join-Path $InventoryRoot ("RunAllSubscriptions_diagnostics_{0}_{1}.log" -f (Get-Date).ToString('yyyy-MM-dd_HH-mm-ss-fff', [cultureinfo]::InvariantCulture), [guid]::NewGuid().ToString().Substring(0, 4))
    }
    $EmptyDiag = @()
    $EmptyDiag += "==== Subscriptions with 0 resources - access verdict ===="
    $EmptyDiag += "Timestamp: $(Get-Date -Format 'o')"
    foreach ($e in $GenuinelyEmptySubs)
    {
        $EmptyDiag += ("EMPTY {0} ({1}) - read access found by the up-front role check, no resources; no action needed" -f $e.Name, $e.Id)
    }
    foreach ($e in $UnknownSubs)
    {
        $EmptyDiag += ("UNDETERMINED   {0} ({1}) - not covered by this run's up-front role check; {2}" -f $e.Name, $e.Id, $(if ($ContinueUnsafe) { 'start a new run with -Fresh for it' } else { 're-run for it' }))
    }
    $EmptyDiag += ""
    try
    {
        $EmptyDiag | ConvertTo-RdaMaskedLine | Out-File -LiteralPath $DiagFile -Append -Encoding utf8
        Write-Host ("  Access verdict written to diagnostic log: {0}" -f $DiagFile) -ForegroundColor DarkGray
    }
    catch
    {
        $DiagFileWarned = Write-FailuresLogWarning -Path $DiagFile -Reason $_.Exception.Message -Said $DiagFileWarned
    }
    Write-Host ""
}

# Surface consumption (billing) data health. The inner script's consumption
# loop populates these globals; if every Get-UsageAggregates call failed
# (typically because the Az PowerShell module is broken on disk and cannot
# load its bundled MSAL/Azure.Core assemblies) the customer ends up with an
# empty consumption sheet and no signal that anything went wrong. Make it
# loud here so it's caught before the report is shared.
$ConsumptionRecords = if ($null -ne $Global:ConsumptionRecordCount) { [int]$Global:ConsumptionRecordCount } else { 0 }
$ConsumptionFailures = if ($null -ne $Global:ConsumptionFailedSubs) { @($Global:ConsumptionFailedSubs) } else { @() }
if ($ConsumptionRecords -gt 0 -or $ConsumptionFailures.Count -gt 0)
{
    Write-Host ("Consumption Records:     {0:N0} record(s) collected" -f $ConsumptionRecords) -ForegroundColor Green
}
if ($ConsumptionFailures.Count -gt 0)
{
    # One rule for the count and the list, as RunSummary.log and
    # MainSummary.html use: each real subscription once, by name and id (two
    # can share a name). The '(auth)' rows of a phase skipped for sign-in name
    # no subscription here, so they get their own count line.
    $ConsumptionView = Get-ConsumptionFailureView -ConsumptionFailedSubs $ConsumptionFailures
    Write-Host ""
    Write-Host ("Consumption Failures:    {0} subscription(s)" -f @($ConsumptionView.Subscriptions).Count) -ForegroundColor Yellow
    # List the affected subscriptions by name so the operator knows exactly
    # which subs are missing billing data (e.g. to go request Reader access
    # on them). Mirrors the metrics-failure block below.
    foreach ($cf in @($ConsumptionView.Subscriptions))
    {
        Write-Host ("  - {0} ({1})" -f $cf.Name, $cf.Id) -ForegroundColor Yellow
    }
    if ($ConsumptionView.SignInSkipped -gt 0)
    {
        Write-Host ("  Consumption skipped for sign-in on {0} subscription(s)." -f $ConsumptionView.SignInSkipped) -ForegroundColor Yellow
    }
    # The consumption failure message is repeated verbatim across every sub
    # when the cause is a broken Az module - dedupe to avoid screen wall.
    $UniqueMessages = @($ConsumptionFailures | Select-Object -ExpandProperty Message -Unique)
    foreach ($m in $UniqueMessages)
    {
        Write-Host ("  - {0}" -f $m) -ForegroundColor Yellow
    }
    if ($UniqueMessages | Where-Object { $_ -match 'context has not been properly initialized|Could not load file or assembly|MSAL|Azure\.Core' })
    {
        Write-Host "  This message strongly suggests the Az PowerShell module is broken on disk." -ForegroundColor Yellow
        Write-Host "  Reinstall with:" -ForegroundColor Yellow
        Write-Host "    Get-Module Az* -ListAvailable | Uninstall-Module -Force" -ForegroundColor Yellow
        Write-Host "    Install-Module -Name Az -Repository PSGallery -Force -AllowClobber -SkipPublisherCheck" -ForegroundColor Yellow
    }
    Write-Host "  Note: the consumption sheet in the output report may be empty or incomplete for these subscriptions." -ForegroundColor Yellow
    Write-Host ""
}

# Subscriptions the up-front consumption data check passed with no usage
# values (outcome NoUsage): repeated here so their empty consumption sheet is
# not mistaken for a collection failure.
Write-NoUsageSummary -ConsumptionResult $ConsumptionCheck

# Surface metrics-phase auth health. Mirrors the consumption block above:
# metrics were requested (no -SkipMetrics) but skipped because no usable Azure
# context/token could be established even after a reconnect attempt. Without
# this the metrics sheet is silently empty and looks like "no metric-eligible
# resources" rather than an auth failure. Listed per-subscription so the
# operator knows exactly which subs are missing metrics.
# Metrics left incomplete because Azure Monitor kept failing (Complete = $false)
# are not a sign-in problem: they are in FAILED (metrics) at the end of the run.
$MetricsFailures = if ($null -ne $Global:MetricsFailedSubs) { @(@($Global:MetricsFailedSubs) | Where-Object { $null -ne $_ -and -not (Test-MetricsIncompleteEntry -Entry $_) }) } else { @() }
if ($MetricsFailures.Count -gt 0)
{
    Write-Host ""
    Write-Host ("Metrics Auth Failures:   {0} subscription(s) - metrics SKIPPED" -f $MetricsFailures.Count) -ForegroundColor Yellow
    # By name and id, as for consumption above.
    foreach ($m in ($MetricsFailures | Sort-Object -Property Name, Id -Unique))
    {
        Write-Host ("  - {0} ({1})" -f $m.Name, $m.Id) -ForegroundColor Yellow
    }
    # The reason is the same across subs (auth), so show it once.
    $FirstMsg = @($MetricsFailures | Where-Object { -not [string]::IsNullOrEmpty($_.Message) } | Select-Object -First 1).Message
    if (-not [string]::IsNullOrEmpty($FirstMsg))
    {
        Write-Host ("  Reason: {0}" -f $FirstMsg) -ForegroundColor Yellow
    }
    if ($ContinueUnsafe) { Write-Host ("  Sign in again ({0}), then start a new run with -Fresh." -f $SignInAgainHow) -ForegroundColor Yellow }
    else { Write-Host ("  Sign in again ({0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume." -f $SignInAgainHow) -ForegroundColor Yellow }
    Write-Host "  Note: the metrics sheet in the output report will be empty for these subscriptions." -ForegroundColor Yellow
    Write-Host ""
}

# Metrics left incomplete because Azure Monitor kept failing (Complete = $false),
# with their own count, apart from the sign-in skips above. VM size lookups that
# still failed (Source = 'VmSizes') share that list, but get their own lines: no
# metric row is missing for them.
$MetricsIncompleteList = @(Get-MetricsIncompleteEntries -Entries @(@($Global:MetricsFailedSubs) | Where-Object { -not (Test-VmSizesIncompleteEntry -Entry $_) }))
$SizesIncompleteList = @(Get-MetricsIncompleteEntries -Entries @(@($Global:MetricsFailedSubs) | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }))
if ($MetricsIncompleteList.Count -gt 0)
{
    Write-Host ""
    Write-Host ("Metrics Incomplete:      {0} subscription(s)" -f $MetricsIncompleteList.Count) -ForegroundColor Yellow
    foreach ($m in $MetricsIncompleteList)
    {
        Write-Host ("  - {0} ({1}): {2}" -f $m.Name, $m.Id, $m.Message) -ForegroundColor Yellow
    }
    # No record is in the report of a subscription for which no request was sent.
    if (@($MetricsIncompleteList | Where-Object { -not (Test-MetricsNotSentEntry -Entry $_) }).Count -gt 0) { Write-Host "  Note: the failed metrics are in the output report with MetricError set." -ForegroundColor Yellow }
    Write-Host ""
}
if ($SizesIncompleteList.Count -gt 0)
{
    Write-Host ""
    Write-Host ("VM Sizes Incomplete:     {0} subscription(s)" -f $SizesIncompleteList.Count) -ForegroundColor Yellow
    foreach ($s in $SizesIncompleteList)
    {
        Write-Host ("  - {0} ({1}): {2}" -f $s.Name, $s.Id, $s.Message) -ForegroundColor Yellow
    }
    Write-Host "  Note: their virtual machines and scale sets have blank CPU and memory in the output report." -ForegroundColor Yellow
    Write-Host ""
}
# The subscriptions without metrics because a run turned them off part way
# ($MetricsOffSubs above), by name and id.
if ($MetricsOffSubs.Count -gt 0)
{
    Write-Host ""
    Write-Host ("Metrics Turned Off:      {0} subscription(s) - -SkipMetrics turned the metrics off part way through this run ({1}), so their reports have no metrics; the subscriptions collected earlier in the run keep theirs" -f $MetricsOffSubs.Count, $MetricsOffAt.Text) -ForegroundColor Yellow
    foreach ($m in $MetricsOffSubs) { Write-Host ("  - {0} ({1})" -f $m.Name, $m.Id) -ForegroundColor Yellow }
    Write-Host ""
}
# The subscriptions whose plan has no Marketplace usage list, by name and id. The
# run collected them as far as it can, so the exit code stays.
if ($NoMarketplaceSubs.Count -gt 0)
{
    Write-Host ""
    Write-Host ("Marketplace Not Included: {0} subscription(s) - Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports:" -f $NoMarketplaceSubs.Count) -ForegroundColor Yellow
    foreach ($m in $NoMarketplaceSubs) { Write-Host ("  - {0} ({1})" -f $m.Name, $m.Id) -ForegroundColor Yellow }
    Write-Host ""
}

# Surface collector failures (#22). A Services/*/*.ps1 collector threw for a
# specific subscription and was caught by ResourceInventory.ps1's circuit
# breaker (CreateResourceJobs); that resource type is missing from the
# affected subscription's report, not silently empty because none exist.
# Grouped by subscription so the operator can see exactly which sub(s) and
# which resource type(s) were affected without hunting through per-sub logs.
$CollectorFailuresList = if ($null -ne $Global:CollectorFailures) { @($Global:CollectorFailures) } else { @() }
if ($CollectorFailuresList.Count -gt 0)
{
    Write-Host ""
    Write-Host ("Collector Failures:      {0} failure(s) across {1} subscription(s)" -f $CollectorFailuresList.Count, (@($CollectorFailuresList | Select-Object -ExpandProperty Id -Unique)).Count) -ForegroundColor Yellow
    foreach ($SubGroup in ($CollectorFailuresList | Group-Object -Property Id))
    {
        Write-Host ("  - Subscription {0}:" -f $SubGroup.Name) -ForegroundColor Yellow
        foreach ($f in $SubGroup.Group)
        {
            Write-Host ("      {0}{1}: {2}" -f $f.Module, $(if ($null -ne $f.PSObject.Properties['Incomplete'] -and $f.Incomplete -eq $true) { ' (partly collected)' } else { '' }), $f.Message) -ForegroundColor Yellow
        }
    }
    # An entry with Incomplete = $true is a collector that wrote its rows but could not read some of them
    # after its retries (the AVD user counts), or that wrote errors that did not stop it: the rows it read are in the inventory file of the report, so it is
    # not called missing.
    $PartialFailures = @($CollectorFailuresList | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Incomplete'] -and $_.Incomplete -eq $true })
    if ($PartialFailures.Count -lt $CollectorFailuresList.Count)
    {
        Write-Host "  These resource types are missing (not empty) from the affected subscription's report." -ForegroundColor Yellow
    }
    if ($PartialFailures.Count -gt 0)
    {
        Write-Host "  A collector marked (partly collected) above could not read all of its rows after its retries, or wrote errors that did not stop it: the rows it read are in the inventory file of the report, and the subscription is on the retry list." -ForegroundColor Yellow
    }
    if ($ContinueUnsafe) { Write-Host '  To retry, start a new run with -Fresh; investigate the error(s) above if they repeat.' -ForegroundColor Yellow }
    else { Write-Host "  Re-run to retry, or investigate the error(s) above if they repeat." -ForegroundColor Yellow }
    Write-Host ""
}

if ($RetryNotListed.Count -gt 0)
{
    # After the delete the next run is a new run. The same -ResumeFailedOnly command would stop then (there is
    # no unfinished run to retry), so a -ResumeFailedOnly run names the command without the switch, as that
    # stop does.
    $AfterDelete = if ($ResumeFailedOnly) { '; then run the same command without -ResumeFailedOnly: it starts a new run that collects every subscription' } else { ', so the next run collects every subscription' }
    Write-Host ("Not Listed:              {0} ({1}) - on the retry list, but not in this run's subscription listing, so this run could not collect them. If they are gone for good, delete the resume state files {2} in the inventory folder to drop them; that also forgets every completion and other retry entry{3}." -f $RetryNotListed.Count, (@($RetryNotListed | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id }) -join ', '), (Get-ResumeStateFileNames -Scope $ResumeScope), $AfterDelete) -ForegroundColor Yellow
}
# The retry-list entries that -ResumeFailedOnly would still retry: none past
# the retry limit, none outside this run's set, none the listing did not show.
$OwedNotInRunIds = @($RetryOwedNotInRun | ForEach-Object { [string]$_.Id })
$NotListedIdsForPending = @($RetryNotListed | ForEach-Object { [string]$_.Id })
$PendingRetryCount = @($FailedAttempts | Where-Object { $null -ne $_ -and $RetryLimitedIds -notcontains [string]$_.Id -and $OwedNotInRunIds -notcontains [string]$_.Id -and $NotListedIdsForPending -notcontains [string]$_.Id }).Count
# The retry-list entries this run's role check skipped because it could not finish, or because its two answers
# disagree: the up-front check puts them on the retry list, and the end of the run names them under Pending Retries.
# Only the entries Pending Retries counts, so its lines for them print only when one of them was skipped so.
$PendingIds = @($FailedAttempts | Where-Object { $null -ne $_ -and $RetryLimitedIds -notcontains [string]$_.Id -and $OwedNotInRunIds -notcontains [string]$_.Id -and $NotListedIdsForPending -notcontains [string]$_.Id } | ForEach-Object { [string]$_.Id })
$RoleCheckPending = @(if ($null -ne $AccessDecision) { @($AccessDecision.Inaccessible) | Where-Object { $null -ne $_ -and @('Unknown', 'Disagree') -contains [string]$_.State -and $PendingIds -contains [string]$_.Id } })
if ($RetryOwedNotInRun.Count -gt 0)
{
    Write-Host ("Not In This Run:         {0} ({1}) - on the retry list, but not in this run's subscription set (disabled without -IncludeDisabled, or not readable)" -f $RetryOwedNotInRun.Count, (@($RetryOwedNotInRun | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id }) -join ', ')) -ForegroundColor Yellow
    if ($ContinueUnsafe) { Write-Host ("  Fix that, then start a new run: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow }
    else { Write-Host ("  Fix that and run again, or delete the resume state files {0} in the inventory folder to start over with an empty retry list." -f (Get-ResumeStateFileNames -Scope $ResumeScope)) -ForegroundColor Yellow }
}
if ($FailedSubscriptions.Count -gt 0)
{
    Write-Host ("Subscriptions Failed:    {0} ({1})" -f $FailedSubscriptions.Count, ($FailedSubscriptions -join ', ')) -ForegroundColor Red
    Write-NotCountedRetrySummary -FailedAttempts $FailedAttempts -FreshOnly:$ContinueUnsafe
    Write-Host ("Resume State:            {0}" -f $ResumeStateFile) -ForegroundColor Yellow
    if ($ContinueUnsafe)
    {
        Write-Host ("Start a new run to retry them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow
    }
    elseif ($ResumeCommandBelow -and -not $OnNoRetryList)
    {
        Write-Host "The command below, with -Resume, retries them too (those past the retry limit only with -RetryLimitReached)." -ForegroundColor Yellow
    }
    else
    {
        # Not 'with -Resume' alone: after a -Fresh run, the same command plus -Resume
        # stops with exit 1 (the two switches are refused together).
        # While a subscription is on no retry list ($OnNoRetryList), only the run
        # that continues this one collects it: -ResumeFailedOnly is not named as
        # a way on, and the same command of a -ResumeFailedOnly run is not either.
        if ($ResumeFailedOnly -and $OnNoRetryList) { Write-Host "Run the same command without -ResumeFailedOnly, with -Resume, to retry failed and any unprocessed subscriptions (those past the retry limit only with -RetryLimitReached)." -ForegroundColor Yellow }
        else { Write-Host "Run the same command again (without -Fresh), or with -Resume, to retry failed and any unprocessed subscriptions (without -Resume only before -ResumeMaxAgeDays; those past the retry limit only with -RetryLimitReached)." -ForegroundColor Yellow }
        if ($OnNoRetryList) { Write-Host "Not -ResumeFailedOnly: it would leave out a subscription that is on no retry list (named under Subscriptions Failed above, or under Not Collected or Sign-In Ran Out below)." -ForegroundColor Yellow }
        else { Write-Host "Or re-run with -ResumeFailedOnly to retry ONLY the subscriptions on the retry list (failed or incomplete; those past the retry limit only with -RetryLimitReached)." -ForegroundColor Yellow }
    }
    if ($DiagFile -and (Test-Path -LiteralPath $DiagFile))
    {
        Write-Host ("Failure Diagnostics:     {0}" -f $DiagFile) -ForegroundColor Red
    }
    if ($WrapperTranscriptStarted)
    {
        Write-Host ("Wrapper Transcript:      {0}" -f $WrapperTranscriptFile) -ForegroundColor Red
    }
}
elseif ($PendingRetryCount -gt 0)
{
    # No subscription failed this run, but the retry list is not empty: entries
    # from a prior run that were not retried, subscriptions this run's role check
    # skipped for a cause that can pass on a later run, or subscriptions whose
    # metrics or consumption this run left incomplete. Surface them so the
    # operator does not lose track of them simply because no subscription failed
    # outright. Those not in this run's subscription set are named under Not In
    # This Run instead, and those past the retry limit under Retry Limit Reached
    # ($PendingRetryCount); -ResumeFailedOnly does not retry those without
    # -RetryLimitReached.
    Write-Host ("Pending Retries:         {0} subscription(s) on the retry list (FailedAttempts)" -f $PendingRetryCount) -ForegroundColor Yellow
    # A subscription whose role check could not finish, or whose two answers disagree, keeps the state, so every
    # later run continues this one. The run that collects it is the one that continues this one and is not
    # -ResumeFailedOnly, which stops with exit 1 while none of the subscriptions on its list is readable.
    # Any of them the role check skipped as not readable, with the fix.
    Write-PendingRetrySkippedSummary -FailedAttempts @($FailedAttempts | Where-Object { $null -ne $_ -and $RetryLimitedIds -notcontains [string]$_.Id }) -Decision $AccessDecision -ReRun $(if ($ContinueUnsafe) { 'start a new run with -Fresh (below)' } else { 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume (below)' })
    Write-NotCountedRetrySummary -FailedAttempts $FailedAttempts -FreshOnly:$ContinueUnsafe
    if ($ContinueUnsafe) { Write-Host ("Start a new run to retry them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow }
    # A subscription on no retry list ($OnNoRetryList) would be left out by
    # -ResumeFailedOnly: the way on is the run that continues this one. It is
    # named as the same command without the two switches that do not continue a
    # run, with -Resume, here and in the fix lines above: the same command plus
    # -Resume is still a -ResumeFailedOnly run, and after -Fresh it stops with exit 1.
    elseif ($OnNoRetryList) { Write-Host "Run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to retry them and to collect the subscriptions under Not Collected or Sign-In Ran Out below that are on no retry list; one that is still without a read role is named and not collected." -ForegroundColor Yellow }
    elseif ($RoleCheckPending.Count -gt 0) { Write-Host "Run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to retry them." -ForegroundColor Yellow }
    elseif ($ResumeCommandBelow) { Write-Host "The command below, with -Resume, retries them too." -ForegroundColor Yellow }
    else { Write-Host "Re-run with -ResumeFailedOnly to retry them." -ForegroundColor Yellow }
    # A subscription whose role check could not finish, or whose two answers
    # disagree, keeps the state, so every later run continues this one, and a new
    # run keeps them on the retry list too: only the check passing, or deleting
    # the resume state files (named under Retry Limit Reached), ends it.
    if ($RoleCheckPending.Count -gt 0 -and -not $ContinueUnsafe)
    {
        Write-Host ("Until their role check passes, every later run that continues this run checks them again. A run without -Resume continues it until it started more than {0} days ago (-ResumeMaxAgeDays), then starts a new run, which keeps them on the retry list; once one has failed 3 runs in a row it is no longer retried without -RetryLimitReached." -f $ResumeMaxAgeDays) -ForegroundColor Yellow
    }
}
$NetworkStopTime = Get-NetworkStopTime -ProxySignIn ($StreamProxySignIn -or (Test-NetworkStopProxySignIn))
if ($NotAttemptedSubscriptions.Count -gt 0)
{
    Write-Host ("Not Collected:           {0} ({1}) - Azure could not be reached{2}, so the run stopped before it collected them; no failed run is counted for them" -f $NotAttemptedSubscriptions.Count, (@($NotAttemptedSubscriptions | ForEach-Object { $_.Name }) -join ', '), $NetworkStopTime) -ForegroundColor Yellow
    # As every other line here that names a way on: only the new run when a run that continues this one is not safe.
    if ($ContinueUnsafe)
    {
        Write-Host ("Once Azure can be reached, start a new run to collect them ({0}):" -f (Get-FreshOnlyReason)) -ForegroundColor Yellow
        Write-Host ('  ' + $FreshCommand) -ForegroundColor Yellow
    }
    else
    {
        Write-Host "Once Azure can be reached, continue the run to collect them:" -ForegroundColor Yellow
        Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings)) -ForegroundColor Yellow
    }
}
if ($TimeLimitSubscriptions.Count -gt 0)
{
    Write-Host ("Not Collected:           {0} ({1}) - the time limit of {2} minute(s) (-TimeLimitMinutes) was over before the run collected them; no failed run is counted for them" -f [string]($TimeLimitSubscriptions.Count), (@($TimeLimitSubscriptions | ForEach-Object { $_.Name }) -join ', '), [string]$TimeLimitMinutes) -ForegroundColor Yellow
    if ($ContinueUnsafe)
    {
        Write-Host ("Start a new run to collect them ({0}):" -f (Get-FreshOnlyReason)) -ForegroundColor Yellow
        Write-Host ('  ' + $FreshCommand) -ForegroundColor Yellow
    }
    else
    {
        Write-Host "Run this command to go on:" -ForegroundColor Yellow
        Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings)) -ForegroundColor Yellow
    }
}
if ($NoOutcome.Count -gt 0)
{
    Write-Host ("Not Collected:           {0} ({1}) - this run has no report of them and no record of why (look for an error above)" -f $NoOutcome.Count, (@($NoOutcome | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Red
    if ($ContinueUnsafe)
    {
        Write-Host ("Start a new run to collect them ({0}):" -f (Get-FreshOnlyReason)) -ForegroundColor Yellow
        Write-Host ('  ' + $FreshCommand) -ForegroundColor Yellow
    }
    else
    {
        Write-Host "Run this command to go on:" -ForegroundColor Yellow
        # One that is past the retry limit is collected only with -RetryLimitReached.
        if (@($NoOutcome | Where-Object { $RetryLimitedIds -contains [string]$_.Id }).Count -gt 0) { Write-Host ('  ' + (Get-RetryLimitReachedCommand -TenantID $TenantID -Settings $RetryCommandSettings)) -ForegroundColor Yellow }
        else { Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings)) -ForegroundColor Yellow }
    }
}
# Sorted with en-US rules. In .NET globalization-invariant mode (some slim
# containers) no culture can be made by name and such a sort throws; there the
# host's own culture is the invariant one, so the sort is given no -Culture.
# https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
$NetworkStopSort = @{ Culture = 'en-US' }
try { $null = [System.Globalization.CultureInfo]::GetCultureInfo('en-US') } catch { $NetworkStopSort = @{} }
$SignInStopSubscriptions = @($SignInStopSubscriptions | Where-Object { $null -ne $_ } | Sort-Object -Property Id -Unique @NetworkStopSort)
if ($SignInStopSubscriptions.Count -gt 0 -and $null -eq $SignInLossKind) { $SignInLossKind = $SignInStopSubscriptions | ForEach-Object { if ($null -ne $_.PSObject.Properties['SignIn']) { [string]$_.SignIn } } | Where-Object { $_ } | Select-Object -First 1 }
if ($SignInStopSubscriptions.Count -gt 0)
{
    # The one whose collection met it is named too (in a parallel run, one for
    # each stream that met it), so a run whose last subscription met it says so.
    Write-Host ("Sign-In Ran Out:         {0} ({1}) - the sign-in to Azure ran out and could not be renewed without you, so the run did not collect them; no failed run is counted for them" -f [string]($SignInStopSubscriptions.Count), [string](@($SignInStopSubscriptions | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Yellow
    $SignInFix = Get-RdaSignInLostAdvice -Kind $SignInLossKind -Tenant $TenantID -DeviceLogin ([bool]$DeviceLogin)
    # As every other line here that names a way on: only the new run when a run that continues this one is not safe.
    if ($ContinueUnsafe)
    {
        Write-Host ("{0}, then start a new run to collect what is left ({1}):" -f $SignInFix, (Get-FreshOnlyReason)) -ForegroundColor Yellow
        Write-Host ('  ' + $FreshCommand) -ForegroundColor Yellow
    }
    else
    {
        Write-Host ("{0}, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to collect what is left:" -f $SignInFix) -ForegroundColor Yellow
        Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings)) -ForegroundColor Yellow
    }
}
$NetworkStopKept = @($NetworkStopKept | Where-Object { $null -ne $_ } | Sort-Object -Property Id -Unique @NetworkStopSort)
if ($NetworkStopKept.Count -gt 0)
{
    Write-Host ("Stopped By Network:      {0} ({1}) - Azure could not be reached{2} while they were collected; their reports are kept but incomplete; they stay on the retry list and no failed run is counted for them" -f [string]($NetworkStopKept.Count), [string](@($NetworkStopKept | ForEach-Object { $_.Name }) -join ', '), $NetworkStopTime) -ForegroundColor Yellow
    if ($ContinueUnsafe)
    {
        Write-Host ("Once Azure can be reached, start a new run to collect them again ({0}):" -f (Get-FreshOnlyReason)) -ForegroundColor Yellow
        Write-Host ('  ' + $FreshCommand) -ForegroundColor Yellow
    }
    else
    {
        Write-Host "Once Azure can be reached, continue the run to collect them again:" -ForegroundColor Yellow
        Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings)) -ForegroundColor Yellow
    }
}
if ($UnreadableStreamSummaries.Count -gt 0)
{
    # Not failed subscriptions: the stream's reports may well be in the
    # consolidated zip, but the run cannot confirm them. With no zip made,
    # it says so, as the Exit code lines do.
    $UnreadableZipText = if ($null -ne $OuterZipFile -and (Test-Path -LiteralPath $OuterZipFile)) { 'check the consolidated zip' } else { 'no consolidated zip was made' }
    Write-UnreadableStreamSummary -UnreadableStreams $UnreadableStreamSummaries -Unconfirmed $UnconfirmedSubs -ZipText $UnreadableZipText
    Write-Host ("Resume State:            {0}" -f $ResumeStateFile) -ForegroundColor Yellow
    if ($ContinueUnsafe) { Write-Host ("Start a new run to collect them: {0}. It collects every subscription: {1}." -f $FreshCommand, (Get-FreshOnlyReason)) -ForegroundColor Yellow }
    else { Write-Host "Re-run with -Resume to collect any subscription of that stream that did not complete." -ForegroundColor Yellow }
}
if ($NotCollected.Count -gt 0)
{
    # Set by the resume-state cleanup above on a -ResumeFailedOnly run.
    Write-NotCollectedSummary -NotCollected $NotCollected -ResumeStateFile $ResumeStateFile -FreshCommand $(if ($ContinueUnsafe) { $FreshCommand } else { '' })
}
if ($ZipOwedIds.Count -gt 0)
{
    # Set by the resume-state cleanup above on a -ResumeFailedOnly run.
    if ($ContinueUnsafe)
    {
        Write-Host ("Not finished: -ResumeFailedOnly puts only the reports it collected into its consolidated zip, so the reports of {0} subscription(s) completed earlier in this run are not in it, and the resume state is kept. To get every report into one consolidated zip, start a new run ({1}):" -f $ZipOwedIds.Count, (Get-FreshOnlyReason)) -ForegroundColor Yellow
        Write-Host ('  ' + $FreshCommand) -ForegroundColor Yellow
    }
    else
    {
        Write-Host ("Not finished: -ResumeFailedOnly puts only the reports it collected into its consolidated zip, so the reports of {0} subscription(s) completed earlier in this run are not in it, and the resume state is kept. To put every report of the run into a new consolidated zip, continue the run:" -f $ZipOwedIds.Count) -ForegroundColor Yellow
        Write-Host ('  ' + (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings)) -ForegroundColor Yellow
    }
}
if ($RetryLimited.Count -gt 0)
{
    # Set by the resume-state cleanup above.
    Write-RetryLimitSummary -RetryLimited $RetryLimited -TenantID $TenantID -ExcludedIds @($Excluded | ForEach-Object { [string]$_.Id }) -NotListedIds $KeptNotListedIds -NotReadableIds @(if ($null -ne $AccessDecision) { @($AccessDecision.InaccessibleIds) | Where-Object { $_ } | ForEach-Object { [string]$_ } }) -Settings $RetryCommandSettings -FreshOnly:$ContinueUnsafe
}
Write-Host ("Execution Time:          {0}" -f $Elapsed.ToString('hh\:mm\:ss')) -ForegroundColor Green
if ($WrapperTranscriptStarted)
{
    Write-Host ("Wrapper Transcript:      {0}" -f $WrapperTranscriptFile) -ForegroundColor Green
}
# A -Obfuscate run names a subscription that is not complete by its token: the
# command that finds its name, filled in for the first one.
if ($null -ne (Get-RdaMaskedScreen))
{
    $NotComplete = @(@($NotAttemptedSubscriptions) + @($TimeLimitSubscriptions) + @($NoOutcome) + @($SignInStopSubscriptions) + @($NetworkStopKept) + @($FailedAttempts) + @($NotCollected) + @($CollectorFailuresList) + @($ConsumptionFailures) + @($MetricsFailures) + @(if ($null -ne $AccessDecision) { $AccessDecision.Inaccessible }) | Where-Object { $null -ne $_ } | ForEach-Object { $RdaMaskedScreen.TokenOf([string]$_.Id) } | Where-Object { $_ })
    $FindNameLine = if ($NotComplete.Count -gt 0) { Get-RdaFindNameLine -Token $NotComplete[0] }
    if ($null -ne $FindNameLine) { Write-Host $FindNameLine -ForegroundColor Yellow }
}
Write-Host "=========================================" -ForegroundColor Green

# The exit code, worked out here so RunSummary.log below and the end of the
# console say the same thing ($AuthSkipped and $CollectorsFailed are worked
# out above the output verification); a zip the fold below loses takes the log
# with it, and the console's lines are then worked out again after the fold.
$SubscriptionsFailed = @($FailedSubscriptions | Where-Object { $null -ne $_ }).Count -gt 0
# An unreadable stream summary also gives 2 (its subscriptions are not
# confirmed), but it is named as such, not as a failed subscription.
# The other causes of 2 (a missing report, as for the verification gap).
$ExitTwoReasons = @()
# Whether this run clears the resume state when it ends (the test of the clear below).
$ClearStateDue = { $FailedSubscriptions.Count -eq 0 -and $RetryOwedCount -eq 0 -and $NotCollected.Count -eq 0 -and $ZipOwedIds.Count -eq 0 -and $null -eq $BundleBuildError -and -not ($MissingReportCount -gt 0) -and $UnreadableStreamSummaries.Count -eq 0 -and $LeftStreamFiles.Count -eq 0 -and -not $RunEndUnreadable -and $NotAttemptedSubscriptions.Count -eq 0 -and $TimeLimitSubscriptions.Count -eq 0 -and $SignInStopSubscriptions.Count -eq 0 -and $NoOutcome.Count -eq 0 -and -not $ExitCodeFromRecords -and $NetworkStopKept.Count -eq 0 -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) }
# Read here, before RunSummary.log goes into the zip: a save of the resume state that failed in this run, with no
# later save that worked, gives 2, with or without a state file, so the log in the zip, the last lines and the
# exit code agree. While the file is there and the run keeps it, the FAILED banner below says what to do. No
# banner prints when the run clears the file below, or when no file is there (the run read the per-stream state
# files of an unfinished run and could not write it): the line then names the WARNING of the failed save, which
# gives its cause, and says what the consolidated zip holds: the reports this run collected, reports it carried
# from an earlier run, or both. The fold below can still lose the zip: the line is then worked out again after
# it, for the last lines. Each reason is fixed text, one statement a case: the offline mask reads them from
# this code (Get-RdaExitCodeLineSet).
if ((Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) -and $ResumeStateSaveFailed -and -not (& $ClearStateDue)) { $ExitTwoReasons += 'the resume state could not be saved (see the FAILED banner above)' }
elseif ($ResumeStateSaveFailed)
{
    $SaveFailedOwn = @($SubResourceCounts | Where-Object { $null -ne $_ }).Count -gt 0
    $SaveFailedCarried = @($CarriedReports).Count -gt 0
    if ($null -eq $OuterZipFile -or -not (Test-Path -LiteralPath $OuterZipFile)) { $ExitTwoReasons += 'a save of the resume state failed in this run and no later save worked (see the WARNING above)' }
    elseif ($SaveFailedOwn -and $SaveFailedCarried) { $ExitTwoReasons += 'a save of the resume state failed in this run and no later save worked (see the WARNING above); the consolidated zip holds the reports this run collected and reports carried from an earlier run' }
    elseif ($SaveFailedCarried) { $ExitTwoReasons += 'a save of the resume state failed in this run and no later save worked (see the WARNING above); this run collected no subscription, and the consolidated zip holds only reports carried from an earlier run' }
    else { $ExitTwoReasons += 'a save of the resume state failed in this run and no later save worked (see the WARNING above); the consolidated zip holds the reports this run collected' }
}
if (@($LeftStreamFiles).Count -gt 0) { $ExitTwoReasons += 'a per-stream resume state file is kept (named above)' }
if (@($RetryOwedNotInRun).Count -gt 0) { $ExitTwoReasons += 'a subscription on the retry list is not in this run (see Not In This Run)' }
if (@($RetryLimitedOwed | Where-Object { $NotListedIdsForPending -notcontains [string]$_.Id }).Count -gt 0) { $ExitTwoReasons += 'a subscription past the retry limit was not collected (see Retry Limit Reached)' }
if ($null -ne $BundleBuildError -or $InventoryFolderGone) { $ExitTwoReasons += 'no consolidated zip was made (see the FAILED banner above)' }
# A report of this run missing from the consolidated zip, and the reports a
# -ResumeFailedOnly run left out of it, give 2 too; a failed billing download
# or incomplete metrics give 3 (5 with a collector failure).
if ($MissingReportCount -gt 0) { $ExitTwoReasons += 'a report of this run is missing from the consolidated zip (see FAILED (report missing) below)' }
if ($NotAttemptedSubscriptions.Count -gt 0) { $ExitTwoReasons += 'a subscription was not collected because Azure could not be reached (see Not Collected)' }
if ($TimeLimitSubscriptions.Count -gt 0) { $ExitTwoReasons += 'the time limit (-TimeLimitMinutes) was over before every subscription was collected (see Not Collected); the resume state is kept' }
if ($SignInStopSubscriptions.Count -gt 0) { $ExitTwoReasons += 'a subscription was not collected because the sign-in to Azure ran out (see Sign-In Ran Out)' }
if ($NoOutcome.Count -gt 0) { $ExitTwoReasons += 'a subscription has no report and no record of why (see Not Collected); the resume state is kept' }
if ($ZipOwedIds.Count -gt 0) { $ExitTwoReasons += 'the reports of subscriptions completed earlier in the run are not in this -ResumeFailedOnly zip (see Not finished above)' }
# A -ResumeFailedOnly run that retried its list and leaves a subscription not
# collected (named under Not Collected above; the state is kept for it) is not
# a success while that work remains, and its consolidated zip does not hold
# that subscription: 2, as the same run gives with an empty retry list.
if ($NotCollected.Count -gt 0) { $ExitTwoReasons += ('{0} subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list' -f $NotCollected.Count) }
# A subscription on the retry list that this run's role check skipped because it could not finish, or because
# its two answers disagree, is not collected: it is named under Pending Retries and the state is kept for it. One
# past the retry limit is counted under Retry Limit Reached, and a run with a failed subscription ends 2 already.
# A subscription with no read role is not on the retry list; skipping it does not change the exit code.
$RoleCheckNotCollected = @(if ($FailedSubscriptions.Count -eq 0) { @($RoleCheckPending | Where-Object { $RetryLimitedIds -notcontains [string]$_.Id }) })
if ($RoleCheckNotCollected.Count -gt 0) { $ExitTwoReasons += ('{0} subscription(s) were not collected because their role check gave no clear answer (see Pending Retries above)' -f $RoleCheckNotCollected.Count) }
# A retry-list entry the subscription listing does not show (the listing came back with warnings or errors)
# is named under Not Listed, and no run can collect it while the listing leaves it out.
if (@($RetryNotListed).Count -gt 0) { $ExitTwoReasons += ('{0} subscription(s) on the retry list are not in this run''s subscription listing (see Not Listed above)' -f @($RetryNotListed).Count) }
$ConsumptionIncomplete = @(Get-ConsumptionIncompleteEntries -Entries $Global:ConsumptionFailedSubs).Count -gt 0
$MetricsIncompleteRun = @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count -gt 0
# The subscriptions the role check skipped as not readable, counted as the list at the end of the run counts them
# (Write-SkippedSubscriptionSummary). They leave the exit code as it is, but the exit code line and the line of
# the cleared state count them, so such a run does not call itself clean.
$NotReadableSkippedCount = @(if ($null -ne $AccessDecision) { @($AccessDecision.Inaccessible) | Where-Object { $null -ne $_ } }).Count
$WrapperExitCode = Get-WrapperExitCode -AuthSkipped $AuthSkipped -CollectorsFailed $CollectorsFailed -SubscriptionsFailed ($SubscriptionsFailed -or $UnreadableStreamSummaries.Count -gt 0) -ReportsMissing ($ExitTwoReasons.Count -gt 0) -ConsumptionFailed $ConsumptionIncomplete -MetricsIncomplete $MetricsIncompleteRun -NetworkStopped ($NetworkStopKept.Count -gt 0) -StateFileNotMoved ($StreamStateNotMoved.Count -gt 0)
# A flag above can be lost to an error the run does not expect, so the code is held against the records: with no
# value it is 2, and 0 needs each subscription complete or not readable (1 and 3-5: complete, or with a report; so
# too after a stream's state file that could not be read, which leaves none complete, whatever the run collected).
# The reason goes into the lines below, so the text and the code say the same, and the state is kept.
$ExitCodeFromRecords = $false
if ($null -eq $WrapperExitCode)
{
    $ExitTwoReasons += 'the exit code of this run could not be worked out (look for an error above); the resume state is kept'
    $WrapperExitCode = 2
    $ExitCodeFromRecords = $true
}
if ($WrapperExitCode -ne 2)
{
    $SettledIds = @(@($CompletedIds) + @(if ($WrapperExitCode -ne 0 -or $RunEndUnreadable) { @($RunReports) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id } }) + @(if ($null -ne $AccessDecision) { @($AccessDecision.Inaccessible) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_.Id } }))
    if (@(Get-NotCollectedSubscriptions -Eligible $ScopeSubscriptions -CompletedIds $SettledIds -NotReadableIds $NotReadableIds).Count -gt 0)
    {
        $ExitTwoReasons += 'a subscription of this run is not complete (see the lines above); the resume state is kept'
        $WrapperExitCode = 2
        $ExitCodeFromRecords = $true
    }
}
$ExitCodeLines = @(Get-WrapperExitCodeSummary -AuthSkipped $AuthSkipped -CollectorsFailed $CollectorsFailed -SubscriptionsFailed $SubscriptionsFailed -UnreadableStreams $UnreadableStreamSummaries -ReportMade ($null -ne $OuterZipFile -and (Test-Path -LiteralPath $OuterZipFile)) -OtherReasons $ExitTwoReasons -StateFileNotMoved ($StreamStateNotMoved.Count -gt 0) -ConsumptionFailed $ConsumptionIncomplete -MetricsIncomplete $MetricsIncompleteRun -MetricsEntries $Global:MetricsFailedSubs -NotReadableSkipped $NotReadableSkippedCount -NetworkStopped ($NetworkStopKept.Count -gt 0))

# --- Fold run-level extras into the consolidated bundle --------------
# Make the single AllSubscriptions zip the customer receives self-contained.
# It already holds the per-subscription inner zips (the reports,
# left untouched); here we ADD a run-level RunSummary.log (parameters + sub
# tally + health) and the unified MainSummary.html, plus a copy of each
# per-subscription HTML so the summary's drill-down links resolve straight
# out of the extracted zip. Only additive members are folded in and NO loose
# *.json is added, so the report data (*.json) is in the inner zips only and
# is there once. Best-effort: any failure is a
# warning - the per-sub reports and the outer zip are already written.
if ($null -ne $OuterZipFile -and (Test-Path -LiteralPath $OuterZipFile))
{
    try
    {
        $BundleStage = Join-Path $InventoryRoot ('.rda-bundle-{0}-{1}' -f $RunKey, ([guid]::NewGuid().ToString('N').Substring(0, 4)))
        New-Item -ItemType Directory -Path $BundleStage -Force | Out-Null

        # Version is display-only. Prefer Version.json (in parallel mode the
        # wrapper's $Global:Version is never set - child processes set it),
        # fall back to $Global:Version then blank.
        $BundleVer = $Global:Version
        try
        {
            $BundleVerObj = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Version.json') -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $BundleVer = ('{0}.{1}.{2}' -f $BundleVerObj.MajorVersion, $BundleVerObj.MinorVersion, $BundleVerObj.BuildVersion)
        }
        catch { Write-Verbose ("Bundle finalize: could not read Version.json: {0}" -f $_.Exception.Message) }

        # 1. RunSummary.log - run-level parameters + tally + health. Obfuscated
        #    runs emit counts, and tokens for the subscriptions no report shows;
        #    default runs include per-sub detail.
        $ConsumptionRecordTotal = if ($null -ne $Global:ConsumptionRecordCount) { [int]$Global:ConsumptionRecordCount } else { 0 }
        # The commands in the log go without the time limit: a reader of the log
        # continues the run with the settings of its data only.
        $LogCommandSettings = [ordered]@{}
        foreach ($Key in @($RetryCommandSettings.Keys | Where-Object { $_ -and $_ -ne 'TimeLimitMinutes' })) { $LogCommandSettings[$Key] = $RetryCommandSettings[$Key] }
        $RunSummaryLines = Get-RunSummaryLogContent `
            -InvocationParameters $PSBoundParameters `
            -Version $BundleVer `
            -StartTime $RunStartTime -EndTime (Get-Date) `
            -Visible $AllSubscriptions.Count -Excluded $Excluded.Count `
            -Eligible $EligibleCount -Processed ($EligibleCount - $SkippedCount) -Skipped $SkippedCount `
            -EmptyNoAccess $NoAccessSubs -EmptyGenuinelyEmpty $GenuinelyEmptySubs -EmptyUndetermined $UnknownSubs `
            -FailedSubscriptions $FailedSubscriptionDetail `
            -CollectorFailures $Global:CollectorFailures `
            -MetricsFailedSubs $Global:MetricsFailedSubs `
            -ConsumptionFailedSubs $Global:ConsumptionFailedSubs `
            -RetryLimited $RetryLimited `
            -RetryNotListed $RetryNotListed `
            -UnconfirmedSubs $UnconfirmedSubs `
            -MissingReportCount $MissingReportCount -MissingReports $MissingReports `
            -CoverageLines $CoverageLines `
            -MetricsOffSubs $MetricsOffSubs `
            -NoMarketplaceSubs $NoMarketplaceSubs `
            -ConsumptionRecordCount $ConsumptionRecordTotal `
            -HostVCpu $AutoTune.VCpu -HostRamGB $AutoTune.RamGB `
            -Streams $ParallelStreams -StreamsSource $StreamsSrc `
            -Concurrency $ConcurrencyLimit -ConcurrencySource $ConcurrencySrc `
            -CommandSettings $LogCommandSettings `
            -WorkLeft:(($FailedSubscriptions.Count -gt 0) -or ($NotAttemptedSubscriptions.Count -gt 0) -or ($TimeLimitSubscriptions.Count -gt 0) -or ($SignInStopSubscriptions.Count -gt 0) -or ($NoOutcome.Count -gt 0) -or ($RetryOwedCount -gt 0) -or ($NotCollected.Count -gt 0) -or ($ZipOwedIds.Count -gt 0) -or ($MissingReportCount -gt 0)) `
            -NotListedOnly:((@($RetryNotListed).Count -gt 0) -and (@($RetryNotListed).Count -eq $RetryOwedCount) -and ($FailedSubscriptions.Count -eq 0) -and ($NotAttemptedSubscriptions.Count -eq 0) -and ($TimeLimitSubscriptions.Count -eq 0) -and ($SignInStopSubscriptions.Count -eq 0) -and ($NoOutcome.Count -eq 0) -and ($NotCollected.Count -eq 0) -and ($ZipOwedIds.Count -eq 0) -and ($MissingReportCount -eq 0)) `
            -ExitCodeLines $ExitCodeLines `
            -FreshOnly:$ContinueUnsafe `
            -Obfuscated:$Obfuscate `
            -Tokens (Get-RdaSubscriptionTokenMap -Subscriptions (@($AllSubscriptions) + @($MetricsOffSubs) + @($NoMarketplaceSubs) + @($RetryNotListed) + @($UnconfirmedSubs)))
        $RunSummaryLines | Out-File -LiteralPath (Join-Path $BundleStage 'RunSummary.log') -Encoding utf8

        # 2. Unified MainSummary.html at the bundle root (renamed from the
        #    timestamped file; its links are relative to sibling folders, so
        #    renaming the summary itself does not break them).
        # 3. A copy of each per-subscription HTML at HTML<stamp>/ (the folder
        #    name is the source ResourcesReport<stamp> with the leading
        #    'ResourcesReport' replaced by 'HTML'). These bundle folders carry
        #    ONLY the report HTML, so the HTML prefix tells them apart from the
        #    sibling ResourcesReport_<stamp>.zip data archives, and nothing is
        #    copied twice. The summary's hrefs are rewritten to match
        #    (href="ResourcesReport... -> href="HTML...), which also points each
        #    row's Folder link at its HTML<stamp>/ folder; a link whose folder
        #    or html was not staged becomes muted text. Only the folders whose
        #    report zip is in the consolidated zip (this run's own records, plus
        #    the report folders carried from an earlier run on -Resume), not by
        #    timestamp: a share whose clock runs behind dates this run's folders
        #    early. A de-obfuscated *_revealed* report is never copied.
        #    Copy-RdaBundleSummary comes from the summary library the main
        #    summary step dot-sourced; when that step could not load it there is
        #    no summary to link from, so the zip gets RunSummary.log only and no
        #    HTML<stamp>/ copies (each report's html stays in its inner zip).
        if (Get-Command -Name Copy-RdaBundleSummary -CommandType Function -ErrorAction SilentlyContinue)
        {
            $InZipFolders = @($SubZips | ForEach-Object { $_.Directory.Name })
            $BundleReportFolders = @(Get-ChildItem -LiteralPath $InventoryRoot -Directory -Filter 'ResourcesReport*' -ErrorAction SilentlyContinue | Where-Object { $InZipFolders -contains $_.Name })
            Copy-RdaBundleSummary -MainSummaryFile $MainSummaryFile -BundleStage $BundleStage -ReportFolders $BundleReportFolders
        }
        else
        {
            Write-Host 'WARNING: The summary library was not loaded, so the consolidated zip gets no MainSummary.html or report HTML copies.' -ForegroundColor Yellow
        }

        # Fold the staged extras into the existing outer zip (additive; the
        # inner per-sub zips already inside it are kept), as Compress-Archive
        # -Update would; see Add-ItemsToZipArchive for why it is not used.
        $StageItems = @(Get-ChildItem -LiteralPath $BundleStage -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
        if ($StageItems.Count -gt 0)
        {
            Add-ItemsToZipArchive -ZipPath $OuterZipFile -Items $StageItems
            # Not by name: the zip still has its private build name here.
            Write-Host "Bundle finalized: RunSummary.log + MainSummary.html folded into the consolidated zip" -ForegroundColor Green
        }
        Remove-Item -LiteralPath $BundleStage -Recurse -Force -ErrorAction SilentlyContinue
    }
    catch
    {
        Write-Host ("WARNING: Could not fold run-summary / main-summary into the consolidated zip: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
    }
    finally
    {
        # The staging folder holds copies of the reports: removed on every path,
        # and named when it cannot be.
        $StageLeft = Get-Variable -Name BundleStage -ValueOnly -ErrorAction SilentlyContinue
        if ($StageLeft -and [System.IO.Directory]::Exists($StageLeft))
        {
            try { Remove-Item -LiteralPath $StageLeft -Recurse -Force -ErrorAction Stop }
            catch { Write-Host ("WARNING: Could not remove the staging folder {0}: {1} Delete it by hand." -f $StageLeft, $_.Exception.Message) -ForegroundColor Yellow }
        }
    }
}

# A failed fold can remove the zip itself (a full disk does), so it is checked
# again: the extras are optional, the per-subscription zips are not. Only then
# does it take the name a run ships, and its path is printed.
if ($null -ne $OuterZipFile)
{
    $ZipProblem = Get-ConsolidatedZipProblem -Path $OuterZipFile -SubZipNames $SubZips.Name
    $NameProblem = $null
    if (-not $ZipProblem)
    {
        try { $OuterZipFile = Move-RunOutputFile -Source $OuterZipFile -Directory $InventoryRoot -Stem $OuterZipStem -Extension '.zip' }
        catch { $NameProblem = $_.Exception.Message }
    }
    if ($NameProblem -and -not (Test-Path -LiteralPath $OuterZipFile -PathType Leaf))
    {
        # The move failed because the zip itself went away: it is lost.
        $ZipProblem = 'the zip is not on disk.'
        $NameProblem = $null
    }
    if ($NameProblem)
    {
        # The zip passed its check but could not take its name: it is kept
        # under its private name, which the error gives, and is not printed as
        # the run's zip.
        $BundleBuildError = "The consolidated zip passed its check but could not take its name ({0}). It is kept as {1}: rename it to a .zip name to use it." -f $NameProblem, $OuterZipFile
        $ZipKeptAs = $OuterZipFile
        Write-Host ("ERROR: {0}" -f $BundleBuildError) -ForegroundColor Red
        $OuterZipFile = $null
    }
    elseif ($ZipProblem)
    {
        $BundleBuildError = "The consolidated zip was lost while the run summary was added to it: {0}" -f $ZipProblem
        # Still under its private name: it is not left in the folder. When it
        # cannot be removed, the error names it, so it is not shipped.
        Remove-Item -LiteralPath $OuterZipFile -Force -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $OuterZipFile)
        {
            $BundleBuildError += (" {0} could not be removed: delete it, do not share it." -f $OuterZipFile)
        }
        Write-Host ("ERROR: {0}" -f $BundleBuildError) -ForegroundColor Red
        $OuterZipFile = $null
    }
    else
    {
        Write-Host ("Reporting Data File: {0}" -f $OuterZipFile) -ForegroundColor Green
        Write-Host ("Consolidated Report:     {0}" -f $OuterZipFile) -ForegroundColor Green
    }
    # The exit code and its lines above were worked out for RunSummary.log in this zip. A zip the check found
    # lost, or kept under its private name, is not the run's: the run ends with exit 2 (below) and keeps its
    # state (see the clear below), so the last lines are worked out again, as for a zip that could not be
    # built. The line of a failed save said what the zip holds: it names the FAILED banner while the state file
    # is there, and with no file there it names no zip. It is the first reason of the list (see above).
    if ($null -ne $BundleBuildError)
    {
        if ($ResumeStateSaveFailed) { $ExitTwoReasons[0] = if (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) { 'the resume state could not be saved (see the FAILED banner above)' } else { $ExitTwoReasons[0] -replace '; .*\z' } }
        $ExitTwoReasons += 'no consolidated zip was made (see the FAILED banner above)'
        $WrapperExitCode = 2
        $ExitCodeLines = @(Get-WrapperExitCodeSummary -AuthSkipped $AuthSkipped -CollectorsFailed $CollectorsFailed -SubscriptionsFailed $SubscriptionsFailed -UnreadableStreams $UnreadableStreamSummaries -ReportMade $false -OtherReasons $ExitTwoReasons -StateFileNotMoved ($StreamStateNotMoved.Count -gt 0) -ConsumptionFailed $ConsumptionIncomplete -MetricsIncomplete $MetricsIncompleteRun -MetricsEntries $Global:MetricsFailedSubs -NotReadableSkipped $NotReadableSkippedCount -NetworkStopped ($NetworkStopKept.Count -gt 0))
    }
}

# The resume state is decided here, after the last check of the consolidated
# zip: the fold above can still lose it (a full disk), and a run whose zip is
# lost must keep the state, so the next -Resume carries the reports on disk
# into a new zip instead of collecting every subscription again.
# The per-stream files this run read and folded in at startup and could not
# remove then are deleted with it: their records belong to the run this one
# has just finished, and a later -Resume or -ResumeFailedOnly would otherwise
# fold them in again. (After a parallel merge they are gone already.) A run in
# which a per-stream file could not be read is not a clean run, so it says so
# instead.
$CleanRun = $false
# A consolidated zip that could not be built, or was lost while the run
# summary was added to it, keeps the state too: the next
# -Resume then skips the completed subscriptions and carries their reports
# into a new zip instead of collecting them all again (exit 2 says why).
# A run whose end-of-run merge could not read a per-stream file, or kept one,
# keeps it too: that file may hold a failure, so the run is not known to be
# fully successful.
$ResumeStateClearTried = $false
# The report is made, or its failure is known: what is left is on the lines above
# and below. Set before the state is cleared, so no line names a state that is gone.
if ($null -eq $BundleBuildError) { Set-RdaStopNotice -Line (Get-WrapperStoppedLine -Stage Finished) }
if (& $ClearStateDue)
{
    $ResumeStateClearTried = $true
    try
    {
        # The per-stream files first, then the resume state file, each removal
        # checked (Remove-ResumeStateFiles). While one is left the resume state
        # is kept and the run does not say it cleared the state. Only files
        # that were read are deleted; one that could not be read was moved
        # aside and is kept.
        # A file holding a list this version does not keep is renamed aside
        # instead; one that cannot be renamed keeps the state, like a file left.
        $Untracked = Move-UntrackedStreamStateFiles -Files @($FoldedStreamFiles | Where-Object { $null -ne $_ -and (Test-Path -LiteralPath $_.FullName) })
        foreach ($Item in @($Untracked.Moved)) { $UnusedListStreamFiles.Add($Item) }
        $StreamFilesToRemove = @($Untracked.Left)
        $FoldedStreamFiles = @()
        $MergeFilesLeft = @(@($StreamFilesLeft) + @($Untracked.NotMoved) | Where-Object { -not [string]::IsNullOrEmpty($_) -and (Test-Path -LiteralPath $_) })
        $StateFilesLeft = @($MergeFilesLeft + $ResumeStateFile)
        if ($MergeFilesLeft.Count -eq 0)
        {
            $StateFilesLeft = @(Remove-ResumeStateFiles -StreamFiles $StreamFilesToRemove -StateFile $ResumeStateFile)
        }
        # With the state gone no run continues this one.
        if (-not [string]::IsNullOrEmpty($MetricsProgressFolder) -and $StateFilesLeft.Count -eq 0) { Remove-RdaMetricsProgress -Folder $MetricsProgressFolder }
        # A run that skipped subscriptions as not readable is complete, but not clean: the line counts them, as
        # its exit code line does.
        if ($StateFilesLeft.Count -eq 0 -and @($UnreadableStreamFiles | Where-Object { $null -ne $_ }).Count -eq 0 -and $UnusedListStreamFiles.Count -eq 0 -and $WrongShapeStateFiles.Count -eq 0 -and $StreamStateNotMoved.Count -eq 0 -and -not $ResumeStateSaveFailed)
        {
            if ($NotReadableSkippedCount -gt 0) { Write-Host ('Resume state cleared (completed; {0} subscription(s) skipped as not readable).' -f $NotReadableSkippedCount) -ForegroundColor Green }
            else { Write-Host "Resume state cleared (clean run)." -ForegroundColor Green }
            $CleanRun = $true
        }
        # A run in which a save of the resume state failed and no later save worked ends with exit 2 (see the
        # exit code above), so it does not call itself clean. Every other test of the line above holds, and
        # the files of the state are handled as at a clean end.
        elseif ($ResumeStateSaveFailed -and $StateFilesLeft.Count -eq 0 -and @($UnreadableStreamFiles | Where-Object { $null -ne $_ }).Count -eq 0 -and $UnusedListStreamFiles.Count -eq 0 -and $WrongShapeStateFiles.Count -eq 0 -and $StreamStateNotMoved.Count -eq 0)
        {
            Write-Host 'Resume state cleared, but not a clean run: a save of the resume state failed in this run (see the WARNING above).' -ForegroundColor Yellow
            $CleanRun = $true
        }
    }
    catch
    {
        Write-Host ("WARNING: Could not remove resume state file {0}: $_" -f $ResumeStateFile) -ForegroundColor Yellow
    }
}
# When the resume state is kept, the per-stream files folded in at startup are
# deleted too, but only once the resume state file on disk holds every record
# they gave: the startup fold and each later change wrote it. If it does not (a
# write failed, or it cannot be read back), they are kept and named, and a later
# -Resume folds them in again (Invoke-FoldedStreamStateCleanup).
if (-not $ResumeStateClearTried)
{
    $null = Invoke-FoldedStreamStateCleanup -Files $FoldedStreamFiles -ResumeStateFile $ResumeStateFile -Tenant $ResumeScope -Ids $FoldedRecordIds -CompletedIds $CompletedIds -FailedAttempts $FailedAttempts -Moved $UnusedListStreamFiles
    $FoldedStreamFiles = @()
}

# A run that could not read a per-stream state file is not a clean run: say
# whether the state was cleared or kept, and where that file went.
Write-UnreadableStreamStateSummary -Unreadable $UnreadableStreamFiles -StateKept (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf)
Write-WrongShapeStateSummary -Files $WrongShapeStateFiles -StateKept (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf)

# The per-stream state files of another run that are on disk at this point came
# while this run went: a run that continues moves the others aside where it
# begins to collect. A run that ends clean moves these aside the same way
# (Move-OtherRunStreamStateFiles), and one it cannot move gets a warning: the
# run has ended, so its exit code stays. Any other run leaves them and names
# them, as an early exit does (Exit-Wrapper).
if ($CleanRun)
{
    $EndMoves = @(Move-OtherRunStreamStateFiles -Files @(Get-OtherRunStreamStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope -RunId $RunId))
    Write-OtherRunStreamMoveLines -Moves $EndMoves
    foreach ($Stuck in @($EndMoves | Where-Object { $_.NotMoved }))
    {
        Write-Host ('WARNING: Could not move the per-stream state file {0} of another run aside: {1}. It stays in the inventory folder. A later run can take it for an unfinished run, and would then skip the subscriptions that file lists as finished and use that file''s cost dates: move it out of the inventory folder or remove it before the next run.' -f $Stuck.Name, $Stuck.Reason) -ForegroundColor Yellow
    }
}
elseif ($OtherRunLineReady)
{
    Write-OtherRunStreamStateLine -InventoryRoot $InventoryRoot -Tenant $ResumeScope -RunId $RunId
}
# Named once: the end-of-run stop for a per-stream state file that cannot be
# moved aside leaves through Exit-Wrapper below, which would name them again.
$OtherRunLineReady = $false

# The consolidated zip is the run's output. When it could not be built, or was
# lost afterwards, this banner says so after the summary and the run exits 2
# below, even though every per-subscription report was written.
if ($null -ne $BundleBuildError)
{
    Write-Host ""
    Write-Host "================ FAILED (consolidated zip) ================" -ForegroundColor Red
    Write-Host $BundleBuildError -ForegroundColor Red
    # Read now: the folder can go while the zip is built, summarised or checked.
    $GoneZips = @()
    if (Test-Path -LiteralPath $InventoryRoot -PathType Container)
    {
        # A report zip the output check found can be gone by now (see the build).
        $GoneZips = @(@($ActualSubZips) | Where-Object { $null -ne $_ -and -not (Test-Path -LiteralPath $_.FullName -PathType Leaf) })
        if ($GoneZips.Count -gt 0 -and $GoneZips.Count -eq @(@($ActualSubZips) | Where-Object { $null -ne $_ }).Count) { Write-Host ("All {0} per-subscription report zip(s) of this run are gone from {1}." -f $GoneZips.Count, $InventoryRoot) -ForegroundColor Red }
        elseif ($GoneZips.Count -gt 0) { Write-Host ("{0} per-subscription report zip(s) of this run are gone; the others are still on disk under {1}." -f $GoneZips.Count, $InventoryRoot) -ForegroundColor Red }
        else { Write-Host ("The per-subscription report zips of this run are still on disk under {0}." -f $InventoryRoot) -ForegroundColor Red }
    }
    else
    {
        Write-Host ("The inventory folder {0} is gone, with the report zips and the resume state that were in it. The next run collects every subscription again." -f $InventoryRoot) -ForegroundColor Red
    }
    if ($null -ne $ZipKeptAs)
    {
        Write-Host ("The zip itself is complete: rename {0} to a .zip name (for example after removing old AllSubscriptions_ResourcesReport_*.zip files of that second) instead of running again." -f $ZipKeptAs) -ForegroundColor Red
    }
    # The resume state is kept on this path (see above), so a -Resume carries
    # the reports into a new zip; without a state file it would collect them.
    # Only while every report zip of the run is still on disk and a run that
    # continues this one is safe: a gone zip cannot be carried (that run puts
    # its subscription back on the retry list), so then the way is a new run.
    # A run with none of -Resume, -ResumeFailedOnly or -Fresh starts a new run
    # once the unfinished run's first start is past -ResumeMaxAgeDays, so the
    # line names the days.
    elseif ($ResumeStateFile -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf) -and $GoneZips.Count -eq 0 -and -not $ContinueUnsafe)
    {
        Write-Host ("Fix the cause (for example, free up disk space), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume: it puts these reports into a new consolidated zip without collecting them again. A run with none of -Resume, -ResumeFailedOnly or -Fresh does that only within {0} day(s) of when the unfinished run first started (-ResumeMaxAgeDays); after that it starts a new run, which collects everything this run covers again." -f $ResumeMaxAgeDays) -ForegroundColor Red
    }
    elseif ($ResumeStateFile -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf))
    {
        $Why = if ($ContinueUnsafe) { Get-FreshOnlyReason } else { 'a report zip that is gone cannot be put into a new consolidated zip' }
        Write-Host ("Fix the cause (for example, free up disk space), then start a new run: {0}. It collects every subscription again: {1}." -f $FreshCommand, $Why) -ForegroundColor Red
    }
    else
    {
        Write-Host "Fix the cause (for example, free up disk space), then run again." -ForegroundColor Red
    }
    Write-Host "=========================================================" -ForegroundColor Red
}

# Final, last-thing-the-user-sees banner when a requested data phase could not
# be collected due to authentication. Printed AFTER the summary block so it is
# the final output on screen. Covers metrics (no -SkipMetrics) and consumption
# (no -SkipConsumption) auth skips. The report's data files are intentionally NOT
# annotated (they hold collected data only); this banner is the
# human-facing signal, and the non-zero exit below is the machine-facing one.
# $AuthSkippedPhases is worked out above the bundle fold.
if ($AuthSkippedPhases.Count -gt 0)
{
    Write-Host ""
    Write-Host "===================== FAILED (auth) =====================" -ForegroundColor Red
    Write-Host ("Could not collect: {0}" -f ($AuthSkippedPhases -join ' and ')) -ForegroundColor Red
    Write-Host "Reason: no usable Azure context/token (even after one reconnect attempt)." -ForegroundColor Red
    Write-Host "These were requested (no matching -Skip switch) but returned no data." -ForegroundColor Red
    if ($ContinueUnsafe) { Write-Host ("Fix: sign in again ({0}), then start a new run with -Fresh." -f $SignInAgainHow) -ForegroundColor Red }
    else { Write-Host ("Fix: sign in again ({0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume." -f $SignInAgainHow) -ForegroundColor Red }
    Write-Host "The rest of the inventory completed and the report was still produced." -ForegroundColor Yellow
    Write-Host "=========================================================" -ForegroundColor Red
}

# Machine-facing signal for collector failures (#22), distinct from the auth
# banner above. A collector failure is not an auth problem - it means one or
# more resource types are silently MISSING from one or more subscriptions'
# reports because a Services/*/*.ps1 collector threw. This must be
# machine-detectable (not just console-visible in the summary block above),
# per the same "do not sweep failures under the rug" requirement that drove
# the circuit breaker itself - a human-only signal that scrolls past in a
# large multi-subscription run is not good enough for CI/automation.
if (@($Global:CollectorFailures).Count -gt 0)
{
    Write-Host ""
    Write-Host "=================== FAILED (collectors) ===================" -ForegroundColor Red
    Write-Host ("{0} collector failure(s) across {1} subscription(s) - see 'Collector Failures' above for detail." -f @($Global:CollectorFailures).Count, (@($Global:CollectorFailures | Select-Object -ExpandProperty Id -Unique)).Count) -ForegroundColor Red
    $PartialFailures = @($Global:CollectorFailures | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Incomplete'] -and $_.Incomplete -eq $true })
    if ($PartialFailures.Count -lt @($Global:CollectorFailures | Where-Object { $null -ne $_ }).Count)
    {
        Write-Host "One or more resource types are MISSING (not empty) from the affected subscription(s)' reports." -ForegroundColor Red
    }
    if ($PartialFailures.Count -gt 0)
    {
        Write-Host "One or more collectors are partly collected: the rows they read are in the inventory files of the reports; the rest were not read after their retries, or the collector wrote errors that did not stop it." -ForegroundColor Red
    }
    if ($ContinueUnsafe) { Write-Host 'To retry, start a new run with -Fresh; investigate the error(s) above if they repeat.' -ForegroundColor Red }
    else { Write-Host "Re-run to retry, or investigate the error(s) above if they repeat." -ForegroundColor Red }
    Write-Host "The rest of the inventory completed and the report was still produced." -ForegroundColor Yellow
    Write-Host "=========================================================" -ForegroundColor Red
}

# A subscription whose billing download failed or stopped part-way for a reason
# other than the sign-in (that one is in FAILED (auth) above) is missing some or
# all of its cost data: exit 3 below (5 with a collector failure). It is on the
# retry list, so the next run collects it again; once it has failed 3 runs in a
# row the retry limit leaves it out (Retry Limit Reached) unless the run has
# -RetryLimitReached, and that run is not exited 3 for it.
Write-ConsumptionFailedBanner -Entries $Global:ConsumptionFailedSubs -Advice @(Get-ConsumptionFailedAdvice -Entries $Global:ConsumptionFailedSubs -FailedAttempts $FailedAttempts -TenantID $TenantID -Settings $RetryCommandSettings -FreshOnly:$ContinueUnsafe)

# A subscription whose Azure Monitor metric request (grouped or for one
# metric) still failed after its retries (throttling, timeout, server error)
# has incomplete metrics: the same retry list, retry limit and exit 3 (5) as a
# failed billing download above.
Write-MetricsIncompleteBanner -Entries $Global:MetricsFailedSubs -Advice @(Get-ConsumptionFailedAdvice -Entries @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs) -FailedAttempts $FailedAttempts -TenantID $TenantID -Settings $RetryCommandSettings -FreshOnly:$ContinueUnsafe)

# A subscription completed this run whose report zip is missing is not in the
# consolidated zip, which holds the reports that exist. It is on the retry list
# and the resume state is kept, so the next run collects it again and carries
# the others, unless it has now failed 3 runs in a row (then only a run with
# -RetryLimitReached collects it); sets exit code 2 below.
# With the inventory folder gone, one line says so instead.
Write-MissingReportBanner -MissingReports @($MissingReports) -MissingReportCount $MissingReportCount -RetryLimited $RetryLimited -ZipBuilt ($null -ne $OuterZipFile) -TenantID $TenantID -Settings $RetryCommandSettings -GoneFolder $(if ($InventoryFolderGone) { $InventoryRoot } else { '' }) -FreshOnly:$ContinueUnsafe -MaxAgeDays $ResumeMaxAgeDays

# A save of the resume state that failed this run (Save-CompletedSubscriptionIds
# warned), with no later save that reached the disk, can leave the file listing
# a subscription this run failed as completed, so a -Resume run would skip it
# and carry its old report: say so, and how to run instead, while the file is
# there; the run then ends with exit 2 (see the exit code below).
if ($ResumeStateSaveFailed -and (Test-Path -LiteralPath $ResumeStateFile -PathType Leaf))
{
    Write-Host ""
    Write-Host "============== FAILED (resume state not saved) ==============" -ForegroundColor Red
    if ($ContinueUnsafe)
    {
        Write-Host ("The resume state file {0} could not be written at least once this run (see the WARNING above), so it may still list a subscription this run failed as completed: a -Resume or -ResumeFailedOnly run would skip it and carry its old report." -f $ResumeStateFile) -ForegroundColor Red
        Write-Host ("Fix the cause (for example, free up disk space), then start a new run: {0}. It collects every subscription." -f $FreshCommand) -ForegroundColor Red
    }
    else
    {
        # Safe to continue (Get-ContinueUnsafe): the file read back lists as
        # completed only what this run completed, with the same reports.
        Write-Host ("The last save of the resume state file {0} this run could not be written (see the WARNING above), so it holds an earlier save of this run. That save lists as completed only subscriptions this run completed, with their reports, so a run that continues this one skips only those and collects the others again." -f $ResumeStateFile) -ForegroundColor Red
        Write-Host ("Fix the cause (for example, free up disk space), then run the same command with -Resume, which continues this run at any age: {0}" -f (Get-WrapperRunCommand -TenantID $TenantID -Mode '-Resume' -Settings $RetryCommandSettings)) -ForegroundColor Red
    }
    Write-Host "=============================================================" -ForegroundColor Red
}

# A per-stream state file the end-of-run merge could not move aside: the run
# above is finished; the stop says what to do, and the exit code is set below
# (exit 1 in place of 0 and 3-5; exit 2 keeps its code).
if ($StreamStateNotMoved.Count -gt 0)
{
    Stop-WrongShapeStateNotMoved -Files $StreamStateNotMoved -AfterCollection -NoExit -ResumeFailedOnly:$ResumeFailedOnly -FreshCommand $(if ($ContinueUnsafe) { $FreshCommand } else { '' }) -Reason $(if ($ContinueUnsafe) { Get-FreshOnlyReason } else { '' })
}

# The last lines: what the exit code means, for 2 whether a consolidated zip
# was made, and for 1 and 2 which 3-5 condition it hides (worked out above the bundle
# fold, the same lines as in RunSummary.log, and worked out again after it
# when the fold lost the zip).
# The run has come to its own exit code: a Ctrl+C from here on keeps it.
Set-RdaStopNotice -Code $WrapperExitCode
Write-Host ""
foreach ($ExitLine in $ExitCodeLines)
{
    Write-Host $ExitLine -ForegroundColor $(if ($WrapperExitCode -eq 0) { 'Green' } else { 'Yellow' })
}

# Release this run's lock before the transcript stops. Exit-Wrapper does the
# same on the early exits.
Remove-RunLock -Lock $RunLock

# Stop the wrapper transcript on the normal-completion path. Error paths take
# Exit-Wrapper which does the same.
if ($WrapperTranscriptStarted)
{
    try { Stop-Transcript | Out-Null }
    catch { Write-Verbose ("Stop-Transcript on normal completion failed: {0}" -f $_.Exception.Message) }
    $null = Hide-RdaProxySignInInFile -Path $WrapperTranscriptFile
}

# Everything is saved by now. Each exit below goes through Exit-RdaProcess
# (Common.Functions.ps1), since a given-up Azure call can keep this process
# open after a plain exit. The plain exit after it is for a copy of these
# lines run without that helper.
$EndThroughExitRdaProcess = [bool](Get-Command -Name 'Exit-RdaProcess' -ErrorAction SilentlyContinue)

# No consolidated zip means no report of this run is in it: exit 2, as for the
# per-subscription verification gap, ahead of codes 3-5.
if ($null -ne $BundleBuildError -or $InventoryFolderGone)
{
    if ($EndThroughExitRdaProcess) { Exit-RdaProcess -Code 2 -OwnsProcess $WrapperEndsProcess }
    exit 2
}

# A per-stream state file the merge could not move aside stops the next run at
# its start: exit 1, in place of 0 and 3-5, so a caller acts on it. Exit 2
# keeps its code; the stop above names the file either way. $WrapperExitCode
# and the last lines above give the same code (-StateFileNotMoved).
if ($StreamStateNotMoved.Count -gt 0 -and $WrapperExitCode -ne 2)
{
    if ($EndThroughExitRdaProcess) { Exit-RdaProcess -Code 1 -OwnsProcess $WrapperEndsProcess }
    exit 1
}
if ($WrapperExitCode -ne 0)
{
    if ($EndThroughExitRdaProcess) { Exit-RdaProcess -Code $WrapperExitCode -OwnsProcess $WrapperEndsProcess }
    exit $WrapperExitCode
}
# A clean run sets its exit code too. Without it, a PowerShell session that
# starts the run (Cloud Shell, a calling script) reads $LASTEXITCODE as it was
# before the run, for example 130 or 2 from an earlier run.
if ($EndThroughExitRdaProcess) { Exit-RdaProcess -Code 0 -OwnsProcess $WrapperEndsProcess }
exit 0

