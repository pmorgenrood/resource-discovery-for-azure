# [CmdletBinding()] makes PowerShell reject a parameter name this script does not
# declare, so a misspelled switch (for example -Obfuscte) stops before any work
# instead of being ignored. It also supplies the -Debug switch read further down.
[CmdletBinding()]
param ($TenantID,
    $Appid,
    # A GUID, or a token of an earlier -Obfuscate run ('prod_<GUID>'), looked up below.
    # Not ValidatePattern with ErrorMessage: Windows PowerShell 5.1 has no ErrorMessage there and would
    # end this script before the version check below. ValidateScript gives the same words in both.
    [ValidateScript({ if ($_ -match '^(?:[a-z]+_)*[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { $true } else { throw 'Invalid SubscriptionID; must be a GUID' } })]
    [string]$SubscriptionID,
    [securestring]$Secret,
    # The names Azure allows (https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/resource-name-rules):
    # \p{L} and \p{Nd} are the letters and digits of Char.IsLetterOrDigit. The same pattern is in
    # Get-SubscriptionResourceCounts (Functions/Common.Functions.ps1). \z, not $: $ also matches before a last line break.
    [ValidateScript({ if ($_ -match '^[\p{L}\p{Nd}_.()-]{1,90}(?<!\.)\z') { $true } else { throw 'Invalid resource group name; Azure allows 1 to 90 letters (of any language), digits, underscores, hyphens, periods and parentheses, with no period at the end' } })]
    [string]$ResourceGroup,
    [string[]]$Service,
    [string]$ObfuscationDictionary,
    [switch]$SkipMetrics,
    [switch]$SkipConsumption,
    [switch]$DeviceLogin,
    [switch]$UseManagedIdentity,
    [switch]$Obfuscate,
    [switch]$RunAllSubs,
    # Pull the network types that no collector reads too (see
    # Get-RdaNetworkSkipList). Off by default: they cost time and
    # memory, and network costs come from the consumption data either way.
    [switch]$IncludeNetworkResources,
    # Collect metrics with the Azure Monitor batch API (metrics:getBatch): one
    # request for up to 50 resources of one subscription, region and type.
    # Off by default. Whatever the batch cannot answer is collected with one
    # request per resource, so the records are the same.
    [Alias('UseMetricsBatch')]
    [switch]$UseBatchMetrics,
    $ConcurrencyLimit = 6,
    $MetricsLookbackDays = 31,
    $ReportName = 'ResourcesReport',
    $OutputDirectory,
    # Internal, set by Run-AllSubscriptions.ps1 (with -RunAllSubs): the
    # consumption window its up-front check queried, as 'yyyy-MM-dd' dates, so
    # this run collects the same window even after midnight. When absent (or
    # not valid) the run computes the window itself.
    [string]$ConsumptionWindowStart,
    [string]$ConsumptionWindowEnd,
    # Internal, set by Run-AllSubscriptions.ps1 with -UseBatchMetrics: the
    # subscriptions its preflight left without Microsoft.Insights, whose
    # metrics stay on the per-resource path this run. Last, so the position
    # of every earlier parameter stays as it was.
    [string[]]$MetricsBatchPerCallSubscriptionIds,
    # Internal, set by Run-AllSubscriptions.ps1: the folder that keeps this
    # run's metric answers while they are collected, so that a run that was
    # stopped goes on with them (Functions/MetricsProgress.Functions.ps1).
    # Without it nothing is kept.
    [string]$MetricsProgressFolder,
    # Internal, set by Run-AllSubscriptions.ps1 with -TimeLimitMinutes: when that
    # limit is over (UTC). The metrics step can then end after a batch, with what
    # it read kept in the folder above.
    [Nullable[datetime]]$MetricsTimeLimitEnd)

# PowerShell 7.2 or later on every platform, checked first, before any module
# or sign-in step can stop the run with other advice: the Az modules this tool
# needs do not load on PowerShell 7.0 or 7.1. The same check, word for word, is
# in Run-AllSubscriptions.ps1. Only syntax Windows PowerShell 5.1 reads, and no
# #Requires line in this script: PowerShell applies one before any line runs,
# so this message, with the command that upgrades PowerShell, would not print.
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

# A caller's session can have strict mode on, where reading a value that is not set is an
# error. Such an error would end this run (the trap further down), so it is off in here;
# the caller keeps its own setting.
Set-StrictMode -Off

$FunctionsFile = Join-Path $PSScriptRoot 'Functions/ResourceInventory.Functions.ps1'
if (-not (Test-Path -LiteralPath $FunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $FunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $FunctionsFile

$CommonFunctionsFile = Join-Path $PSScriptRoot 'Functions/Common.Functions.ps1'
if (-not (Test-Path -LiteralPath $CommonFunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $CommonFunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $CommonFunctionsFile

# What a -Obfuscate run prints and logs. Same dot-source pattern.
$MaskedScreenFunctionsFile = Join-Path $PSScriptRoot 'Functions/MaskedScreen.Functions.ps1'
if (-not (Test-Path -LiteralPath $MaskedScreenFunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $MaskedScreenFunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $MaskedScreenFunctionsFile
# Whether a direct run may end its pwsh process when a given-up Azure call
# would keep it open (Exit-RdaProcess): only as the process's startup script
# without -NoExit (Test-RdaOwnsProcessExit, the wrapper's own test); in a
# session it goes back to the prompt. Read here, at the top of the call stack.
$DirectRunOwnsProcess = Test-RdaOwnsProcessExit -IsStartupScript (@(Get-PSCallStack).Count -eq 1) -ScriptPath $PSCommandPath -ProcessArguments ([Environment]::GetCommandLineArgs())
# The line and the exit code of a run stopped by Ctrl+C. Here, before the first
# line a run prints, and before the next step on purpose: a stopped
# `pwsh -Command` keeps PowerShell's own exit code, 1, as a run of
# Run-AllSubscriptions.ps1 does.
$StoppedLine = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.'
if (-not $RunAllSubs)
{
    $script:RdaMaskedScreen = $null
    Start-RdaStopNotice -ScriptPath $PSCommandPath -OwnsProcess $DirectRunOwnsProcess -Line $StoppedLine
}
# A `pwsh -Command` that runs only this script ends its process right after it,
# so the run may end that process too (Get-RdaCommandLineKind).
if (-not $DirectRunOwnsProcess) { $DirectRunOwnsProcess = (Get-RdaCommandLineKind -ScriptPath $PSCommandPath -ProcessArguments ([Environment]::GetCommandLineArgs())) -eq 'ScriptOnly' }
# A direct run starts its own masked screen. Under -RunAllSubs the script that runs
# this one has started it, and the print commands and the state are found there.
# $TypedTenant and the ones below: a direct run takes the token of an earlier
# masked run of this machine too, as Run-AllSubscriptions.ps1 does.
$TypedTenant = $null
$TypedSubscription = $null
$TypedGroup = $null
$TypedApp = $null
$NamesFolder = $null
if (-not $RunAllSubs.IsPresent)
{
    $NamesFolder = if ($OutputDirectory) { [string]$OutputDirectory } elseif ($PSVersionTable.Platform -eq 'Unix') { "$HOME/InventoryReports" } else { 'C:\InventoryReports' }
    $TypedTenant = Resolve-RdaTypedToken -Value $TenantID -InventoryRoot $NamesFolder -Kind 'Tenant', 'Host', 'Other id'
    $TypedSubscription = Resolve-RdaTypedToken -Value $SubscriptionID -InventoryRoot $NamesFolder
    $TypedGroup = Resolve-RdaTypedGroup -Value $ResourceGroup -SubscriptionID $TypedSubscription.Value -InventoryRoot $NamesFolder
    $TypedApp = Resolve-RdaTypedToken -Value ([string]$Appid) -InventoryRoot $NamesFolder -Kind 'Other id'
    foreach ($Typed in @(@{ Name = 'TenantID'; Answer = $TypedTenant }, @{ Name = 'SubscriptionID'; Answer = $TypedSubscription }, @{ Name = 'ResourceGroup'; Answer = $TypedGroup }, @{ Name = 'Appid'; Answer = $TypedApp }))
    {
        if ($null -eq $Typed.Answer.Problem) { continue }
        Write-Host ("ERROR: -{0} '{1}' cannot be used: {2}. The run stopped before creating or writing any file (exit 1)." -f $Typed.Name, $Typed.Answer.Value, $Typed.Answer.Problem) -ForegroundColor Red
        Write-Host ('  Next: use the machine of that masked run, or pass the real {0}.' -f $(if ($Typed.Name -eq 'ResourceGroup') { 'name' } else { 'id' })) -ForegroundColor Yellow
        exit 1
    }
    if ($TypedTenant.Known) { $TenantID = $TypedTenant.Value }
    if ($TypedSubscription.Known) { $SubscriptionID = $TypedSubscription.Value }
    if ($TypedGroup.Known) { $ResourceGroup = $TypedGroup.Value }
    if ($TypedApp.Known) { $Appid = $TypedApp.Value }
    if ($Obfuscate.IsPresent)
    {
        try { Start-RdaMaskedScreen -ToolFolder $PSScriptRoot -KeepPath $NamesFolder }
        catch
        {
            $script:RdaMaskedScreen = $null
            Write-Host ("ERROR: -Obfuscate cannot be used: the part that masks the screen and the logs did not load on PowerShell {0}: {1}. The run stopped before creating or writing any file (exit 1)." -f $PSVersionTable.PSVersion, $_.Exception.Message) -ForegroundColor Red
            exit 1
        }
        # A Ctrl+C from here on passes the filter of the masked screen too.
        Set-RdaStopNotice -Line $StoppedLine
        Add-RdaMaskedTenant -TenantID ([string]$TenantID) -InventoryRoot $NamesFolder
        if ($TypedSubscription.IsToken -and $TypedSubscription.Name) { Add-RdaMaskedSubscription -Subscriptions ([pscustomobject]@{ Id = $TypedSubscription.Value; Name = $TypedSubscription.Name }) -Typed $TypedSubscription }
        elseif (-not [string]::IsNullOrEmpty($SubscriptionID)) { $script:RdaMaskedScreen.AddId($SubscriptionID) }
        Add-RdaMaskedTyped -SubscriptionID $SubscriptionID -ResourceGroup $ResourceGroup -Appid ([string]$Appid) -TypedGroup $TypedGroup -TypedApp $TypedApp
        Write-Host 'Masked run (-Obfuscate): this screen and all logs show tokens, not real names or ids. The real names stay on this machine: PrivateNames_*.csv and ObfuscationDictionary_*.json. Do not share those files.' -ForegroundColor Yellow
    }
}

$AzModulesFunctionsFile = Join-Path $PSScriptRoot 'Functions/AzModules.Functions.ps1'
if (-not (Test-Path -LiteralPath $AzModulesFunctionsFile -PathType Leaf))
{
    Write-Host "ERROR: Required functions file not found: $AzModulesFunctionsFile" -ForegroundColor Red
    Write-Host "Ensure the 'Functions' folder ships alongside this script." -ForegroundColor Yellow
    exit 1
}
. $AzModulesFunctionsFile
$InventoryJsonFunctionsFile = Join-Path $PSScriptRoot 'Functions/InventoryJson.Functions.ps1'
if (-not (Test-Path -LiteralPath $InventoryJsonFunctionsFile -PathType Leaf))
{
    # Common.Functions.ps1 is loaded by now, so the run's own Write-Log prints these lines.
    Write-Log -Message "ERROR: Required functions file not found: $InventoryJsonFunctionsFile" -Severity 'Error'
    Write-Log -Message "Ensure the 'Functions' folder ships alongside this script." -Severity 'Warning'
    exit 1
}
. $InventoryJsonFunctionsFile
if (-not [string]::IsNullOrEmpty($MetricsProgressFolder)) { . (Join-Path $PSScriptRoot 'Functions/MetricsProgress.Functions.ps1') }
# -Debug:$false is bound too, so read the value, not only whether it was passed.
$DebugMode = $PSBoundParameters.ContainsKey('Debug') -and [bool]$PSBoundParameters['Debug']

if ($DebugMode) { $DebugPreference = 'Continue' }

if ($DebugMode) { $ErrorActionPreference = "Continue" }Else { $ErrorActionPreference = "silentlycontinue" }
# As Run-AllSubscriptions.ps1 does for itself: each line this script prints is
# an information record, so a session whose $InformationPreference is 'Stop'
# would end the script at its first printed line, and one whose preference is
# 'Inquire' would ask before each line. Those two values become 'Continue'
# here; any other value stays. A caller that runs this script with & keeps its
# own preference.
if ($InformationPreference -in 'Stop', 'Inquire') { $InformationPreference = 'Continue' }
# And for the progress bars (Write-Progress): under 'Stop' the first one would
# end the script with a raw error, and under 'Inquire' the session would ask.
# Those two values become 'Continue' here too; any other value stays. A caller
# that runs this script with & keeps its own preference.
if ($ProgressPreference -in 'Stop', 'Inquire') { $ProgressPreference = 'Continue' }
# And without the strict mode of a session or a calling script: there an empty
# list or a value that is not there is an error, which PowerShell otherwise reads
# as nothing. The caller keeps its own setting.
Set-StrictMode -Off

Write-Debug ('Debugging Mode: On. ErrorActionPreference was set to "Continue", every error will be presented.')

function Variables
{
    $Global:ResourceContainers = @()
    $Global:Resources = @()
    # Discovered resource count for this run. $Global:Resources is released once the inventory
    # is written, so callers read this instead; reset here so an early exit never reports the
    # previous run's count.
    $Global:ResourceCount = 0
    # Network rows left out of the pull, in total and by type. Cleared on every
    # run so a wrapper never reads the last subscription's count.
    $Global:SkippedResourceCount = 0
    $Global:SkippedResourceTypes = [ordered]@{}
    $Global:Subscriptions = ''
    $Global:ReportName = $ReportName
    $Global:Version = GetLocalVersion

    $Global:ResourceIdDictionary = $null
    $Global:ResourceNameDictionary = $null
    $Global:ResourceSubscriptionDictionary = $null
    $Global:ResourceResourceGroupDictionary = $null
    $Global:TagValueDictionary = $null
    $Global:FreeTextDictionary = $null
    $Global:ObfuscationSubscriptionTokens = $null
    $Global:ObfuscationResourceGroupTokens = $null
    $Global:ObfuscationSubscriptionIndex = $null
    # New-ObfuscatedRowIdWithoutId's count of no-id rows and name index, per run.
    $script:RdaNoIdRowsSeen = $null
    $script:RdaNoIdNameIndex = $null

    if ($Obfuscate.IsPresent)
    {
        # Keyed by real resource id, ignoring case: Azure ids are not case
        # sensitive, Resource Graph gives them in lower case and consumption
        # and metrics can give the same id in other casing. A case miss would
        # give the same resource a second name token and break the join.
        $Global:ResourceIdDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceNameDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceSubscriptionDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:ResourceResourceGroupDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $Global:TagValueDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        $Global:FreeTextDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        # Subscription id -> token (the prefix from its display name) and
        # resource group name -> token, shared by the inventory and the
        # consumption rows.
        $Global:ObfuscationSubscriptionTokens = @{}
        $Global:ObfuscationResourceGroupTokens = @{}
    }

    # The update check reads Version.json from the main branch of the copy of the tool its
    # users get, and its advice names that copy's page.
    $Global:RawRepo = 'https://raw.githubusercontent.com/pmorgenrood/resource-discovery-for-azure/main'
    $Global:TableStyle = "Medium15"
}

# 'nonprod_' when a name looks like a non-production one, else 'prod_'. A word
# ends at any character that is not a letter or a digit ('(?<![^\W_])' and
# '(?![^\W_])'; '\b' counts '_' as part of a word), so '_' splits words as '-'
# does. The token loop, the tag step and Protect-FreeTextValue hold copies of
# these two patterns.
function Get-ObfuscationPrefix
{
    param([string]$Value)
    if ($Value -match '(?<![^\W_])(dev|test|qa|tst|development|non-prod|uat|nonprod|np|stg|stag[iI]ng|sandbox|sbx|demo|perf)(?![^\W_])' -or $Value -match '(^|[-_])([dts])[-_]') { return 'nonprod_' }
    return 'prod_'
}

# The -Culture argument, for splatting, of a Sort-Object that follows the rules
# of culture $Name: @{ Culture = $Name }. In .NET globalization-invariant mode
# (DOTNET_SYSTEM_GLOBALIZATION_INVARIANT, some slim containers) no culture can be
# made by name and such a sort throws; there the host's own culture is the
# invariant one, so no argument is given.
# https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
function Get-RdaSortCulture
{
    param([string]$Name)
    try { $null = [System.Globalization.CultureInfo]::GetCultureInfo($Name); return @{ Culture = $Name } }
    catch { return @{} }
}

# A new token for the resource name $Name of resource $ResourceId, with the type
# hint the report uses for Databricks, AKS-managed and scale set resources. A node
# pool of an AKS cluster is a scale set that Azure names aks-<pool>-<8 digits>-vmss;
# the names of its VMs and disks start with that name. They get 'aks_' in any resource
# group, because a node resource group need not start with 'MC_'. No other name with
# 'aks' in it is taken for one. A pool name is 1 to 12 letters and digits:
# https://learn.microsoft.com/azure/aks/create-node-pools
# https://learn.microsoft.com/azure/aks/node-access
# This defines the name token format; the per-resource loop of RunInventorySetup builds
# the same token inline.
function New-ObfuscatedNameToken
{
    param([string]$ResourceId, [string]$Name)
    $Hint = if ($ResourceId -match 'databricks') { 'databricks_' } elseif ($ResourceId -match '/resourcegroups/mc_' -or $ResourceId -match '/providers/microsoft\.compute/(?:virtualmachinescalesets|virtualmachines|disks)/aks-[a-z][a-z0-9]{0,11}-[0-9]{8}-vmss(?:[0-9a-z]{6})?(?:[/_]|\z)') { 'aks_' } elseif ($ResourceId -match 'virtualmachinescalesets') { 'vmss_' } else { '' }
    return (Get-ObfuscationPrefix $Name) + $Hint + [guid]::NewGuid().ToString()
}

# The $Global:Subscriptions entries by subscription id, in list order, so a lookup
# per resource does not scan the list. Built once per list, and again when the list
# is replaced. Ids compare as the -eq scans this replaces did (ignoring case,
# invariant culture); entries with no id are kept apart in NoId, the entries a
# missing subscription id matched.
function Get-ObfuscationSubscriptionIndex
{
    $Index = $Global:ObfuscationSubscriptionIndex
    if ($null -ne $Index -and [object]::ReferenceEquals($Index.Source, $Global:Subscriptions)) { return $Index }

    $ById = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::InvariantCultureIgnoreCase)
    $NoId = [System.Collections.Generic.List[object]]::new()
    foreach ($Sub in @($Global:Subscriptions))
    {
        if ($null -eq $Sub -or $null -eq $Sub.id) { $NoId.Add($Sub); continue }
        $Key = [string]$Sub.id
        if (-not $ById.ContainsKey($Key)) { $ById[$Key] = [System.Collections.Generic.List[object]]::new() }
        $ById[$Key].Add($Sub)
    }
    $Global:ObfuscationSubscriptionIndex = @{ Source = $Global:Subscriptions; ById = $ById; NoId = $NoId }
    return $Global:ObfuscationSubscriptionIndex
}

# Whether $ResourceId reads as a resource id from its first part to its last:
# '/subscriptions/<id>', a group ('/resourcegroups/<name>', the name may be
# empty), then for each provider its namespace and its pairs of a type and a
# name ('/providers/<namespace>/<type>/<name>...'); or the '/providers/...' part
# alone (a reservation order, a management group), with at least one pair. A
# namespace has a dot, and a type is letters and digits, as Azure writes both.
# Get-ObfuscatedResourceId keeps the path of such an id. In any other value (an
# empty part, a slash at the end, a part too many or too few) a real name can
# stand where a type is read, so it gets one flat token for the whole of it. The
# seed check and the offline mask ask the same.
# shortcut: a type word is taken by its form, not from a list, so a name of
# letters and digits alone in a type's place is kept. Upgrade to a list of
# Azure's types if a report ever holds such an id.
function Test-RdaIdPathMaskable
{
    param([string]$ResourceId)
    $Pairs = '(?:/(?!providers/)[A-Za-z][A-Za-z0-9]*/[^/]+)'
    $Namespace = '/providers/[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)+'
    return $ResourceId -match ('^(?:/subscriptions/[^/]+(?:/resourcegroups/[^/]*)?(?:{0}{1}*)*|(?:{0}{1}+)+)\z' -f $Namespace, $Pairs)
}

# The masked form of a resource id. Every name segment is replaced (the
# subscription, the resource group and each resource name, a parent's
# included) and the 'subscriptions', 'resourcegroups', 'providers', namespace
# and type segments are kept, so the id keeps its ARM shape. Each segment uses
# the token its own subscription, resource group or resource already has, so a
# child's id holds its parent's masked name and ids join across the inventory,
# metrics and consumption files. A segment with no token yet gets one, recorded
# in the run's dictionaries (a name keyed by the real id up to that segment), so
# the obfuscation dictionary can reverse every segment. A value that does not
# read as a resource id (Test-RdaIdPathMaskable) gets one flat token, recorded
# under the whole of it, so it has the same token each time. A caller that masks many
# ids passes the index from Get-ObfuscationSubscriptionIndex once as
# $SubscriptionIndex; without it the function gets the index itself.
function Get-ObfuscatedResourceId
{
    param([string]$ResourceId, [hashtable]$SubscriptionIndex)

    if ([string]::IsNullOrEmpty($ResourceId)) { return 'obfuscated' }
    if (-not (Test-RdaIdPathMaskable -ResourceId $ResourceId))
    {
        if (-not $ResourceIdDictionary.ContainsKey($ResourceId) -or [string]::IsNullOrEmpty($ResourceIdDictionary[$ResourceId])) { $ResourceIdDictionary[$ResourceId] = (Get-ObfuscationPrefix $ResourceId) + [guid]::NewGuid().ToString() }
        return $ResourceIdDictionary[$ResourceId]
    }
    $Parts = $ResourceId.Split('/')
    $Masked = [System.Collections.Generic.List[string]]::new()
    $Masked.Add('')
    # A tenant-scope id has no subscription, so its masked id has none either and
    # keeps the path of the real one. Changing this shape is an output change.
    if ($Parts[1] -ieq 'providers') { $i = 1 }
    else
    {
        if ($null -eq $SubscriptionIndex) { $SubscriptionIndex = Get-ObfuscationSubscriptionIndex }
        $SubEntries = $SubscriptionIndex.ById[$Parts[2]]
        $SubName = if ($null -ne $SubEntries) { [string]$SubEntries[0].name } else { '' }
        if ([string]::IsNullOrEmpty($SubName)) { $SubName = $Parts[2] }
        # One token per subscription id (two subscriptions may share a
        # display name); its prod_/nonprod_ prefix comes from the name.
        if (-not $Global:ObfuscationSubscriptionTokens.ContainsKey($Parts[2])) { $Global:ObfuscationSubscriptionTokens[$Parts[2]] = (Get-ObfuscationPrefix $SubName) + [guid]::NewGuid().ToString() }
        $SubToken = $Global:ObfuscationSubscriptionTokens[$Parts[2]]
        if (-not $ResourceSubscriptionDictionary.ContainsKey($ResourceId)) { $ResourceSubscriptionDictionary[$ResourceId] = $SubToken }

        $Masked.Add($Parts[1])
        $Masked.Add($SubToken)
        $i = 3
    }
    while ($i -lt $Parts.Count)
    {
        $Segment = $Parts[$i]
        $Masked.Add($Segment)
        $Next = $Parts[$i + 1]
        # An empty group stays empty (the branch below), as the shape check reads it.
        if ($i -eq 3 -and $Segment -ieq 'resourcegroups' -and $Next -ne '')
        {
            if (-not $Global:ObfuscationResourceGroupTokens.ContainsKey($Next)) { $Global:ObfuscationResourceGroupTokens[$Next] = (Get-ObfuscationPrefix $Next) + [guid]::NewGuid().ToString() }
            $Masked.Add($Global:ObfuscationResourceGroupTokens[$Next])
            if (-not $ResourceResourceGroupDictionary.ContainsKey($ResourceId)) { $ResourceResourceGroupDictionary[$ResourceId] = $Global:ObfuscationResourceGroupTokens[$Next] }
        }
        elseif ($Segment -ieq 'providers' -or [string]::IsNullOrEmpty($Next))
        {
            # A provider namespace or an empty group.
            $Masked.Add($Next)
        }
        else
        {
            $UpToName = $Parts[0..($i + 1)] -join '/'
            if (-not $ResourceNameDictionary.ContainsKey($UpToName) -or [string]::IsNullOrEmpty($ResourceNameDictionary[$UpToName])) { $ResourceNameDictionary[$UpToName] = New-ObfuscatedNameToken -ResourceId $UpToName -Name $Next }
            $Masked.Add($ResourceNameDictionary[$UpToName])
        }
        $i += 2
    }
    return ($Masked -join '/')
}

# Whether $MaskedId is the masked form of $RealId that Get-ObfuscatedResourceId
# writes: the same segments, with the subscription, the resource group and
# every name segment a prod_/nonprod_ token, and the
# 'subscriptions', 'resourcegroups', 'providers', namespace and type segments
# as in the real id (ignoring case). A seeded id from an older dictionary
# (which masked only the last name, so a parent's real name was left) or a
# flat seeded token fails, and the run masks the real id again. So does any
# path for a real id that gets a flat token (Test-RdaIdPathMaskable).
function Test-ObfuscatedIdShape
{
    param([string]$RealId, [string]$MaskedId)
    if (-not (Test-RdaIdPathMaskable -ResourceId $RealId) -or [string]::IsNullOrEmpty($MaskedId)) { return $false }
    $R = $RealId.Split('/')
    $M = $MaskedId.Split('/')
    if ($R.Count -ne $M.Count -or $M[0] -ne '') { return $false }
    # The tokens each slot takes: a subscription token has no hint, a resource
    # group token at most the older 'mc_' one, a name token at most the
    # databricks_/aks_/vmss_ hint. So the metric step's old sub_/rg_ tokens,
    # or any other word in a token, fail.
    $Guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    $SubToken = '^(prod|nonprod)_' + $Guid + '$'
    $RgToken = '^(prod|nonprod)_(mc_)?' + $Guid + '$'
    $Token = '^(prod|nonprod)_(databricks_|aks_|vmss_)?' + $Guid + '$'
    if ($R[1] -ieq 'subscriptions')
    {
        if ($M[1] -ine 'subscriptions' -or $M[2] -cnotmatch $SubToken) { return $false }
        $i = 3
    }
    else { $i = 1 }
    while ($i -lt $R.Count)
    {
        if ($M[$i] -ine $R[$i]) { return $false }
        $Next = $R[$i + 1]
        if ($R[$i] -ieq 'providers' -or [string]::IsNullOrEmpty($Next))
        {
            if ($M[$i + 1] -ine $Next) { return $false }
        }
        elseif ($i -eq 3 -and $R[$i] -ieq 'resourcegroups' -and $R[1] -ieq 'subscriptions')
        {
            if ($M[$i + 1] -cnotmatch $RgToken) { return $false }
        }
        elseif ($M[$i + 1] -cnotmatch $Token) { return $false }
        $i += 2
    }
    return $true
}

# Whether $MaskedId is a masked form of $RealId whose only fault is a name
# '$system' left as written, as earlier versions wrote it. The seed check masks
# such an id again, and keeps the tokens of its other segments.
function Test-ObfuscatedIdKeepsSystem
{
    param([string]$RealId, [string]$MaskedId)
    if ([string]::IsNullOrEmpty($RealId) -or [string]::IsNullOrEmpty($MaskedId)) { return $false }
    $R = $RealId.Split('/')
    $M = $MaskedId.Split('/')
    if ($R.Count -ne $M.Count) { return $false }
    $Kept = $false
    for ($i = 4; $i -lt $M.Count; $i += 2)
    {
        if ($M[$i] -ine '$system' -or $R[$i] -ine '$system') { continue }
        # A token in its place, so the shape check below reads the other segments.
        $M[$i] = 'prod_00000000-0000-0000-0000-000000000000'
        $Kept = $true
    }
    return ($Kept -and (Test-ObfuscatedIdShape -RealId $RealId -MaskedId ($M -join '/')))
}

# A masked ARM path for a collector row with no resource id under -Obfuscate,
# so the inventory never holds an empty or flat ID. The row gets a stand-in
# real id, which goes through Get-ObfuscatedResourceId and into the run's
# dictionaries like any other id, so its ResourceIdMap entry reverses it:
#   real:   /subscriptions/<sub id>/resourcegroups/<group>/providers/rda.noid/<collector>/<name>~<8 hex>
#   masked: /subscriptions/<sub tok>/resourcegroups/<rg tok>/providers/rda.noid/<collector>/<name tok>
# The subscription is the row's Subscription (display name) looked up in the
# run's list, so the tokens are the ones the subscription's other rows get.
# 'rda.noid' names no Azure provider: the row has no real id. A missing
# subscription, group or name is written '~nosub', '~norg', '~noname' ('~' is
# in no Azure name, so it never meets a real one). The 8 hex are the start of
# a SHA-256 of collector, subscription, group and name, so the same row gets
# the same stand-in every run and a seeded run (-ObfuscationDictionary) reuses
# its masked id; a second row with all four the same in one run adds -2, -3...
# Returns the masked id and the three tokens, which are its own segments.
function New-ObfuscatedRowIdWithoutId
{
    param([string]$Subscription, [string]$ResourceGroup, [string]$Name, [string]$Collector)

    $SubSegment = '~nosub'
    if (-not [string]::IsNullOrEmpty($Subscription))
    {
        $SubSegment = $Subscription
        # Display name -> ids in list order, built once per subscription list.
        if ($null -eq $script:RdaNoIdNameIndex -or -not [object]::ReferenceEquals($script:RdaNoIdNameIndex.Source, $Global:Subscriptions))
        {
            $ByName = @{}
            foreach ($Sub in @($Global:Subscriptions))
            {
                if ($null -eq $Sub -or [string]::IsNullOrEmpty([string]$Sub.id) -or [string]::IsNullOrEmpty([string]$Sub.name)) { continue }
                if (-not $ByName.ContainsKey([string]$Sub.name)) { $ByName[[string]$Sub.name] = [System.Collections.Generic.List[string]]::new() }
                if (-not $ByName[[string]$Sub.name].Contains([string]$Sub.id)) { $ByName[[string]$Sub.name].Add([string]$Sub.id) }
            }
            $script:RdaNoIdNameIndex = @{ Source = $Global:Subscriptions; ByName = $ByName; Warned = @{} }
        }
        $NameIds = @(if ($script:RdaNoIdNameIndex.ByName.ContainsKey($Subscription)) { $script:RdaNoIdNameIndex.ByName[$Subscription] })
        if ($NameIds.Count -ge 1) { $SubSegment = $NameIds[0] }
        # The row names its subscription only by display name: with two
        # subscriptions of that name it is filed under the first one (said
        # once per name).
        if ($NameIds.Count -gt 1 -and -not $script:RdaNoIdNameIndex.Warned.ContainsKey($Subscription))
        {
            $script:RdaNoIdNameIndex.Warned[$Subscription] = $true
            if (Get-Command -Name Write-Log -ErrorAction SilentlyContinue)
            {
                Write-Log -Message ("A collector row with no id names subscription '{0}', which {1} subscriptions share; its masked id is filed under the first of them." -f $Subscription, $NameIds.Count) -Severity 'Warning'
            }
        }
    }
    $RgSegment = if ([string]::IsNullOrEmpty($ResourceGroup)) { '~norg' } else { $ResourceGroup }
    $Type = ([string]$Collector).ToLowerInvariant() -replace '[^a-z0-9.]', ''
    if ($Type -notmatch '^[a-z]') { $Type = 'unknown' }
    $NameBase = if ([string]::IsNullOrEmpty($Name)) { '~noname' } else { $Name -replace '/', '_' }
    $SubSegment = $SubSegment -replace '/', '_'
    $RgSegment = $RgSegment -replace '/', '_'
    $Key = ('{0}|{1}|{2}|{3}' -f $Type, $SubSegment, $RgSegment, $NameBase).ToLowerInvariant()
    # SHA256.Create() and ComputeHash, because SHA256.HashData and
    # Convert.ToHexString need .NET 5, which PowerShell 7.0 does not have.
    $Sha = [System.Security.Cryptography.SHA256]::Create()
    try { $HashBytes = $Sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Key)) }
    finally { $Sha.Dispose() }
    $Hash = -join @($HashBytes[0..3] | ForEach-Object { $_.ToString('x2') })
    if ($null -eq $script:RdaNoIdRowsSeen) { $script:RdaNoIdRowsSeen = @{} }
    $script:RdaNoIdRowsSeen[$Key] = 1 + [int]$script:RdaNoIdRowsSeen[$Key]
    $Suffix = if ($script:RdaNoIdRowsSeen[$Key] -gt 1) { '{0}-{1}' -f $Hash, $script:RdaNoIdRowsSeen[$Key] } else { $Hash }
    $StandIn = '/subscriptions/{0}/resourcegroups/{1}/providers/rda.noid/{2}/{3}~{4}' -f $SubSegment, $RgSegment, $Type, $NameBase, $Suffix

    # A seeded run already holds this stand-in's masked id: keep it.
    $Masked = $null
    if (-not ($ResourceIdDictionary.TryGetValue($StandIn, [ref]$Masked) -and (Test-ObfuscatedIdShape -RealId $StandIn -MaskedId $Masked)))
    {
        $Masked = Get-ObfuscatedResourceId -ResourceId $StandIn
    }
    $ResourceIdDictionary[$StandIn] = $Masked
    $Parts = $Masked.Split('/')
    # The id's own tokens, recorded as Get-ObfuscatedResourceId records them,
    # also when a seeded id was kept, so the dictionary file reverses them.
    $ResourceNameDictionary[$StandIn] = $Parts[-1]
    $ResourceSubscriptionDictionary[$StandIn] = $Parts[2]
    $ResourceResourceGroupDictionary[$StandIn] = $Parts[4]
    return [pscustomobject]@{
        Id            = $Masked
        Name          = $Parts[-1]
        Subscription  = $Parts[2]
        ResourceGroup = $Parts[4]
    }
}

# The token loop of a -Obfuscate run: gives every resource row its name,
# subscription and resource group tokens, then its masked id. Ids are built once
# every resource has its name token, so a child's id can use its parent's token
# (Get-ObfuscatedResourceId). Each row needs ID, name, subscriptionId and
# resourceGroup, as Resource Graph rows have them. Run by RunInventorySetup on the
# pull's rows, and by Protect-RdaReport.ps1 on the rows of a finished plain report,
# so both write the same tokens the same way.
function Add-RdaObfuscationToken
{
    param($Rows, [hashtable]$SubscriptionIndex)

    $SubIndex = if ($null -ne $SubscriptionIndex) { $SubscriptionIndex } else { Get-ObfuscationSubscriptionIndex }
    $SubLookup = $Global:ObfuscationSubscriptionTokens
    $RgLookup = $Global:ObfuscationResourceGroupTokens
    $IdsToMask = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($resourceItem in $Rows)
    {
        if ($IdsToMask.Contains($resourceItem.ID)) { continue }

        # The token New-ObfuscatedNameToken writes, built inline because this loop
        # runs once per resource.
        $TokenId = [string]$resourceItem.id
        $TokenName = [string]$resourceItem.name
        $Hint = if ($TokenId -match 'databricks') { 'databricks_' } elseif ($TokenId -match '/resourcegroups/mc_' -or $TokenId -match '/providers/microsoft\.compute/(?:virtualmachinescalesets|virtualmachines|disks)/aks-[a-z][a-z0-9]{0,11}-[0-9]{8}-vmss(?:[0-9a-z]{6})?(?:[/_]|\z)') { 'aks_' } elseif ($TokenId -match 'virtualmachinescalesets') { 'vmss_' } else { '' }
        $Prefix = if ($TokenName -match '(?<![^\W_])(dev|test|qa|tst|development|non-prod|uat|nonprod|np|stg|stag[iI]ng|sandbox|sbx|demo|perf)(?![^\W_])' -or $TokenName -match '(^|[-_])([dts])[-_]') { 'nonprod_' } else { 'prod_' }
        $ObfuscatedName = $Prefix + $Hint + [guid]::NewGuid().ToString()

        # The subscription is read from the id's own /subscriptions/<id>/
        # segment first, as Get-ObfuscatedResourceId reads it, so the row's
        # field matches its id; then from subscriptionId.
        $SubIdOfRow = if ([string]$resourceItem.id -match '(?i)^/subscriptions/([^/]+)') { $Matches[1] } elseif (-not [string]::IsNullOrEmpty([string]$resourceItem.subscriptionId)) { [string]$resourceItem.subscriptionId } else { $null }
        $SubEntries = if ($null -eq $SubIdOfRow) { if ($null -eq $resourceItem.subscriptionId) { $SubIndex.NoId } else { $null } } else { $SubIndex.ById[$SubIdOfRow] }
        # The first entry's name, as Get-ObfuscatedResourceId reads it: a
        # subscription listed twice would give an array here otherwise.
        # (A plain loop: this runs once per resource.)
        $RealSub = ''
        foreach ($SubEntry in @($SubEntries)) { if ($null -ne $SubEntry) { $RealSub = [string]$SubEntry.Name; break } }
        if ([string]::IsNullOrEmpty($RealSub)) { $RealSub = if ($null -ne $SubIdOfRow) { $SubIdOfRow } else { [string]$resourceItem.subscriptionId } }
        # The token is keyed by subscription id, as Get-ObfuscatedResourceId
        # keys it; the prefix comes from the display name.
        $SubKey = if ($null -ne $SubIdOfRow) { $SubIdOfRow } elseif (-not [string]::IsNullOrEmpty($RealSub)) { $RealSub } else { '~nosub' }
        if (-not $SubLookup.ContainsKey($SubKey))
        {
            $SubPrefix = if ($RealSub -match '(?<![^\W_])(dev|test|qa|tst|development|non-prod|uat|nonprod|np|stg|stag[iI]ng|sandbox|sbx|demo|perf)(?![^\W_])' -or $RealSub -match '(^|[-_])([dts])[-_]') { "nonprod_" } else { "prod_" }
            $SubLookup[$SubKey] = $SubPrefix + [guid]::NewGuid().ToString()
        }
        $ObfuscatedSubscription = $SubLookup[$SubKey]

        $RealRG = $resourceItem.resourceGroup
        if ([string]::IsNullOrEmpty($RealRG)) { $RealRG = '__none__' }
        if (-not $RgLookup.ContainsKey($RealRG))
        {
            $RgPrefix = if ($RealRG -match '(?<![^\W_])(dev|test|qa|tst|development|non-prod|uat|nonprod|np|stg|stag[iI]ng|sandbox|sbx|demo|perf)(?![^\W_])' -or $RealRG -match '(^|[-_])([dts])[-_]') { "nonprod_" } else { "prod_" }
            $RgLookup[$RealRG] = $RgPrefix + [guid]::NewGuid().ToString()
        }
        $ObfuscatedResourceGroup = $RgLookup[$RealRG]

        # A seeded id is kept when it has the right shape, or when the real id
        # does not read as a resource id and the seed check kept its flat token.
        $SeedKept = $false
        if ($ResourceIdDictionary.ContainsKey($resourceItem.ID))
        {
            $SeedKept = (Test-ObfuscatedIdShape -RealId $resourceItem.ID -MaskedId $ResourceIdDictionary[$resourceItem.ID]) -or -not (Test-RdaIdPathMaskable -ResourceId $resourceItem.ID)
        }
        if ($SeedKept)
        {
            # A seeded id (-ObfuscationDictionary): the seed gives its
            # masked id but no subscription or resource group entry, so
            # reading those dictionaries gave empty values and every row
            # then got random tokens. The name, subscription and resource
            # group tokens are the seeded path's own segments, so the
            # row's fields always equal its id.
            $ObfuscatedID = $ResourceIdDictionary[$resourceItem.ID]
            $SeedParts = ([string]$ObfuscatedID).Split('/')
            if ($SeedParts.Count -ge 3 -and $SeedParts[1] -ieq 'subscriptions' -and -not [string]::IsNullOrEmpty($SeedParts[2])) { $ObfuscatedSubscription = $SeedParts[2] }
            if ($SeedParts.Count -ge 5 -and $SeedParts[3] -ieq 'resourcegroups' -and -not [string]::IsNullOrEmpty($SeedParts[4])) { $ObfuscatedResourceGroup = $SeedParts[4] }
            if ($SeedParts.Count -ge 2 -and -not [string]::IsNullOrEmpty($SeedParts[-1])) { $ObfuscatedName = $SeedParts[-1] }
            elseif ($ResourceNameDictionary.ContainsKey($resourceItem.ID) -and -not [string]::IsNullOrEmpty($ResourceNameDictionary[$resourceItem.ID])) { $ObfuscatedName = $ResourceNameDictionary[$resourceItem.ID] }
        }
        else
        {
            # Not seeded, or seeded with an id of another shape (see
            # Test-ObfuscatedIdShape): masked below like a new id, which
            # still reuses the seed's subscription, group and parent tokens.
            # A name token the seed already gave this resource (its name map
            # entry, or its slot as the parent of a kept seeded id) is kept,
            # so the resource's own id and every id under it share one token.
            $ObfuscatedID = $null
            if ($ResourceNameDictionary.ContainsKey($resourceItem.ID) -and -not [string]::IsNullOrEmpty($ResourceNameDictionary[$resourceItem.ID])) { $ObfuscatedName = $ResourceNameDictionary[$resourceItem.ID] }
            [void]$IdsToMask.Add($resourceItem.ID)
        }

        if ($null -ne $ObfuscatedID) { $ResourceIdDictionary[$resourceItem.ID] = $ObfuscatedID }
        $ResourceNameDictionary[$resourceItem.ID] = $ObfuscatedName
        $ResourceSubscriptionDictionary[$resourceItem.ID] = $ObfuscatedSubscription
        $ResourceResourceGroupDictionary[$resourceItem.ID] = $ObfuscatedResourceGroup

    }

    foreach ($MaskId in $IdsToMask)
    {
        $ResourceIdDictionary[$MaskId] = Get-ObfuscatedResourceId -ResourceId $MaskId -SubscriptionIndex $SubIndex
    }
}

# The masking of a -Obfuscate run's collector rows: each row's ID, Name,
# Subscription and ResourceGroup become the tokens of its real id (an id the
# token loop did not mask gets its masked ARM path; a row with no id gets the
# masked stand-in path of New-ObfuscatedRowIdWithoutId, typed by $Collector, the
# collector's name and its inventory section), and each tag value its tag token. A tag
# name stays, but for one that holds a resource id: that becomes a free-text token.
# Only the fields a row has are set: setting a key a hashtable lacks adds it, and a
# masked row has the fields of its plain row (some collectors write no Name).
# Rows are hashtables, as the collectors write them; they are changed in place. Run by
# ExecuteInventoryProcessing on each collector's rows, and by Protect-RdaReport.ps1
# on the rows of a finished plain report, so both mask a row the same way.
function Protect-RdaCollectorRow
{
    param($Rows, [string]$Collector)

    foreach ($resourceItem in $Rows)
    {
        $OrigID = $resourceItem.ID

        # A Databricks or Synapse workspace names its managed group as a
        # value (in the workspace's subscription): it takes the group's
        # token from the ids (recorded for Reveal), so it equals the group
        # of the resources in it (a Databricks workspace's worker VMs and
        # disks) in the inventory and in the consumption file. A row whose
        # id is no such workspace id gets 'obfuscated', never the real name.
        if ($resourceItem.ContainsKey('ManagedResourceGroup') -and -not [string]::IsNullOrEmpty([string]$resourceItem.ManagedResourceGroup))
        {
            if ([string]$OrigID -match '(?i)^/subscriptions/([^/]+)/resourcegroups/[^/]+/providers/microsoft\.(databricks|synapse)/workspaces/[^/]+$') { $resourceItem.ManagedResourceGroup = (Get-ObfuscatedResourceId -ResourceId ('/subscriptions/{0}/resourceGroups/{1}' -f $Matches[1], $resourceItem.ManagedResourceGroup)).Split('/')[4] }
            else { $resourceItem.ManagedResourceGroup = 'obfuscated' }
        }

        if ([string]::IsNullOrEmpty($OrigID))
        {
            # No id to mask: a masked ARM path from the row's own
            # subscription, resource group and name (never empty).
            $NoId = New-ObfuscatedRowIdWithoutId -Subscription ([string]$resourceItem.Subscription) -ResourceGroup ([string]$resourceItem.ResourceGroup) -Name ([string]$resourceItem.Name) -Collector $Collector
            if ($resourceItem.ContainsKey('ID')) { $resourceItem.ID = $NoId.Id }
            if ($resourceItem.ContainsKey('Name')) { $resourceItem.Name = $NoId.Name }
            if ($resourceItem.ContainsKey('Subscription')) { $resourceItem.Subscription = $NoId.Subscription }
            if ($resourceItem.ContainsKey('ResourceGroup')) { $resourceItem.ResourceGroup = $NoId.ResourceGroup }
            if ($resourceItem.ContainsKey('tags')) { $resourceItem.tags = $null }
            if ($resourceItem.ContainsKey('Tags')) { $resourceItem.Tags = $null }
            continue
        }

        # An id the token loop did not mask (a collector row that is
        # not a discovered resource) gets the masked ARM path
        # Get-ObfuscatedResourceId gives it, which also records its
        # name, subscription and resource group tokens, so the row's
        # fields match its own id path.
        if (-not $ResourceIdDictionary.ContainsKey($OrigID) -or [string]::IsNullOrEmpty($ResourceIdDictionary[$OrigID]))
        {
            $ResourceIdDictionary[$OrigID] = Get-ObfuscatedResourceId -ResourceId $OrigID
        }
        $resourceItem.ID = $ResourceIdDictionary[$OrigID]

        $Prefix = Get-ObfuscationPrefix $OrigID

        if (-not $ResourceNameDictionary.ContainsKey($OrigID) -or [string]::IsNullOrEmpty($ResourceNameDictionary[$OrigID]))
        {
            $ResourceNameDictionary[$OrigID] = $Prefix + [guid]::NewGuid().ToString()
        }
        if ($resourceItem.ContainsKey('Name')) { $resourceItem.Name = $ResourceNameDictionary[$OrigID] }

        if (-not $ResourceSubscriptionDictionary.ContainsKey($OrigID) -or [string]::IsNullOrEmpty($ResourceSubscriptionDictionary[$OrigID]))
        {
            $ResourceSubscriptionDictionary[$OrigID] = $Prefix + [guid]::NewGuid().ToString()
        }
        if ($resourceItem.ContainsKey('Subscription')) { $resourceItem.Subscription = $ResourceSubscriptionDictionary[$OrigID] }

        if (-not $ResourceResourceGroupDictionary.ContainsKey($OrigID) -or [string]::IsNullOrEmpty($ResourceResourceGroupDictionary[$OrigID]))
        {
            $ResourceResourceGroupDictionary[$OrigID] = $Prefix + [guid]::NewGuid().ToString()
        }
        if ($resourceItem.ContainsKey('ResourceGroup')) { $resourceItem.ResourceGroup = $ResourceResourceGroupDictionary[$OrigID] }

        if ($resourceItem.ContainsKey('Tags') -and $null -ne $resourceItem.Tags)
        {
            foreach ($Tag in $resourceItem.Tags)
            {
                # Azure's portal links two resources by such a name: hidden-link:/subscriptions/...
                if ($null -ne $Tag -and [string]$Tag.Name -match '/subscriptions/[^/]') { $Tag.Name = Protect-FreeTextValue ([string]$Tag.Name) }
                if ($null -ne $Tag -and -not [string]::IsNullOrEmpty([string]$Tag.Value))
                {
                    $RealTagValue = [string]$Tag.Value
                    if (-not $Global:TagValueDictionary.ContainsKey($RealTagValue))
                    {
                        $TagPrefix = if ($RealTagValue -match '(?<![^\W_])(dev|test|qa|tst|development|non-prod|uat|nonprod|np|stg|stag[iI]ng|sandbox|sbx|demo|perf)(?![^\W_])' -or $RealTagValue -match '(^|[-_])([dts])[-_]') { 'nonprod_' } else { 'prod_' }
                        $Global:TagValueDictionary[$RealTagValue] = $TagPrefix + [guid]::NewGuid().ToString()
                    }
                    $Tag.Value = $Global:TagValueDictionary[$RealTagValue]
                }
            }
        }
    }
}

# The masking of one consumption row of a -Obfuscate run: the row's ResourceId and
# the ResourceUri in its InstanceData object become the masked id (the inventory's
# when it has the id, else built from the run's tokens and added to the
# dictionary), and a reservation id or order id gets its free-text token. Only
# those cells change; the additionalInfo fields are left as they are. Run by the
# consumption loop on each row, and by Protect-RdaReport.ps1 on the rows of a
# finished plain report, so both mask a row the same way.
function Protect-RdaUsageRow
{
    param($Row, $InstanceObject)

    $RawUri = $InstanceObject.'Microsoft.Resources'.resourceUri

    if (![string]::IsNullOrEmpty($RawUri) -and $ResourceIdDictionary.ContainsKey($RawUri))
    {
        $ObfuscatedUri = $ResourceIdDictionary[$RawUri]
    }
    else
    {
        # A resource that is not in the inventory: its segments reuse the
        # inventory's tokens where they exist (subscription, resource
        # group, parent resource), and new ones go into the dictionary.
        $ObfuscatedUri = Get-ObfuscatedResourceId -ResourceId $RawUri

        if (![string]::IsNullOrEmpty($RawUri))
        {
            $ResourceIdDictionary[$RawUri] = $ObfuscatedUri
        }
    }

    $Row.ResourceId = $ObfuscatedUri
    $InstanceObject.'Microsoft.Resources'.resourceUri = $ObfuscatedUri

    # A reservation and its order get the run's free-text token of the value, so one
    # reservation keeps one token on every row and Reveal (FreeText) gives it back.
    # With no free-text dictionary (Protect-FreeTextValue would give the value back)
    # the cell is 'obfuscated', never the real value.
    foreach ($Column in 'ReservationId', 'ReservationOrderId')
    {
        if ([string]::IsNullOrEmpty([string]$Row.$Column)) { continue }
        $Row.$Column = if ($null -eq $Global:FreeTextDictionary) { 'obfuscated' } else { Protect-FreeTextValue ([string]$Row.$Column) }
    }
}

# The obfuscation dictionary of a -Obfuscate run (token -> real value, per map),
# from the run's dictionaries and $Global:Subscriptions. Its JSON is the
# ObfuscationDictionary_*.json file Reveal.ps1 reads. Used by the end of a run and
# by Protect-RdaReport.ps1, so both write the same maps.
function Get-RdaObfuscationDictionary
{
    $Dictionary = @{
        GeneratedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
        ResourceIdMap = @{}
        ResourceNameMap = @{}
        SubscriptionMap = @{}
        ResourceGroupMap = @{}
        SubscriptionNameMap = @{}
        TagMap = @{}
        FreeTextMap = @{}
    }

    foreach ($key in $ResourceIdDictionary.Keys)
    {
        $Dictionary.ResourceIdMap[$ResourceIdDictionary[$key]] = $key
    }
    foreach ($key in $ResourceNameDictionary.Keys)
    {
        $Dictionary.ResourceNameMap[$ResourceNameDictionary[$key]] = $key
    }
    foreach ($key in $ResourceSubscriptionDictionary.Keys)
    {
        $Dictionary.SubscriptionMap[$ResourceSubscriptionDictionary[$key]] = $key
    }
    foreach ($key in $ResourceResourceGroupDictionary.Keys)
    {
        $Dictionary.ResourceGroupMap[$ResourceResourceGroupDictionary[$key]] = $key
    }

    foreach ($key in $ResourceSubscriptionDictionary.Keys)
    {
        $SubToken = $ResourceSubscriptionDictionary[$key]
        if ($Dictionary.SubscriptionNameMap.ContainsKey($SubToken)) { continue }
        $SubGuid = if ($key -match '(?i)/subscriptions/([^/]+)') { $Matches[1] } else { $null }
        if (-not [string]::IsNullOrEmpty($SubGuid))
        {
            $SubName = ($Global:Subscriptions | Where-Object { $_.id -eq $SubGuid } | Select-Object -First 1).name
            if (-not [string]::IsNullOrEmpty($SubName))
            {
                $Dictionary.SubscriptionNameMap[$SubToken] = $SubName
            }
        }
    }

    if ($null -ne $Global:TagValueDictionary)
    {
        foreach ($realValue in $Global:TagValueDictionary.Keys)
        {
            $Dictionary.TagMap[$Global:TagValueDictionary[$realValue]] = $realValue
        }
    }

    if ($null -ne $Global:FreeTextDictionary)
    {
        foreach ($realValue in $Global:FreeTextDictionary.Keys)
        {
            $Dictionary.FreeTextMap[$Global:FreeTextDictionary[$realValue]] = $realValue
        }
    }

    return $Dictionary
}

# The build of this copy of the tool, for the version line: the first 12 characters of the
# commit its folder is checked out at, read from the files of the git clone it runs from (a
# clone, or a worktree whose .git is a file naming its own folder). No git program is run. A
# copy that is not a git clone (a zip download, say) has no commit, and the text says so; it
# says so too when the git files are there but cannot be read.
function Get-RdaLocalBuild
{
    param([string]$Root)
    $NotAClone = 'not known: this folder is not a git clone'
    try
    {
        $GitPath = Join-Path $Root '.git'
        if (Test-Path -LiteralPath $GitPath -PathType Leaf)
        {
            $Pointer = [System.IO.File]::ReadAllText($GitPath).Trim()
            if ($Pointer -notmatch '^gitdir:\s*(.+)$') { return $NotAClone }
            $GitDir = $Matches[1].Trim()
            if (-not [System.IO.Path]::IsPathRooted($GitDir)) { $GitDir = Join-Path $Root $GitDir }
        }
        elseif (Test-Path -LiteralPath $GitPath -PathType Container) { $GitDir = $GitPath }
        else { return $NotAClone }

        # A worktree keeps its own HEAD and shares the branches of the clone it belongs to.
        $CommonDir = $GitDir
        $CommonFile = Join-Path $GitDir 'commondir'
        if (Test-Path -LiteralPath $CommonFile -PathType Leaf)
        {
            $CommonDir = [System.IO.File]::ReadAllText($CommonFile).Trim()
            if (-not [System.IO.Path]::IsPathRooted($CommonDir)) { $CommonDir = Join-Path $GitDir $CommonDir }
        }

        $Head = [System.IO.File]::ReadAllText((Join-Path $GitDir 'HEAD')).Trim()
        $Id = $null
        if ($Head -cmatch '^ref:\s*(refs/\S+)$')
        {
            $Ref = $Matches[1]
            foreach ($Dir in @($GitDir, $CommonDir))
            {
                $RefFile = Join-Path $Dir $Ref
                if (Test-Path -LiteralPath $RefFile -PathType Leaf) { $Id = [System.IO.File]::ReadAllText($RefFile).Trim(); break }
            }
            $Packed = Join-Path $CommonDir 'packed-refs'
            if ($null -eq $Id -and (Test-Path -LiteralPath $Packed -PathType Leaf))
            {
                foreach ($Line in [System.IO.File]::ReadAllLines($Packed))
                {
                    if ($Line -cmatch '^([0-9a-f]+) (\S+)$' -and $Matches[2] -ceq $Ref) { $Id = $Matches[1]; break }
                }
            }
        }
        else { $Id = $Head }

        if ($Id -cmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$') { return $Id.Substring(0, 12) }
        return 'not known: the git clone of this folder names no commit'
    }
    catch { return 'not known: the git files of this folder could not be read' }
}

Function RunInventorySetup()
{
    function CheckVersion()
    {
        if ($Global:RdaSessionInitialized)
        {
            return
        }

        Write-Log -Message ('Checking Version') -Severity 'Info'
        $Build = Get-RdaLocalBuild -Root $PSScriptRoot
        Write-Log -Message ('Version: {0} (build {1})' -f $Global:Version, $Build) -Severity 'Info'

        try
        {
            $VersionJson = (New-Object System.Net.WebClient).DownloadString($RawRepo + '/Version.json') | ConvertFrom-Json
        }
        catch
        {
            Write-Log -Message ("Could not reach {0}/Version.json to check for an update: {1}" -f $RawRepo, $_.Exception.Message) -Severity 'Warning'
            Write-Log -Message ('Continuing with local version {0}. If you are on a managed network, this is expected.' -f $Global:Version) -Severity 'Info'
            return
        }

        $VersionNumber = ('{0}.{1}.{2}' -f $VersionJson.MajorVersion, $VersionJson.MinorVersion, $VersionJson.BuildVersion)

        if ($VersionNumber -ne $Global:Version)
        {
            $LocalParsed = $null
            $UpstreamParsed = $null
            $HaveSemver = [version]::TryParse($Global:Version, [ref]$LocalParsed) -and `
                [version]::TryParse($VersionNumber, [ref]$UpstreamParsed)

            if ($HaveSemver -and $LocalParsed -lt $UpstreamParsed)
            {
                Write-Log -Message ('A newer version ({0}) is available; you are running {1}. Consider updating: https://github.com/pmorgenrood/resource-discovery-for-azure' -f $VersionNumber, $Global:Version) -Severity 'Warning'
            }
            elseif ($HaveSemver -and $LocalParsed -gt $UpstreamParsed)
            {
                Write-Log -Message ('Running a local/pre-release version ({0}); latest published is {1}.' -f $Global:Version, $VersionNumber) -Severity 'Info'
            }
            else
            {
                Write-Log -Message ('Local version ({0}) differs from the latest published version ({1}).' -f $Global:Version, $VersionNumber) -Severity 'Warning'
            }
        }
    }

    function CheckCliRequirements()
    {
        $RequiredAzSubModules = @('Az.Accounts', 'Az.Compute', 'Az.Monitor', 'Az.Billing')

        # An earlier run in this session loaded the modules. Skip the checks
        # only when all four are still loaded (one can have been removed
        # since, with Remove-Module) and the lowest loaded Az.Accounts is
        # still the supported version: an older build of the tool may have
        # loaded an older one. Get-Module without -ListAvailable reads the
        # session only, so this stays cheap. Otherwise the full check below
        # runs: it loads what is missing, or stops the run.
        if ($Global:AzPowerShellLoaded)
        {
            $NotLoaded = @($RequiredAzSubModules | Where-Object { $null -eq (Get-Module -Name $_ -ErrorAction SilentlyContinue | Select-Object -First 1) })
            $LoadedAzAccounts = @(Get-Module -Name Az.Accounts -ErrorAction SilentlyContinue |
                    Where-Object { $_ -and $_.Version } |
                    ForEach-Object { [version]$_.Version } |
                    Sort-Object) | Select-Object -First 1
            if ($NotLoaded.Count -eq 0 -and $LoadedAzAccounts -and $LoadedAzAccounts -ge (Get-RdaAzAccountsMinimumVersion))
            {
                return
            }
        }

        Write-Log -Message ('Checking Azure PowerShell Module...') -Severity 'Info'

        $MissingAzSubModules = @($RequiredAzSubModules | Where-Object { $null -eq (Get-Module -Name $_ -ListAvailable -ErrorAction SilentlyContinue | Select-Object -First 1) })

        if ($MissingAzSubModules.Count -gt 0)
        {
            Write-Log -Message ('Required Azure PowerShell module(s) not found: {0}' -f ($MissingAzSubModules -join ', ')) -Severity 'Error'
            Write-Log -Message ('This tool needs only these Az submodules. Install them manually before re-running. From an elevated PowerShell 7 prompt:') -Severity 'Error'
            Write-Log -Message ('  Install-Module -Name {0} -Repository PSGallery -Force -AllowClobber -SkipPublisherCheck' -f ($RequiredAzSubModules -join ',')) -Severity 'Error'
            Write-Log -Message ('Or install the full rollup (larger, slower first import): Install-Module -Name Az -Repository PSGallery -Force -AllowClobber -SkipPublisherCheck') -Severity 'Error'
            Write-Log -Message ('Or in Cloud Shell, the Az module is already preinstalled - if it is missing your shell environment is broken.') -Severity 'Error'
            # exit, not throw: the lines above name what is missing and how to
            # get it. A throw would add the line of an unexpected error and end
            # a direct run with exit 2.
            exit 1
        }

        # Az.Accounts must be the supported version or newer, on disk and in
        # this session (Functions/AzModules.Functions.ps1 holds the number).
        # The printed command is the way out: once it has run, the next run
        # passes this check.
        # -SubModule: Az modules an earlier run in this session loaded can
        # hold an older Az.Accounts there, and the copy of a submodule that
        # would load can pin one in its manifest; the check names the one to
        # update, before anything is loaded.
        $AzAccountsCheck = Test-RdaAzAccountsVersion -SubModule $RequiredAzSubModules
        if ($AzAccountsCheck.Status -ne 'Ok')
        {
            foreach ($Line in $AzAccountsCheck.Messages)
            {
                Write-Log -Message $Line -Severity 'Error'
            }
            # exit, not throw, for the same reason as above.
            exit 1
        }
        Write-Log -Message ('Azure PowerShell modules present (Az.Accounts {0}, {1} or newer needed); required: {2}' -f $AzAccountsCheck.Installed, $AzAccountsCheck.Required, ($RequiredAzSubModules -join ', ')) -Severity 'Success'

        try
        {
            # Az.Accounts first, with -MinimumVersion: the check above saw the
            # highest copy on disk, but a plain import takes the first copy in
            # PSModulePath order, which can be an older one.
            Write-Log -Message 'Loading Az.Accounts...' -Severity 'Info'
            Import-Module Az.Accounts -MinimumVersion (Get-RdaAzAccountsMinimumVersion) -ErrorAction Stop -DisableNameChecking | Out-Null
            foreach ($AzSubModule in @($RequiredAzSubModules | Where-Object { $_ -ne 'Az.Accounts' }))
            {
                Write-Log -Message ('Loading {0}...' -f $AzSubModule) -Severity 'Info'
                Import-Module $AzSubModule -ErrorAction Stop -DisableNameChecking | Out-Null
            }
            $Global:AzPowerShellLoaded = $true
        }
        catch
        {
            Write-Log -Message ('Azure PowerShell module is present on disk but failed to load: {0}' -f $_.Exception.Message) -Severity 'Error'
            Write-Log -Message ('This usually indicates a broken install - the module manifest is present but its bundled assemblies (MSAL, Azure.Core, etc.) are missing or unloadable.') -Severity 'Error'
            Write-Log -Message ('Reinstall with: Install-Module -Name Az -Repository PSGallery -Force -AllowClobber -SkipPublisherCheck') -Severity 'Error'
            Write-Log -Message ('If the broken install was created by a previous run of this script, also run: Get-Module Az* -ListAvailable | Uninstall-Module -Force') -Severity 'Error'
            $Global:AzPowerShellLoaded = $false
            # exit, not throw, for the same reason as above.
            exit 1
        }

        # Check the copy that actually loaded. The import above takes 5.5.4 or
        # newer, but Az.Compute, Az.Monitor and Az.Billing load after it: one
        # whose manifest asks for an exact older Az.Accounts (RequiredVersion)
        # makes PowerShell load that older copy next to the new one, and the
        # check reads the lowest loaded copy. A new session alone loads the
        # same pair again, so -SubModule makes the advice name the submodule
        # and the command that updates it. The printed advice is the way out;
        # nothing retries.
        $AzAccountsCheck = Test-RdaAzAccountsVersion -SubModule $RequiredAzSubModules
        if ($AzAccountsCheck.Status -ne 'Ok')
        {
            foreach ($Line in $AzAccountsCheck.Messages)
            {
                Write-Log -Message $Line -Severity 'Error'
            }
            $Global:AzPowerShellLoaded = $false
            # exit, not throw, for the same reason as above.
            exit 1
        }

    }

    function CheckPowerShell()
    {
        if (-not $Global:RdaSessionInitialized)
        {
            Write-Log -Message ('Checking PowerShell...') -Severity 'Info'

            $Global:PlatformOS = 'PowerShell Desktop'
            $CloudShell = try { Get-CloudDrive }catch {}

            if ($CloudShell)
            {
                Write-Log -Message ('Identified Environment as Azure CloudShell') -Severity 'Success'
                $Global:PlatformOS = 'Azure CloudShell'
            }
            elseif ($PSVersionTable.Platform -eq 'Unix')
            {
                Write-Log -Message ('Identified Environment as PowerShell Unix') -Severity 'Success'
                $Global:PlatformOS = 'PowerShell Unix'
            }
            else
            {
                Write-Log -Message ('Identified Environment as PowerShell Desktop') -Severity 'Success'
                $Global:PlatformOS = 'PowerShell Desktop'
            }

            # PowerShell 7.2 or later is checked at the top of the script.
            Write-Log -Message ("PowerShell Version {0}" -f $PSVersionTable.PSVersion.Major) -Severity 'Info'
        }

        $ProcDiscriminator = ('{0:x4}' -f ($PID -band 0xffff))
        # The stamp in the name of every report file and zip of this run, in the
        # invariant culture: the Gregorian date on every host (th-TH would write
        # the Buddhist year, ar-SA a Hijri date).
        $Global:CurrentDateTime = ((Get-Date).ToString('yyyyMMddHHmmssfff', [cultureinfo]::InvariantCulture) + $ProcDiscriminator)
        $Global:FolderName = $Global:ReportName + $CurrentDateTime

        if ($Global:PlatformOS -eq 'Azure CloudShell' -or $Global:PlatformOS -eq 'PowerShell Unix')
        {
            $DefaultOutputDir = "$HOME/InventoryReports/" + $Global:FolderName + "/"
        }
        else
        {
            $DefaultOutputDir = "C:\InventoryReports\" + $Global:FolderName + "\"
        }

        if ($OutputDirectory)
        {
            try
            {
                $OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory -ErrorAction Stop).Path + [IO.Path]::DirectorySeparatorChar
            }
            catch
            {
                Write-Log -Message ("The output directory {0} could not be found or made. Pass -OutputDirectory as the full path of a folder you can write to." -f $OutputDirectory) -Severity 'Error'
                exit 1
            }
        }

        $Global:DefaultPath = if ($OutputDirectory) { $OutputDirectory } else { $DefaultOutputDir }

        # Refused before sign-in, so nobody is asked to sign in or pick a
        # tenant for a run that cannot go on.
        if (![string]::IsNullOrEmpty($ResourceGroup) -and [string]::IsNullOrEmpty($SubscriptionID))
        {
            Write-Log -Message ("-ResourceGroup was given without -SubscriptionID.") -Severity 'Error'
            Write-Log -Message ("Pass -SubscriptionID when you use -ResourceGroup.") -Severity 'Error'
            exit 1
        }

        # Every environment signs in through LoginSession. In Cloud Shell the
        # sign-in Cloud Shell made is a cached sign-in like any other (rule 2),
        # so -Appid, -UseManagedIdentity, -DeviceLogin and -TenantID are
        # honoured and its token and tenant are checked there too.
        if ($platformOS -in 'Azure CloudShell', 'PowerShell Unix', 'PowerShell Desktop')
        {
            LoginSession
        }
    }

    function LoginSession()
    {
        if (-not $Global:RdaSessionInitialized)
        {
            # The cloud of the Az PowerShell sign-in (Connect-AzAccount signs
            # in to AzureCloud unless it is told another environment).
            $CloudEnvName = try { (Get-AzContext -ErrorAction Stop).Environment.Name } catch { $null }
            Write-Host "Azure Cloud Environment: " -NoNewline
            if ($CloudEnvName) { Write-Host $CloudEnvName -ForegroundColor Green }
            else { Write-Host 'AzureCloud (not signed in yet)' -ForegroundColor Green }
        }

        # Direct run (not -RunAllSubs), Azure Cloud Shell included. The tool
        # signs in with Az PowerShell only, by three rules:
        #  1. -Appid/-Secret/-TenantID: always the service principal, even
        #     when a user is already signed in. If that sign-in fails, or the
        #     context is then not that service principal, the run stops with
        #     exit 1; it never goes on as whoever was signed in before. The
        #     same holds for -UseManagedIdentity and the machine's identity.
        #  2. Otherwise a cached sign-in that can acquire a token for the
        #     target tenant silently is reused, with no prompt: as it is when
        #     it is on that tenant, switched to it for this process when it is
        #     on another one. Cloud Shell's own sign-in is such a sign-in.
        #  3. Otherwise sign in once (device code with -DeviceLogin; a
        #     session with no console stops with exit 1 instead of opening a
        #     browser), then check the token; if the sign-in fails or the
        #     token still fails the run stops with exit 1 instead of prompting
        #     again or collecting an empty inventory. The next run starts from
        #     the same checks, so it cannot loop either.
        # Whatever the rule, the run goes on only when the context is on the
        # target tenant (Invoke-AzRestMethod and Get-AzSubscription use the
        # context's tenant) and the tenant lists a subscription to collect:
        # an Enabled one without -SubscriptionID, else the one it names.
        # With nothing usable and no -TenantID, the sign-in is made without a
        # tenant and the tenant is chosen afterwards. A usable sign-in is never
        # disconnected; a tenant switch applies to this process only, and so
        # do service principal and managed identity sign-ins.
        if (!$RunAllSubs.IsPresent)
        {
            # Ends with exit 1 through Exit-RdaProcess: a token check or subscription
            # list given up on its time limit can still wait, and would keep a plain
            # exit waiting.
            function Stop-SignIn([string]$Message, [string]$Advice)
            {
                Write-Log -Message $Message -Severity 'Error'
                Write-Log -Message $Advice -Severity 'Error'
                # An id that Azure refused can be a token of a masked run of another machine.
                Write-RdaTypedTokenLine -Parameter '-TenantID' -Typed $TypedTenant -Obfuscate $Obfuscate.IsPresent -InventoryRoot $NamesFolder
                Write-RdaTypedTokenLine -Parameter '-SubscriptionID' -Typed $TypedSubscription -Obfuscate $Obfuscate.IsPresent -InventoryRoot $NamesFolder
                Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
            }

            function Stop-UnusableSignIn([string]$Tenant, [string]$Advice)
            {
                Stop-SignIn -Message ("Az PowerShell: sign-in to tenant {0} did not give a usable token; stopping instead of prompting again." -f $Tenant) -Advice $Advice
            }

            function Get-UserSignInAdvice([string]$Tenant)
            {
                $Command = if ($Tenant) { "Connect-AzAccount -Tenant $Tenant" } else { 'Connect-AzAccount' }
                return ("Run '{0}' yourself, complete any MFA or Conditional Access prompt, then re-run (or pass -DeviceLogin, or -UseManagedIdentity on an Azure VM)." -f $Command)
            }

            # The one sign-in of a run. A failed sign-in stops the run: it is
            # not tried again, and the run does not go on with whatever was
            # signed in before it.
            # Once the network wait has given up (a token check before it waited for
            # the network), no sign-in is started: Connect-AzAccount has no time limit
            # and would wait on the same lost network. The run stops as at an up-front
            # check, ending its own process (Exit-RdaProcess), since the given-up call
            # can still wait.
            # A service principal or managed identity sign-in needs no person, so it
            # runs with its time limit and the network wait (Invoke-RdaUnattendedSignIn).
            # A person's sign-in (a browser, the Windows sign-in window or a device
            # code) has no time limit (docs/network-resilience.md, Limits).
            function Invoke-AzPsSignIn([hashtable]$SignInArgs, [string]$What, [string]$Advice)
            {
                if (Test-RdaNetworkDown)
                {
                    Write-Log -Message (Get-RdaUpFrontNetworkStopLine) -Severity 'Error'
                    Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
                }
                try
                {
                    if ($SignInArgs.ContainsKey('ServicePrincipal') -or $SignInArgs.ContainsKey('Identity')) { Invoke-RdaUnattendedSignIn -Parameters $SignInArgs -Activity ('the ' + $What) }
                    else { Invoke-RdaPersonSignIn -Parameters $SignInArgs }
                }
                catch
                {
                    if (Test-RdaNetworkDown)
                    {
                        Write-Log -Message (Get-RdaUpFrontNetworkStopLine) -Severity 'Error'
                        Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
                    }
                    Stop-SignIn -Message ("Az PowerShell: {0} failed: {1}" -f $What, (Hide-RdaProxySignIn -Text $_.Exception.Message)) -Advice $Advice
                }
            }

            # The silent token check of a direct run (Get-AzPsTokenProbe): $true when it
            # gives a token. A check that got no answer stops the run with exit 1
            # instead of starting a sign-in that would wait on the same sign-in address
            # (Get-RdaSignInUnansweredLine); one the network wait gave up on stops as
            # at an up-front check. -PersonMaySignIn, for a check before a user's
            # sign-in: in a session with a console a person is there, sees a sign-in
            # that waits and can stop it, so a check that got no answer (while the
            # network wait found Azure answering) gives $false and the sign-in goes
            # on. -AfterSignIn: the check after the run's one sign-in.
            function Test-AzPsTokenOrStop([string]$Tenant, [switch]$PersonMaySignIn, [switch]$AfterSignIn)
            {
                $Probe = Get-AzPsTokenProbe -Tenant $Tenant
                if ($Probe.Kind -eq 'Ok') { return $true }
                if (Test-RdaNetworkDown)
                {
                    Write-Log -Message (Get-RdaUpFrontNetworkStopLine) -Severity 'Error'
                    Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
                }
                if ($Probe.Kind -eq 'Unanswered' -and $PersonMaySignIn -and (Test-RdaInteractiveSession))
                {
                    Write-Log -Message ("Az PowerShell: the token check for tenant {0} got no answer in time; signing in, since this session has a console: if the sign-in waits too, stop it (Ctrl+C) and check that this machine reaches the Microsoft Entra sign-in address ({1})." -f $Tenant, (Get-RdaSignInAddress)) -Severity 'Warning'
                    return $false
                }
                if ($Probe.Kind -eq 'Unanswered')
                {
                    Write-Log -Message (Get-RdaSignInUnansweredLine -Tenant $Tenant -AfterSignIn:$AfterSignIn) -Severity 'Error'
                    Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
                }
                return $false
            }

            function Invoke-AzPsUserSignIn([string]$Tenant)
            {
                $Advice = Get-UserSignInAdvice -Tenant $Tenant
                if (-not $DeviceLogin.IsPresent -and -not (Test-RdaInteractiveSession))
                {
                    Stop-SignIn -Message 'Az PowerShell: no usable sign-in, and this session has no console to sign in from (non-interactive); stopping instead of opening a browser.' -Advice ('Sign in before the run, or pass -Appid/-Secret/-TenantID, -UseManagedIdentity on an Azure VM, or -DeviceLogin. ' + $Advice)
                }
                $SignInArgs = @{}
                if ($Tenant) { $SignInArgs.Tenant = $Tenant }
                if ($DeviceLogin.IsPresent) { $SignInArgs.UseDeviceAuthentication = $true }
                # The reconnect before metrics and consumption reads this: a
                # run prompts a person at most once.
                $script:RdaUserSignInMade = $true
                Invoke-AzPsSignIn -SignInArgs $SignInArgs -What 'sign-in' -Advice $Advice
            }

            # The tenant id (a GUID) of tenant $Tenant, given as an id or a
            # domain: a domain is resolved through the token Az PowerShell
            # acquires for it.
            function Get-AzPsTenantId([string]$Tenant)
            {
                $Id = [guid]::Empty
                if ([guid]::TryParse($Tenant, [ref]$Id)) { return $Tenant }
                try { return [string](Invoke-RdaBoundedAzCall -CommandName 'Get-AzAccessToken' -Parameters @{ TenantId = $Tenant; WarningAction = 'SilentlyContinue' } -Activity 'a token for the tenant' -HostUri (Get-RdaSignInUri)).TenantId }
                catch { return $null }
            }

            function Test-AzPsContextOnTenant([string]$Tenant)
            {
                $Current = Get-AzPsSignedInTenant
                $Expected = Get-AzPsTenantId -Tenant $Tenant
                return ([bool]$Current -and [bool]$Expected -and $Current -eq $Expected)
            }

            # A token for the tenant does not prove the context is on it, and
            # the collectors use the context. Returns the tenant id.
            function Confirm-AzPsContextTenant([string]$Tenant, [string]$Advice)
            {
                if (-not (Test-AzPsContextOnTenant -Tenant $Tenant))
                {
                    $Current = Get-AzPsSignedInTenant
                    Stop-SignIn -Message ("Az PowerShell: the context is on tenant {0}, not on tenant {1}; stopping instead of collecting another tenant." -f $(if ($Current) { $Current } else { '(none)' }), $Tenant) -Advice $Advice
                }
                return (Get-AzPsSignedInTenant)
            }

            # After a service principal or managed identity sign-in the
            # context must be that identity, never a cached user.
            function Confirm-AzPsAccount([string]$Type, [string]$Id, [string]$What, [string]$Advice)
            {
                $Account = try { (Get-AzContext -ErrorAction Stop).Account } catch { $null }
                if ($null -eq $Account -or [string]$Account.Type -ne $Type -or ($Id -and [string]$Account.Id -ne $Id))
                {
                    Stop-SignIn -Message ("Az PowerShell: after the {0} the context is not that identity; stopping instead of running as another account." -f $What) -Advice $Advice
                }
            }

            # The run's subscriptions. A direct run with none stops instead of
            # writing an empty report. Without -SubscriptionID only Enabled
            # subscriptions are kept, as `az account list` did by default. With
            # -SubscriptionID every state is kept, so a named Disabled or Warned
            # subscription is still found; a named one the sign-in does not
            # list stops the run.
            function Set-RdaRunSubscriptions([string]$Tenant)
            {
                $script:RdaRunTenant = $Tenant
                $ListProblems = [System.Collections.Generic.List[string]]::new()
                Add-RdaMaskedTenant -TenantID $Tenant -InventoryRoot $NamesFolder
                $Listed = @(Get-RdaTenantSubscriptions -Tenant $Tenant -Problems $ListProblems)
                # Each subscription's token, before a line names it.
                Add-RdaMaskedSubscription -Subscriptions $Listed -Typed $TypedSubscription
                $Access = 'Check that the signed-in identity has at least Reader on a subscription of the tenant, and that -TenantID names the right tenant, then re-run.'
                $Empty = "Az PowerShell: tenant {0} lists {1} for this sign-in; stopping instead of writing an empty report."
                # The network wait gave up while the list was read: the run stops as at
                # an up-front check, not as a sign-in with no access.
                if ($Listed.Count -eq 0 -and (Test-RdaNetworkDown))
                {
                    Write-Log -Message (Get-RdaUpFrontNetworkStopLine) -Severity 'Error'
                    Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
                }
                if ($Listed.Count -eq 0 -and $ListProblems.Count -gt 0)
                {
                    Stop-SignIn -Message ("Az PowerShell: the subscription list of tenant {0} could not be read: {1}; stopping instead of writing an empty report." -f [string]($Tenant), [string]($ListProblems -join '; ')) -Advice 'Run the same command again; if it fails the same way, check that Get-AzSubscription -TenantId <tenant> answers in this session.'
                }
                if ($Listed.Count -eq 0)
                {
                    Stop-SignIn -Message ($Empty -f $Tenant, 'no subscriptions') -Advice $Access
                }
                if ([string]::IsNullOrEmpty($SubscriptionID))
                {
                    $Listed = @($Listed | Where-Object { [string]$_.state -eq 'Enabled' })
                    if ($Listed.Count -eq 0)
                    {
                        Stop-SignIn -Message ($Empty -f $Tenant, 'no Enabled subscription') -Advice ('Without -SubscriptionID only Enabled subscriptions are collected. To collect a subscription that is not Enabled, pass -SubscriptionID; or pass -TenantID for a tenant with Enabled subscriptions.')
                    }
                }
                elseif (@($Listed | Where-Object { [string]$_.id -eq $SubscriptionID }).Count -eq 0)
                {
                    Stop-SignIn -Message ("Az PowerShell: tenant {0} does not list subscription {1} for this sign-in; stopping instead of writing an empty report." -f $Tenant, $SubscriptionID) -Advice 'Check that -SubscriptionID is right, that -TenantID names its tenant, and that the signed-in identity has at least Reader on it, then re-run.'
                }
                $Global:Subscriptions = $Listed
            }

            if ($Appid)
            {
                if ($UseManagedIdentity.IsPresent)
                {
                    Write-Log -Message ('-UseManagedIdentity is ignored because -Appid is given; signing in as the Service Principal.') -Severity 'Warning'
                }
                if (!$Secret -or !$TenantID)
                {
                    Write-Log -Message ("You are trying to use Service Principal Authentication Method in a wrong way.") -Severity 'Error'
                    Write-Log -Message ("It's Mandatory to specify Application ID, Secret and Tenant ID in Azure Resource Inventory") -Severity 'Error'
                    Write-Log -Message (".\ResourceInventory.ps1 -appid <SP AppID> -secret <SP Secret> -tenant <TenantID>") -Severity 'Error'
                    exit 1
                }

                Write-Log -Message ("Using Service Principal Authentication Method") -Severity 'Success'
                $SpAdvice = 'Check the -Appid, -Secret and -TenantID values and that the Service Principal can sign in to the tenant, then re-run.'
                # The secret stays a SecureString inside the credential.
                $Credential = New-Object System.Management.Automation.PSCredential($Appid, $Secret)
                # -Scope Process: not saved as the default context, so a later
                # run without -Appid does not reuse the service principal.
                Invoke-AzPsSignIn -SignInArgs @{ ServicePrincipal = $true; Credential = $Credential; Tenant = $TenantID; Scope = 'Process' } -What 'service principal sign-in' -Advice $SpAdvice
                Confirm-AzPsAccount -Type 'ServicePrincipal' -Id $Appid -What 'service principal sign-in' -Advice $SpAdvice
                if (!(Test-AzPsTokenOrStop -Tenant $TenantID -AfterSignIn)) { Stop-UnusableSignIn -Tenant $TenantID -Advice $SpAdvice }

                Set-RdaRunSubscriptions -Tenant (Confirm-AzPsContextTenant -Tenant $TenantID -Advice $SpAdvice)
                return
            }

            if ($UseManagedIdentity.IsPresent)
            {
                Write-Log -Message ('Using Managed Identity Authentication Method') -Severity 'Info'
                $MiAdvice = 'Check that this machine has a managed identity with access to the tenant (and pass -TenantID for a specific tenant), then re-run.'
                # -Scope Process, as for the service principal.
                $MiArgs = @{ Identity = $true; Scope = 'Process' }
                if ($TenantID) { $MiArgs.Tenant = $TenantID }
                Invoke-AzPsSignIn -SignInArgs $MiArgs -What 'managed identity sign-in' -Advice $MiAdvice
                Confirm-AzPsAccount -Type 'ManagedService' -What 'managed identity sign-in' -Advice $MiAdvice

                $TargetTenant = if ($TenantID) { $TenantID } else { Get-AzPsSignedInTenant }
                if (!$TargetTenant) { Stop-UnusableSignIn -Tenant '(managed identity)' -Advice $MiAdvice }
                if (!(Test-AzPsTokenOrStop -Tenant $TargetTenant -AfterSignIn)) { Stop-UnusableSignIn -Tenant $TargetTenant -Advice $MiAdvice }

                Set-RdaRunSubscriptions -Tenant (Confirm-AzPsContextTenant -Tenant $TargetTenant -Advice $MiAdvice)
                return
            }

            $PsTenant = Get-AzPsSignedInTenant

            # Without -TenantID the target is the tenant of the cached sign-in,
            # usable or not: one that cannot acquire a token is signed in to
            # that same tenant again below.
            $TargetTenant = $null
            if ($TenantID) { $TargetTenant = $TenantID }
            elseif ($PsTenant) { $TargetTenant = $PsTenant }
            # Only the tenant the run collects is checked: a cached sign-in on
            # another tenant is checked for -TenantID below, never for its own.
            $PsTokenOk = if ($PsTenant -and $PsTenant -eq $TargetTenant) { Test-AzPsTokenOrStop -Tenant $PsTenant -PersonMaySignIn } else { $false }

            if (!$TargetTenant)
            {
                # Nothing usable and no -TenantID: sign in once without a
                # tenant, choose the tenant, then check the token on it.
                Write-Log -Message ('Tenant ID not specified. Use -TenantID parameter if you want to specify directly.') -Severity 'Warning'
                Write-Log -Message ('Authenticating Azure') -Severity 'Info'

                # No Az debug lines during the sign-in; afterwards the caller's
                # setting again (Continue only under -Debug).
                $SavedDebugPreference = $DebugPreference
                $DebugPreference = "SilentlyContinue"
                if ($DeviceLogin.IsPresent) { Write-Log -Message ('Calling Login, using device login.') -Severity 'Info' }
                # With no console, Invoke-AzPsUserSignIn stops instead of
                # opening a browser, so the line is only for a console. From Az
                # 12.0.0 the sign-in on Windows is the Windows sign-in window (Web
                # Account Manager) unless that is turned off (Update-AzConfig
                # -EnableLoginByWam $false), on Linux and macOS the browser
                # (https://learn.microsoft.com/en-us/powershell/azure/authenticate-interactive).
                elseif (Test-RdaInteractiveSession) { Write-Log -Message ('Calling Login: a sign-in window opens (on Windows the Windows sign-in window, or the browser when Web Account Manager is turned off; elsewhere the browser); sign in there.') -Severity 'Info' }

                try { Invoke-AzPsUserSignIn }
                finally { $DebugPreference = $SavedDebugPreference }

                # The tenants the sign-in reaches, by the tenant each
                # subscription is accessed through (TenantId, not
                # HomeTenantId: a subscription delegated with Azure Lighthouse
                # has the customer's tenant as its home), plus the tenant the
                # sign-in is on.
                $Listed = try { @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Parameters @{ WarningAction = 'SilentlyContinue' } -Warnings ([System.Collections.Generic.List[object]]::new()) -Activity 'the subscription list' -HostUri (Get-RdaSignInUri)) }
                catch { Write-Log -Message ('Could not list the subscriptions: {0}' -f $_.Exception.Message) -Severity 'Error'; @() }
                $SortCulture = Get-RdaSortCulture -Name 'en-US'
                $Tenants = @(@(@($Listed).TenantId) + @(Get-AzPsSignedInTenant) | Where-Object { $_ } | Sort-Object -Unique @SortCulture)

                Write-Log -Message ('Checking number of Tenants') -Severity 'Info'

                if ($Tenants.Count -eq 0)
                {
                    Stop-UnusableSignIn -Tenant '(none given)' -Advice (Get-UserSignInAdvice)
                }
                elseif ($Tenants.Count -eq 1)
                {
                    Write-Log -Message ('You have privileges only in One Tenant') -Severity 'Success'
                    $TargetTenant = $Tenants[0]
                }
                elseif ($null -ne (Get-RdaMaskedScreen) -and (Test-RdaInteractiveSession))
                {
                    # The list would show tokens made just now, which say nothing to a person who has to choose.
                    Write-Log -Message ('This sign-in reaches {0} tenants. A run with -Obfuscate does not show their ids, so it cannot ask which one to collect, and nothing was collected. Run the same command again with -TenantID: Get-AzSubscription in this session lists the tenants (TenantId).' -f $Tenants.Count) -Severity 'Error'
                    Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
                }
                else
                {
                    Write-Log -Message ('Select the Azure Tenant ID that you want to connect: ') -Severity 'Warning'

                    $SequenceID = 1
                    foreach ($ListedTenant in $Tenants)
                    {
                        write-host "$SequenceID)  $ListedTenant"
                        $SequenceID ++
                    }

                    if (-not (Test-RdaInteractiveSession))
                    {
                        $TargetTenant = $Tenants[0]
                        Write-Log -Message ("Non-interactive session with multiple tenants and no -TenantID: defaulting to the first tenant ({0}). Pass -TenantID to choose explicitly." -f $TargetTenant) -Severity 'Warning'
                    }
                    else
                    {
                        # Asked at most twice; an answer that is not a number
                        # of the list stops the run.
                        for ($Ask = 1; $Ask -le 2 -and !$TargetTenant; $Ask++)
                        {
                            $Answer = [string](Read-Host "Select Tenant (Default 1)")
                            $Number = 0
                            if ([string]::IsNullOrWhiteSpace($Answer)) { $Number = 1 }
                            elseif (-not [int]::TryParse($Answer.Trim(), [ref]$Number)) { $Number = 0 }
                            if ($Number -ge 1 -and $Number -le $Tenants.Count) { $TargetTenant = $Tenants[$Number - 1] }
                            else { Write-Log -Message ("'{0}' is not a number from 1 to {1}." -f $Answer, $Tenants.Count) -Severity 'Warning' }
                        }
                        if (!$TargetTenant)
                        {
                            Stop-SignIn -Message 'No tenant was chosen; stopping.' -Advice 'Re-run with -TenantID <tenant> to choose the tenant directly.'
                        }
                    }
                }

                # Point Az PowerShell at the chosen tenant (no new sign-in); this
                # process only, so the user's saved context is left alone.
                if ((Get-AzPsSignedInTenant) -ne $TargetTenant)
                {
                    Switch-RdaProcessTenant -Tenant $TargetTenant
                }

                $Advice = Get-UserSignInAdvice -Tenant $TargetTenant
                if (!(Test-AzPsTokenOrStop -Tenant $TargetTenant -AfterSignIn)) { Stop-UnusableSignIn -Tenant $TargetTenant -Advice $Advice }
                $TargetTenant = Confirm-AzPsContextTenant -Tenant $TargetTenant -Advice $Advice

                Write-Log -Message ("Extracting from Tenant $TargetTenant") -Severity 'Info'
                Write-Log -Message ("Extracting Subscriptions") -Severity 'Info'

                Set-RdaRunSubscriptions -Tenant $TargetTenant
                return
            }

            $Reused = $false
            if ($PsTokenOk -and $PsTenant -eq $TargetTenant)
            {
                Write-Log -Message ("Az PowerShell: reusing existing sign-in for tenant {0}" -f $TargetTenant) -Severity 'Success'
                $Reused = $true
            }
            elseif ($PsTenant -and $PsTenant -ne $TargetTenant -and (Test-AzPsTokenOrStop -Tenant $TargetTenant -PersonMaySignIn))
            {
                # The cached account reaches the target tenant without a
                # prompt: switch this process to it instead of signing in.
                Write-Log -Message ("Az PowerShell: signed in to tenant {0}; switching this process to {1} with the same sign-in." -f $PsTenant, $TargetTenant) -Severity 'Info'
                Switch-RdaProcessTenant -Tenant $TargetTenant
                $Reused = Test-AzPsContextOnTenant -Tenant $TargetTenant
            }

            if (-not $Reused)
            {
                if ($null -eq $PsTenant) { Write-Log -Message ('Az PowerShell: not signed in; signing in.') -Severity 'Info' }
                elseif ($PsTenant -ne $TargetTenant) { Write-Log -Message ("Az PowerShell: signed in to tenant {0}; signing in to {1}." -f $PsTenant, $TargetTenant) -Severity 'Warning' }
                else { Write-Log -Message ("Az PowerShell: session for tenant {0} cannot acquire a token silently; signing in again." -f $TargetTenant) -Severity 'Warning' }

                Invoke-AzPsUserSignIn -Tenant $TargetTenant

                if (!(Test-AzPsTokenOrStop -Tenant $TargetTenant -AfterSignIn))
                {
                    Stop-UnusableSignIn -Tenant $TargetTenant -Advice (Get-UserSignInAdvice -Tenant $TargetTenant)
                }
            }

            Set-RdaRunSubscriptions -Tenant (Confirm-AzPsContextTenant -Tenant $TargetTenant -Advice (Get-UserSignInAdvice -Tenant $TargetTenant))
            return
        }

        # -RunAllSubs: Run-AllSubscriptions.ps1 has already signed Az
        # PowerShell in to -TenantID before it starts this script, so that
        # sign-in is used as it is: no sign-in here.
        $Context = try { Get-AzContext -ErrorAction Stop } catch { $null }
        $ContextTenant = if ($null -ne $Context -and $null -ne $Context.Account) { [string]$Context.Tenant.Id } else { $null }
        if ($ContextTenant -and -not $Global:RdaSessionInitialized)
        {
            Write-Log -Message ("Already authenticated as: {0}" -f $Context.Account.Id) -Severity 'Success'
        }

        $TargetTenant = if ($TenantID) { $TenantID } else { $ContextTenant }
        if ($TargetTenant -and $ContextTenant -and $ContextTenant -ne $TargetTenant)
        {
            Write-Log -Message ("Current session is for tenant {0}, but requested tenant is {1}. Switching this process to it." -f $ContextTenant, $TargetTenant) -Severity 'Warning'
            Switch-RdaProcessTenant -Tenant $TargetTenant
        }

        if (!$TargetTenant)
        {
            Write-Log -Message ('Tenant ID not specified. Use -TenantID parameter if you want to specify directly.') -Severity 'Warning'
            $Listed = try { @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Parameters @{ WarningAction = 'SilentlyContinue' } -Warnings ([System.Collections.Generic.List[object]]::new()) -Activity 'the subscription list' -HostUri (Get-RdaSignInUri)) }
            catch { Write-Log -Message ('Could not list the subscriptions: {0}' -f $_.Exception.Message) -Severity 'Error'; @() }
            $SortCulture = Get-RdaSortCulture -Name 'en-US'
            $Tenants = @(@($Listed).HomeTenantId | Where-Object { $_ } | Sort-Object -Unique @SortCulture)
            if ($Tenants.Count -gt 0)
            {
                $TargetTenant = $Tenants[0]
                if ($Tenants.Count -gt 1) { Write-Log -Message ("Non-interactive session with multiple tenants and no -TenantID: defaulting to the first tenant ({0}). Pass -TenantID to choose explicitly." -f $TargetTenant) -Severity 'Warning' }
                Write-Log -Message ("Extracting from Tenant $TargetTenant") -Severity 'Info'
            }
        }

        if (!$TargetTenant)
        {
            $Global:Subscriptions = @()
            return
        }

        # The wrapper starts this script once per subscription in the same
        # process; the tenant's subscription list is read once, and kept only when
        # it was read without an error.
        $script:RdaSubscriptionListProblem = $null
        $Cache = $Global:RdaTenantSubscriptionCache
        if ($null -ne $Cache -and $Cache.Tenant -eq $TargetTenant)
        {
            $Global:Subscriptions = @($Cache.Subscriptions)
        }
        else
        {
            $ListProblems = [System.Collections.Generic.List[string]]::new()
            $Global:Subscriptions = @(Get-RdaTenantSubscriptions -Tenant $TargetTenant -Problems $ListProblems)
            if ($Global:Subscriptions.Count -gt 0 -and $ListProblems.Count -eq 0)
            {
                $Global:RdaTenantSubscriptionCache = @{ Tenant = $TargetTenant; Subscriptions = @($Global:Subscriptions) }
            }
            if ($ListProblems.Count -gt 0) { $script:RdaSubscriptionListProblem = ('the subscription list could not be read: {0}' -f [string]($ListProblems -join '; ')) }
        }
        # The consumption phase reads the usage of the subscriptions in this list
        # only; one the list does not hold is recorded there as not collected, with
        # this reason (GetResorceConsumption).
        if (![string]::IsNullOrEmpty($SubscriptionID) -and @($Global:Subscriptions | Where-Object { [string]$_.id -eq $SubscriptionID }).Count -eq 0 -and $null -eq $script:RdaSubscriptionListProblem)
        {
            $script:RdaSubscriptionListProblem = 'the subscription list of the tenant does not hold this subscription'
        }
    }

    function GetSubscriptionsData()
    {
        $SubscriptionCount = $Subscriptions.Count

        if (-not $Global:RdaSessionInitialized)
        {
            Write-Log -Message ("Number of Subscriptions Found: {0}" -f $SubscriptionCount) -Severity 'Info'
        }

        Write-Log -Message ("Checking report folder: {0}" -f $DefaultPath) -Severity 'Info'

        if ((Test-Path -LiteralPath $DefaultPath -PathType Container) -eq $false)
        {
            New-Item -Type Directory -Force -Path $DefaultPath | Out-Null
        }

        $Global:RdaSessionInitialized = $true
    }

    # Every resource discovery query goes through here. Invoke-AzGraphQuerySafe
    # throws when a Resource Graph call still fails after its retries or returns
    # output that cannot be parsed. A direct run stops here with exit 1 before any
    # report is written, so a page that was not read is never left out of the
    # inventory without a word. The line printed here says which subscriptions the
    # stop holds for and what to do; the throw alone would end the run too, but
    # with exit 2 and the line of an unexpected error.
    # Under -RunAllSubs the error is passed on, so Run-AllSubscriptions.ps1
    # records the subscription as failed with this reason and -ResumeFailedOnly
    # retries it; the other subscriptions carry on.
    function Invoke-DiscoveryGraphQuery
    {
        param(
            [Parameter(Mandatory = $true)][string]$Query,
            [Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$SubscriptionId,
            [switch]$Lowercase,
            [switch]$HideRawOutput
        )

        try
        {
            return (Invoke-AzGraphQuerySafe -Query $Query -SubscriptionId $SubscriptionId -Lowercase:$Lowercase -HideRawOutput:$HideRawOutput)
        }
        catch
        {
            if ($RunAllSubs.IsPresent) { throw }

            # With -SubscriptionID the stop line names that subscription. Without
            # it one query reads every subscription of the run, so the line says
            # the stop holds for all of them and names Run-AllSubscriptions.ps1,
            # which reads each subscription on its own and goes on past one that
            # fails. This function's -SubscriptionId is the query's scope and
            # hides the script's -SubscriptionID (names are not case sensitive),
            # so the line reads the script's own value.
            $Stop = if (![string]::IsNullOrEmpty($script:SubscriptionID)) { "Resource discovery failed for subscription $script:SubscriptionID, so the inventory would be incomplete. No report was written; fix the cause below and re-run." } else { 'Resource discovery failed, so the inventory would be incomplete. One query reads every subscription of this run, so this stop holds for all of them. No report was written; fix the cause below and re-run, or run Run-AllSubscriptions.ps1, which reads each subscription on its own and goes on past one that fails.' }
            Write-Log -Message ("{0} {1}" -f $Stop, $_.Exception.Message) -Severity 'Error'
            # Not a plain exit: a Resource Graph call given up after the network wait
            # can keep this process open (see Exit-RdaProcess).
            Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
        }
    }

    # The resources are sorted by their id in lower case. Resource Graph sorts
    # text by its exact characters, upper case first, and the case of the
    # resource group in an id can change between two reads of the same resource
    # (a virtual machine that is starting or stopping switches several times).
    # Sorted by the id as returned, such a resource moves between pages while
    # they are read: it is listed twice or not at all, and the resource at a
    # page edge is lost or listed twice with it.
    function ResourceInventoryLoop()
    {
        if (![string]::IsNullOrEmpty($ResourceGroup))
        {
            # Invariant rules: on a tr-TR or az-Latn host ToLower() turns 'I'
            # into a dotless i, and the query then matches no resource group.
            $ResourceGroup = $ResourceGroup.ToLowerInvariant()
        }

        # The same type filter on the count and the page query, so the paging
        # matches the count. Empty with -IncludeNetworkResources.
        $SkipFilter = Get-RdaNetworkSkipFilter -IncludeNetworkResources:$IncludeNetworkResources.IsPresent

        # Every resource of the scope is read, Logic Apps with large
        # definitions too: a page too large for one answer is asked for again
        # with fewer rows (Invoke-AzGraphPage). Without -ResourceGroup the
        # where clause matches every resource; the id query and the skipped
        # count below take the same clause.
        if (![string]::IsNullOrEmpty($ResourceGroup) -and ![string]::IsNullOrEmpty($SubscriptionID))
        {
            Write-Log -Message ('Extracting Resources from Subscription: ' + $SubscriptionID + '. And from Resource Group: ' + $ResourceGroup) -Severity 'Success'

            $Subscri = $SubscriptionID
            $ScopeIds = @($Subscri)
            $Where = "resourceGroup == '$ResourceGroup'"

            $GraphQuery = "resources | where $Where$SkipFilter | summarize count()"
            $EnvSize = Invoke-DiscoveryGraphQuery -Query $GraphQuery -SubscriptionId $ScopeIds -HideRawOutput:$Obfuscate.IsPresent
            $EnvSizeNum = Get-AzGraphCount -Result $EnvSize

            if ($EnvSizeNum -ge 1)
            {
                # Every page, read with the skip token.
                $GraphQuery = "resources | where $Where$SkipFilter | project id,name,type,tenantId,kind,location,resourceGroup,subscriptionId,managedBy,sku,plan,properties,identity,zones,extendedLocation,tags | order by tolower(id) asc"
                $Resource = Invoke-DiscoveryGraphQuery -Query $GraphQuery -SubscriptionId $ScopeIds -Lowercase -HideRawOutput:$Obfuscate.IsPresent

                $Global:Resources += $Resource.data
            }
        }
        elseif ([string]::IsNullOrEmpty($ResourceGroup) -and ![string]::IsNullOrEmpty($SubscriptionID))
        {
            Write-Log -Message ('Extracting Resources from Subscription: ' + $SubscriptionID) -Severity 'Success'
            $ScopeIds = @($SubscriptionID)
            $Where = 'isnotempty(id)'

            $GraphQuery = "resources | where $Where$SkipFilter | summarize count()"
            $EnvSize = Invoke-DiscoveryGraphQuery -Query $GraphQuery -SubscriptionId $ScopeIds -HideRawOutput:$Obfuscate.IsPresent
            $EnvSizeNum = Get-AzGraphCount -Result $EnvSize

            if ($EnvSizeNum -ge 1)
            {
                # Every page, read with the skip token.
                $GraphQuery = "resources | where $Where$SkipFilter | project id,name,type,tenantId,kind,location,resourceGroup,subscriptionId,managedBy,sku,plan,properties,identity,zones,extendedLocation,tags | order by tolower(id) asc"
                $Resource = Invoke-DiscoveryGraphQuery -Query $GraphQuery -SubscriptionId $ScopeIds -Lowercase -HideRawOutput:$Obfuscate.IsPresent

                $Global:Resources += $Resource.data
            }
        }
        else
        {
            # Every subscription of the run, named explicitly (in batches of
            # 1000), rather than whatever scope Resource Graph defaults to.
            $RunSubscriptionIds = @($Global:Subscriptions | ForEach-Object { [string]$_.id })
            $ScopeIds = $RunSubscriptionIds
            $Where = 'isnotempty(id)'
            $GraphQuery = "resources | where $Where$SkipFilter | summarize count()"
            $EnvSize = Invoke-DiscoveryGraphQuery -Query $GraphQuery -SubscriptionId $ScopeIds -HideRawOutput:$Obfuscate.IsPresent
            $EnvSizeCount = Get-AzGraphCount -Result $EnvSize

            Write-Log -Message ("Resources Output: {0} Resources Identified" -f $EnvSizeCount) -Severity 'Success'

            if ($EnvSizeCount -ge 1)
            {
                # Every page, read with the skip token.
                $GraphQuery = "resources | where $Where$SkipFilter | project id,name,type,tenantId,kind,location,resourceGroup,subscriptionId,managedBy,sku,plan,properties,identity,zones,extendedLocation,tags | order by tolower(id) asc"
                $Resource = Invoke-DiscoveryGraphQuery -Query $GraphQuery -SubscriptionId $ScopeIds -Lowercase -HideRawOutput:$Obfuscate.IsPresent

                $Global:Resources += $Resource.Data
            }
        }

        # Under -Obfuscate the token loop also gives the skipped rows their
        # masked ids, as it did when the pull held them, so every id, token and
        # dictionary entry stays as before the skip. One id-only query reads
        # them (Get-RdaNetworkTokenQuery): the same scope, where clause, paging
        # and lower-case text as the pull, through the same query path, so a
        # failure stops this run (exit 1, or a failed subscription under
        # -RunAllSubs) as a failed pull does; it is never read as 0 rows. The
        # rows feed only the token loop, never a collector or the inventory.
        # Not run without -Obfuscate, nor with -IncludeNetworkResources (the
        # pull then holds the rows itself).
        $script:NetworkTokenRows = $null
        $script:NetworkTokenQueryTime = $null
        if ($Obfuscate.IsPresent -and -not $IncludeNetworkResources.IsPresent)
        {
            $TokenQueryTimer = [System.Diagnostics.Stopwatch]::StartNew()
            $TokenMemoryBefore = [System.GC]::GetTotalMemory($false)
            $TokenResult = Invoke-DiscoveryGraphQuery -Query (Get-RdaNetworkTokenQuery -Where $Where) -SubscriptionId $ScopeIds -Lowercase -HideRawOutput:$Obfuscate.IsPresent
            if ($null -eq $TokenResult -or $null -eq $TokenResult.PSObject.Properties['data'])
            {
                $TokenFailure = 'Resource Graph gave no answer to the id query for the skipped network types, so their masked ids cannot be made.'
                if ($RunAllSubs.IsPresent) { throw $TokenFailure }
                # The same stop line as Invoke-DiscoveryGraphQuery.
                $Stop = if (![string]::IsNullOrEmpty($SubscriptionID)) { "Resource discovery failed for subscription $SubscriptionID, so the inventory would be incomplete. No report was written; fix the cause below and re-run." } else { 'Resource discovery failed, so the inventory would be incomplete. One query reads every subscription of this run, so this stop holds for all of them. No report was written; fix the cause below and re-run, or run Run-AllSubscriptions.ps1, which reads each subscription on its own and goes on past one that fails.' }
                Write-Log -Message ("{0} {1}" -f $Stop, $TokenFailure) -Severity 'Error'
                Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
            }
            $script:NetworkTokenRows = @($TokenResult.data)
            $TokenResult = $null
            $TokenQueryTimer.Stop()
            $script:NetworkTokenQueryTime = $TokenQueryTimer.Elapsed
            Write-Log -Message ("Network id query for the masked ids: {0:N0} rows in {1:N0} ms, about {2:N0} KB of managed memory." -f $script:NetworkTokenRows.Count, $TokenQueryTimer.Elapsed.TotalMilliseconds, [math]::Max(0, ([System.GC]::GetTotalMemory($false) - $TokenMemoryBefore) / 1KB)) -Severity 'Info'
        }

        # How many network rows the filter left out, for the log only. Same
        # scope and same where as the pull. Nothing is skipped, and nothing is
        # counted, with -IncludeNetworkResources.
        if ($IncludeNetworkResources.IsPresent)
        {
            $Global:SkippedResourceCount = 0
            $Global:SkippedResourceTypes = [ordered]@{}
        }
        else
        {
            # The access-skip filter below drops a skipped subscription's rows
            # from the pull; its network rows are left out of this count too.
            $ExcludeIds = if ($null -ne $script:AccessSkipped) { @($script:AccessSkipped.InaccessibleIds) } else { @() }
            # Under -Obfuscate the id query above already read every skipped
            # row of this scope, so count those rows instead of asking again.
            $Skipped = if ($null -ne $script:NetworkTokenRows)
            {
                Get-RdaSkippedNetworkCountFromRow -Row $script:NetworkTokenRows -ExcludeSubscriptionId $ExcludeIds
            }
            else
            {
                Get-RdaSkippedNetworkCount -Where $Where -SubscriptionId $ScopeIds -ExcludeSubscriptionId $ExcludeIds -HideRawOutput:$Obfuscate.IsPresent
            }
            # $null means unknown: the log then reads as if nothing was skipped.
            $Global:SkippedResourceCount = if ($null -ne $Skipped) { $Skipped.Total } else { $null }
            $Global:SkippedResourceTypes = if ($null -ne $Skipped) { $Skipped.ByType } else { [ordered]@{} }
        }
    }

    function ResourceInventoryAvd()
    {
        # The subscriptions ResourceInventoryLoop reads: -SubscriptionID alone
        # when it is given, else every subscription of the run, named explicitly
        # (in batches of 1000). Session hosts of other subscriptions never match
        # this run's host pools, and the wrapper runs one -SubscriptionID run per
        # subscription, so reading them put their real ids in every run's
        # dictionary, each run with its own tokens, and counted them as the
        # run's own resources.
        $RunSubscriptionIds = if (![string]::IsNullOrEmpty($SubscriptionID)) { @([string]$SubscriptionID) } else { @($Global:Subscriptions | ForEach-Object { [string]$_.id }) }
        # A -ResourceGroup run reads that group only, for the same reason. =~
        # matches without regard to case: only the resources table is known to
        # keep resourceGroup in lower case, other tables may keep the portal's.
        # Lower-cased without the host's culture: on a Turkish host ToLower()
        # turns I into a dotless i, which matches no group.
        $AVDGroupFilter = if (![string]::IsNullOrEmpty($ResourceGroup)) { " | where resourceGroup =~ '{0}'" -f $ResourceGroup.ToLowerInvariant() } else { '' }
        $AVDSize = Invoke-DiscoveryGraphQuery -Query ("desktopvirtualizationresources{0} | summarize count()" -f $AVDGroupFilter) -SubscriptionId $RunSubscriptionIds -HideRawOutput:$Obfuscate.IsPresent
        $AVDSizeCount = Get-AzGraphCount -Result $AVDSize

        Write-Host ("AVD Resources Output: {0} AVD Resources Identified" -f $AVDSizeCount) -BackgroundColor Black -ForegroundColor Green

        if ($AVDSizeCount -ge 1)
        {
            # Every page, read with the skip token, sorted by the id in lower
            # case for the reason given above ResourceInventoryLoop.
            $GraphQuery = "desktopvirtualizationresources$AVDGroupFilter | project id,name,type,tenantId,kind,location,resourceGroup,subscriptionId,managedBy,sku,plan,properties,identity,zones,extendedLocation,tags | order by tolower(id) asc"
            $AVD = Invoke-DiscoveryGraphQuery -Query $GraphQuery -SubscriptionId $RunSubscriptionIds -Lowercase -HideRawOutput:$Obfuscate.IsPresent

            $Global:Resources += $AVD.data
        }
    }

    CheckVersion
    CheckCliRequirements
    CheckPowerShell
    GetSubscriptionsData

    # One consumption window per run, used by the up-front consumption data
    # check below and by the consumption phase (GetResorceConsumption), so a
    # run that crosses midnight still collects the window it checked. Under
    # -RunAllSubs the wrapper passes the window its own check used.
    $script:ConsumptionWindow = ConvertFrom-ConsumptionWindowArgument -Start $ConsumptionWindowStart -End $ConsumptionWindowEnd
    if ($null -eq $script:ConsumptionWindow)
    {
        if (-not [string]::IsNullOrEmpty($ConsumptionWindowStart) -or -not [string]::IsNullOrEmpty($ConsumptionWindowEnd))
        {
            Write-Log -Message ("Ignoring -ConsumptionWindowStart '{0}' / -ConsumptionWindowEnd '{1}': both must be yyyy-MM-dd dates, start not after end. Using this run's own consumption window." -f $ConsumptionWindowStart, $ConsumptionWindowEnd) -Severity 'Warning'
        }
        $script:ConsumptionWindow = Get-ConsumptionWindow
    }

    # Direct runs check two things up front, before any inventory, collector or
    # metrics work (both in Functions/Common.Functions.ps1). Under -RunAllSubs
    # the wrapper has already checked every subscription, so neither is repeated.
    #
    # 1. The identity's roles, with or without -SkipConsumption
    #    (Test-SubscriptionRoleAccessAll). Resource Graph returns 0 rows rather
    #    than an error for a subscription the identity cannot read, so without
    #    this check such a run is exempted from the consumption check
    #    (0 resources) and finishes with an empty report. With -ResourceGroup
    #    the read verdict is for that resource group, because Reader on only
    #    that resource group is enough for such a run. -ResourceGroup without
    #    -SubscriptionID is refused by ResourceInventoryLoop, so it is not
    #    checked here. When consumption is requested the usage permission is
    #    printed too, for information. A subscription that is not readable is
    #    skipped: listed with the reason right after the check and again at
    #    the end of the run, left out of the consumption check, and its
    #    resources are left out of the inventory. When none is readable (for
    #    example the one -SubscriptionID names) the run stops with exit 1, and
    #    so does a run over every visible subscription that sees none.
    # 2. Consumption: unless -SkipConsumption, every in-scope subscription must
    #    return usage values (Invoke-ConsumptionDataCheck) for the run's
    #    window. With -ResourceGroup only that resource group's usage rows
    #    count, the rows the consumption phase keeps for such a run. The role
    #    check records are passed in: a subscription with no usage above zero
    #    passes with a warning (NoUsage, listed again at the end of the run)
    #    only when both role-check answers grant the usage permission at the
    #    subscription or above. On a refusal the role check's usage verdict is
    #    printed with the fix.
    if (-not $RunAllSubs.IsPresent)
    {
        $AccessProbed = @()
        $ConsumptionCheckScope = if (![string]::IsNullOrEmpty($SubscriptionID))
        {
            $Match = @($Global:Subscriptions | Where-Object { $_.id -eq $SubscriptionID })
            if ($Match.Count -gt 0) { $Match } else { @([pscustomobject]@{ Id = $SubscriptionID; Name = $SubscriptionID }) }
        }
        else
        {
            @($Global:Subscriptions)
        }

        if (@($ConsumptionCheckScope).Count -eq 0 -and [string]::IsNullOrEmpty($ResourceGroup))
        {
            # No subscription in scope: Resource Graph would return no rows and the run would
            # end with an empty report, so stop as for no readable subscription.
            Write-Host '  No subscription is visible to the signed-in identity. Stopping before any work. Sign in with an identity that has Reader on a subscription of this tenant, then re-run.' -ForegroundColor Red
            # Not a plain exit: a call given up earlier can keep this process open (see Exit-RdaProcess).
            Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
        }

        if (@($ConsumptionCheckScope).Count -gt 0 -and ([string]::IsNullOrEmpty($ResourceGroup) -or ![string]::IsNullOrEmpty($SubscriptionID)))
        {
            if ([string]::IsNullOrEmpty($ResourceGroup))
            {
                Write-Host ("Verifying subscription access up front for {0} subscription(s)..." -f @($ConsumptionCheckScope).Count) -ForegroundColor Cyan
            }
            else
            {
                Write-Host ("Verifying access to resource group '{0}' up front..." -f $ResourceGroup) -ForegroundColor Cyan
            }
            $AccessProbed = @(Test-SubscriptionRoleAccessAll -Subscriptions $ConsumptionCheckScope -ResourceGroup $ResourceGroup -IncludeUsage:(-not $SkipConsumption.IsPresent))
            if (Test-RdaNetworkDown)
            {
                Write-Log -Message (Get-RdaUpFrontNetworkStopLine) -Severity 'Error'
                Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
            }
            $AccessDecision = Resolve-AccessPreflight -Probed $AccessProbed
            Write-AccessPreflightReport -Decision $AccessDecision -ScopeCount @($ConsumptionCheckScope).Count -ResourceGroup $ResourceGroup
            if ($AccessDecision.ShouldBlock)
            {
                # Not a plain exit: a call given up earlier in the run can still wait
                # and keep this process open (see Exit-RdaProcess).
                Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
            }
            if ($AccessDecision.Inaccessible.Count -gt 0)
            {
                $script:AccessSkipped = $AccessDecision
                $ConsumptionCheckScope = @($ConsumptionCheckScope | Where-Object { $AccessDecision.InaccessibleIds -notcontains [string]$_.Id })
                $Global:Subscriptions = @($Global:Subscriptions | Where-Object { $AccessDecision.InaccessibleIds -notcontains [string]$_.Id })
            }
        }

        if (-not $SkipConsumption.IsPresent)
        {
            $ConsumptionCheck = Invoke-ConsumptionDataCheck -Subscriptions $ConsumptionCheckScope -RoleCheck $AccessProbed -Window $script:ConsumptionWindow -ResourceGroup $ResourceGroup
            if (Test-RdaNetworkDown)
            {
                Write-Log -Message (Get-RdaUpFrontNetworkStopLine) -Severity 'Error'
                Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
            }
            Write-ConsumptionDataCheckReport -Result $ConsumptionCheck
            Write-UsageRoleReport -ConsumptionResult $ConsumptionCheck -RoleCheck $AccessProbed
            if ($ConsumptionCheck.ShouldBlock)
            {
                Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
            }
            $script:ConsumptionCheckResult = $ConsumptionCheck
            Write-MarketplaceRightReport -Subscriptions $ConsumptionCheckScope -Window $script:ConsumptionWindow
        }

        # -UseBatchMetrics only: offer once to register the Microsoft.Insights
        # resource provider where it is missing (see Run-AllSubscriptions.ps1;
        # under -RunAllSubs the wrapper has asked already).
        if ($UseBatchMetrics.IsPresent -and -not $SkipMetrics.IsPresent -and @($ConsumptionCheckScope).Count -gt 0)
        {
            # Script scope: this runs inside RunInventorySetup, and the metrics phase
            # (another function) must see the list.
            $script:MetricsBatchPerCallSubscriptionIds = @((Invoke-RdaInsightsProviderPreflight -SubscriptionIds @($ConsumptionCheckScope | ForEach-Object { [string]$_.Id })).NotRegistered)
        }
    }

    ResourceInventoryLoop
    ResourceInventoryAvd

    # A run over every visible subscription queries Resource Graph tenant-wide,
    # which also returns whatever a skipped subscription's identity can partly
    # read; leave those resources out, so a skipped subscription is not half
    # reported.
    if ($null -ne $script:AccessSkipped)
    {
        $Global:Resources = @($Global:Resources | Where-Object { $script:AccessSkipped.InaccessibleIds -notcontains [string]$_.subscriptionId })
        if ($null -ne $script:NetworkTokenRows)
        {
            $script:NetworkTokenRows = @($script:NetworkTokenRows | Where-Object { $script:AccessSkipped.InaccessibleIds -notcontains [string]$_.subscriptionId })
        }
    }

    $Global:ResourceCount = @($Global:Resources).Count

    $CountMessage = Get-RdaResourceCountMessage -Collected $Global:ResourceCount -Skipped $Global:SkippedResourceCount -SkippedByType $Global:SkippedResourceTypes
    if ($CountMessage.Kind -eq 'Empty') { Write-Log -Message 'Resources collected: 0' -Severity 'Info' }
    else { Write-Log -Message $CountMessage.Text -Severity 'Success' }

    if ($Obfuscate.IsPresent)
    {
        $SubLookup = $Global:ObfuscationSubscriptionTokens
        $RgLookup = $Global:ObfuscationResourceGroupTokens

        if (-not [string]::IsNullOrEmpty($ObfuscationDictionary))
        {
            $SeedDictionary = Get-Content -LiteralPath $ObfuscationDictionary -Raw | ConvertFrom-Json

            if ($null -ne $SeedDictionary.ResourceIdMap)
            {
                # Ids are looked up ignoring case, so two seeded entries for one
                # real id in two casings (an older build's dictionary) become
                # one: say so now, before a recovery merge meets it. (Not of an
                # entry that kept the name '$system', nor of one real id in one
                # casing with an id of the right shape and one of another shape:
                # a merged dictionary holds an older bundle's form beside the
                # form this build writes, which is the one kept.)
                $SeedCaseTwice = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                # Real id -> its text in the entry that is kept.
                $SeedKeptText = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($SeedProp in $SeedDictionary.ResourceIdMap.PSObject.Properties)
                {
                    if ($ResourceIdDictionary.ContainsKey($SeedProp.Value) -and $ResourceIdDictionary[$SeedProp.Value] -cne $SeedProp.Name)
                    {
                        $KeptGood = Test-ObfuscatedIdShape -RealId $SeedProp.Value -MaskedId $ResourceIdDictionary[$SeedProp.Value]
                        $NextGood = Test-ObfuscatedIdShape -RealId $SeedProp.Value -MaskedId $SeedProp.Name
                        $TwoForms = $KeptGood -ne $NextGood -and [string]$SeedProp.Value -ceq $SeedKeptText[$SeedProp.Value]
                        if (-not $TwoForms -and -not (Test-ObfuscatedIdKeepsSystem -RealId $SeedProp.Value -MaskedId $SeedProp.Name) -and -not (Test-ObfuscatedIdKeepsSystem -RealId $SeedProp.Value -MaskedId $ResourceIdDictionary[$SeedProp.Value])) { [void]$SeedCaseTwice.Add([string]$SeedProp.Value) }
                        # Of two, keep one of the right shape if there is one.
                        if ($KeptGood -and -not $NextGood) { continue }
                    }
                    $ResourceIdDictionary[$SeedProp.Value] = $SeedProp.Name
                    $SeedKeptText[$SeedProp.Value] = [string]$SeedProp.Value
                }
                if ($SeedCaseTwice.Count -gt 0)
                {
                    Write-Log -Message ("Obfuscation dictionary: it gives {0} resource(s) two masked ids by case (an older build's file); only one can be kept for each. A recovery merge (Merge-RecoveryData) of a later bundle with this run's could then give such a resource two ids: collect the gap bundle on this build, then run the recovery with that bundle's ObfuscationDictionary_*.json." -f $SeedCaseTwice.Count) -Severity 'Warning'
                }
            }
            if ($null -ne $SeedDictionary.ResourceNameMap)
            {
                foreach ($SeedProp in $SeedDictionary.ResourceNameMap.PSObject.Properties) { $ResourceNameDictionary[$SeedProp.Value] = $SeedProp.Name }
            }
            if ($null -ne $SeedDictionary.TagMap)
            {
                foreach ($SeedProp in $SeedDictionary.TagMap.PSObject.Properties) { $Global:TagValueDictionary[$SeedProp.Value] = $SeedProp.Name }
            }
            if ($null -ne $SeedDictionary.FreeTextMap)
            {
                foreach ($SeedProp in $SeedDictionary.FreeTextMap.PSObject.Properties) { $Global:FreeTextDictionary[$SeedProp.Value] = $SeedProp.Name }
            }
            # The seed's SubscriptionNameMap (token -> display name) is not read
            # for tokens: a display name can belong to two subscriptions, or to
            # another one after a rename. A subscription's token comes from the
            # seeded ids of that subscription id (the seed check below); one
            # with no seeded id gets a new token, and has no seeded id to join.
            if ($null -ne $SeedDictionary.ResourceGroupMap)
            {
                foreach ($SeedProp in $SeedDictionary.ResourceGroupMap.PSObject.Properties)
                {
                    if ($SeedProp.Value -match '(?i)/resourcegroups/([^/]+)') { $RgLookup[$Matches[1]] = $SeedProp.Name }
                }
            }

            Write-Log -Message ("Obfuscation dictionary seeded from '{0}': {1} id, {2} name, {3} resource-group, {4} tag, {5} free-text mappings preloaded; matching real values will reuse their existing tokens (subscription tokens come from the seeded ids, checked below)." -f $ObfuscationDictionary, @($ResourceIdDictionary.Keys).Count, @($ResourceNameDictionary.Keys).Count, @($RgLookup.Keys).Count, @($Global:TagValueDictionary.Keys).Count, @($Global:FreeTextDictionary.Keys).Count) -Severity 'Info'
            # The parsed seed file is not needed past here: free it before the
            # token loop (a recovery run's seed can hold every id of a tenant).
            $SeedDictionary = $null
            $SeedProp = $null
        }

        $SubIndex = Get-ObfuscationSubscriptionIndex

        # The seed's ids, checked once here, so every place that reuses a
        # seeded id (the token loop, the collector rows, consumption, metrics)
        # and the dictionary file this run writes see only good ones:
        # - an id of another shape (Test-ObfuscatedIdShape: an older
        #   dictionary's child id with a real parent name, a flat token, the
        #   metric step's old sub_/rg_ tokens) is dropped, and masked again
        #   wherever this run meets its resource. One whose only fault is a
        #   name '$system' left as written (Test-ObfuscatedIdKeepsSystem) is
        #   dropped too, and its other token slots are read as a good id's;
        # - every token slot of the good ids (the subscription, the resource
        #   group, each parent and the resource's own name) wins over the
        #   seed's maps, so seeded and new rows share one token per
        #   subscription, group and parent;
        # - a subscription, group or parent that the good ids give two tokens
        #   (a seed written before this check) has every id that holds it
        #   dropped, and gets one new token. The dictionary this run writes is
        #   then consistent, so the next seeded run keeps every id: no repeat;
        # - a token that the seed gives two real subscriptions, groups or
        #   resources (in any slots) is the same: kept for none, every id
        #   holding it dropped. A SQL VM and its VM count as one resource.
        if (-not [string]::IsNullOrEmpty($ObfuscationDictionary))
        {
            # The seed's maps first: a group or name token that is not of its
            # slot's form (the metric step's old rg_ tokens, say) is not kept,
            # so no id is built from it again. (Subscription tokens come only
            # from good seeded ids, checked below.)
            $SeedGuid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
            foreach ($K in @($RgLookup.Keys)) { if ([string]$RgLookup[$K] -cnotmatch ('^(prod|nonprod)_(mc_)?' + $SeedGuid + '$')) { [void]$RgLookup.Remove($K) } }
            foreach ($K in @($ResourceNameDictionary.Keys)) { if ([string]$ResourceNameDictionary[$K] -cnotmatch ('^(prod|nonprod)_(databricks_|aks_|vmss_)?' + $SeedGuid + '$')) { [void]$ResourceNameDictionary.Remove($K) } }
            $SeedSlotTokens = @{}
            $SeedSlotsOf = @{}
            $SeedSubTokenIds = @{}
            # Each token stands for one real subscription, group or resource:
            # token -> the '<kind>|<real>' values it is given, from the seed's
            # maps and the good ids' slots. A token given to two (a hand-merged
            # seed, or one token in a subscription and a group slot) would give
            # two resources one masked id. A SQL VM's id is its VM's id with
            # the provider swapped, and the two share one name token on
            # purpose, so a SQL VM path counts as its VM's path here.
            # (Inline, not a helper: this runs once per slot of every seeded id.)
            $SeedTokenReals = @{}
            foreach ($K in @($RgLookup.Keys))
            {
                $T = [string]$RgLookup[$K]
                if (-not $SeedTokenReals.ContainsKey($T)) { $SeedTokenReals[$T] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase) }
                [void]$SeedTokenReals[$T].Add('rg|' + [string]$K)
            }
            foreach ($K in @($ResourceNameDictionary.Keys))
            {
                $T = [string]$ResourceNameDictionary[$K]
                if (-not $SeedTokenReals.ContainsKey($T)) { $SeedTokenReals[$T] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase) }
                [void]$SeedTokenReals[$T].Add('name|' + ([string]$K -replace '(?i)/providers/microsoft\.sqlvirtualmachine/sqlvirtualmachines/', '/providers/microsoft.compute/virtualmachines/'))
            }
            $SeedDropped = 0
            foreach ($SeedRealId in @($ResourceIdDictionary.Keys))
            {
                $SeedMasked = $ResourceIdDictionary[$SeedRealId]
                # A real id that does not read as a resource id has one flat
                # token (not changed here); a seeded flat token of that form is
                # kept as it is, so it stays the same across seeded runs. Any
                # other value (empty, plain text, a path that an older version
                # wrote for it) is not kept.
                if (-not (Test-RdaIdPathMaskable -ResourceId $SeedRealId))
                {
                    if ([string]$SeedMasked -cnotmatch ('^(prod|nonprod)_' + $SeedGuid + '$'))
                    {
                        [void]$ResourceIdDictionary.Remove($SeedRealId)
                        $SeedDropped++
                    }
                    continue
                }
                if (-not (Test-ObfuscatedIdShape -RealId $SeedRealId -MaskedId $SeedMasked))
                {
                    [void]$ResourceIdDictionary.Remove($SeedRealId)
                    $SeedDropped++
                    if (-not (Test-ObfuscatedIdKeepsSystem -RealId $SeedRealId -MaskedId $SeedMasked)) { continue }
                }
                # The id's token slots: kind, the real value the token stands
                # for (subscription name, group name, or the real id up to
                # that name, as Get-ObfuscatedResourceId keys it) and token.
                $RealParts = $SeedRealId.Split('/')
                $MaskedParts = $SeedMasked.Split('/')
                $Slots = [System.Collections.Generic.List[object]]::new()
                if ($RealParts[1] -ieq 'subscriptions')
                {
                    # Keyed by subscription id, as Get-ObfuscatedResourceId keys it.
                    $Slots.Add([pscustomobject]@{ Kind = 'sub'; Real = $RealParts[2]; Token = $MaskedParts[2] })
                    $i = 3
                }
                else { $i = 1 }
                while ($i + 1 -lt $RealParts.Count)
                {
                    $Next = $RealParts[$i + 1]
                    # A name left as written is no token.
                    if ($MaskedParts[$i + 1] -ieq '$system') { $i += 2; continue }
                    if ($i -eq 3 -and $RealParts[1] -ieq 'subscriptions' -and $RealParts[$i] -ieq 'resourcegroups' -and $Next -ne '') { $Slots.Add([pscustomobject]@{ Kind = 'rg'; Real = $Next; Token = $MaskedParts[$i + 1] }) }
                    elseif (-not ($RealParts[$i] -ieq 'providers' -or [string]::IsNullOrEmpty($Next))) { $Slots.Add([pscustomobject]@{ Kind = 'name'; Real = ($RealParts[0..($i + 1)] -join '/'); Token = $MaskedParts[$i + 1] }) }
                    $i += 2
                }
                $SeedSlotsOf[$SeedRealId] = $Slots
                foreach ($Slot in $Slots)
                {
                    $SlotKey = $Slot.Kind + '|' + $Slot.Real.ToLowerInvariant()
                    if (-not $SeedSlotTokens.ContainsKey($SlotKey)) { $SeedSlotTokens[$SlotKey] = @{} }
                    $SeedSlotTokens[$SlotKey][$Slot.Token] = $true
                    $T = [string]$Slot.Token
                    if (-not $SeedTokenReals.ContainsKey($T)) { $SeedTokenReals[$T] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase) }
                    $SlotReal = if ($Slot.Kind -eq 'name') { [string]$Slot.Real -replace '(?i)/providers/microsoft\.sqlvirtualmachine/sqlvirtualmachines/', '/providers/microsoft.compute/virtualmachines/' } else { [string]$Slot.Real }
                    [void]$SeedTokenReals[$T].Add($Slot.Kind + '|' + $SlotReal)
                    # A subscription token is one subscription's: a seed from
                    # before tokens were keyed by id can give two subscriptions
                    # with one display name the same token.
                    if ($Slot.Kind -eq 'sub')
                    {
                        if (-not $SeedSubTokenIds.ContainsKey($Slot.Token)) { $SeedSubTokenIds[$Slot.Token] = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase) }
                        [void]$SeedSubTokenIds[$Slot.Token].Add($Slot.Real)
                    }
                }
            }
            foreach ($SeedRealId in @($SeedSlotsOf.Keys))
            {
                $Conflict = $false
                foreach ($Slot in $SeedSlotsOf[$SeedRealId])
                {
                    if ($SeedSlotTokens[$Slot.Kind + '|' + $Slot.Real.ToLowerInvariant()].Count -gt 1) { $Conflict = $true; break }
                    if ($Slot.Kind -eq 'sub' -and $SeedSubTokenIds[$Slot.Token].Count -gt 1) { $Conflict = $true; break }
                    if ($SeedTokenReals[[string]$Slot.Token].Count -gt 1) { $Conflict = $true; break }
                }
                if ($Conflict)
                {
                    # An id dropped above is counted there.
                    if ($ResourceIdDictionary.Remove($SeedRealId)) { $SeedDropped++ }
                    continue
                }
                foreach ($Slot in $SeedSlotsOf[$SeedRealId])
                {
                    switch ($Slot.Kind)
                    {
                        # The id's own subscription and group entries too, so a
                        # row or metric that reuses this seeded id outside the
                        # token loop gets the fields of its own path.
                        'sub' { $SubLookup[$Slot.Real] = $Slot.Token; $ResourceSubscriptionDictionary[$SeedRealId] = $Slot.Token }
                        'rg' { $RgLookup[$Slot.Real] = $Slot.Token; $ResourceResourceGroupDictionary[$SeedRealId] = $Slot.Token }
                        'name' { $ResourceNameDictionary[$Slot.Real] = $Slot.Token }
                    }
                }
            }
            # A slot with two tokens starts again with no token at all.
            foreach ($SlotKey in @($SeedSlotTokens.Keys))
            {
                if ($SeedSlotTokens[$SlotKey].Count -le 1) { continue }
                $Kind, $Real = $SlotKey.Split('|', 2)
                switch ($Kind)
                {
                    'rg' { foreach ($K in @($RgLookup.Keys)) { if ($K -ieq $Real) { [void]$RgLookup.Remove($K) } } }
                    'name' { [void]$ResourceNameDictionary.Remove($Real) }
                }
            }
            # A token given to two reals is kept for none of them.
            $SharedTokens = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($T in @($SeedTokenReals.Keys)) { if ($SeedTokenReals[$T].Count -gt 1) { [void]$SharedTokens.Add($T) } }
            if ($SharedTokens.Count -gt 0)
            {
                foreach ($K in @($RgLookup.Keys)) { if ($SharedTokens.Contains([string]$RgLookup[$K])) { [void]$RgLookup.Remove($K) } }
                foreach ($K in @($ResourceNameDictionary.Keys)) { if ($SharedTokens.Contains([string]$ResourceNameDictionary[$K])) { [void]$ResourceNameDictionary.Remove($K) } }
            }
            Write-Log -Message ("Obfuscation dictionary: {0} subscription token(s) kept from the seeded ids." -f @($SubLookup.Keys).Count) -Severity 'Info'
            if ($SeedDropped -gt 0)
            {
                Write-Log -Message ("Obfuscation dictionary: {0} seeded id(s) of another shape, or holding a subscription, resource group or parent with two tokens, or a token two subscriptions, groups or resources share, were not kept; their resources get new masked ids this run." -f $SeedDropped) -Severity 'Warning'
            }
            # The slot index is only for this check: free it before the token loop.
            $SeedSlotsOf = $null
            $SeedSlotTokens = $null
            $SeedSubTokenIds = $null
            $SeedTokenReals = $null
            $SharedTokens = $null
        }

        # The pull's rows, then the skipped network rows of the id query
        # (ResourceInventoryLoop), so those keep the tokens and dictionary
        # entries they had when the pull held them. Only this loop reads them.
        $TokenLoopRows = $Global:Resources
        if ($null -ne $script:NetworkTokenRows -and $script:NetworkTokenRows.Count -gt 0)
        {
            $TokenLoopRows = @(@($Global:Resources) + $script:NetworkTokenRows)
        }

        # The screen and the logs use the tokens of the report: the subscriptions' before
        # the rows are masked, the groups' and resources' once they have one.
        Sync-RdaMaskedSubscription -Lookup $SubLookup -Subscriptions @($Global:Subscriptions)
        Sync-RdaMaskedGroup -Lookup $RgLookup -SubscriptionID $SubscriptionID
        Add-RdaObfuscationToken -Rows $TokenLoopRows -SubscriptionIndex $SubIndex
        $TokenLoopRows = $null
        $MaskedScreen = Get-RdaMaskedScreen
        if ($null -ne $MaskedScreen) { $MaskedScreen.SetResources($ResourceNameDictionary, $RgLookup) }
    }
    # The id query's rows are not needed past the token loop.
    $script:NetworkTokenRows = $null
}

function ExecuteInventoryProcessing()
{
    function InitializeInventoryProcessing()
    {
        $Global:ZipOutputFile = ($DefaultPath + $Global:ReportName + "_" + $CurrentDateTime + ".zip")
        $Global:HtmlFile = ($DefaultPath + $Global:ReportName + "_" + $CurrentDateTime + ".html")
        $Global:AllResourceFile = ($DefaultPath + "Full_" + $Global:ReportName + "_" + $CurrentDateTime + ".json")
        $Global:JsonFile = ($DefaultPath + "Inventory_" + $Global:ReportName + "_" + $CurrentDateTime + ".json")
        $Global:MetricsJsonFile = ($DefaultPath + "Metrics_" + $Global:ReportName + "_" + $CurrentDateTime + ".json")
        $Global:ConsumptionFileCsv = ($DefaultPath + "Consumption_" + $Global:ReportName + "_" + $CurrentDateTime + ".csv")

        if ($RunAllSubs.IsPresent)
        {
            $ErrorLogDir = Split-Path -Path ($Global:DefaultPath.TrimEnd([IO.Path]::DirectorySeparatorChar, '/', '\')) -Parent
            # The id, or in a -Obfuscate run its token's: a file name is read as a log line is.
            $ErrorLogSubTag = if (![string]::IsNullOrEmpty($SubscriptionID)) { Protect-RdaText -Text $SubscriptionID } else { $Global:CurrentDateTime }
            $Global:ErrorLogFile = (Join-Path $ErrorLogDir ("ErrorLog_" + $Global:ReportName + "_" + $Global:CurrentDateTime + "_" + $ErrorLogSubTag + ".log"))
        }
        else
        {
            $Global:ErrorLogFile = ($DefaultPath + "ErrorLog_" + $Global:ReportName + "_" + $CurrentDateTime + ".log")
        }

        if ($RunAllSubs.IsPresent)
        {
            $DebugLogDir = Split-Path -Path ($Global:DefaultPath.TrimEnd([IO.Path]::DirectorySeparatorChar, '/', '\')) -Parent
            $DebugLogSubTag = if (![string]::IsNullOrEmpty($SubscriptionID)) { Protect-RdaText -Text $SubscriptionID } else { $Global:CurrentDateTime }
            $Global:DebugLogFile = (Join-Path $DebugLogDir ("DebugLog_" + $Global:ReportName + "_" + $Global:CurrentDateTime + "_" + $DebugLogSubTag + ".log"))
        }
        else
        {
            $Global:DebugLogFile = ($DefaultPath + "DebugLog_" + $Global:ReportName + "_" + $CurrentDateTime + ".log")
        }

        Write-Log -Message ('Report HTML File: {0}' -f $Global:HtmlFile) -Severity 'Info'
    }

    function Test-DataPlaneAuthReady([string]$Phase)
    {
        # 'Ok' (a token), 'Unanswered' (no answer within the time limit, or the
        # network did not carry the check, after the waits of the bounded call) or
        # 'Refused' (no context, an error, or no token).
        $TokenCheck = {
            $Ctx = $null
            try { $Ctx = Get-AzContext -ErrorAction Stop } catch { return 'Refused' }
            if ($null -eq $Ctx -or $null -eq $Ctx.Account) { return 'Refused' }
            try
            {
                $Tok = Invoke-RdaBoundedAzCall -CommandName 'Get-AzAccessToken' -Parameters @{ WarningAction = 'SilentlyContinue' } -Activity 'a token check' -HostUri (Get-RdaSignInUri)
                if ($null -ne $Tok -and -not [string]::IsNullOrWhiteSpace($Tok.Token)) { return 'Ok' }
                return 'Refused'
            }
            catch
            {
                if ((Test-RdaBoundedTimeout -Exception $_.Exception) -or (Test-RdaNetworkFailure -Exception $_.Exception)) { return 'Unanswered' }
                return 'Refused'
            }
        }
        $TokenOk = { (& $TokenCheck) -eq 'Ok' }
        # A token check that got no answer while Azure itself still answered: no
        # reconnect is made, since a sign-in asks the same sign-in address and has no
        # time limit. In a direct run: true, as for the network stop below, so the
        # phase goes on, and its own calls have their time limits and the network
        # wait. Under -RunAllSubs: false, so the phase is skipped, as for any token
        # check that gives no token there (the wrapper signs in, never this script).
        $StopForNoAnswer = {
            if ($RunAllSubs.IsPresent)
            {
                Write-Log -Message ("{0}: the token check got no answer in time; running under -RunAllSubs (Run-AllSubscriptions.ps1), which signs in once before it collects, so no reconnect is made and {0} data is not collected for this subscription." -f [string]($Phase)) -Severity 'Error'
                return $false
            }
            Write-Log -Message ("{0}: the token check got no answer in time; no reconnect is made, since a sign-in would wait on the same sign-in address with no time limit." -f [string]($Phase)) -Severity 'Warning'
            return $true
        }

        # Once the network wait has given up (Test-RdaNetworkDown, before the token
        # check or during it), no token check and no reconnect are made:
        # Connect-AzAccount has no time limit and would wait on the same lost network.
        # True, so the phase goes on to its own network stop, which sends nothing and
        # records its data as not collected because Azure could not be reached.
        $FirstCheck = if (Test-RdaNetworkDown) { $null } else { & $TokenCheck }
        if ($FirstCheck -eq 'Ok') { return $true }
        if (Test-RdaNetworkDown)
        {
            Write-Log -Message ("{0}: Azure could not be reached for the whole network wait earlier in this run; no token check or reconnect is made." -f [string]($Phase)) -Severity 'Warning'
            return $true
        }
        if ($FirstCheck -eq 'Unanswered') { return (& $StopForNoAnswer) }

        Write-Log -Message ("{0}: no usable Azure context/token detected; attempting one reconnect before collecting {0} data." -f $Phase) -Severity 'Warning'

        # At most one reconnect per run, whatever the identity: after it,
        # later phases are skipped without trying again. A user is never
        # prompted a second time in a run, and only for the run's tenant.
        if ($script:RdaReconnectTried)
        {
            Write-Log -Message ("{0}: the one reconnect of this run was already made; not trying again. Re-authenticate (Connect-AzAccount), then re-run." -f $Phase) -Severity 'Error'
            return $false
        }
        $RunTenant = if ($TenantID) { $TenantID } else { $script:RdaRunTenant }
        # The kind of the silent token check for the run's tenant, read below.
        $RunTenantKind = $null

        try
        {
            # A service principal or managed identity reconnect needs no person: it
            # runs with its time limit and the network wait, as the first sign-in
            # does (Invoke-RdaUnattendedSignIn).
            if ($Appid -and $Secret -and $TenantID)
            {
                $script:RdaReconnectTried = $true
                Write-Log -Message ("{0}: reconnecting via Service Principal." -f $Phase) -Severity 'Info'
                $Credential = New-Object System.Management.Automation.PSCredential($Appid, $Secret)
                Invoke-RdaUnattendedSignIn -Parameters @{ ServicePrincipal = $true; Credential = $Credential; Tenant = $TenantID; Scope = 'Process' } -Activity 'the service principal reconnect'
            }
            elseif ($UseManagedIdentity.IsPresent)
            {
                # Never a user sign-in for a managed identity run.
                $script:RdaReconnectTried = $true
                Write-Log -Message ("{0}: reconnecting with the managed identity." -f $Phase) -Severity 'Info'
                $MiArgs = @{ Identity = $true; Scope = 'Process' }
                if ($TenantID) { $MiArgs['Tenant'] = $TenantID }
                Invoke-RdaUnattendedSignIn -Parameters $MiArgs -Activity 'the managed identity reconnect'
                if (& $TokenOk) { return $true }
                Write-Log -Message ("{0}: the managed identity reconnect did not give a usable token. Check that this machine has a managed identity with access to the tenant, then re-run." -f $Phase) -Severity 'Error'
                return $false
            }
            elseif ($RunAllSubs.IsPresent)
            {
                # Under Run-AllSubscriptions.ps1 the advice names only what that
                # command takes: it has no service principal options.
                Write-Log -Message ("{0}: running under -RunAllSubs (Run-AllSubscriptions.ps1), which signs in once before it collects, so no sign-in is made here. Sign in again (Connect-AzAccount{1}), then re-run." -f $Phase, $(if ($RunTenant) { " -Tenant $RunTenant" })) -Severity 'Error'
                return $false
            }
            elseif ($RunTenant -and ($RunTenantKind = (Get-AzPsTokenProbe -Tenant $RunTenant).Kind) -eq 'Ok')
            {
                # The sign-in still reaches the run's tenant without a prompt:
                # point this process back at it.
                $script:RdaReconnectTried = $true
                Write-Log -Message ("{0}: switching this process back to tenant {1} with the same sign-in." -f $Phase, $RunTenant) -Severity 'Info'
                $null = Invoke-RdaBoundedAzCall -CommandName 'Set-AzContext' -Parameters @{ Tenant = $RunTenant; Scope = 'Process' } -ChangesProcessContext -Activity 'a switch to the tenant' -HostUri (Get-RdaSignInUri)
            }
            elseif ($RunTenantKind -eq 'Unanswered') { return (& $StopForNoAnswer) }
            elseif ($script:RdaUserSignInMade)
            {
                Write-Log -Message ("{0}: reconnecting would prompt a second time in this run; not prompting again. Re-authenticate (Connect-AzAccount{1}), then re-run." -f $Phase, $(if ($RunTenant) { " -Tenant $RunTenant" })) -Severity 'Error'
                return $false
            }
            elseif (-not (Test-RdaInteractiveSession))
            {
                Write-Log -Message ("{0}: no usable Azure context and no interactive console to prompt for login (non-interactive session). Authenticate before the run (Connect-AzAccount) or supply -Appid/-Secret/-TenantID, then re-run." -f $Phase) -Severity 'Error'
                return $false
            }
            else
            {
                $script:RdaReconnectTried = $true
                $script:RdaUserSignInMade = $true
                $SignInArgs = @{}
                if ($RunTenant) { $SignInArgs.Tenant = $RunTenant }
                if ($DeviceLogin.IsPresent)
                {
                    Write-Log -Message ("{0}: reconnecting via device login." -f $Phase) -Severity 'Info'
                    $SignInArgs.UseDeviceAuthentication = $true
                }
                else { Write-Log -Message ("{0}: reconnecting: a sign-in window opens (on Windows the Windows sign-in window, or the browser when Web Account Manager is turned off; elsewhere the browser); sign in there." -f $Phase) -Severity 'Info' }
                Invoke-RdaPersonSignIn -Parameters $SignInArgs
            }
        }
        catch
        {
            # The network wait gave up during the reconnect: as above, the phase goes
            # on to its own network stop.
            if (Test-RdaNetworkDown)
            {
                Write-Log -Message ("{0}: Azure could not be reached for the whole network wait during the reconnect; no other reconnect is made." -f [string]($Phase)) -Severity 'Warning'
                return $true
            }
            Write-Log -Message ("{0}: reconnect attempt failed: {1}" -f $Phase, $_.Exception.Message) -Severity 'Error'
            return $false
        }

        return (& $TokenOk)
    }

    # The name of the report folder this run writes to (the last part of
    # $Global:DefaultPath), or $null before it is set. Failure entries carry
    # it, so the wrapper's main summary marks the row of that report.
    function Get-ReportFolderName
    {
        if ($Global:DefaultPath) { return (Split-Path -Path ($Global:DefaultPath.TrimEnd([IO.Path]::DirectorySeparatorChar, '/', '\')) -Leaf) }
        return $null
    }

    function CreateMetricsJob()
    {
        Write-Log -Message ('Checking if Metrics Job Should be Run.') -Severity 'Info'

        if (!$SkipMetrics.IsPresent)
        {
            if (-not (Test-DataPlaneAuthReady -Phase 'Metrics'))
            {
                # Under -RunAllSubs only what Run-AllSubscriptions.ps1 takes: no
                # service principal options.
                Write-Log -Message ('Metrics: SKIPPED - could not establish a usable Azure context/token after one reconnect attempt. Metrics were requested (no -SkipMetrics) but cannot be collected. Re-authenticate (Connect-AzAccount){0}, then re-run. The rest of the inventory will continue.' -f $(if ($RunAllSubs.IsPresent) { '' } else { ' or pass -Appid/-Secret/-TenantID' })) -Severity 'Error'

                $Global:AzMetrics = New-Object PSObject
                $Global:AzMetrics | Add-Member -MemberType NoteProperty -Name Metrics -Value NotSet
                $Global:AzMetrics.Metrics = [System.Collections.Concurrent.ConcurrentBag[psobject]]::new()

                if ($null -eq $Global:MetricsFailedSubs) { $Global:MetricsFailedSubs = @() }
                $MetricsSkipMsg = 'Metrics phase skipped: no usable Azure context/token after one reconnect attempt.'
                # The report folder this run writes to, as the consumption phase records it,
                # so the wrapper's main summary marks that report's row.
                $MetricsReportFolder = Get-ReportFolderName
                $AffectedSubs = @(
                    if (![string]::IsNullOrEmpty($SubscriptionID))
                    {
                        $Global:Subscriptions | Where-Object { $_.id -eq $SubscriptionID }
                    }
                    else
                    {
                        $Global:Subscriptions
                    }
                )
                if ($AffectedSubs.Count -eq 0)
                {
                    $IdLabel = if (![string]::IsNullOrEmpty($SubscriptionID)) { $SubscriptionID } else { '(unknown)' }
                    $Global:MetricsFailedSubs += [pscustomobject]@{ Name = '(subscription)'; Id = $IdLabel; Message = $MetricsSkipMsg; ReportFolder = $MetricsReportFolder }
                }
                else
                {
                    foreach ($asub in $AffectedSubs)
                    {
                        $Global:MetricsFailedSubs += [pscustomobject]@{ Name = $asub.Name; Id = $asub.Id; Message = $MetricsSkipMsg; ReportFolder = $MetricsReportFolder }
                    }
                }
                return
            }

            Write-Log -Message ('Running Metrics Jobs') -Severity 'Success'

            if ($PSScriptRoot -like '*\*')
            {
                $MetricPath = Get-ChildItem -LiteralPath ($PSScriptRoot + '\Extension\Metrics.ps1') -Recurse
            }
            else
            {
                $MetricPath = Get-ChildItem -LiteralPath ($PSScriptRoot + '/Extension/Metrics.ps1') -Recurse
            }

            $MetricsFilePath = ($DefaultPath + "Metrics_" + $Global:ReportName + "_" + $CurrentDateTime + "_")

            $Global:AzMetrics = New-Object PSObject
            $Global:AzMetrics | Add-Member -MemberType NoteProperty -Name Metrics -Value NotSet
            $MetricsProgress = if (-not [string]::IsNullOrEmpty($MetricsProgressFolder)) { New-RdaMetricsProgress -Folder $MetricsProgressFolder -SubscriptionId $SubscriptionID -LookbackDays $MetricsLookbackDays -TimeLimitEnd $MetricsTimeLimitEnd } else { $null }
            # However the metrics step ends (Ctrl+C among it), what was answered
            # since its last save is saved.
            try
            {
                $Global:AzMetrics.Metrics = & $MetricPath -Subscriptions $Subscriptions -Resources $Resources -Task "Processing" -ConcurrencyLimit $ConcurrencyLimit -FilePath $MetricsFilePath -ResourceIdDictionary $(if ($Obfuscate.IsPresent) { $ResourceIdDictionary } else { $null }) -ResourceNameDictionary $(if ($Obfuscate.IsPresent) { $ResourceNameDictionary } else { $null }) -ResourceSubDictionary $(if ($Obfuscate.IsPresent) { $ResourceSubscriptionDictionary } else { $null }) -ResourceGroupDictionary $(if ($Obfuscate.IsPresent) { $ResourceResourceGroupDictionary } else { $null }) -Obfuscate $Obfuscate.IsPresent -MetricsLookbackDays $MetricsLookbackDays -UseBatchMetrics:$UseBatchMetrics.IsPresent -MetricsBatchPerCallSubscriptionIds @($MetricsBatchPerCallSubscriptionIds | Where-Object { $_ }) -MetricsProgress $MetricsProgress
            }
            finally
            {
                if ($null -ne $MetricsProgress) { Save-RdaMetricsProgress -Progress $MetricsProgress }
            }
        }
    }

    function ProcessMetricsResult()
    {
        if (!$SkipMetrics.IsPresent)
        {
            $([System.GC]::GetTotalMemory($false))
            $([System.GC]::Collect())
            $([System.GC]::GetTotalMemory($true))
        }
    }

    function GetServiceName($moduleUrl)
    {
        if ($moduleUrl -like '*Services/Analytics*')
        {
            $DirectoryService = 'Analytics'
        }

        if ($moduleUrl -like '*Services/Compute*')
        {
            $DirectoryService = 'Compute'
        }

        if ($moduleUrl -like '*Services/Containers*')
        {
            $DirectoryService = 'Containers'
        }

        if ($moduleUrl -like '*Services/Data*')
        {
            $DirectoryService = 'Data'
        }

        if ($moduleUrl -like '*Services/Infrastructure*')
        {
            $DirectoryService = 'Infrastructure'
        }

        if ($moduleUrl -like '*Services/Integration*')
        {
            $DirectoryService = 'Integration'
        }

        if ($moduleUrl -like '*Services/Networking*')
        {
            $DirectoryService = 'Networking'
        }

        if ($moduleUrl -like '*Services/Storage*')
        {
            $DirectoryService = 'Storage'
        }

        return $DirectoryService
    }

    function CreateResourceJobs()
    {
        $Global:SmaResources = New-Object PSObject

        Write-Log -Message ('Starting Service Processing Jobs.') -Severity 'Info'

        if ($PSScriptRoot -like '*\*')
        {
            $Modules = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Services') -Filter '*.ps1' -Recurse
        }
        else
        {
            $Modules = Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Services') -Filter '*.ps1' -Recurse
        }

        # The order of the sections in the inventory file. The folders keep the order Get-ChildItem gives
        # them. Inside a folder it lists by the language of the computer, so the files of each folder are
        # ordered letter by letter here.
        $ModuleFolders = @($Modules | ForEach-Object { $_.DirectoryName } | Select-Object -Unique)
        $Modules = @(foreach ($ModuleFolder in $ModuleFolders)
            {
                $ModulePaths = [string[]]@($Modules | Where-Object { $_.DirectoryName -ceq $ModuleFolder } | ForEach-Object { $_.FullName })
                [array]::Sort($ModulePaths, [System.StringComparer]::OrdinalIgnoreCase)
                $ModulePaths | ForEach-Object { [System.IO.FileInfo]::new($_) }
            })

        if ($Service -and @($Service).Count -gt 0)
        {
            $AvailableServices = @($Modules | ForEach-Object { $_.BaseName } | Sort-Object)
            # The pre-flight check picks with the same helper (AVD also picks AVDUsers).
            $ServicePick = Select-RdaServiceCollector -Names $AvailableServices -Service $Service
            $Modules = @($Modules | Where-Object { $ServicePick.Selected -contains $_.BaseName })

            # Every name must be a collector: a direct run's pre-flight and the wrapper stop on any other name
            # before they sign in, so this is the last guard (a -RunAllSubs run started by hand). It names the
            # collectors there are and exits 1 before any collector runs, where a throw would end the run with
            # the line of an unexpected error. The wrapper reads a non-zero exit as a failed subscription.
            # (Under -RunAllSubs the trap of this script takes no error: it goes on to the caller.)
            $UnmatchedServices = @($ServicePick.Unmatched)
            if (@($Modules).Count -eq 0 -or @($UnmatchedServices).Count -gt 0)
            {
                $Problem = if (@($Modules).Count -eq 0) { '-Service matched no collectors' } else { '-Service names that are no collector: [{0}]' -f ($UnmatchedServices -join ', ') }
                Write-Log -Message ("{0}. Requested: [{1}]. Available: [{2}]. The run stopped before any collector ran (exit 1)." -f $Problem, ($Service -join ', '), ($AvailableServices -join ', ')) -Severity 'Error'
                # Not a plain exit: a call given up earlier can keep this process open (see Exit-RdaProcess).
                Exit-RdaProcess -Code 1 -OwnsProcess ([bool]$DirectRunOwnsProcess)
            }

            $MatchedNames = @($Modules | ForEach-Object { $_.BaseName } | Sort-Object)
            Write-Log -Message ("-Service filter active: collecting {0} of {1} collectors: [{2}]" -f @($Modules).Count, @($AvailableServices).Count, ($MatchedNames -join ', ')) -Severity 'Info'
        }

        $Resource = $Resources | Select-Object -First $Resources.count

        $ConsecutiveCollectorFailures = 0
        $CollectorFailureCircuitBreakerThreshold = 5

        $ModuleTotal = @($Modules).Count
        $ModuleIndex = 0

        $HeartbeatSubLabel = if (![string]::IsNullOrEmpty($SubscriptionID)) { $SubscriptionID } else { '(all in-scope subscriptions)' }
        Write-Log -Message ("Service processing started for {0}: {1} collectors" -f $HeartbeatSubLabel, $ModuleTotal) -NoConsole -ToDebugLog

        foreach ($Module in $Modules)
        {
            $ModName = $Module.Name.Substring(0, $Module.Name.length - ".ps1".length)
            $ModuleIndex++

            Write-RdaProgress -Activity 'Service Processing' -CurrentItem $ModName -Index $ModuleIndex -Total $ModuleTotal -BarOnly

            Write-Log -Message ("START ({0}/{1}) {2}" -f $ModuleIndex, $ModuleTotal, $ModName) -NoConsole -ToDebugLog

            # A collector that wrote its rows but could not read some of them for a passing reason (its retries
            # spent on throttling, a timeout, a server error or a partial answer; Services/Compute/AVDUsers.ps1) adds one line here,
            # read through its caller's scope. Its rows are kept, and it counts as a failed collector with
            # Incomplete set, which keeps the subscription on the wrapper's retry list (Get-IncompleteDataReason).
            $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
            try
            {
                # The run's SilentlyContinue preference (top of this file) writes nothing for an error that does
                # not stop a collector, such as a cmdlet that finds nothing or a Write-Error, so the rows it could
                # not make would go missing with no line. The collector runs with Continue, and its error stream
                # is merged into its output (2>&1) and taken out of it here: each such error is a reason it is
                # partly collected (below). Errors it hides itself (-ErrorAction SilentlyContinue or Ignore, or
                # its own try/catch) stay hidden, and an error that stops it still reaches the catch below.
                # https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_preference_variables
                # https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_redirection
                $CollectorOutput = & {
                    $ErrorActionPreference = 'Continue'
                    & $Module -Sub $Subscriptions -Resources $Resource -Task "Processing" -ResourceIdDictionary $(if ($Obfuscate.IsPresent) { $ResourceIdDictionary } else { $null })
                } 2>&1
                $CollectorErrors = @($CollectorOutput | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
                # With no such error the output is the collector's, as it returned it.
                if ($CollectorErrors.Count -eq 0) { $Result = $CollectorOutput }
                else
                {
                    $Result = @($CollectorOutput | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] })
                    if ($Result.Count -eq 0) { $Result = $null }
                }
                $CollectorOutput = $null
                $ConsecutiveCollectorFailures = 0

                Write-Log -Message ("DONE  ({0}/{1}) {2}" -f $ModuleIndex, $ModuleTotal, $ModName) -NoConsole -ToDebugLog

                $CollectorFacts = ''
                if ($CollectorErrors.Count -gt 0)
                {
                    foreach ($CollectorError in @($CollectorErrors | Select-Object -First 20))
                    {
                        Write-Log -Message ("ERROR ({0}/{1}) {2}: {3}" -f $ModuleIndex, $ModuleTotal, $ModName, $CollectorError.Exception.Message) -NoConsole -ToDebugLog
                    }
                    $FirstErrorText = (Hide-RdaProxySignIn -Text $CollectorErrors[0].Exception.Message).Trim()
                    if ($FirstErrorText -notmatch '[.!?]\z') { $FirstErrorText += '.' }
                    $CollectorIncomplete.Add(("{0} error(s) did not stop it; the first: {1}" -f $CollectorErrors.Count, $FirstErrorText))
                    $CollectorFacts = Get-RdaErrorFacts $CollectorErrors[0]
                }
                $CollectorErrors = $null

                if ($CollectorIncomplete.Count -gt 0)
                {
                    if ($null -eq $Global:CollectorFailures) { $Global:CollectorFailures = @() }
                    $CollectorFailure = [pscustomobject]@{
                        Id         = $SubscriptionID
                        Module     = $ModName
                        # Printed again at the end of the run, when the names of this
                        # subscription's resources are gone from the masked screen's lists.
                        Message    = Protect-RdaText -Text ($CollectorIncomplete -join ' ')
                        Facts      = $CollectorFacts
                        Incomplete = $true
                    }
                    $Global:CollectorFailures += $CollectorFailure
                    $script:CollectorFailuresThisRun += $CollectorFailure
                    Write-Log -Message ("Collector INCOMPLETE: {0}: {1} The rows it read are in this report; collect it again for the rest." -f $ModName, $CollectorFailure.Message) -Severity 'Error'
                }
            }
            catch
            {
                $ConsecutiveCollectorFailures++

                Write-Log -Message ("FAIL  ({0}/{1}) {2}: {3}" -f $ModuleIndex, $ModuleTotal, $ModName, $_.Exception.Message) -NoConsole -ToDebugLog

                if ($null -eq $Global:CollectorFailures) { $Global:CollectorFailures = @() }
                $CollectorFailure = [pscustomobject]@{
                    Id      = $SubscriptionID
                    Module  = $ModName
                    Message = Protect-RdaText -Text (Hide-RdaProxySignIn -Text $_.Exception.Message)
                    Facts   = (Get-RdaErrorFacts $_)
                }
                $Global:CollectorFailures += $CollectorFailure
                # $Global:CollectorFailures is a running total across every subscription a wrapper run
                # processes; this list holds only this run's failures, for this run's HTML report.
                $script:CollectorFailuresThisRun += $CollectorFailure

                Write-Log -Message ("Collector FAILED: {0}: {1}" -f $ModName, $_.Exception.Message) -Severity 'Error'

                if ($ConsecutiveCollectorFailures -ge $CollectorFailureCircuitBreakerThreshold)
                {
                    throw ("Stopping: {0} collectors failed in a row (most recently '{1}': {2}). This pattern indicates a systemic problem (authentication dropped mid-run, network lost, or a broken Az module) rather than an issue with any single resource type. Fix the underlying problem (see the error above) and re-run rather than continuing - limping through the remaining collectors would only produce more identical failures and an incomplete report that looks like an empty environment. Total collector failures across the whole run so far (all subscriptions processed to this point): {3}." -f $ConsecutiveCollectorFailures, $ModName, (Hide-RdaProxySignIn -Text $_.Exception.Message), ($Global:CollectorFailures.Count))
                }

                Write-Log -Message ("The rest of the inventory will continue, but the '{0}' resource type is MISSING from this report - not empty because there are none, but because the collector errored. Re-run to retry, or investigate the error above if it repeats." -f $ModName) -Severity 'Error'

                $Result = @()
            }

            if ($Obfuscate.IsPresent)
            {
                Protect-RdaCollectorRow -Rows $Result -Collector $ModName
            }

            $Global:SmaResources | Add-Member -MemberType NoteProperty -Name $ModName -Value NotSet
            $Global:SmaResources.$ModName = @($Result)

            # Frees the memory that a collector which returned rows leaves behind. It stops the process
            # while all memory is walked, so it is not made after a collector that returned none.
            # The count is read, not the first row: that one can be $null, and an empty list has none to
            # read (an error under a caller's Set-StrictMode -Version Latest).
            $HadRows = $null -ne $Result -and @($Result).Count -gt 0
            $Result = $null
            if ($HadRows) { [System.GC]::Collect() }
        }

        Write-RdaProgress -Activity 'Service Processing' -Completed

        Write-Log -Message ("Service processing complete: {0} collectors" -f $ModuleTotal) -NoConsole -ToDebugLog
    }

    function ProcessResourceResult()
    {
        Write-Log -Message ("Starting Reporting Phase.") -Severity 'Info'

        $Global:SmaResources | Add-Member -MemberType NoteProperty -Name 'Version' -Value NotSet
        $Global:SmaResources.Version = $Global:Version

        # Write-InventoryJson removes its temporary file and throws when the write fails (out of
        # memory on a large estate, a full disk, a value ConvertTo-Json rejects). The real cause
        # is logged here first, then thrown on: a direct run takes it at the end of the collection
        # and makes no report, and under -RunAllSubs the caller names the subscription as failed.
        # Fail-safe rule for the files a stopped or failed write leaves: this run names them itself,
        # with Write-Log, and reads nothing from a PowerShell stream for that (a profile, a default
        # parameter value, -WarningAction or -InformationAction can silence any stream). Before the
        # write: each temporary inventory file already in the folder (the writer's own pattern) and
        # the exact temporary path of this write (its name chosen here, passed as -TempName), so a run
        # stopped during the write still names it.
        # After a failed write: that path again when the file is still there or the folder cannot
        # be read.
        # The provider path: .NET reads a PowerShell drive name (an -OutputDirectory on a PSDrive) as a folder name.
        # (The inventory file is $DefaultPath + its name, so its folder is $DefaultPath; a root such as / or D:\ keeps its separator.)
        $InventoryFolder = [System.IO.Path]::TrimEndingDirectorySeparator($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DefaultPath))
        $InventoryTempName = 'rda-write-{0}.tmp' -f [guid]::NewGuid().ToString('N')
        $InventoryTempPath = Join-Path $InventoryFolder $InventoryTempName
        try
        {
            foreach ($Leftover in @([System.IO.Directory]::EnumerateFiles($InventoryFolder, '*.tmp') | Where-Object { [System.IO.Path]::GetFileName($_) -cmatch '(?s)^(rda-write-[0-9a-f]{32}|.+\.json\.[0-9a-f]{32})\.tmp\z' } | Sort-Object))
            {
                Write-Log -Message ("'{0}' is a temporary file of an inventory write that was stopped, or of one another run is writing now; delete it once no other run is writing to this folder." -f $Leftover) -Severity 'Warning' -ToDebugLog
            }
        }
        catch { $null = $_ }
        Write-Log -Message ("Writing the inventory through the temporary file {0}; if this run is stopped before the write ends, delete that file once no other run is writing to its folder." -f $InventoryTempPath) -NoConsole -ToDebugLog
        try
        {
            # Its warnings: those it starts with 'Write-InventoryJson:' (leftovers, a removal) this
            # run says itself, so they are not shown twice; any other (ConvertTo-Json cutting a value
            # nested too deep, which loses data) is logged, as it was shown before.
            Write-InventoryJson -InputObject $Global:SmaResources -Path $Global:JsonFile -TempName $InventoryTempName 3>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.WarningRecord] -and -not $_.Message.StartsWith('Write-InventoryJson:')) { Write-Log -Message $_.Message -Severity 'Warning' -ToDebugLog } }
        }
        catch
        {
            # The throw skips the release below, so free the collector data here, first, so the log
            # line below has the memory it needs: the report step, and under the wrappers the next
            # subscription, must not share memory with it. As in the release, the Azure context read
            # and the handler removal let go of the rows the Azure session still holds.
            $Global:SmaResources = $null
            $Global:Resources = $null
            Write-Log -Message ("Inventory write FAILED: {0} was not written: {1}" -f $Global:JsonFile, $_.Exception.Message) -Severity 'Error' -ToDebugLog
            $TempLeft = try { [System.IO.File]::Exists($InventoryTempPath) -or @([System.IO.Directory]::EnumerateFiles($InventoryFolder, $InventoryTempName)).Count -gt 0 } catch { $true }
            if ($TempLeft) { Write-Log -Message ("The temporary file {0} may still be there; delete it by hand once no other run is writing to its folder." -f $InventoryTempPath) -Severity 'Warning' -ToDebugLog }
            try
            {
                $null = Get-AzContext -ErrorAction Stop
                [Microsoft.Azure.Commands.Common.Authentication.AzureSession]::Instance.ClientFactory.RemoveHandler([Microsoft.Azure.Commands.Common.Authentication.Models.RPRegistrationDelegatingHandler])
            }
            catch
            {
                Write-Log -Message ('Azure session read or handler removal after the failed inventory write failed: {0}.' -f $_.Exception.Message) -NoConsole -ToDebugLog
            }
            throw
        }

        Write-Log -Message ('Resource Reporting Phase Done.') -Severity 'Info'
    }

    # $MaxPages: the most usage pages read for one subscription. A paging token
    # that never runs out would otherwise keep the run reading without end; at
    # the limit the subscription's consumption is reported INCOMPLETE. A marker
    # Azure sends a second time ends the pull at once ($SeenMarkers). At the
    # usage API's page size (up to 1,000 rows a page) 10,000 pages is about 10
    # million rows for one subscription.
    # $MaxHeldRows: the most bare Marketplace usage rows held in memory for one
    # subscription (at most one page more), about 11 KB each. Above it they are
    # matched with the rows read so far, written, and holding starts again.
    function GetResorceConsumption([int]$MaxPages = 10000, [int]$MaxHeldRows = 20000)
    {
        $DebugPreference = "SilentlyContinue"
        # A usage row leaves out the InstanceData parts Azure has no value for
        # (additionalInfo, or some of its keys), and the row loop reads them as
        # properties that may be absent. Strict mode is off for this phase only, so
        # a run started from a shell with Set-StrictMode -Version Latest writes such
        # a row with its empty defaults instead of stopping the subscription's pull.
        Set-StrictMode -Off

        # Usage rows are read and written with en-US rules. In .NET
        # globalization-invariant mode (DOTNET_SYSTEM_GLOBALIZATION_INVARIANT,
        # some slim containers) no culture but the invariant one can be made:
        # setting en-US throws, and the step would stop with the Consumption CSV
        # holding its header only. There the step keeps the invariant culture,
        # whose numbers read as en-US writes them; the usage dates are written
        # below with the invariant culture on every host.
        # https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
        try
        {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = "en-US";
            [System.Threading.Thread]::CurrentThread.CurrentCulture = "en-US";
        }
        catch
        {
            [System.Threading.Thread]::CurrentThread.CurrentUICulture = [System.Globalization.CultureInfo]::InvariantCulture
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
        }

        # UsageStartTime / UsageEndTime are written in this format with the
        # invariant culture, so the text is the same on every host. The en-US
        # culture's own time pattern comes from the host's culture data: with
        # ICU (on Linux, for example) it can have U+202F, not a space, before AM/PM.
        $UsageDateFormat = 'M/d/yyyy h:mm:ss tt'
        $InvariantCulture = [System.Globalization.CultureInfo]::InvariantCulture

        # The run's window (RunInventorySetup): the one the up-front
        # consumption data check queried, or under -RunAllSubs the wrapper's.
        $ReportedStartTime = $script:ConsumptionWindow.Start
        $ReportedEndTime = $script:ConsumptionWindow.End

        # Name of the report folder this run writes to, recorded on a consumption
        # failure (and on the sign-in skip below) so the wrapper's main summary can
        # mark that report's row.
        $ConsumptionReportFolder = Get-ReportFolderName

        if (-not (Test-DataPlaneAuthReady -Phase 'Consumption'))
        {
            # Under -RunAllSubs only what Run-AllSubscriptions.ps1 takes, as for metrics.
            Write-Log -Message ('Consumption: SKIPPED - could not establish a usable Azure context/token after one reconnect attempt. Consumption was requested (no -SkipConsumption) but cannot be collected. Re-authenticate (Connect-AzAccount){0}, then re-run. The rest of the inventory will continue.' -f $(if ($RunAllSubs.IsPresent) { '' } else { ' or pass -Appid/-Secret/-TenantID' })) -Severity 'Error'

            if ($null -eq $Global:ConsumptionRecordCount) { $Global:ConsumptionRecordCount = 0 }
            if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
            # SubscriptionId: the one subscription a wrapper run is for (empty
            # in a direct run of all), so the wrapper counts each skip once.
            # Only counted, never printed.
            $Global:ConsumptionFailedSubs += [pscustomobject]@{
                Name           = '(all subscriptions)'
                Id             = '(auth)'
                Message        = 'Consumption phase skipped: no usable Azure context/token after one reconnect attempt.'
                ReportFolder   = $ConsumptionReportFolder
                SubscriptionId = [string]$SubscriptionID
            }
            return
        }

        # Under -RunAllSubs the usage is read for the subscriptions of the tenant's
        # list only. When that list could not be read, or does not hold
        # -SubscriptionID, the loop below would read nothing and record no gap; so the
        # subscription's consumption is recorded here as not collected, with the
        # reason, and the run ends incomplete (exit 3) and keeps it on the retry list.
        # A network wait that gave up reads as the network stop it is.
        if ($RunAllSubs.IsPresent -and ![string]::IsNullOrEmpty($SubscriptionID) -and @($Global:Subscriptions | Where-Object { [string]$_.Id -eq $SubscriptionID }).Count -eq 0)
        {
            $ListProblem = Get-Variable -Name 'RdaSubscriptionListProblem' -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            $NotListedMessage = if (Test-RdaNetworkDown) { 'Consumption not collected: Azure could not be reached for the whole network wait earlier in this run, so no usage page was asked for.' }
            elseif ($ListProblem) { 'Consumption not collected: {0}, so no usage page was asked for.' -f [string]($ListProblem) }
            else { 'Consumption not collected: the subscription list of the tenant does not hold this subscription, so no usage page was asked for.' }
            Write-Log -Message ("Consumption: {0} - {1}" -f [string]($SubscriptionID), [string]($NotListedMessage)) -Severity 'Error'
            if ($null -eq $Global:ConsumptionRecordCount) { $Global:ConsumptionRecordCount = 0 }
            if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
            $Global:ConsumptionFailedSubs += [pscustomobject]@{
                Name             = [string]$SubscriptionID
                Id               = [string]$SubscriptionID
                Message          = Protect-RdaText -Text $NotListedMessage
                Complete         = $false
                PageAtFailure    = 0
                RecordsCollected = 0
                ReportFolder     = $ConsumptionReportFolder
                SubscriptionId   = [string]$SubscriptionID
            }
            return
        }

        # A -SubscriptionID run passes over every other subscription in the list:
        # one line in the local debug log, never one console line for each.
        if (![string]::IsNullOrEmpty($SubscriptionID))
        {
            $PassedOverCount = @($Global:Subscriptions | Where-Object { $_.Id -ne $SubscriptionID }).Count
            if ($PassedOverCount -gt 0)
            {
                Write-Log -Message ("Consumption: {0} other subscription(s) in this run's subscription list not collected; the run is limited to -SubscriptionID." -f $PassedOverCount) -Severity 'Info' -NoConsole -ToDebugLog
            }
        }

        # The window is by the time Azure recorded the usage, so its first and last day can
        # be in it in part. On the screen in a direct run only: under -RunAllSubs this script
        # runs once for each subscription.
        $PartDays = 'The usage is read by the time Azure recorded it, so the first day ({0}) and the last day ({1}) in the file can hold only part of that day.' -f $ReportedStartTime.ToString('yyyy-MM-dd', $InvariantCulture), $ReportedEndTime.AddDays(-1).ToString('yyyy-MM-dd', $InvariantCulture)
        Write-Log -Message $PartDays -Severity 'Info' -NoConsole:$RunAllSubs.IsPresent -ToDebugLog:$RunAllSubs.IsPresent

        # Whether the usage cmdlet takes the context of each page (-DefaultProfile,
        # Read-ConsumptionUsagePage).
        $UsageCommand = Get-Command -Name 'Get-UsageAggregates' -ErrorAction SilentlyContinue | Select-Object -First 1
        $UsageTakesProfile = $null -ne $UsageCommand -and $null -ne $UsageCommand.Parameters -and $UsageCommand.Parameters.ContainsKey('DefaultProfile')

        # A full usage page: the page size the usage API sends (Microsoft's
        # documentation does not give it). Used by the check after the last page.
        $FullPageRows = 1000
        # What to do about a pull that ended early, said with its reason; the retry
        # limit is the wrapper's (Get-RetryLimitedAttempts, Get-ConsumptionFailedAdvice).
        $CutAdvice = 'Run the same command again to read it again; with Run-AllSubscriptions.ps1, run the command the end of the run names, and a subscription that fails 3 runs in a row is not collected again by a run that continues (Retry Limit Reached), and the run says so.'

        foreach ($sub in $Global:Subscriptions)
        {
            if (![string]::IsNullOrEmpty($SubscriptionID) -and $SubscriptionID -ne $sub.Id)
            {
                continue
            }

            # Azure could not be reached for the whole network wait (Wait-RdaNetworkRecovery)
            # earlier in this run: no context switch or usage page is sent for this
            # subscription, since each would wait out its time limit on the same lost
            # network. It is recorded as incomplete with nothing read, so the end banner
            # names it and the run does not end as complete.
            if (Test-RdaNetworkDown)
            {
                $NetworkMessage = 'Consumption not collected: Azure could not be reached for the whole network wait earlier in this run, so no usage page was asked for.'
                Write-Log -Message ("Consumption: {0} - {1}" -f $sub.Name, $NetworkMessage) -Severity 'Error'
                if ($null -eq $Global:ConsumptionRecordCount) { $Global:ConsumptionRecordCount = 0 }
                if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
                $Global:ConsumptionFailedSubs += [pscustomobject]@{
                    Name             = $sub.Name
                    Id               = $sub.Id
                    Message          = $NetworkMessage
                    Complete         = $false
                    PageAtFailure    = 0
                    RecordsCollected = 0
                    ReportFolder     = $ConsumptionReportFolder
                }
                continue
            }

            $ContextOk = $false
            $ContextSwitchError = $null
            # Whether the last switch failed because the network did not carry it
            # (Test-RdaNetworkFailure): the skip then names the network, not access.
            $ContextSwitchNetwork = $false
            # For this run only: -Scope Process keeps the switch out of the user's saved default
            # subscription. The switch asks Azure for the subscription, so it has a time limit
            # (Invoke-RdaBoundedCommand; -ChangesProcessContext, so it switches the context this
            # run reads), and a network failure waits for Azure and switches again, at most 5 times.
            # A switch that only ran out of its time limit (Test-RdaBoundedTimeout) waits so once:
            # a slow answer does not prove the network was down. The switch can ask the sign-in
            # address for a token first, so the wait asks that host too (-HostUri).
            $SwitchTimeoutWaits = 0
            for ($SwitchWaits = 0; $true; $SwitchWaits++)
            {
                try
                {
                    $null = Invoke-RdaBoundedCommand -CommandName 'Set-AzContext' -Parameters @{ Subscription = $sub.id; Scope = 'Process' } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph) -ChangesProcessContext
                    $ContextOk = ((Get-AzContext).Subscription.Id -eq $sub.id)
                    $ContextSwitchError = $null
                    $ContextSwitchNetwork = $false
                    break
                }
                catch
                {
                    $ContextSwitchError = Hide-RdaProxySignIn -Text $_.Exception.Message
                    $ContextSwitchNetwork = Test-RdaNetworkFailure -Exception $_.Exception
                    $SwitchOwnTimeout = Test-RdaBoundedTimeout -Exception $_.Exception
                    if (-not ($SwitchWaits -lt 5 -and -not ($SwitchOwnTimeout -and $SwitchTimeoutWaits -ge 1) -and $ContextSwitchNetwork -and (Wait-RdaNetworkRecovery -Activity 'a switch to the subscription' -Exception $_.Exception -HostUri (Get-RdaSignInUri)))) { break }
                    if ($SwitchOwnTimeout) { $SwitchTimeoutWaits++ }
                }
            }

            if (-not $ContextOk)
            {
                $SkipCause = if ($ContextSwitchNetwork) { 'The cause is the network (Azure could not be reached, or did not answer in time), not missing access.' } else { 'The signed-in identity likely lacks access to it.' }
                $SkipMessage = ("Consumption SKIPPED: could not switch the Azure context to this subscription{0}. {1} Skipped to avoid attributing another subscription's billing data to this one." -f $(if ($ContextSwitchError) { " ($ContextSwitchError)" } else { ' (context did not match the target after Set-AzContext)' }), $SkipCause)
                Write-Log -Message ("Consumption: {0} - {1}" -f $sub.Name, $SkipMessage) -Severity 'Error'

                if ($null -eq $Global:ConsumptionRecordCount) { $Global:ConsumptionRecordCount = 0 }
                if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
                $Global:ConsumptionFailedSubs += [pscustomobject]@{
                    Name             = $sub.Name
                    Id               = $sub.Id
                    Message          = Protect-RdaText -Text $SkipMessage
                    Complete         = $false
                    PageAtFailure    = 0
                    RecordsCollected = 0
                    ReportFolder     = $ConsumptionReportFolder
                }

                continue
            }

            Write-Log -Message ("Gathering Consumption for: {0}" -f $sub.Name) -Severity 'Info'

            $ConsumptionRecordsThisSub = 0
            # Written rows whose usage is not counted (see the warning below the loop).
            $NegativeQuantityThisSub = 0
            $EmptyMeterIdThisSub = 0
            $EmptyResourceIdThisSub = 0
            $ConsumptionFailedThisSub = $false
            $ConsumptionFailureMessage = $null
            $ConsumptionFailureFacts = ''
            $ConsumptionPageIndex = 0

            # $UsageData is the last page read, and the next page's token comes
            # from it. A subscription whose pull failed part-way leaves its token
            # there, so each subscription starts with none.
            $UsageData = $null
            # The next-page markers Azure has sent in this pull. An answer that brings one
            # of them again would lead back to pages already read, so it is not used and
            # the subscription is INCOMPLETE, unless the reported days, read one by one,
            # hold the same usage (Test-ConsumptionPullWhole). The check below asks for another
            # range, so it starts with none.
            $SeenMarkers = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

            # Azure can end the usage pages early: an answer with no next-page marker
            # after a full page, while it holds more usage. So when the last page with
            # rows was full, usage is asked for again from the latest usage day read
            # ($LastUsageDay) on: reported from that day ($CheckFrom, the window start
            # at the earliest) to the window end, same options, through the same call
            # as every page. The check's rows are read, never written. The rows of
            # $LastUsageDay are counted in the pull ($LastDayRows) and in the check
            # ($CheckDayRows). A row of a later day, or more rows of that day than the
            # pull read, means the pull ended early, and the subscription is recorded
            # INCOMPLETE below.
            # After a whole pull the two counts are equal: usage of a day is never
            # reported before that day, so both ranges hold every row of it that was
            # reported by the window end, and a query by reported time gives the same
            # rows each time
            # (https://learn.microsoft.com/en-us/previous-versions/azure/reference/mt219001(v=azure.100)).
            # A check that ends on a full page with no next-page marker itself, or that
            # holds fewer rows of that day than the pull, proves nothing. Then each reported
            # day is read on its own and held against the rows of the pull ($UsageRowSum):
            # the pull is whole when they are the same (Test-ConsumptionPullWhole), else
            # INCOMPLETE, as usage pages that may have ended early.
            # $CheckDone: the check read its last page and found the pull complete, so
            # a failure after it (the write of the Marketplace rows) is not the check's.
            $LastUsageDay = $null
            $LastDayText = $null
            $LastDayRows = 0
            $LastPageFull = $false
            $CheckFrom = $null
            $CheckPages = 0
            $CheckDayRows = 0
            $CheckPageFull = $false
            $MoreUsageFound = $false
            $CheckDone = $false
            $UsageRowSum = New-ConsumptionRowSum
            # The rows of the last reported day, read on its own before the pull, that the pull
            # has not brought. A pull that Azure ends early on a page that is not full lacks
            # them, but for a cut in the few rows that can stand after them. Read before the
            # pull: usage that Azure adds late is then in the pull too. A row counts as read
            # when the pull has a row of its resource, meter and usage time.
            $LastDayAwaited = $null
            $LastDayCut = $false
            $LastReportedDay = $ReportedEndTime.AddDays(-1)
            $LastDayNote = 'Consumption for {0}: the last reported day was not read whole for its check: {1}.'
            $DayRead = @{ Subscription = $sub; Start = $ReportedStartTime; End = $ReportedEndTime; UsageTakesProfile = $UsageTakesProfile; MaxPages = $MaxPages; FullPageRows = $FullPageRows }

            # How the Marketplace read ended (Get-MarketplaceConsumptionRows): a failed
            # read leaves this subscription's consumption incomplete, below. It is read
            # before the usage pages, so a bare usage row of the same usage can be left
            # out, and written after them. A bare row that may be the usage of a record
            # without a meter id is held ($MarketplaceHeld) until the last page is read, then
            # all are matched at once (Resolve-MarketplaceHeldRow) and written.
            $MarketplaceRead = @{}
            $MarketplaceRows = @()
            $MarketplaceMatcher = $null
            $MarketplaceHeld = [System.Collections.Generic.List[object]]::new()
            $MarketplaceWritten = 0
            # Whether the write of the Marketplace rows after the last page has begun: a
            # failure of that write does not write them a second time.
            $MarketplaceWriteBegun = $false

            try
            {
                if ($LastReportedDay -ge $ReportedStartTime)
                {
                    $LastDay = Read-ConsumptionDay -Subscription $sub -Start $LastReportedDay -End $ReportedEndTime -UsageTakesProfile $UsageTakesProfile -MaxPages $MaxPages -FullPageRows $FullPageRows -CountRows -RetryOnce
                    $LastDayAwaited = New-ConsumptionAwaitedRow -RowSum $LastDay.RowSum
                    if (-not $LastDay.Settled)
                    {
                        Write-Log -Message ('Consumption for {0}: the newest usage was not checked: Azure gave no whole answer when asked for {1}, the last day of the window, alone. The usage pages are read as always.' -f $sub.Name, $LastReportedDay.ToString('yyyy-MM-dd', $InvariantCulture)) -Severity 'Info'
                        Write-Log -Message ($LastDayNote -f $sub.Name, $LastDay.Reason) -Severity 'Info' -NoConsole -ToDebugLog
                    }
                }

                $MarketplaceRows = Get-MarketplaceConsumptionRows -SubscriptionId $sub.Id -SubscriptionName $sub.Name -Start $ReportedStartTime -End $ReportedEndTime -Outcome $MarketplaceRead
                $MarketplaceMatcher = New-MarketplaceMatcher -Rows $MarketplaceRows -Waiting $MarketplaceRead['Waiting']

                do
                {
                    $ConsumptionPageIndex++
                    $Params = @{
                        ReportedStartTime      = $ReportedStartTime
                        ReportedEndTime        = $ReportedEndTime
                        AggregationGranularity = 'Daily'
                        ShowDetails            = $true
                    }

                    $Params.ContinuationToken = if ($null -ne $UsageData) { $UsageData.ContinuationToken } else { $null }
                    if ($null -ne $CheckFrom) { $Params.ReportedStartTime = $CheckFrom }

                    $UsageData = Read-ConsumptionUsagePage -Subscription $sub -Parameters $Params -UsageTakesProfile $UsageTakesProfile -Activity ('consumption page {0} of {1}' -f $ConsumptionPageIndex, $sub.Name)

                    # Tested before a row is written or counted: the answer can be the page that brought this marker first.
                    $NextMarker = if ('ContinuationToken' -in $UsageData.psobject.properties.name) { [string]$UsageData.ContinuationToken } else { '' }
                    if ($NextMarker -and -not $SeenMarkers.Add($NextMarker))
                    {
                        # The rows read may still be all: the reported days can prove it.
                        $Doubt = 'Azure sent the same next-page marker a second time, so this page and any page after it were not used'
                        if (-not (Test-ConsumptionPullWhole -RowSum $UsageRowSum -DayRead $DayRead -Doubt $Doubt)) { throw $Doubt }
                        $CheckDone = $true
                        break
                    }

                    # A page of the check (set below the row loop): read, not written.
                    if ($null -ne $CheckFrom)
                    {
                        $CheckPages++
                        $CheckRows = @($UsageData.UsageAggregations.Properties | Where-Object { $null -ne $_ })
                        foreach ($CheckRow in $CheckRows)
                        {
                            if ($CheckRow.UsageStartTime -isnot [datetime]) { continue }
                            if ($CheckRow.UsageStartTime.Date -gt $LastUsageDay) { $MoreUsageFound = $true; break }
                            if ($CheckRow.UsageStartTime.Date -eq $LastUsageDay) { $CheckDayRows++ }
                        }
                        if ($MoreUsageFound)
                        {
                            throw ("Azure ended the usage pages early: a full page of {0} rows came with no next-page marker, but Azure has usage after {1}, the last usage day read" -f $FullPageRows, $LastDayText)
                        }
                        if ($CheckDayRows -gt $LastDayRows)
                        {
                            $MoreUsageFound = $true
                            throw ("Azure ended the usage pages early: a full page of {0} rows came with no next-page marker, but Azure has more than the {1} row(s) read of {2}, the last usage day read" -f $FullPageRows, $LastDayRows, $LastDayText)
                        }
                        # An empty answer after a full page counts as none, as in the pull.
                        if ($CheckRows.Count -gt 0) { $CheckPageFull = $CheckRows.Count -ge $FullPageRows }
                        $MorePages = ('ContinuationToken' -in $UsageData.psobject.properties.name -and $UsageData.ContinuationToken)
                        if ($MorePages -and $ConsumptionPageIndex -ge $MaxPages)
                        {
                            $ConsumptionPageIndex++
                            throw ("Read the limit of {0:N0} usage pages for one subscription; the usage API offered more, which were not read" -f $MaxPages)
                        }
                        if (-not $MorePages)
                        {
                            Write-Log -Message ("Consumption check: the pull read {0} row(s) of {1}, the last usage day read; the check read {2} row(s) of that day." -f $LastDayRows, $LastDayText, $CheckDayRows) -Severity 'Info' -NoConsole -ToDebugLog
                            $Doubt = if ($CheckPageFull) { 'the check ended on a full page with no next-page marker too' }
                            elseif ($CheckDayRows -lt $LastDayRows) { 'the check read {0} row(s) of that day, fewer than the {1} the pull read' -f $CheckDayRows, $LastDayRows }
                            else { '' }
                            if ($Doubt -and -not (Test-ConsumptionPullWhole -RowSum $UsageRowSum -DayRead $DayRead -Doubt $Doubt)) { throw $Doubt }
                            $CheckDone = $true
                        }
                        continue
                    }

                    # Every row Azure sent, before the -ResourceGroup filter below.
                    Add-ConsumptionRowSum -RowSum $UsageRowSum -Rows $UsageData.UsageAggregations.Properties -Awaited $LastDayAwaited

                    # An array even for one row, since each row is replaced in place below.
                    $UsageDataExport = @($UsageData.UsageAggregations.Properties | Select-Object InstanceData, MeterCategory, MeterId, MeterName, MeterRegion, MeterSubCategory, Quantity, Unit, UsageStartTime, UsageEndTime)

                    Write-Log -Message ("Records found: $($UsageDataExport.Count)...") -Severity 'Info'

                    $NewUsageDataExport = [System.Collections.ArrayList]::new()
                    $NegativeQuantityThisPage = 0
                    $EmptyMeterIdThisPage = 0
                    $EmptyResourceIdThisPage = 0
                    $MarketplaceThisPage = 0

                    for ($Item = 0; $Item -lt $UsageDataExport.Count; $Item++)
                    {
                        # The latest usage day read and how many rows it has, from every row
                        # Azure sent (before the -ResourceGroup filter below), for the check
                        # after the last page.
                        $RowStart = $UsageDataExport[$Item].UsageStartTime
                        if ($RowStart -is [datetime])
                        {
                            if ($null -eq $LastUsageDay -or $RowStart.Date -gt $LastUsageDay) { $LastUsageDay = $RowStart.Date; $LastDayRows = 1 }
                            elseif ($RowStart.Date -eq $LastUsageDay) { $LastDayRows++ }
                        }

                        # A row whose InstanceData is missing, not JSON, or JSON without
                        # 'Microsoft.Resources' keeps its cost with blank resource fields, as
                        # the up-front check reads such a row (Get-ConsumptionRowResourceUri);
                        # it does not stop the subscription. The blank fields are empty text,
                        # not null, so each field keeps the type it has in every other row.
                        $InstanceInfo = $null
                        $InstanceText = [string]$UsageDataExport[$Item].InstanceData
                        if (-not [string]::IsNullOrWhiteSpace($InstanceText))
                        {
                            try { $InstanceInfo = ($InstanceText.tolower() | ConvertFrom-Json -ErrorAction Stop) }
                            catch { $InstanceInfo = $null }
                        }
                        if ($null -eq $InstanceInfo -or $null -eq $InstanceInfo.'microsoft.resources')
                        {
                            $InstanceInfo = [pscustomobject]@{ 'microsoft.resources' = [pscustomobject]@{ resourceuri = ''; location = ''; additionalinfo = [pscustomobject]@{} } }
                        }

                        # Read once: the resource part and its additionalInfo (null when absent).
                        $UsageResource = $InstanceInfo.'Microsoft.Resources'
                        $UsageInfo = $UsageResource.additionalInfo

                        if (![string]::IsNullOrEmpty($ResourceGroup))
                        {
                            # Same test the up-front consumption data check counts rows by.
                            if (-not (Test-ConsumptionResourceUriInResourceGroup -ResourceUri $UsageResource.resourceUri -ResourceGroup $ResourceGroup))
                            {
                                continue;
                            }
                        }

                        $UsageQuantity = $UsageDataExport[$Item].Quantity
                        $IsNegative = ($UsageQuantity -is [ValueType] -and $UsageQuantity -lt 0) -or ($UsageQuantity -is [string] -and $UsageQuantity.StartsWith('-'))

                        $HeldRow = $null
                        if (($MarketplaceMatcher.UsageKeys.Count + $MarketplaceMatcher.WaitingGroups.Count) -gt 0 -and [string]::IsNullOrEmpty($UsageDataExport[$Item].MeterCategory))
                        {
                            $MarketplaceMatch = Select-MarketplaceMatch -Matcher $MarketplaceMatcher -ResourceId $UsageResource.resourceUri -MeterId $UsageDataExport[$Item].MeterId -Day (Get-ConsumptionUsageDay -Value $UsageDataExport[$Item].UsageStartTime) -Quantity $UsageDataExport[$Item].Quantity
                            $HeldRow = $MarketplaceMatch.Held
                            if (-not $MarketplaceMatch.Keep -and $null -eq $HeldRow) { continue }
                        }

                        # The clock value as Get-UsageAggregates returned it, no time-zone conversion.
                        $UsageRecord = $UsageDataExport[$Item]
                        # A row is written as Azure gave it, but the usage of a row with a
                        # negative quantity, an empty MeterId or an empty ResourceId is not
                        # counted: it is counted here, to be named. The ResourceId is read before masking, which
                        # writes a stand-in for an empty one. A held row is counted when it is
                        # written; it has a MeterId and a ResourceId.
                        if ($IsNegative -and $null -eq $HeldRow) { $NegativeQuantityThisPage++ }
                        if ([string]::IsNullOrEmpty([string]$UsageRecord.MeterId)) { $EmptyMeterIdThisPage++ }
                        if ([string]::IsNullOrEmpty([string]$UsageResource.resourceUri)) { $EmptyResourceIdThisPage++ }
                        $StartText = $UsageRecord.UsageStartTime
                        if ($StartText -is [datetime]) { $StartText = $StartText.ToString($UsageDateFormat, $InvariantCulture) }
                        $EndText = $UsageRecord.UsageEndTime
                        if ($EndText -is [datetime]) { $EndText = $EndText.ToString($UsageDateFormat, $InvariantCulture) }

                        # The row and its JSON column are each built in one go: an Add-Member per
                        # column was about half of this loop's time. Column order and values are
                        # the ones the file always had.
                        $UsageDataExport[$Item] = [pscustomobject]@{
                            InstanceData       = $UsageRecord.InstanceData
                            MeterCategory      = $UsageRecord.MeterCategory
                            MeterId            = $UsageRecord.MeterId
                            MeterName          = $UsageRecord.MeterName
                            MeterRegion        = $UsageRecord.MeterRegion
                            MeterSubCategory   = $UsageRecord.MeterSubCategory
                            Quantity           = $UsageRecord.Quantity
                            Unit               = $UsageRecord.Unit
                            UsageStartTime     = $StartText
                            UsageEndTime       = $EndText
                            ResourceId         = $UsageResource.resourceUri
                            ResourceLocation   = $UsageResource.location
                            ConsumptionMeter   = $UsageInfo.ConsumptionMeter
                            ReservationId      = $UsageInfo.ReservationId
                            ReservationOrderId = $UsageInfo.ReservationOrderId
                        }

                        $AdditionalInfoInstance = [PSCustomObject]@{
                            ResourceUri = $UsageResource.resourceUri
                            Location = $UsageResource.location
                            additionalInfo = [PSCustomObject]@{
                                ConsumptionMeter = if ($null -eq $UsageInfo.ConsumptionMeter) { "" } else { $UsageInfo.ConsumptionMeter }
                                ImageType = if ($null -eq $UsageInfo.ImageType) { "" } else { $UsageInfo.ImageType }
                                AHB = if ($null -eq $UsageInfo.AHB) { "" } else { $UsageInfo.AHB }
                                vCores = if ($null -eq $UsageInfo.vCores) { 0 } else { $UsageInfo.vCores }
                                VCPUs = if ($null -eq $UsageInfo.VCPUs) { 0 } else { $UsageInfo.VCPUs }
                                ServiceType = if ($null -eq $UsageInfo.ServiceType) { "" } else { $UsageInfo.ServiceType }
                                ResourceCategory = ""
                                Edition = if ($null -eq $UsageInfo.Edition) { "" } else { $UsageInfo.Edition }
                                LicenseType = if ($null -eq $UsageInfo.LicenseType) { "" } else { $UsageInfo.LicenseType }
                                HostLicenseType = if ($null -eq $UsageInfo.HostLicenseType) { "" } else { $UsageInfo.HostLicenseType }
                                OS = if ($null -eq $UsageInfo.OS) { "" } else { $UsageInfo.OS }
                                IsVM = if ($null -eq $UsageInfo.IsVM) { "" } else { $UsageInfo.IsVM }
                                NumberOfCores = if ($null -eq $UsageInfo.NumberOfCores) { 0 } else { $UsageInfo.NumberOfCores }
                                NumberOfLogicalProcessors = if ($null -eq $UsageInfo.NumberOfLogicalProcessors) { 0 } else { $UsageInfo.NumberOfLogicalProcessors }
                                SLO = if ($null -eq $UsageInfo.SLO) { "" } else { $UsageInfo.SLO }
                                ServerSku = if ($null -eq $UsageInfo.ServerSku) { "" } else { $UsageInfo.ServerSku }
                                ServerEdition = if ($null -eq $UsageInfo.ServerEdition) { "" } else { $UsageInfo.ServerEdition }
                                IsHAEnabled = if ($null -eq $UsageInfo.IsHAEnabled) { "" } else { $UsageInfo.IsHAEnabled }
                            }
                        }

                        $InstanceObject = [pscustomobject]@{ 'Microsoft.Resources' = $AdditionalInfoInstance }

                        # Masked and written after the last page, or left out for its record.
                        if ($null -ne $HeldRow)
                        {
                            $HeldRow.UsageRow = [pscustomobject]@{ MeterId = $UsageRecord.MeterId; Quantity = $UsageRecord.Quantity; UsageStartTime = $UsageRecord.UsageStartTime; UsageEndTime = $UsageRecord.UsageEndTime }
                            $HeldRow.Location = $UsageResource.location
                            $HeldRow.BareRow = $UsageDataExport[$Item]
                            $HeldRow.BareRow.InstanceData = ''
                            $HeldRow.Instance = $InstanceObject
                            $MarketplaceHeld.Add($HeldRow)
                            continue
                        }

                        if ($Obfuscate.IsPresent)
                        {
                            Protect-RdaUsageRow -Row $UsageDataExport[$Item] -InstanceObject $InstanceObject
                        }

                        $UsageDataExport[$Item].InstanceData = $InstanceObject | ConvertTo-Json -Compress

                        $NewUsageDataExport.Add($UsageDataExport[$Item]) | Out-Null
                    }

                    if ($MarketplaceHeld.Count -ge $MaxHeldRows)
                    {
                        $HeldResult = Resolve-MarketplaceHeldRow -Matcher $MarketplaceMatcher -Held $MarketplaceHeld -Partial
                        $MarketplaceHeld.Clear()
                        foreach ($HeldOne in $HeldResult.Rows) { $NewUsageDataExport.Add($HeldOne) | Out-Null }
                        $MarketplaceThisPage += $HeldResult.Matched
                        $NegativeQuantityThisPage += Get-NegativeQuantityCount -Rows $HeldResult.Rows
                    }

                    # A write that fails (a full disk) throws, so the page counts as not read.
                    $NewUsageDataExport | Select-Object InstanceData, MeterCategory, MeterId, MeterName, MeterRegion, MeterSubCategory, Quantity, Unit, UsageStartTime, UsageEndTime, ResourceId, ResourceLocation, ConsumptionMeter, ReservationId, ReservationOrderId, Tags, DeploymentSku | Export-CsvRow -LiteralPath $Global:ConsumptionFileCsv
                    # Rows written to the consumption file: a -ResourceGroup run leaves out the
                    # other resource groups' rows, and a page that fails part-way writes none.
                    $ConsumptionRecordsThisSub += $NewUsageDataExport.Count
                    $NegativeQuantityThisSub += $NegativeQuantityThisPage
                    $EmptyMeterIdThisSub += $EmptyMeterIdThisPage
                    $EmptyResourceIdThisSub += $EmptyResourceIdThisPage
                    $MarketplaceWritten += $MarketplaceThisPage

                    $MorePages = ('ContinuationToken' -in $UsageData.psobject.properties.name -and $UsageData.ContinuationToken)
                    if ($MorePages -and $ConsumptionPageIndex -ge $MaxPages)
                    {
                        $ConsumptionPageIndex++
                        throw ("Read the limit of {0:N0} usage pages for one subscription; the usage API offered more, which were not read" -f $MaxPages)
                    }

                    # The pull ended on a full page (an empty answer after it counts as
                    # none): ask again from the latest usage day read on, from the window
                    # start at the earliest, also when that day is the last of the window.
                    # Azure is asked for no range that starts at the window end or later.
                    if ($UsageDataExport.Count -gt 0) { $LastPageFull = $UsageDataExport.Count -ge $FullPageRows }
                    if (-not $MorePages -and $LastPageFull -and $null -ne $LastUsageDay)
                    {
                        $CheckFrom = [datetime]::SpecifyKind($LastUsageDay, [System.DateTimeKind]::Unspecified)
                        if ($CheckFrom -lt $ReportedStartTime) { $CheckFrom = $ReportedStartTime }
                        if ($CheckFrom -lt $ReportedEndTime)
                        {
                            $LastDayText = $LastUsageDay.ToString('yyyy-MM-dd', $InvariantCulture)
                            $MorePages = $true
                            $UsageData = $null
                            $SeenMarkers.Clear()
                        }
                        else { $CheckFrom = $null }
                    }
                } while ($MorePages)

                $LastDayMissing = @(if ($null -ne $LastDayAwaited) { $LastDayAwaited.Wanted | Where-Object { -not $LastDayAwaited.Seen.Contains($LastDay.RowSum.Plain[$_]) } })
                if ($LastDayMissing.Count -gt 0)
                {
                    # Rows are missing already, so the day is asked for as often as a usage page.
                    # Only a whole answer with usage clears a row that it does not bring: a refusal,
                    # a part of the day or a day that is empty all at once says nothing on it, and
                    # neither does one that lacks usage of the first read that the pull has.
                    $DayAgain = Read-ConsumptionDay -Subscription $sub -Start $LastReportedDay -End $ReportedEndTime -UsageTakesProfile $UsageTakesProfile -MaxPages $MaxPages -FullPageRows $FullPageRows -CountRows
                    $NotWhole = if (-not $DayAgain.Settled) { $DayAgain.Reason } elseif ($DayAgain.RowSum.Broken) { 'a usage row has no quantity or no usage time' } elseif ($DayAgain.RowSum.Sums.Count -eq 0) { 'it had usage before the pull and has none after it' } else { '' }
                    if (-not $NotWhole)
                    {
                        $UsageAgain = Get-ConsumptionUsagePlainKey -RowSum $DayAgain.RowSum
                        $UsageFound = Get-ConsumptionUsagePlainKey -RowSum $LastDay.RowSum
                        foreach ($Key in $LastDayMissing) { $null = $UsageFound.Remove($LastDay.RowSum.Plain[$Key]) }
                        if (-not $UsageFound.IsSubsetOf($UsageAgain)) { $NotWhole = 'it lacks usage that the pull has' }
                        else { $LastDayMissing = @($LastDayMissing | Where-Object { $UsageAgain.Contains($LastDay.RowSum.Plain[$_]) }) }
                    }
                    if ($NotWhole) { Write-Log -Message ($LastDayNote -f $sub.Name, $NotWhole) -Severity 'Info' -NoConsole -ToDebugLog }
                    if ($LastDayMissing.Count -gt 0)
                    {
                        $LastDayCut = $true
                        $RowsShort = 0
                        foreach ($Key in $LastDayMissing) { $RowsShort += $LastDay.RowSum.Rows[$Key] }
                        throw ('Azure ended the usage pages early: the newest usage is missing, {0} usage row(s) for {1} resource and meter pair(s), reported on {2}, the last day of the window{3}' -f $RowsShort, $LastDayMissing.Count, $LastReportedDay.ToString('yyyy-MM-dd', $InvariantCulture), $(if ($NotWhole) { '; Azure did not confirm it, as it gave no clear answer when asked for that day again' }))
                    }
                }

                # The check of a full last page, or the reported days after a doubt, found the pull complete.
                if ($null -ne $CheckFrom)
                {
                    Write-Log -Message ("Consumption for {0}: the last usage page was full and had no next-page marker; the check of the days from {1} to {2} ({3} page(s)) found no usage after {4}, the last usage day read, so the pull is complete." -f $sub.Name, $CheckFrom.ToString('yyyy-MM-dd', $InvariantCulture), $ReportedEndTime.ToString('yyyy-MM-dd', $InvariantCulture), $CheckPages, $LastDayText) -Severity 'Info' -NoConsole -ToDebugLog
                }

                $HeldResult = Resolve-MarketplaceHeldRow -Matcher $MarketplaceMatcher -Held $MarketplaceHeld
                $MarketplaceLastRows = @(Get-MarketplaceRowsToWrite -Matcher $MarketplaceMatcher -Rows $MarketplaceRows)
                $RowsAfterPages = @($HeldResult.Rows) + $MarketplaceLastRows
                $MarketplaceWriteBegun = $true
                $ConsumptionRecordsThisSub += Export-MarketplaceConsumption -Rows $RowsAfterPages
                $MarketplaceWritten += $HeldResult.Matched + $MarketplaceLastRows.Count
                $NegativeQuantityThisSub += Get-NegativeQuantityCount -Rows $RowsAfterPages
                if ($MarketplaceRead['RecordsRead'] -gt 0)
                {
                    # The window ends at the start of the day after its last day.
                    $MarketplaceUnmatched = Get-MarketplaceUnmatchedCount -Matcher $MarketplaceMatcher -Waiting $MarketplaceRead['Waiting'] -Rows $MarketplaceRows -Written $MarketplaceLastRows -LastDay $ReportedEndTime.AddDays(-1).ToString('yyyy-MM-dd', $InvariantCulture)
                    Write-Log -Message (Get-MarketplaceUsageSummary -Name $sub.Name -Read $MarketplaceRead['RecordsRead'] -Written $MarketplaceWritten -PlanCharges $MarketplaceRead['PlanCharges'] -Unmatched $MarketplaceUnmatched -Estimated $MarketplaceRead['Estimated']) -Severity 'Info'
                    $MarketplaceOver = Get-MarketplaceUsageOverText -Matcher $MarketplaceMatcher -Rows $MarketplaceRows
                    if ($MarketplaceOver) { Write-Log -Message ('Marketplace usage: Azure sent more usage than its Marketplace records hold, and the rest is not in the file: {0}.' -f $MarketplaceOver) -Severity 'Info' }
                }
            }
            catch
            {
                $ConsumptionFailedThisSub = $true
                $StopError = $_
                $StopReason = Hide-RdaProxySignIn -Text $StopError.Exception.Message
                # The pages written leave out the bare rows that Marketplace records with a
                # meter id cover, and the held rows, so both are written also after a stop.
                if (-not $MarketplaceWriteBegun -and $null -ne $MarketplaceMatcher)
                {
                    try
                    {
                        $HeldResult = Resolve-MarketplaceHeldRow -Matcher $MarketplaceMatcher -Held $MarketplaceHeld -Partial
                        $MarketplaceLastRows = @(Get-MarketplaceRowsToWrite -Matcher $MarketplaceMatcher -Rows $MarketplaceRows -Stopped)
                        $RowsAfterPages = @($HeldResult.Rows) + $MarketplaceLastRows
                        $ConsumptionRecordsThisSub += Export-MarketplaceConsumption -Rows $RowsAfterPages
                        $MarketplaceWritten += $HeldResult.Matched + $MarketplaceLastRows.Count
                        $NegativeQuantityThisSub += Get-NegativeQuantityCount -Rows $RowsAfterPages
                    }
                    catch
                    {
                        Write-Log -Message ("Consumption for {0}: the Marketplace rows of the usage pages read could not be written: {1}" -f $sub.Name, $_.Exception.Message) -Severity 'Warning'
                    }
                }
                # The check and $CutAdvice are named only when the check failed or found a
                # cut, $CutAdvice also when rows of the last reported day are missing. A failure
                # after a check that found the pull complete is named as it is.
                $CheckFailed = $null -ne $CheckFrom -and -not $CheckDone
                if ($CheckFailed -and -not $MoreUsageFound)
                {
                    $StopReason = ("The usage pages may have ended early: a full page of {0} rows came with no next-page marker, and the check for usage from {1}, the last usage day read, failed: {2}" -f $FullPageRows, $LastDayText, $StopReason)
                }
                $ConsumptionFailureMessage = ("{0} (stopped at consumption page {1}, after {2} record(s); this subscription's consumption is INCOMPLETE)" -f $StopReason, $ConsumptionPageIndex, $ConsumptionRecordsThisSub)
                if ($CheckFailed -or $LastDayCut) { $ConsumptionFailureMessage += ' ' + $CutAdvice }
                $ConsumptionFailureFacts = (Get-RdaErrorFacts $StopError)
                Write-Log -Message ("Consumption query failed for {0}: {1}" -f $sub.Name, $ConsumptionFailureMessage) -Severity 'Warning'
                if ($MarketplaceRead['RecordsRead'] -gt 0)
                {
                    Write-Log -Message (Get-MarketplaceUsageSummary -Name $sub.Name -Read $MarketplaceRead['RecordsRead'] -Written $MarketplaceWritten -Stopped -Estimated $MarketplaceRead['Estimated']) -Severity 'Info'
                }
            }
            # The Marketplace usage of a failed read is missing from the file, so the
            # subscription's consumption is incomplete, as after a failed usage page. A
            # subscription whose offer has no Marketplace usage API ('Unsupported') is not:
            # the end of the run names it.
            if ($MarketplaceRead['Read'] -eq 'Unsupported')
            {
                if ($null -eq $Global:MarketplaceNotOfferedSubs) { $Global:MarketplaceNotOfferedSubs = @() }
                $Global:MarketplaceNotOfferedSubs += [pscustomobject]@{ Name = [string]$sub.Name; Id = [string]$sub.Id; Plan = [string]$MarketplaceRead['Plan'] }
            }
            if ($MarketplaceRead['Read'] -eq 'Failed')
            {
                $ConsumptionFailedThisSub = $true
                $MarketplaceFailureMessage = ("Marketplace usage could not be read: {0} (this subscription's consumption is INCOMPLETE)" -f $MarketplaceRead['Message'])
                $ConsumptionFailureMessage = if ([string]::IsNullOrEmpty($ConsumptionFailureMessage)) { $MarketplaceFailureMessage } else { '{0}; {1}' -f $ConsumptionFailureMessage, $MarketplaceFailureMessage }
                if ([string]::IsNullOrEmpty($ConsumptionFailureFacts)) { $ConsumptionFailureFacts = [string]$MarketplaceRead['Facts'] }
            }
            # Named, not changed: the rows stay as Azure gave them (the offline mask writes them
            # the same way and names them too).
            if (($NegativeQuantityThisSub + $EmptyMeterIdThisSub + $EmptyResourceIdThisSub) -gt 0)
            {
                Write-Log -Message ("Consumption for {0}: {1} written row(s) have a negative Quantity, {2} an empty MeterId and {3} an empty ResourceId. They are written as Azure gave them, but their usage is not counted." -f $sub.Name, $NegativeQuantityThisSub, $EmptyMeterIdThisSub, $EmptyResourceIdThisSub) -Severity 'Warning'
            }

            if ($null -eq $Global:ConsumptionRecordCount) { $Global:ConsumptionRecordCount = 0 }
            if ($null -eq $Global:ConsumptionFailedSubs) { $Global:ConsumptionFailedSubs = @() }
            $Global:ConsumptionRecordCount += $ConsumptionRecordsThisSub
            if ($ConsumptionFailedThisSub)
            {
                $Global:ConsumptionFailedSubs += [pscustomobject]@{
                    Name             = $sub.Name
                    Id               = $sub.Id
                    Message          = Protect-RdaText -Text $ConsumptionFailureMessage
                    Facts            = $ConsumptionFailureFacts
                    Complete         = $false
                    PageAtFailure    = $ConsumptionPageIndex
                    RecordsCollected = $ConsumptionRecordsThisSub
                    ReportFolder     = $ConsumptionReportFolder
                }
            }
            $script:ConsumptionEnded = @($script:ConsumptionEnded) + [string]$sub.Id
        }

        $DebugPreference = "Continue"
    }

    InitializeInventoryProcessing

    $script:PhaseTimings = [ordered]@{}
    # The -Obfuscate id query for the skipped network types (ResourceInventoryLoop).
    if ($null -ne $script:NetworkTokenQueryTime) { $script:PhaseTimings['Network id query for masked ids (-Obfuscate)'] = $script:NetworkTokenQueryTime }
    $script:CollectorFailuresThisRun = @()

    $MetricsPhaseTimer = [System.Diagnostics.Stopwatch]::StartNew()
    CreateMetricsJob
    $MetricsPhaseTimer.Stop()

    $CollectorPhaseTimer = [System.Diagnostics.Stopwatch]::StartNew()
    CreateResourceJobs
    $CollectorPhaseTimer.Stop()

    ProcessMetricsResult
    ProcessResourceResult

    # Nothing reads the collector output or the discovery rows after the inventory is written, and
    # on a large estate the report step needs that memory. The count stays in $Global:ResourceCount.
    $Global:SmaResources = $null
    $Global:Resources = $null
    # Setting the two globals to $null does not free the rows on its own. Az cmdlets leave their stream
    # handlers in the shared Azure session when they return, so the collector that made the last Azure
    # call piped into a filter (the VM or scale set size lookup) stays referenced, and with it the rows
    # it was given. The next Az cmdlet replaces those handlers; this read is that call, made from a
    # scope that holds no rows. The size lookup also adds a provider-registration handler to the shared
    # client factory, which keeps the same cmdlet referenced, and the read does not always remove it, so
    # it is removed by type; the next resource-manager cmdlet adds its own again. -ErrorAction Stop
    # sends any failure to the catch, so it is logged and the run goes on.
    try
    {
        $null = Get-AzContext -ErrorAction Stop
        [Microsoft.Azure.Commands.Common.Authentication.AzureSession]::Instance.ClientFactory.RemoveHandler([Microsoft.Azure.Commands.Common.Authentication.Models.RPRegistrationDelegatingHandler])
    }
    catch
    {
        Write-Log -Message ('Azure session read or handler removal after the release failed: {0}. The collector data may stay in memory until the next Azure call.' -f $_.Exception.Message) -NoConsole -ToDebugLog
    }
    [System.GC]::Collect()
    [System.GC]::WaitForPendingFinalizers()
    [System.GC]::Collect()

    if (!$SkipMetrics.IsPresent)
    {
        $script:PhaseTimings['Metrics collection (Azure Monitor)'] = $MetricsPhaseTimer.Elapsed
    }
    $script:PhaseTimings['Resource detail collection (service collectors)'] = $CollectorPhaseTimer.Elapsed

    if (!$SkipConsumption.IsPresent)
    {
        $ConsumptionPhaseTimer = [System.Diagnostics.Stopwatch]::StartNew()
        # Each subscription the phase came to the end of (GetResorceConsumption).
        $script:ConsumptionEnded = @()
        $ConsumptionStop = $null
        $RowsBefore = [int]$Global:ConsumptionRecordCount
        try
        {
            GetResorceConsumption
            $script:UsageRowsWritten = [int]$Global:ConsumptionRecordCount - $RowsBefore
            # The rows are on the disk, or no subscription counts as read: some disks (a network
            # share) take a write and say only here that it failed. Once a run: it waits for the disk.
            try { if (Test-Path -LiteralPath $Global:ConsumptionFileCsv) { $null | Export-CsvRow -LiteralPath $Global:ConsumptionFileCsv -ToDisk } }
            catch { $script:ConsumptionEnded = @(); throw }
        }
        catch
        {
            # Run-AllSubscriptions.ps1 takes it and collects the subscription again.
            if ($RunAllSubs.IsPresent) { throw }
            $ConsumptionStop = $_
        }
        if (-not $RunAllSubs.IsPresent)
        {
            # Read after the phase, whatever ended it: a subscription it did not come to
            # the end of is incomplete, as after a failed download.
            foreach ($NotEnded in @(Get-ConsumptionNotEndedEntries -Subscriptions @($Global:Subscriptions | Where-Object { [string]::IsNullOrEmpty($SubscriptionID) -or $_.Id -eq $SubscriptionID }) -Ended $script:ConsumptionEnded -Entries $Global:ConsumptionFailedSubs -StopError $ConsumptionStop -ReportFolder (Get-ReportFolderName)))
            {
                Write-Log -Message ("Consumption query failed for {0}: {1}" -f $NotEnded.Name, $NotEnded.Message) -Severity 'Error'
                $Global:ConsumptionFailedSubs = @($Global:ConsumptionFailedSubs) + $NotEnded
            }
        }
        $ConsumptionPhaseTimer.Stop()
        $script:PhaseTimings['Consumption / cost collection (billing)'] = $ConsumptionPhaseTimer.Elapsed
    }
}

function FinalizeOutputs
{
    function ProcessSummary()
    {
        # Set when Summary.ps1 fails: an HTML file left by a report step that failed part-way is
        # not a report to zip.
        $Global:HtmlReportFailed = $false
        if (-not (Test-Path -LiteralPath $Global:JsonFile))
        {
            # Summary.ps1 would only fail with 'Inventory JSON not found'; say why there is no report.
            Write-Log -Message ("No HTML report: the inventory {0} was not written. See the error above." -f $Global:JsonFile) -Severity 'Error'
            throw ("No HTML report: the inventory {0} was not written." -f $Global:JsonFile)
            # The caller of FinalizeOutputs takes the throw. Where nothing takes it, the step still stops here.
            return
        }

        Write-Log -Message ('Creating Summary Report') -Severity 'Info'
        Write-Log -Message ('Starting Summary Report Processing Job.') -Severity 'Info'

        if ($PSScriptRoot -like '*\*')
        {
            $SummaryPath = Get-ChildItem -LiteralPath ($PSScriptRoot + '\Extension\Summary.ps1') -Recurse
        }
        else
        {
            $SummaryPath = Get-ChildItem -LiteralPath ($PSScriptRoot + '/Extension/Summary.ps1') -Recurse
        }

        $ReportTenantId = if ($Obfuscate.IsPresent) { $null } else { $TenantID }
        # The header's subscription, for a run of one subscription: a subscription
        # with no resources has no record for Summary.ps1 to take the name from.
        # A run without -SubscriptionID over several subscriptions says how many
        # it covers (a count, so nothing to mask under -Obfuscate); naming the
        # first record's subscription would label the whole report with one.
        # Otherwise, under -Obfuscate, Summary.ps1 keeps taking it from the
        # first record (the masked name).
        # The count is of the subscriptions such a run inventories: the list
        # 'az account list' gives (outside Cloud Shell, LoginSession narrows it
        # to -TenantID when one is given), with the same filter az applies by
        # default (state exactly 'Enabled'), so a Disabled or Warned entry is
        # never counted as covered.
        $ReportSubscriptionName = $null
        $RunSubscriptionCount = @(@($Global:Subscriptions) | Where-Object { $null -ne $_ -and [string]$_.state -ceq 'Enabled' }).Count
        if ([string]::IsNullOrEmpty($SubscriptionID) -and $RunSubscriptionCount -gt 1)
        {
            $ReportSubscriptionName = '{0} subscriptions (consolidated)' -f $RunSubscriptionCount
        }
        elseif (-not $Obfuscate.IsPresent -and -not [string]::IsNullOrEmpty($SubscriptionID))
        {
            $ReportSubscriptionName = [string](@($Global:Subscriptions) | Where-Object { $null -ne $_ -and [string]$_.id -eq $SubscriptionID } | Select-Object -First 1).name
        }
        $ReportTitle = ('Azure Resource Inventory - {0}' -f $Global:ReportName)

        try
        {
            $null = & $SummaryPath -JsonFile $Global:JsonFile -HtmlFile $Global:HtmlFile -Title $ReportTitle -SubscriptionName $ReportSubscriptionName -TenantId $ReportTenantId -Version $Global:Version -ExtractionRunTime $Runtime -ReportingRunTime $ReportingRunTime -PhaseTimings $script:PhaseTimings -PlatOS $PlatformOS -ConsumptionFile $Global:ConsumptionFileCsv -CollectorFailures $script:CollectorFailuresThisRun
        }
        catch
        {
            $Global:HtmlReportFailed = $true
            Write-Log -Message ("HTML report generation FAILED: {0}" -f $_.Exception.Message) -Severity 'Error'
            Write-Log -Message ("The data files this run did write are still in {0}, but no HTML report or zip was produced for this run." -f $Global:DefaultPath) -Severity 'Error'
            throw
        }
    }

    ProcessSummary
}

# An error that nothing else takes must not end a direct run as a success. Under
# 'silentlycontinue' such an error (a command that is not there, a throw) skips
# its own line and the run goes on with no word, so it is taken here, wherever in
# this script or in a function it calls it comes up: it is printed and logged, and
# the run ends with exit 2, or with 3 or 5 when the lines on missing data are
# printed already. Under -RunAllSubs it goes on to the caller, as without this
# trap: Run-AllSubscriptions.ps1 names the subscription as failed and keeps it on
# its retry list.
# https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_trap
trap
{
    if ($RunAllSubs.IsPresent) { break }
    # The first line of the stack names the function's own line, also for a command that is not there.
    $StopAt = if ([string]$_.ScriptStackTrace -match '\A.*?([^\\/\r\n]+): line (\d+)\r?(\n|\z)') { ' at line {0} of {1}' -f $Matches[2], $Matches[1] } else { '' }
    $StopText = 'The run stopped on an error{0}: {1}' -f $StopAt, ([string]$_.Exception.Message -replace '\s*[\r\n]+\s*', ' ')
    # The functions files did not load whole, so nothing of theirs is used.
    if (-not (Get-Command -Name 'Exit-RdaProcess' -ErrorAction Ignore))
    {
        Write-Host ("ERROR: {0}. No report was written. Download the tool again, then re-run." -f $StopText.TrimEnd('.')) -ForegroundColor Red
        exit 2
    }
    Write-Log -Message $StopText -Severity 'Error'
    # The lines of a -Obfuscate run that could not be masked, if any.
    if ($null -ne $RdaMaskedScreen) { Write-RdaMaskFaultCount }
    if ($ZipWritten -and (Test-Path -LiteralPath $Global:ZipOutputFile))
    {
        Write-Log -Message ("The report {0} was written, but the run stopped before its end. Run the same command again." -f $Global:ZipOutputFile) -Severity 'Error'
        $StopCode = if (-not $DataIncomplete) { 2 } elseif ($CollectorFailureCount -gt 0) { 5 } else { 3 }
    }
    else
    {
        Write-Log -Message 'No report was written: the run stopped before its end. See the error above, fix the cause and re-run.' -Severity 'Error'
        $StopCode = 2
    }
    Exit-RdaProcess -Code $StopCode -OwnsProcess ([bool]$DirectRunOwnsProcess)
}

# The VM size lookup's sizes, holds and wait budget (Get-RdaVmSizeSkus) belong to
# this run of the script, in every mode: under -RunAllSubs the wrapper or a stream
# runs it once per subscription, so the lists and flags of the subscription before
# are dropped here and do not stay in memory for the rest of the run.
$Global:RdaVmSizeSkuCache = @{}
# The subscriptions of this run whose plan has no Marketplace usage list
# (GetResorceConsumption), in every mode: the wrapper or a stream reads it after each
# subscription (Test-MarketplaceNotOffered), a direct run prints it at its end.
$Global:MarketplaceNotOfferedSubs = @()
# The usage rows this call wrote, for the look at the usage file before the zip.
$script:UsageRowsWritten = 0

if (-not $RunAllSubs.IsPresent)
{
    # Run-wide health totals. The phases below only ever add to them, and a PowerShell
    # window keeps its globals between runs, so a direct run starts from zero: otherwise
    # its diagnostics log lists an earlier run's failures as this run's. Under -RunAllSubs
    # the wrapper (or stream worker) resets them once and adds up every subscription.
    $Global:ConsumptionRecordCount = 0
    $Global:ConsumptionFailedSubs = @()
    $Global:MetricsFailedSubs = @()
    $Global:CollectorFailures = @()
    # The network state: an earlier run must not leave the network
    # marked down or its VM size lists behind, and this is no stream process.
    # Under -RunAllSubs a network loss must stop the subscriptions after this one.
    Reset-RdaNetworkState
    $Global:RdaStreamProcess = $false
    # This run is a direct one: the network wait's last line names this script's
    # own command (it has no -Resume).
    $Global:RdaDirectRun = $true

    $PreFlightInventoryRoot = if ($OutputDirectory)
    {
        try { (Resolve-Path -LiteralPath $OutputDirectory -ErrorAction Stop).Path }
        catch { $OutputDirectory }
    }
    elseif ($PSVersionTable.Platform -eq 'Unix')
    {
        "$HOME/InventoryReports"
    }
    else
    {
        "C:\InventoryReports"
    }
    if (-not (Test-Path -LiteralPath $PreFlightInventoryRoot -PathType Container))
    {
        try { New-Item -Path $PreFlightInventoryRoot -ItemType Directory -Force | Out-Null }
        catch { Write-Verbose ("PreFlightInventoryRoot create failed at {0}: {1}" -f $PreFlightInventoryRoot, $_.Exception.Message) }
    }

    Write-Host "Running pre-flight checks..." -ForegroundColor Cyan

    if ($Service -and @($Service).Count -gt 0)
    {
        $PreFlightAvailableServices = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'Services') -Filter '*.ps1' -Recurse | ForEach-Object { $_.BaseName } | Sort-Object)
        # The collectors the run will pick, as the collector loop picks them (Select-RdaServiceCollector). Every
        # name must be a collector: a run that collected only the names that are would leave the others out of the
        # report with no error.
        $PreFlightPick = Select-RdaServiceCollector -Names $PreFlightAvailableServices -Service $Service
        $PreFlightMatchedServices = @($PreFlightPick.Selected)
        if (@($PreFlightMatchedServices).Count -eq 0)
        {
            Write-Host ("ERROR: -Service matched no collectors. Requested: [{0}]." -f ($Service -join ', ')) -ForegroundColor Red
            Write-Host ("Valid collector names: [{0}]" -f ($PreFlightAvailableServices -join ', ')) -ForegroundColor Yellow
            exit 1
        }
        if (@($PreFlightPick.Unmatched).Count -gt 0)
        {
            Write-Host ("ERROR: -Service names that are no collector: [{0}]. Requested: [{1}]. The run stopped before it signed in or wrote a report." -f (@($PreFlightPick.Unmatched) -join ', '), ($Service -join ', ')) -ForegroundColor Red
            Write-Host ("Valid collector names: [{0}]" -f ($PreFlightAvailableServices -join ', ')) -ForegroundColor Yellow
            exit 1
        }
        Write-Host ("Pre-flight: -Service will collect {0} of {1} collectors: [{2}]" -f @($PreFlightMatchedServices).Count, @($PreFlightAvailableServices).Count, ($PreFlightMatchedServices -join ', ')) -ForegroundColor Green
    }

    # A window from a day to the same day: the AVD user counts read the window's time from its start up to, not
    # including, its end, which is no time at all, and no other window may stand in for the one the run was
    # given. So such a window stops the run here.
    $PreFlightSameDay = [datetime]::MinValue
    if (-not [string]::IsNullOrEmpty($ConsumptionWindowStart) -and $ConsumptionWindowStart -ceq $ConsumptionWindowEnd -and [datetime]::TryParseExact($ConsumptionWindowStart, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$PreFlightSameDay))
    {
        Write-Host ("ERROR: -ConsumptionWindowStart and -ConsumptionWindowEnd are the same day ({0}). Pass an end day after the start day. The run stopped before it signed in or wrote a report." -f $ConsumptionWindowStart) -ForegroundColor Red
        exit 1
    }

    if (-not [string]::IsNullOrEmpty($ObfuscationDictionary))
    {
        if (-not $Obfuscate.IsPresent)
        {
            Write-Host "ERROR: -ObfuscationDictionary requires -Obfuscate (there are no obfuscation dictionaries to seed without it)." -ForegroundColor Red
            exit 1
        }
        if (-not (Test-Path -LiteralPath $ObfuscationDictionary -PathType Leaf))
        {
            Write-Host ("ERROR: -ObfuscationDictionary file not found: {0}" -f $ObfuscationDictionary) -ForegroundColor Red
            exit 1
        }
        try
        {
            $null = Get-Content -LiteralPath $ObfuscationDictionary -Raw | ConvertFrom-Json
        }
        catch
        {
            Write-Host ("ERROR: -ObfuscationDictionary is not valid JSON: {0}" -f $ObfuscationDictionary) -ForegroundColor Red
            exit 1
        }
        Write-Host ("Pre-flight: -ObfuscationDictionary will seed obfuscation tokens from {0}" -f $ObfuscationDictionary) -ForegroundColor Green
    }

    if (Get-Command Get-CloudDrive -ErrorAction SilentlyContinue)
    {
        $CheckCloudDrive = Get-CloudDrive 3>$null 2>$null
        if ($null -eq $CheckCloudDrive)
        {
            Write-Host ""
            Write-Host "WARNING: Cloud Shell detected, but no storage account is mounted." -ForegroundColor Yellow
            Write-Host "  Outputs in $PreFlightInventoryRoot will be lost when this Cloud Shell session ends." -ForegroundColor Yellow
            Write-Host "  To persist outputs, mount a storage account first:" -ForegroundColor Yellow
            Write-Host "    clouddrive mount" -ForegroundColor Yellow
            Write-Host "  Continuing in ephemeral mode - download the report ZIP from $PreFlightInventoryRoot before closing the shell." -ForegroundColor Yellow
            Write-Host ""
        }
        else
        {
            Write-Host ("Cloud Shell drive mounted: {0}" -f $CheckCloudDrive.Name) -ForegroundColor Green
        }
    }

    try
    {
        $RootItem = Get-Item -LiteralPath $PreFlightInventoryRoot -ErrorAction Stop
        $Drive = $RootItem.PSDrive
        if ($null -ne $Drive -and $null -ne $Drive.Free)
        {
            $FreeMB = [math]::Round($Drive.Free / 1MB, 0)
            if ($FreeMB -lt 100)
            {
                # exit, not throw: the catch below takes a throw as free space that
                # could not be read. It only warns, and the run would go on.
                Write-Host ("ERROR: Pre-flight: free disk space at {0} is {1} MB; the script needs at least 100 MB to start. Free space and re-run." -f $PreFlightInventoryRoot, $FreeMB) -ForegroundColor Red
                exit 1
            }
            elseif ($FreeMB -lt 500)
            {
                Write-Host ("WARNING: Free disk space at {0} is {1} MB. A large multi-subscription run can exceed this. Consider freeing space before running." -f $PreFlightInventoryRoot, $FreeMB) -ForegroundColor Yellow
            }
            else
            {
                Write-Host ("Free disk space: {0:N0} MB at {1}" -f $FreeMB, $PreFlightInventoryRoot) -ForegroundColor Green
            }
        }
    }
    catch
    {
        Write-Host ("WARNING: Could not determine free disk space at {0}: {1}" -f $PreFlightInventoryRoot, $_.Exception.Message) -ForegroundColor Yellow
    }

    $ProbePath = Join-Path $PreFlightInventoryRoot (".write-probe-{0}.tmp" -f ([guid]::NewGuid()))
    try
    {
        Set-Content -LiteralPath $ProbePath -Value 'preflight write probe' -Encoding utf8 -ErrorAction Stop
        $ProbeRead = Get-Content -LiteralPath $ProbePath -Raw -ErrorAction Stop
        if ($ProbeRead -notmatch 'preflight write probe')
        {
            throw "Write probe content mismatch (read back '$ProbeRead')"
        }
        Remove-Item -LiteralPath $ProbePath -Force -ErrorAction Stop
        Write-Host ("Write probe: OK ({0})" -f $PreFlightInventoryRoot) -ForegroundColor Green
    }
    catch
    {
        $ProbeError = $_.Exception.Message
        try { if (Test-Path -LiteralPath $ProbePath) { Remove-Item -LiteralPath $ProbePath -Force -ErrorAction SilentlyContinue } }
        catch { Write-Verbose ("Probe cleanup failed at {0}: {1}" -f $ProbePath, $_.Exception.Message) }
        # Stop here with exit 1, the way the -Service and -ObfuscationDictionary checks do:
        # a throw would end the run with exit 2 and the line of an unexpected error.
        Write-Host ("ERROR: Pre-flight: cannot write to {0}: {1}. This usually means readonly directory, denied permissions, antivirus or DLP product blocking writes, or a stale handle. Verify the directory is writable and re-run." -f $PreFlightInventoryRoot, $ProbeError) -ForegroundColor Red
        exit 1
    }

    # The real names of a -Obfuscate run's tokens, from before the sign-in.
    Start-RdaPrivateName -InventoryRoot $PreFlightInventoryRoot
    Write-Host "Pre-flight checks passed." -ForegroundColor Green
    Write-Host ""
}

# A direct run owns the health lists, so it starts them empty: a second run in
# the same session must not report the first run's failures. Under -RunAllSubs
# the wrapper (or its stream worker) empties them once at its own start and
# gathers every subscription's entries in them, so they are left alone here.
if (-not $RunAllSubs.IsPresent)
{
    $Global:CollectorFailures = @()
    $Global:MetricsFailedSubs = @()
    $Global:ConsumptionFailedSubs = @()
    $Global:ConsumptionRecordCount = 0
}

# How many entries each run-wide health list holds before this run adds any.
# Under -RunAllSubs the lists keep the entries of every subscription the wrapper
# (or stream worker) collected before this one, so the Diagnostics log takes
# only the entries after these counts. A direct run counts here, after the block
# above starts its lists from zero. Each list is read through Get-Variable, so a
# list that was never set counts as none, also under a caller's Set-StrictMode.
$script:HealthEntriesAtStart = @{
    CollectorFailuresFrom     = @(Get-Variable -Name 'CollectorFailures' -Scope Global -ErrorAction SilentlyContinue | ForEach-Object { $_.Value } | Where-Object { $null -ne $_ }).Count
    MetricsFailedSubsFrom     = @(Get-Variable -Name 'MetricsFailedSubs' -Scope Global -ErrorAction SilentlyContinue | ForEach-Object { $_.Value } | Where-Object { $null -ne $_ }).Count
    ConsumptionFailedSubsFrom = @(Get-Variable -Name 'ConsumptionFailedSubs' -Scope Global -ErrorAction SilentlyContinue | ForEach-Object { $_.Value } | Where-Object { $null -ne $_ }).Count
}

$Global:Runtime = Measure-Command -Expression {
    Variables
    RunInventorySetup

    $Global:PowerShellTranscriptFile = ($Global:DefaultPath + "Transcript_Log_" + $Global:ReportName + "_" + $Global:CurrentDateTime + ".txt")
    # The transcript is a local log: a direct run goes on without one.
    try { Start-Transcript -LiteralPath $Global:PowerShellTranscriptFile -UseMinimalHeader }
    catch { Write-RdaStepError -ErrorRecord $_ -Message 'No transcript of this run: {0}' -Severity 'Warning' -PassOn:$RunAllSubs }
}

# Reset, so a run whose processing step stops does not show the time of an earlier run in
# the same session.
$Global:ReportingRunTime = $null
$ProcessingEnded = $false
try
{
    $Global:ReportingRunTime = Measure-Command -Expression {
        ExecuteInventoryProcessing
    }
    $ProcessingEnded = $true
}
catch { Write-RdaStepError -ErrorRecord $_ -Message 'The collection stopped before its end, so this run makes no report: {0}' -PassOn:$RunAllSubs }
finally
{
    try { Stop-Transcript }
    catch { }
    # PowerShell itself writes the text of an error into the transcript, with the
    # user and password of a proxy when its address is in it.
    $null = Hide-RdaProxySignInInFile -Path $Global:PowerShellTranscriptFile
}

# No HTML report from an inventory whose run stopped after it was written.
if ($ProcessingEnded -or -not (Test-Path -LiteralPath $Global:JsonFile))
{
    $Global:HtmlReportFailed = $false
    try { FinalizeOutputs }
    catch
    {
        # A missing inventory and a failed Summary.ps1 are named by FinalizeOutputs itself.
        if ($RunAllSubs.IsPresent -or (-not $Global:HtmlReportFailed -and (Test-Path -LiteralPath $Global:JsonFile))) { Write-RdaStepError -ErrorRecord $_ -Message 'HTML report generation FAILED: {0}' -PassOn:$RunAllSubs }
        $Global:HtmlReportFailed = $true
    }
}

# Without the inventory or a finished HTML report there is no report to compress (the zip
# step below then says so), so the run does not announce it.
$ReportInputsReady = -not $Global:HtmlReportFailed -and (Test-Path -LiteralPath $Global:JsonFile) -and (Test-Path -LiteralPath $Global:HtmlFile)
if ($ReportInputsReady)
{
    Write-Log -Message ("Compressing Resources Output: {0}" -f $Global:ZipOutputFile) -Severity 'Info'
}

if ($Obfuscate.IsPresent)
{
    $Global:DictionaryFile = ($DefaultPath + "ObfuscationDictionary_" + $Global:ReportName + "_" + $CurrentDateTime + ".json")

    $Dictionary = Get-RdaObfuscationDictionary

    Write-RdaDataFile -Path $Global:DictionaryFile -Text ($Dictionary | ConvertTo-Json -depth 5)
    Write-Log -Message ("Obfuscation dictionary saved locally: {0}" -f $Global:DictionaryFile) -Severity 'Success'
    Write-Log -Message ("") -Severity 'Info'
    Write-Log -Message ("=== OBFUSCATION NOTICE ===") -Severity 'Warning'
    Write-Log -Message ("The following files remain LOCAL and should NOT be shared:") -Severity 'Warning'
    Write-Log -Message ("  - Dictionary: {0}" -f $Global:DictionaryFile) -Severity 'Warning'
    $MaskedScreen = Get-RdaMaskedScreen
    if ($null -ne $MaskedScreen -and ![string]::IsNullOrEmpty($MaskedScreen.NamesPath))
    {
        Write-Log -Message ("  - Real names: {0}" -f $MaskedScreen.NamesPath) -Severity 'Warning'
    }
    Write-Log -Message ("The transcript and the logs show tokens. Read one before you send it: a text of Azure in it can hold a name this run does not know.") -Severity 'Info'
    Write-Log -Message ("") -Severity 'Info'
    Write-Log -Message ("Partners may ask about obfuscated names (e.g. 'prod_a1b2c3d4-...'). Use the dictionary file to look up the real resource name and respond.") -Severity 'Info'
    Write-Log -Message ("Delete the dictionary and the file with the real names when no longer needed for security.") -Severity 'Warning'
}

if ($SkipMetrics.IsPresent)
{
    Write-RdaDataFile -Path $Global:MetricsJsonFile -Text (@{ Metrics = @() } | ConvertTo-Json -depth 5 -compress)
}
else
{
    $MetricsPattern = ('Metrics_{0}_{1}*.json' -f $Global:ReportName, $CurrentDateTime)
    $MetricsAny = @(Get-ChildItem -LiteralPath $DefaultPath -Filter $MetricsPattern -ErrorAction SilentlyContinue)
    if ($MetricsAny.Count -eq 0)
    {
        Write-RdaDataFile -Path $Global:MetricsJsonFile -Text (@{ Metrics = @() } | ConvertTo-Json -depth 5 -compress)
    }
}

$ConsumptionCreated = Test-Path -LiteralPath $Global:ConsumptionFileCsv

$ConsumptionEmpty = $false
if ($ConsumptionCreated)
{
    try
    {
        $ConsumptionEmpty = ((Get-Item -LiteralPath $Global:ConsumptionFileCsv -ErrorAction Stop).Length -eq 0)
    }
    catch
    {
        $ConsumptionEmpty = $true
    }
}

# Usage rows this call wrote and cannot read back are not a run without usage.
if ($script:UsageRowsWritten -gt 0) { Assert-RdaUsageFile -Path $Global:ConsumptionFileCsv -Rows $script:UsageRowsWritten }

if ($SkipConsumption.IsPresent -or !$ConsumptionCreated -or $ConsumptionEmpty)
{
    Write-RdaDataFile -Path $Global:ConsumptionFileCsv -Text "InstanceData,MeterCategory,MeterId,MeterName,MeterRegion,MeterSubCategory,Quantity,Unit,UsageStartTime,UsageEndTime,ResourceId,ResourceLocation,ConsumptionMeter,ReservationId,ReservationOrderId,Tags,DeploymentSku"
}

# Only JSON files named with this run's stamp go into the zip. With -OutputDirectory
# several runs can share one folder, and an earlier run's files there (its inventory,
# or its local-only dictionary) must not ship in this run's zip.
$JsonFiles = @(Get-ChildItem -LiteralPath $DefaultPath -Filter "*.json" | Where-Object { $_.Name -like "*_$($Global:CurrentDateTime)*" -and $_.Name -notlike "ObfuscationDictionary_*" -and $_.Name -notlike "Full_*" -and $_.Name -notlike "Heartbeat_*" -and $_.Name -notlike "DebugLog_*" -and $_.Name -notlike "ErrorLog_*" } | Select-Object -ExpandProperty FullName)

if ($Obfuscate.IsPresent)
{
    $DiagnosticsFile = Write-RdaShareableDiagnosticsLog -DefaultPath $DefaultPath -ReportName $Global:ReportName -RunDateTime $Global:CurrentDateTime -Version $Global:Version -PhaseTimings $script:PhaseTimings -Obfuscated:$Obfuscate.IsPresent @script:HealthEntriesAtStart

    $ShareableExtras = @()
    if (-not [string]::IsNullOrEmpty($DiagnosticsFile) -and (Test-Path -LiteralPath $DiagnosticsFile)) { $ShareableExtras += $DiagnosticsFile }
    # The archive expands wildcards in -Path, as Compress-Archive does; the escape
    # keeps an output folder with [ or ] in its name as written.
    $CompressionOutput = @{
        Path = @(@($Global:HtmlFile, $Global:ConsumptionFileCsv) + $ShareableExtras + $JsonFiles | ForEach-Object { [WildcardPattern]::Escape($_) })
        CompressionLevel = 'Fastest'
        DestinationPath = $Global:ZipOutputFile
    }
}
else
{
    $DiagnosticsFile = Write-RdaShareableDiagnosticsLog -DefaultPath $DefaultPath -ReportName $Global:ReportName -RunDateTime $Global:CurrentDateTime -Version $Global:Version -PhaseTimings $script:PhaseTimings @script:HealthEntriesAtStart
    $ShareableExtras = @()
    if (-not [string]::IsNullOrEmpty($DiagnosticsFile) -and (Test-Path -LiteralPath $DiagnosticsFile)) { $ShareableExtras += $DiagnosticsFile }

    # The archive expands wildcards in -Path, as Compress-Archive does; the escape
    # keeps an output folder with [ or ] in its name as written.
    $CompressionOutput = @{
        Path = @(@($Global:HtmlFile, $Global:ConsumptionFileCsv) + $ShareableExtras + $JsonFiles | ForEach-Object { [WildcardPattern]::Escape($_) })
        CompressionLevel = 'Fastest'
        DestinationPath = $Global:ZipOutputFile
    }
}

# Only this call finishing makes the zip this run's report: a file at the path can be
# one that was there before (Compress-RdaReportArchive then refuses to overwrite it).
# Compress-RdaReportArchive stops on any error and writes to a temp file that it moves
# into place only when done; -ErrorAction Stop keeps a stand-in for it to the same rule.
$ZipWritten = $true
try
{
    if ($ReportInputsReady) { Compress-RdaReportArchive @CompressionOutput -ErrorAction Stop } else { $ZipWritten = $false }
}
catch
{
    $ZipWritten = $false
    # Write-Log, not Write-Error: the script's 'silentlycontinue' preference hides Write-Error.
    Write-Log -Message ("Error Compressing Output File: {0}: {1}" -f $Global:ZipOutputFile, $_.Exception.Message) -Severity 'Error'
    # Only this run's files: in a reused output folder the zip's '*.json' input also matches
    # files of earlier runs, which may hold real names.
    $ManualZipFiles = @(Resolve-Path -Path $CompressionOutput.Path -ErrorAction SilentlyContinue | ForEach-Object { $_.ProviderPath } | Where-Object { (Split-Path -Leaf $_) -like "*$($Global:CurrentDateTime)*" } | Select-Object -Unique)
    Write-Log -Message ("Please zip the output files manually: {0}" -f ($ManualZipFiles -join ', ')) -Severity 'Error'
    if ($Obfuscate.IsPresent)
    {
        Write-Log -Message ("Add only those files: the obfuscation dictionary and PrivateNames_*.csv hold real names, and they, the transcript and the logs stay local.") -Severity 'Error'
    }
    # No removal here: Compress-RdaReportArchive moves its zip to the final name only as its
    # last step, so after a failure a file at that name is never this call's; it is left
    # alone and, like one that was there before, not named as this run's report.
}

if (-not $ReportInputsReady)
{
    Write-Log -Message ("There is no report to zip: the inventory or the HTML report was not written. See the errors above.") -Severity 'Error'
}
$ZipWritten = $ZipWritten -and (Test-Path -LiteralPath $Global:ZipOutputFile)

if ($ZipWritten)
{
    if (-not $RunAllSubs.IsPresent) { Set-RdaStopNotice -Line 'Interrupted (Ctrl+C) after the report was finished. The lines above say what is left to do, if anything.' }
    if ($Obfuscate.IsPresent)
    {
        Write-Log -Message ('Obfuscate mode: transcript log excluded from zip (kept locally for debug)') -Severity 'Info'
        Write-Log -Message ("The ZIP file is safe to share with AWS or partners.") -Severity 'Success'
    }
    else
    {
        Write-Log -Message ('Transcript log excluded from zip (kept locally for debug)') -Severity 'Info'
    }
}
# The times are shown as a success only when the run wrote its report.
$TimeSeverity = if ($ZipWritten) { 'Success' } else { 'Info' }

Write-Log -Message ("Execution Time: {0}" -f $Runtime) -Severity $TimeSeverity
Write-Log -Message ("Reporting Time: {0}" -f $(if ($null -ne $ReportingRunTime) { $ReportingRunTime } else { 'not measured, the processing step stopped' })) -Severity $TimeSeverity

# Direct runs only (the wrapper prints its own): the subscriptions whose
# consumption failed or is incomplete. Printed ahead of the report check below,
# so a run that wrote no report still ends with its 'No report was written' line.
if (-not $RunAllSubs.IsPresent) { Write-ConsumptionFailureSummary -Failures $Global:ConsumptionFailedSubs -RunSubscriptions @($Global:Subscriptions | Where-Object { $null -ne $_ -and ([string]::IsNullOrEmpty($SubscriptionID) -or $_.Id -eq $SubscriptionID) }) }

# A direct run reaches this point even when it wrote no report (collection stopped,
# or the HTML report or the zip failed), so it must not end as a success. Under
# -RunAllSubs the exit code is left alone: the wrapper treats any non-zero exit as a
# failed subscription and checks each subscription's zip itself.
if (-not $RunAllSubs.IsPresent -and -not $ZipWritten)
{
    Write-RdaMaskFaultCount
    Write-Log -Message ("No report was written: {0} was not created. See the errors above, fix the cause and re-run." -f $Global:ZipOutputFile) -Severity 'Error'
    Exit-RdaProcess -Code 2 -OwnsProcess ([bool]$DirectRunOwnsProcess)
}

# Under -RunAllSubs a run can reach this line with no zip: a zip step that failed printed
# its error above and the run went on. So name the zip only when this run wrote it.
# The exit code stays as it is: the wrapper checks the zip itself.
if ($ZipWritten)
{
    Write-Log -Message ("Reporting Data File: {0}" -f $Global:ZipOutputFile) -Severity 'Success'
}
else
{
    Write-Log -Message ("No report was written: {0} was not created. See the errors above, fix the cause and re-run." -f $Global:ZipOutputFile) -Severity 'Error'
}

# The lines of a direct -Obfuscate run that could not be masked since its transcript closed, if any.
if (-not $RunAllSubs.IsPresent) { Write-RdaMaskFaultCount }

# Direct runs only (the wrapper prints its own): subscriptions the up-front
# consumption data check passed with no usage values, and subscriptions the
# up-front role check skipped.
Write-NoUsageSummary -ConsumptionResult $script:ConsumptionCheckResult
Write-SkippedSubscriptionSummary -Decision $script:AccessSkipped

# A direct run that lost a collector still writes the report and zip, then exits 4.
# One whose billing download failed or stopped part-way for a subscription (other
# than for the sign-in), or whose network wait gave up, ends with the FAILED
# (consumption) or network lines and exits 3, and 5 with a collector failure as
# well: the codes Run-AllSubscriptions.ps1 uses. A direct run keeps
# no retry list: the command printed collects the subscription again.
# Under -RunAllSubs the wrapper treats any non-zero exit as a failed subscription and
# reports these through its own exit code, so this is skipped there.
# The zip check keeps these codes to runs that produced their report: no zip is made
# when the inventory or the HTML report is missing.
# A consumption phase skipped because the sign-in could not be refreshed (the
# '(auth)' entry) collected no billing data for any subscription of the run:
# each of them is listed and the run exits 3 (5), as the wrapper does for a
# sign-in skip (Get-ConsumptionMissingEntries).
$CollectorFailureCount = @(@($script:CollectorFailuresThisRun) | Where-Object { $null -ne $_ }).Count
$ConsumptionIncomplete = @(Get-ConsumptionMissingEntries -Entries $Global:ConsumptionFailedSubs -RunSubscriptions @($Global:Subscriptions | Where-Object { $null -ne $_ -and ([string]::IsNullOrEmpty($SubscriptionID) -or $_.Id -eq $SubscriptionID) }))
if (-not $RunAllSubs.IsPresent -and $ZipWritten)
{
    Write-MarketplaceNotOfferedSummary -Subscriptions $Global:MarketplaceNotOfferedSubs
    $ConsumptionSignInSkipped = @(@($Global:ConsumptionFailedSubs) | Where-Object { $null -ne $_ -and [string]$_.Id -eq '(auth)' }).Count -gt 0
    $RetryTenant = if (-not [string]::IsNullOrEmpty($TenantID)) { $TenantID } else { $script:RdaRunTenant }
    # Each command carries this run's resource group, settings, sign-in switches
    # and output switches (never -Secret).
    $RetrySettings = [ordered]@{ Obfuscate = $Obfuscate.IsPresent; SkipMetrics = $SkipMetrics.IsPresent; SkipConsumption = $SkipConsumption.IsPresent; IncludeNetworkResources = $IncludeNetworkResources.IsPresent; UseBatchMetrics = $UseBatchMetrics.IsPresent; DeviceLogin = $DeviceLogin.IsPresent; UseManagedIdentity = $UseManagedIdentity.IsPresent }
    $RetryArgs = @{ ResourceGroup = $ResourceGroup; Settings = $RetrySettings; Appid = [string]$Appid; Service = $Service; OutputDirectory = [string]$OutputDirectory; ObfuscationDictionary = $ObfuscationDictionary }
    $SignInAdvice = @(if ($ConsumptionSignInSkipped) { 'The consumption phase was skipped: no usable Azure context/token after one reconnect attempt. Sign in again (Connect-AzAccount), then collect it again.' })
    Write-ConsumptionFailedBanner -Entries $ConsumptionIncomplete -Advice (@($SignInAdvice) + @('To collect one again, run:') + @($ConsumptionIncomplete | ForEach-Object { '  ' + (Get-DirectRunRetryCommand -TenantID $RetryTenant -SubscriptionID $_.Id @RetryArgs) }))
    # Metrics left incomplete because Azure Monitor kept failing: the same lines and codes.
    # The banner gets every entry: it splits VM sizes from metrics before it
    # drops repeats, so a subscription with both keeps both lines.
    $MetricsIncomplete = @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs)
    Write-MetricsIncompleteBanner -Entries $Global:MetricsFailedSubs -Advice (@('To collect one again, run:') + @($MetricsIncomplete | ForEach-Object { '  ' + (Get-DirectRunRetryCommand -TenantID $RetryTenant -SubscriptionID $_.Id @RetryArgs) }))
    # A report written while Azure could not be reached for the whole network wait
    # (Test-RdaNetworkDown) is kept but incomplete, whether or not a phase listed a gap.
    $NetworkStopped = [bool](Get-Command -Name 'Test-RdaNetworkDown' -ErrorAction SilentlyContinue) -and (Test-RdaNetworkDown)
    if ($NetworkStopped)
    {
        Write-Log -Message 'Azure could not be reached for the whole network wait, so this report is incomplete. Once Azure can be reached, run the same ResourceInventory.ps1 command again.' -Severity 'Error'
    }
    $DataIncomplete = $ConsumptionIncomplete.Count -gt 0 -or $MetricsIncomplete.Count -gt 0 -or $NetworkStopped
    $DirectExitCode = if ($DataIncomplete -and $CollectorFailureCount -gt 0) { 5 } elseif ($DataIncomplete) { 3 } elseif ($CollectorFailureCount -gt 0) { 4 } else { 0 }
    # The same count for the lines printed since, if any could not be masked.
    Write-RdaMaskFaultCount
    # Code 0 too, not a plain end: a given-up Azure call can keep this process
    # open (see Exit-RdaProcess). Under -RunAllSubs the caller goes on. [bool]:
    # a copy of these lines run without the start-up line does not own a process.
    Exit-RdaProcess -Code $DirectExitCode -OwnsProcess ([bool]$DirectRunOwnsProcess)
}
