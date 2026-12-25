#requires -Version 7.2
param(
    $Subscriptions,
    $Resources, # The massive list of raw discovered infrastructure items (VMs, Disks, DBs)
    $Task, # String tracking the script task mode (e.g., 'Processing')
    $ConcurrencyLimit, # Number of concurrent threads allowed to run simultaneously
    $FilePath, # Root destination directory path for saving JSON data chunks
    $ResourceIdDictionary, # Map dictionary to replace original Resource IDs with obfuscated GUID values
    $ResourceNameDictionary, # Map dictionary to mask the actual human-readable names of the items
    [Alias('ResourceSubscriptionDictionary')]$ResourceSubDictionary, # Map dictionary to obfuscate subscription names
    [Alias('ResourceResourceGroupDictionary')]$ResourceGroupDictionary, # Map dictionary to obfuscate resource group names
    $Obfuscate, # Boolean flag toggle indicating whether sensitive infrastructure details should be masked
    $MetricsLookbackDays = 31, # Default tracking duration window determining how far back to ask Azure for data
    # Opt-in: ask the Azure Monitor batch API (metrics:getBatch) for up to 50
    # resources of one subscription, region and type in one request. Anything it
    # cannot answer goes through the per-resource Get-AzMetric path below.
    [Alias('UseMetricsBatch')]
    [switch]$UseBatchMetrics,
    # Subscriptions the -UseBatchMetrics preflight left without Microsoft.Insights
    # (the person said no, nobody could answer, the register failed or did not
    # finish in time): their metrics stay on the per-resource path this run.
    [string[]]$MetricsBatchPerCallSubscriptionIds = @(),
    # The batch API's regional endpoint, {0} being the region. Internal: tests
    # point it at a local listener.
    [string]$MetricsBatchEndpointFormat = 'https://{0}.metrics.monitor.azure.com',
    # Internal: seconds each Azure Monitor request may take. Tests lower it.
    [int]$MetricsCallTimeoutSeconds = 120,
    # Internal: the fewest seconds between two progress lines of the metrics
    # phase. Tests lower it.
    [int]$MetricsProgressSeconds = 300,
    # The answers of this subscription kept on disk while they are collected
    # (New-RdaMetricsProgress, Functions/MetricsProgress.Functions.ps1), or
    # $null when nothing is kept.
    $MetricsProgress
)


if (-not (Get-Command -Name 'Write-RdaProgress' -ErrorAction SilentlyContinue))
{
    $CommonFunctionsFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
    if (Test-Path -LiteralPath $CommonFunctionsFile -PathType Leaf)
    {
        . $CommonFunctionsFile
    }
}


# The masking of a -Obfuscate run's metric records: each record's ID, Name,
# Subscription and ResourceGroup become the tokens of its real id; a record whose
# id the run has not masked gets the masked ARM path of Get-ObfuscatedResourceId
# (from ResourceInventory.ps1), added to the dictionaries, and a record with no
# id has its fields masked with the run's tokens or free-text tokens. Records
# are changed in place. Run by this script on each batch of records, and by
# Protect-RdaReport.ps1 on the records of a finished plain report, so both mask
# a record the same way.
function Protect-RdaMetricRecord
{
    param($Metrics, $ResourceIdDictionary, $ResourceNameDictionary, $ResourceSubDictionary, $ResourceGroupDictionary)

    foreach ($metric in $Metrics)
    {
        $OriginalId = $metric.ID
        if (![string]::IsNullOrEmpty($OriginalId) -and $null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0 -and $ResourceIdDictionary.ContainsKey($OriginalId))
        {
            $metric.ID = $ResourceIdDictionary[$OriginalId]
            $metric.Name = $ResourceNameDictionary[$OriginalId]
            $metric.Subscription = $ResourceSubDictionary[$OriginalId]
            $metric.ResourceGroup = $ResourceGroupDictionary[$OriginalId]
        }
        else
        {
            if (![string]::IsNullOrEmpty($OriginalId))
            {
                # The masked path the inventory and consumption rows
                # get (Get-ObfuscatedResourceId), from the run's own
                # subscription, resource group and name tokens and their
                # prefix rule, and the row's fields are that path's
                # segments (Get-ObfuscatedResourceId records them).
                $ObfuscatedId = Get-ObfuscatedResourceId -ResourceId $OriginalId
                $ResourceIdDictionary[$OriginalId] = $ObfuscatedId
                $FbPrefix = Get-ObfuscationPrefix $OriginalId
                if (-not $ResourceNameDictionary.ContainsKey($OriginalId) -or [string]::IsNullOrEmpty($ResourceNameDictionary[$OriginalId])) { $ResourceNameDictionary[$OriginalId] = $FbPrefix + [guid]::NewGuid().ToString() }
                if (-not $ResourceSubDictionary.ContainsKey($OriginalId) -or [string]::IsNullOrEmpty($ResourceSubDictionary[$OriginalId])) { $ResourceSubDictionary[$OriginalId] = $FbPrefix + [guid]::NewGuid().ToString() }
                if (-not $ResourceGroupDictionary.ContainsKey($OriginalId) -or [string]::IsNullOrEmpty($ResourceGroupDictionary[$OriginalId])) { $ResourceGroupDictionary[$OriginalId] = $FbPrefix + [guid]::NewGuid().ToString() }

                $metric.ID = $ObfuscatedId
                $metric.Name = $ResourceNameDictionary[$OriginalId]
                $metric.Subscription = $ResourceSubDictionary[$OriginalId]
                $metric.ResourceGroup = $ResourceGroupDictionary[$OriginalId]
            }
            else
            {
                # A row with no id has nothing to look up by id: mask
                # its fields so no real name is left in the file.
                # The group, the subscription (when one subscription
                # has that display name; with two, the row does not
                # say which, so neither one's token is given) and the
                # name (when the run holds one resource of that name,
                # group and subscription) take the tokens the
                # inventory rows carry, so the row matches them by
                # name and group.
                # Any other field gets one token per real value, kept
                # in the run's free-text dictionary so the dictionary
                # file can reveal it.
                $Replaced = @{}
                $RealRgValue = [string]$metric.ResourceGroup
                if (-not [string]::IsNullOrEmpty($RealRgValue) -and $null -ne $Global:ObfuscationResourceGroupTokens -and $Global:ObfuscationResourceGroupTokens.ContainsKey($RealRgValue))
                {
                    $metric.ResourceGroup = $Global:ObfuscationResourceGroupTokens[$RealRgValue]
                    $Replaced['ResourceGroup'] = $true
                }
                $RealSubValue = [string]$metric.Subscription
                $SubIdsOfName = @(@($Global:Subscriptions) | Where-Object { $null -ne $_ -and [string]$_.name -eq $RealSubValue -and -not [string]::IsNullOrEmpty([string]$_.id) } | ForEach-Object { [string]$_.id } | Select-Object -Unique)
                if (-not [string]::IsNullOrEmpty($RealSubValue) -and $SubIdsOfName.Count -eq 1 -and $null -ne $Global:ObfuscationSubscriptionTokens -and $Global:ObfuscationSubscriptionTokens.ContainsKey($SubIdsOfName[0]))
                {
                    $metric.Subscription = $Global:ObfuscationSubscriptionTokens[$SubIdsOfName[0]]
                    $Replaced['Subscription'] = $true
                }
                # (Rows with no id are rare; this scans the names.)
                $RealNameValue = [string]$metric.Name
                if (-not [string]::IsNullOrEmpty($RealNameValue) -and -not [string]::IsNullOrEmpty($RealRgValue) -and $SubIdsOfName.Count -eq 1 -and $null -ne $ResourceNameDictionary)
                {
                    $NameHits = [System.Collections.Generic.List[string]]::new()
                    foreach ($NameKey in @($ResourceNameDictionary.Keys))
                    {
                        $KeyParts = ([string]$NameKey).Split('/')
                        if ($KeyParts.Count -lt 9 -or $KeyParts[1] -ine 'subscriptions' -or $KeyParts[2] -ine $SubIdsOfName[0] -or $KeyParts[3] -ine 'resourcegroups' -or $KeyParts[4] -ine $RealRgValue) { continue }
                        if ($KeyParts[-1] -ieq $RealNameValue -and -not [string]::IsNullOrEmpty($ResourceNameDictionary[$NameKey])) { $NameHits.Add([string]$ResourceNameDictionary[$NameKey]) }
                    }
                    if (@($NameHits | Select-Object -Unique).Count -eq 1)
                    {
                        $metric.Name = $NameHits[0]
                        $Replaced['Name'] = $true
                    }
                }
                foreach ($Field in 'Name', 'Subscription', 'ResourceGroup')
                {
                    $RealValue = [string]$metric.$Field
                    if ($Replaced.ContainsKey($Field) -or [string]::IsNullOrEmpty($RealValue)) { continue }
                    if ($null -eq $Global:FreeTextDictionary) { $Global:FreeTextDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]' }
                    if (-not $Global:FreeTextDictionary.ContainsKey($RealValue)) { $Global:FreeTextDictionary[$RealValue] = (Get-ObfuscationPrefix $RealValue) + [guid]::NewGuid().ToString() }
                    $metric.$Field = $Global:FreeTextDictionary[$RealValue]
                }
            }
        }
    }
}

# Under -Obfuscate a metric row whose resource the inventory does not hold is
# masked with Get-ObfuscatedResourceId from ResourceInventory.ps1, so its id
# and fields match the inventory and consumption rows. This script is run by
# ResourceInventory.ps1, which defines it; run on its own, the rows could not
# be masked that way, so it stops before any Azure call.
if ($Obfuscate -and $Task -eq 'Processing' -and -not (Get-Command -Name 'Get-ObfuscatedResourceId' -CommandType Function -ErrorAction SilentlyContinue))
{
    throw 'Metrics.ps1 -Obfuscate needs Get-ObfuscatedResourceId from ResourceInventory.ps1. Run ResourceInventory.ps1 (or Run-AllSubscriptions.ps1) -Obfuscate, which runs this script.'
}

# One Azure Monitor metric request. Every request for the estate is built before
# the first call, and a class instance takes a fraction of the memory of a
# [PSCustomObject] with the same fields. Fields are untyped so $null stays $null
# ([string] would turn it into ''). Create instances on this thread only: the
# type name does not resolve inside ForEach-Object -Parallel, though instances
# passed in are readable there.
class RdaMetricDefinition
{
    $MetricIndex
    $MetricName
    $StartTime
    $EndTime
    $Interval
    $Aggregation
    $Measure
    $Id
    $SubName
    $ResourceGroup
    $Name
    $Location
    $Service
    $Series
}

# For the summary log: of the given resource ids (Azure Monitor answered 404 for them), the ones
# Resource Graph lists as being deleted, mapped to that state (for example a PostgreSQL flexible
# server whose properties.state is 'Dropping'). Read only for those ids, so a run with no 404
# reads nothing. Matching ignores case.
function Get-MetricDeletingState
{
    param($Resources, [string[]]$Ids)

    $Found = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (@($Ids).Count -eq 0) { return $Found }
    $Wanted = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Ids), [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($Resource in $Resources)
    {
        $Id = [string]$Resource.Id
        if ([string]::IsNullOrEmpty($Id) -or -not $Wanted.Contains($Id) -or $Found.ContainsKey($Id)) { continue }
        $Properties = $Resource.properties
        if ($null -eq $Properties) { continue }
        foreach ($Field in 'state', 'status', 'provisioningState')
        {
            $Value = [string]$Properties.$Field
            if ($Value -match '^(dropping|deleting)$')
            {
                $Found[$Id] = $Value
                break
            }
        }
    }
    return $Found
}

# Definitions of one resource that share a time window, time grain and aggregation
# can be fetched with one Get-AzMetric call, since -MetricName takes several names.
# -AggregationType takes a single value, so different aggregations stay separate
# calls. Time grains are compared as TimeSpan, so '1:00:00' and '01:00:00' match.
function Get-MetricGroupKey
{
    param($Def)

    $Grain = [timespan]::Zero
    $GrainKey = if ([timespan]::TryParse([string]$Def.Interval, [cultureinfo]::InvariantCulture, [ref]$Grain)) { $Grain.Ticks } else { [string]$Def.Interval }
    return ('{0}|{1}|{2}|{3}' -f ([datetime]$Def.StartTime).Ticks, ([datetime]$Def.EndTime).Ticks, $GrainKey, $Def.Aggregation)
}

# Returns a list of groups; each group is an array of definitions, in their original
# order, that can share one Get-AzMetric call. A resource's definitions are added
# consecutively, so grouping only looks within a run of definitions that share the
# same resource Id. Azure Monitor accepts at most 20 metric names in one request, so
# a group holds at most $MaxMetricNames distinct names; definitions that share a
# metric name stay in the same group.
function Group-MetricDefinition
{
    param($MetricDefs, [int]$MaxMetricNames = 20)

    $MetricGroups = [System.Collections.Generic.List[object]]::new()
    $ResourceGroups = [ordered]@{}
    $GroupResourceId = $null
    foreach ($Def in $MetricDefs)
    {
        if (-not [string]::Equals([string]$Def.Id, $GroupResourceId, [System.StringComparison]::Ordinal))
        {
            foreach ($Members in $ResourceGroups.Values) { $MetricGroups.Add($Members.ToArray()) }
            $ResourceGroups.Clear()
            $GroupResourceId = [string]$Def.Id
        }
        $GroupKey = Get-MetricGroupKey -Def $Def
        if (-not $ResourceGroups.Contains($GroupKey)) { $ResourceGroups[$GroupKey] = [System.Collections.Generic.List[object]]::new() }
        $ResourceGroups[$GroupKey].Add($Def)
    }
    foreach ($Members in $ResourceGroups.Values) { $MetricGroups.Add($Members.ToArray()) }

    # Split every group that names more than $MaxMetricNames metrics.
    $Capped = [System.Collections.Generic.List[object]]::new()
    foreach ($Group in $MetricGroups)
    {
        $Chunks = [System.Collections.Generic.List[object]]::new()
        $ChunkOfName = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $NamesInLast = 0
        foreach ($Def in $Group)
        {
            $Name = [string]$Def.MetricName
            if (-not $ChunkOfName.ContainsKey($Name))
            {
                if ($Chunks.Count -eq 0 -or $NamesInLast -ge $MaxMetricNames)
                {
                    $Chunks.Add([System.Collections.Generic.List[object]]::new())
                    $NamesInLast = 0
                }
                $ChunkOfName[$Name] = $Chunks.Count - 1
                $NamesInLast++
            }
            $Chunks[$ChunkOfName[$Name]].Add($Def)
        }
        foreach ($Chunk in $Chunks) { $Capped.Add($Chunk.ToArray()) }
    }

    Write-Output -NoEnumerate -InputObject $Capped
}

# What the batch API needs to know of one resource id: its subscription and its
# metric namespace (the resource type, lower case, for example
# 'microsoft.sql/servers/databases'). $null when the id is not a plain ARM
# resource id (no resource group, an extension resource with a second
# '/providers/', an odd number of type and name parts), which the batch call
# cannot express, so that resource keeps the per-resource path.
# A metrics data plane token (Get-AzAccessToken with $TokenArgs), with the time
# limit of a Resource Graph page (Invoke-RdaBoundedCommand), so a token call on a
# dead connection cannot hang the phase; it throws as Get-AzAccessToken does,
# and a call that runs out of time throws a TimeoutException.
function Get-RdaMetricsToken
{
    param([Parameter(Mandatory = $true)][hashtable]$TokenArgs)
    if (Get-Command -Name 'Invoke-RdaBoundedCommand' -ErrorAction SilentlyContinue)
    {
        return Invoke-RdaBoundedCommand -CommandName 'Get-AzAccessToken' -Parameters $TokenArgs -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph)
    }
    return Get-AzAccessToken @TokenArgs
}

function Get-MetricBatchTarget
{
    param([string]$Id)

    if ([string]::IsNullOrEmpty($Id)) { return $null }
    if ($Id -notmatch '^/subscriptions/([^/]+)/resourcegroups/[^/]+/providers/(.+)$') { return $null }
    $SubscriptionId = $Matches[1]
    $ProviderPart = $Matches[2]
    if ($ProviderPart -match '(?i)/providers/') { return $null }
    $Parts = @($ProviderPart -split '/')
    if ($Parts.Count -lt 3 -or ($Parts.Count % 2) -ne 1) { return $null }
    foreach ($Part in $Parts) { if ([string]::IsNullOrEmpty($Part)) { return $null } }
    $Types = for ($Pi = 1; $Pi -lt $Parts.Count; $Pi += 2) { $Parts[$Pi] }
    return [pscustomobject]@{
        SubscriptionId = $SubscriptionId.ToLowerInvariant()
        Namespace      = (@($Parts[0]) + @($Types) -join '/').ToLowerInvariant()
    }
}

# A time grain as the batch API takes it (ISO 8601: 'PT1H', 'P1D', 'PT1M'), or
# $null when it is not a time span.
function ConvertTo-MetricBatchInterval
{
    param($Interval)

    $Grain = [timespan]::Zero
    if (-not [timespan]::TryParse([string]$Interval, [cultureinfo]::InvariantCulture, [ref]$Grain) -or $Grain -le [timespan]::Zero) { return $null }
    return [System.Xml.XmlConvert]::ToString($Grain)
}

# Splits the per-resource groups (Group-MetricDefinition) into work items, in
# order of first appearance:
#   - a batch unit: groups of up to $MaxResources distinct resources that share
#     subscription, region, namespace, metric-name set, time window, time grain
#     and aggregation, so one getBatch request answers all of them;
#   - a plain group (the group's own array), for a group the batch call cannot
#     express, or of a subscription not in $AllowedSubscriptionIds; it goes
#     through the per-resource path exactly as without -UseBatchMetrics.
# Resource ids are compared without case. A resource listed twice joins the
# same unit and each of its groups gets the same answer.
function New-MetricBatchPlan
{
    param(
        $MetricGroups,
        $AllowedSubscriptionIds,
        [int]$MaxResources = 50
    )

    $Allowed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($AllowedId in @($AllowedSubscriptionIds)) { if (-not [string]::IsNullOrEmpty([string]$AllowedId)) { [void]$Allowed.Add([string]$AllowedId) } }
    $Aggregations = @('Average', 'Maximum', 'Minimum', 'Total', 'Count')

    $Items = [System.Collections.Generic.List[object]]::new()
    $OpenUnits = @{}
    foreach ($Group in $MetricGroups)
    {
        $First = $Group[0]
        $Target = Get-MetricBatchTarget -Id ([string]$First.Id)
        $Region = ([string]$First.Location).ToLowerInvariant()
        $IsoGrain = ConvertTo-MetricBatchInterval -Interval $First.Interval
        $Expressible = $null -ne $Target -and $Allowed.Contains($Target.SubscriptionId) -and $Region -match '^[a-z0-9]+$' -and $Region -ne 'global' -and $null -ne $IsoGrain -and $Aggregations -contains [string]$First.Aggregation -and $First.StartTime -is [datetime] -and $First.EndTime -is [datetime]
        if (-not $Expressible)
        {
            $Items.Add($Group)
            continue
        }

        # Distinct names without regard to case, as Group-MetricDefinition groups them.
        $NameSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $Names = [string[]]@($Group | ForEach-Object { [string]$_.MetricName } | Where-Object { $NameSet.Add($_) })
        $NameKey = (@($Names | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object) -join '|')
        $Key = '{0}|{1}|{2}|{3}|{4}' -f $Target.SubscriptionId, $Region, $Target.Namespace, $NameKey, (Get-MetricGroupKey -Def $First)
        $ResourceKey = ([string]$First.Id).TrimEnd('/').ToLowerInvariant()

        $Unit = $OpenUnits[$Key]
        if ($null -ne $Unit -and -not $Unit.ResourceSet.Contains($ResourceKey) -and $Unit.ResourceSet.Count -ge $MaxResources)
        {
            $Unit = $null
        }
        if ($null -eq $Unit)
        {
            $Unit = [pscustomobject]@{
                RdaBatchUnit   = $true
                SubscriptionId = $Target.SubscriptionId
                Region         = $Region
                Namespace      = $Target.Namespace
                MetricNames    = $Names
                Aggregation    = [string]$First.Aggregation
                Interval       = $IsoGrain
                StartTime      = ([datetime]$First.StartTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [cultureinfo]::InvariantCulture)
                EndTime        = ([datetime]$First.EndTime).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [cultureinfo]::InvariantCulture)
                Groups         = [System.Collections.Generic.List[object]]::new()
                ResourceIds    = [System.Collections.Generic.List[string]]::new()
                ResourceSet    = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
                DefCount       = 0
            }
            $OpenUnits[$Key] = $Unit
            $Items.Add($Unit)
        }
        if ($Unit.ResourceSet.Add($ResourceKey)) { $Unit.ResourceIds.Add($ResourceKey) }
        $Unit.Groups.Add($Group)
        $Unit.DefCount += @($Group).Count
    }

    Write-Output -NoEnumerate -InputObject $Items
}

# The number of metric definitions in one work item: a plain group (an array)
# or a batch unit.
function Get-MetricWorkItemDefCount
{
    param($Item)
    if ($Item -is [System.Array]) { return $Item.Count }
    if ($null -ne $Item.PSObject.Properties['DefCount']) { return [int]$Item.DefCount }
    return @($Item).Count
}

# -Task 'Estimate' builds the same definitions, from the same lists, and returns
# their request counts (below) before anything is asked of Azure.
if ($Task -eq 'Processing' -or $Task -eq 'Estimate')
{
    function Write-MetricsDiag([string]$Line)
    {
        Write-Log -Message ('[Metrics] ' + $Line) -NoConsole -ToDebugLog
    }
    # Instantiate a clean, empty generic PowerShell Custom Object container
    $Tmp = New-Object PSObject

    # Attach a custom note property placeholder string to hold metrics arrays later on
    $Tmp | Add-Member -MemberType NoteProperty -Name Metrics -Value NotSet

    # Swap the placeholder property value for a highly optimized, thread-safe concurrent collection bucket
    $Tmp.Metrics = [System.Collections.Concurrent.ConcurrentBag[psobject]]::new()

    # Create a dynamic, variable-length list array to track specific metric request definitions
    $MetricDefs = [System.Collections.Generic.List[object]]::new()

    # Convert the lookback parameter integer into a clean negative integer value for time calculations
    $MetricsLookbackPeriodDays = -1 * [math]::Abs([int]$MetricsLookbackDays)

    # Calculate the exact starting time date object by rolling back the calendar based on the lookback value
    $MetricStartTime = (Get-Date).AddDays($MetricsLookbackPeriodDays)

    # Record the precise real-time timestamp representing the current end time marker
    $MetricEndTime = (Get-Date)
    # Establish an offset timestamp rolled back exactly 24 hours ago
    $MetricTimeOneDay = (Get-Date).AddDays(-1)

    $SubLookup = @{}
    foreach ($subItem in $Subscriptions)
    {
        if ($null -ne $subItem -and ![string]::IsNullOrEmpty($subItem.id))
        {
            $SubLookup[$subItem.id] = $subItem
        }
    }

    # Define VM Metrics
    $VirtualMachines = $Resources | Where-Object { $_.TYPE -eq 'microsoft.compute/virtualmachines' }

    $MetricCountId = 1;

    if ($VirtualMachines)
    {
        foreach ($virtualMachine in $VirtualMachines)
        {
            $Subscription = $SubLookup[$virtualMachine.subscriptionId]
            # Construct and append a custom configuration object onto the main definitions table for CPU metrics
            $MetricDefs.Add([RdaMetricDefinition]@{
                    MetricIndex = $MetricCountId++;
                    MetricName = 'Percentage CPU';
                    StartTime = $MetricStartTime;
                    EndTime = $MetricEndTime;
                    Interval = '1:00:00';
                    Aggregation = 'Maximum';
                    Measure = 'Average';
                    Id = $virtualMachine.Id;
                    SubName = $Subscription.Name;
                    ResourceGroup = $virtualMachine.ResourceGroup;
                    Name = $virtualMachine.Name;
                    Location = $virtualMachine.Location;
                    Service = 'Virtual Machines';
                    Series = 'true'
                })
            # Construct and append an additional layout tracking object focused strictly on VM memory capacity
            $MetricDefs.Add([RdaMetricDefinition]@{
                    MetricIndex = $MetricCountId++;
                    MetricName = 'Available Memory Bytes';
                    StartTime = $MetricStartTime;
                    EndTime = $MetricEndTime;
                    Interval = '1:00:00';
                    Aggregation = 'Minimum';
                    Measure = 'Average';
                    Id = $virtualMachine.Id;
                    SubName = $Subscription.Name;
                    ResourceGroup = $virtualMachine.ResourceGroup;
                    Name = $virtualMachine.Name;
                    Location = $virtualMachine.Location;
                    Service = 'Virtual Machines';
                    Series = 'true'
                })
        }
    }

    $ManagedDisks = $Resources | Where-Object { $_.TYPE -eq 'microsoft.compute/disks' -and -not [string]::IsNullOrEmpty($_.ManagedBy) }

    if ($ManagedDisks)
    {
        foreach ($managedDisk in $ManagedDisks)
        {
            $Subscription = $SubLookup[$managedDisk.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'Composite Disk Read Operations/sec'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $managedDisk.Id; SubName = $Subscription.Name; ResourceGroup = $managedDisk.ResourceGroup; Name = $managedDisk.Name; Location = $managedDisk.Location; Service = 'Managed Disk'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'Composite Disk Write Operations/sec'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $managedDisk.Id; SubName = $Subscription.Name; ResourceGroup = $managedDisk.ResourceGroup; Name = $managedDisk.Name; Location = $managedDisk.Location; Service = 'Managed Disk'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'Composite Disk Read Bytes/sec'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $managedDisk.Id; SubName = $Subscription.Name; ResourceGroup = $managedDisk.ResourceGroup; Name = $managedDisk.Name; Location = $managedDisk.Location; Service = 'Managed Disk'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'Composite Disk Write Bytes/sec'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $managedDisk.Id; SubName = $Subscription.Name; ResourceGroup = $managedDisk.ResourceGroup; Name = $managedDisk.Name; Location = $managedDisk.Location; Service = 'Managed Disk'; Series = 'true' })
        }
    }

    #Define SQL Metrics

    $SqlDatabases = $Resources | Where-Object { $_.TYPE -eq 'microsoft.sql/servers/databases' -and $_.name -ne 'master' }

    if ($SqlDatabases)
    {
        foreach ($sqlDb in $SqlDatabases)
        {
            $Subscription = $SubLookup[$sqlDb.subscriptionId]

            # The SKU fields of the row. Each is read only when the row has it, so
            # that a caller's Set-StrictMode allows a row without it (the row of a
            # database in an elastic pool can have an SKU and no
            # properties.currentSku).
            $Sku = if ($null -ne $sqlDb.PSObject.Properties['sku']) { $sqlDb.sku } else { $null }
            $SkuTier = if ($null -ne $Sku -and $null -ne $Sku.PSObject.Properties['tier']) { [string]$Sku.tier } else { '' }
            $SkuName = if ($null -ne $Sku -and $null -ne $Sku.PSObject.Properties['name']) { [string]$Sku.name } else { '' }
            $DbProperties = if ($null -ne $sqlDb.PSObject.Properties['properties']) { $sqlDb.properties } else { $null }
            $CurrentSku = if ($null -ne $DbProperties -and $null -ne $DbProperties.PSObject.Properties['currentSku']) { $DbProperties.currentSku } else { $null }
            $CurrentTier = if ($null -ne $CurrentSku -and $null -ne $CurrentSku.PSObject.Properties['tier']) { [string]$CurrentSku.tier } else { '' }
            $CurrentName = if ($null -ne $CurrentSku -and $null -ne $CurrentSku.PSObject.Properties['name']) { [string]$CurrentSku.name } else { '' }
            $Objective = if ($null -ne $DbProperties -and $null -ne $DbProperties.PSObject.Properties['currentServiceObjectiveName']) { [string]$DbProperties.currentServiceObjectiveName } else { '' }

            # A dedicated SQL pool (formerly SQL DW) is a database of the DataWarehouse
            # SKU tier, whose kind holds 'datawarehouse'. It has DWU metrics, and Azure
            # rejects the DTU, storage and log IO ones for it (BadRequest): the
            # Microsoft.Sql/servers/databases list marks them "Not applicable to data
            # warehouses", and dwu_limit and dwu_used "Applies only to data warehouses":
            # https://learn.microsoft.com/en-us/azure/azure-monitor/reference/supported-metrics/microsoft-sql-servers-databases-metrics
            # Its limit and use are asked like dtu_limit and dtu_used below.
            if ([string]$sqlDb.kind -match 'datawarehouse' -or $SkuTier -eq 'DataWarehouse')
            {
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'dwu_limit'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'dwu_used'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'true' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'true' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'physical_data_read_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
                continue
            }

            if ($sqlDb.kind -match 'vcore')
            {
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_limit'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_used'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'true' })

                if ($sqlDb.kind -match 'serverless')
                {
                    $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'app_cpu_billed'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '0.00:01:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
                }
            }
            else
            {
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'dtu_limit'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'dtu_used'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'true' })
            }

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'allocated_data_storage'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Average'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'storage'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })

            # A Hyperscale database has no storage_percent: the list cited above marks
            # it "Not applicable to data warehouses or hyperscale databases", and Azure
            # rejects it (BadRequest). Such a database is known by its SKU tier (its
            # sku or its properties.currentSku) or by a name that starts with HS_: of one
            # of these two SKUs, or of its current service objective (HS_Gen5_2):
            # https://learn.microsoft.com/en-us/rest/api/sql/databases/get
            # The service objective it was asked to change to does not count: until the
            # change is done it is a database of its old tier.
            # Its storage and allocated_data_storage are asked as for any database.
            $IsHyperscale = $SkuTier -eq 'Hyperscale' -or $CurrentTier -eq 'Hyperscale' -or $SkuName -like 'HS_*' -or $CurrentName -like 'HS_*' -or $Objective -like 'HS_*'
            if (-not $IsHyperscale)
            {
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'storage_percent'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
            }

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'physical_data_read_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'log_write_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Largest'; Id = $sqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $sqlDb.ResourceGroup; Name = $sqlDb.Name; Location = $sqlDb.Location; Service = 'SQL Database'; Series = 'false' })
        }
    }

    # Define App Service Metrics

    $AppServices = $Resources | Where-Object { $_.TYPE -eq 'microsoft.web/sites' }

    if ($AppServices)
    {
        # Hosting plan id -> the plan's sku, from the plan rows already in $Resources,
        # so reading an app's plan costs no Azure call. Keys are lower case because a
        # site's serverFarmId can differ in case from the plan row's id.
        $PlanSkuLookup = @{}
        foreach ($PlanRow in ($Resources | Where-Object { $_.TYPE -eq 'microsoft.web/serverfarms' }))
        {
            if ($PlanRow.id -is [string] -and $PlanRow.id -ne '')
            {
                $PlanSkuLookup[$PlanRow.id.ToLowerInvariant()] = $PlanRow.sku
            }
        }

        foreach ($app in $AppServices)
        {
            $Subscription = $SubLookup[$app.subscriptionId]

            # A function app on a Flex Consumption plan (SKU FC1, tier FlexConsumption)
            # does not offer FunctionExecutionCount or FunctionExecutionUnits. It is
            # asked for its own five instead: executions and execution units, each
            # split into always-ready and on-demand, and the always-ready baseline.
            # They use the window, grain and aggregation of the two, so they share one
            # request and their records have the same fields. An app whose plan cannot
            # be read (no plan id, plan row not listed, no SKU, or a malformed value)
            # keeps the two metrics.
            $IsFlexConsumption = $false
            $FarmId = $app.properties.serverFarmId
            if ($FarmId -is [string] -and $FarmId -ne '')
            {
                $PlanSku = $PlanSkuLookup[$FarmId.ToLowerInvariant()]
                if ($null -ne $PlanSku -and $PlanSku -isnot [string])
                {
                    $IsFlexConsumption = ($PlanSku.name -is [string] -and $PlanSku.name -eq 'FC1') -or ($PlanSku.tier -is [string] -and $PlanSku.tier -eq 'FlexConsumption')
                }
            }

            if ($app.kind -match 'functionapp' -and -not $IsFlexConsumption)
            {
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'FunctionExecutionCount'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $app.Id; SubName = $Subscription.Name; ResourceGroup = $app.ResourceGroup; Name = $app.Name; Location = $app.Location; Service = 'Functions'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'FunctionExecutionUnits'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $app.Id; SubName = $Subscription.Name; ResourceGroup = $app.ResourceGroup; Name = $app.Name; Location = $app.Location; Service = 'Functions'; Series = 'false' })
            }
            elseif ($app.kind -match 'functionapp')
            {
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'AlwaysReadyFunctionExecutionCount'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $app.Id; SubName = $Subscription.Name; ResourceGroup = $app.ResourceGroup; Name = $app.Name; Location = $app.Location; Service = 'Functions'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'OnDemandFunctionExecutionCount'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $app.Id; SubName = $Subscription.Name; ResourceGroup = $app.ResourceGroup; Name = $app.Name; Location = $app.Location; Service = 'Functions'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'AlwaysReadyFunctionExecutionUnits'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $app.Id; SubName = $Subscription.Name; ResourceGroup = $app.ResourceGroup; Name = $app.Name; Location = $app.Location; Service = 'Functions'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'OnDemandFunctionExecutionUnits'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $app.Id; SubName = $Subscription.Name; ResourceGroup = $app.ResourceGroup; Name = $app.Name; Location = $app.Location; Service = 'Functions'; Series = 'false' })
                $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'AlwaysReadyUnits'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '1.00:00:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $app.Id; SubName = $Subscription.Name; ResourceGroup = $app.ResourceGroup; Name = $app.Name; Location = $app.Location; Service = 'Functions'; Series = 'false' })
            }
        }
    }

    # Define MariaDB Metrics

    $MariaDbs = $Resources | Where-Object { $_.TYPE -eq 'microsoft.dbformariadb/servers' }

    if ($MariaDbs)
    {
        foreach ($mariaDb in $MariaDbs)
        {
            $Subscription = $SubLookup[$mariaDb.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $mariaDb.Id; SubName = $Subscription.Name; ResourceGroup = $mariaDb.ResourceGroup; Name = $mariaDb.Name; Location = $mariaDb.Location; Service = 'MariaDB'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'memory_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $mariaDb.Id; SubName = $Subscription.Name; ResourceGroup = $mariaDb.ResourceGroup; Name = $mariaDb.Name; Location = $mariaDb.Location; Service = 'MariaDB'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'storage_percent'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Maximum'; Id = $mariaDb.Id; SubName = $Subscription.Name; ResourceGroup = $mariaDb.ResourceGroup; Name = $mariaDb.Name; Location = $mariaDb.Location; Service = 'MariaDB'; Series = 'false' })
        }
    }

    # Define PostgreSQL Metrics

    $PostgresDbs = $Resources | Where-Object { $_.TYPE -eq 'microsoft.dbforpostgresql/servers' }

    if ($PostgresDbs)
    {
        foreach ($postgreDb in $PostgresDbs)
        {
            $Subscription = $SubLookup[$postgreDb.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $postgreDb.Id; SubName = $Subscription.Name; ResourceGroup = $postgreDb.ResourceGroup; Name = $postgreDb.Name; Location = $postgreDb.Location; Service = 'PostgreSQL'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'memory_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $postgreDb.Id; SubName = $Subscription.Name; ResourceGroup = $postgreDb.ResourceGroup; Name = $postgreDb.Name; Location = $postgreDb.Location; Service = 'PostgreSQL'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'storage_percent'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Maximum'; Id = $postgreDb.Id; SubName = $Subscription.Name; ResourceGroup = $postgreDb.ResourceGroup; Name = $postgreDb.Name; Location = $postgreDb.Location; Service = 'PostgreSQL'; Series = 'false' })
        }
    }

    # Define MySQL Metrics

    $MySqldbs = $Resources | Where-Object { $_.TYPE -eq 'microsoft.DBforMySQL/servers' }

    if ($MySqldbs)
    {
        foreach ($mysqlDb in $MySqldbs)
        {
            $Subscription = $SubLookup[$mysqlDb.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $mysqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $mysqlDb.ResourceGroup; Name = $mysqlDb.Name; Location = $mysqlDb.Location; Service = 'MySQL'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'memory_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $mysqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $mysqlDb.ResourceGroup; Name = $mysqlDb.Name; Location = $mysqlDb.Location; Service = 'MySQL'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'storage_percent'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Maximum'; Id = $mysqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $mysqlDb.ResourceGroup; Name = $mysqlDb.Name; Location = $mysqlDb.Location; Service = 'MySQL'; Series = 'false' })
        }
    }

    # Define MySQL Flexible Metrics

    $MySqldbs = $Resources | Where-Object { $_.TYPE -eq 'microsoft.DBforMySQL/flexibleServers' }

    if ($MySqldbs)
    {
        foreach ($mysqlDb in $MySqldbs)
        {
            $Subscription = $SubLookup[$mysqlDb.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $mysqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $mysqlDb.ResourceGroup; Name = $mysqlDb.Name; Location = $mysqlDb.Location; Service = 'MySQL Flexible'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'memory_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $mysqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $mysqlDb.ResourceGroup; Name = $mysqlDb.Name; Location = $mysqlDb.Location; Service = 'MySQL Flexible'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'storage_percent'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Maximum'; Id = $mysqlDb.Id; SubName = $Subscription.Name; ResourceGroup = $mysqlDb.ResourceGroup; Name = $mysqlDb.Name; Location = $mysqlDb.Location; Service = 'MySQL Flexible'; Series = 'false' })
        }
    }

    # Define PostgreSQL Flexible Metrics

    $PostgresDbs = $Resources | Where-Object { $_.TYPE -eq 'microsoft.DBforPostgreSQL/flexibleServers' }

    if ($PostgresDbs)
    {
        foreach ($postgreDb in $PostgresDbs)
        {
            $Subscription = $SubLookup[$postgreDb.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'cpu_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $postgreDb.Id; SubName = $Subscription.Name; ResourceGroup = $postgreDb.ResourceGroup; Name = $postgreDb.Name; Location = $postgreDb.Location; Service = 'PostgreSQL Flexible'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'memory_percent'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Maximum'; Id = $postgreDb.Id; SubName = $Subscription.Name; ResourceGroup = $postgreDb.ResourceGroup; Name = $postgreDb.Name; Location = $postgreDb.Location; Service = 'PostgreSQL Flexible'; Series = 'true' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'storage_percent'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Average'; Measure = 'Maximum'; Id = $postgreDb.Id; SubName = $Subscription.Name; ResourceGroup = $postgreDb.ResourceGroup; Name = $postgreDb.Name; Location = $postgreDb.Location; Service = 'PostgreSQL Flexible'; Series = 'false' })
        }
    }

    # Define Scale Set Metrics

    $VmScaleSets = $Resources | Where-Object { $_.TYPE -eq 'microsoft.compute/virtualmachinescalesets' }

    if ($VmScaleSets)
    {
        foreach ($vmss in $VmScaleSets)
        {
            $Subscription = $SubLookup[$vmss.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'Percentage CPU'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Average'; Id = $vmss.Id; SubName = $Subscription.Name; ResourceGroup = $vmss.ResourceGroup; Name = $vmss.Name; Location = $vmss.Location; Service = 'Virtual Machines Scale Sets'; Series = 'false' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'Available Memory Bytes'; StartTime = $MetricStartTime; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Minimum'; Measure = 'Average'; Id = $vmss.Id; SubName = $Subscription.Name; ResourceGroup = $vmss.ResourceGroup; Name = $vmss.Name; Location = $vmss.Location; Service = 'Virtual Machines Scale Sets'; Series = 'false' })
        }
    }

    # Define CosmosDB Metrics

    $CosmosDbs = $Resources | Where-Object { $_.TYPE -eq 'microsoft.documentdb/databaseaccounts' }

    if ($CosmosDbs)
    {
        foreach ($cosmosDb in $CosmosDbs)
        {
            $Subscription = $SubLookup[$cosmosDb.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'TotalRequests'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '00:01:00'; Aggregation = 'Count'; Measure = 'Largest'; Id = $cosmosDb.Id; SubName = $Subscription.Name; ResourceGroup = $cosmosDb.ResourceGroup; Name = $cosmosDb.Name; Location = $cosmosDb.Location; Service = 'CosmosDB'; Series = 'false' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'TotalRequestUnits'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '00:01:00'; Aggregation = 'Total'; Measure = 'Sum'; Id = $cosmosDb.Id; SubName = $Subscription.Name; ResourceGroup = $cosmosDb.ResourceGroup; Name = $cosmosDb.Name; Location = $cosmosDb.Location; Service = 'CosmosDB'; Series = 'false' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'DataUsage'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Total'; Measure = 'Largest'; Id = $cosmosDb.Id; SubName = $Subscription.Name; ResourceGroup = $cosmosDb.ResourceGroup; Name = $cosmosDb.Name; Location = $cosmosDb.Location; Service = 'CosmosDB'; Series = 'false' })
            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'ProvisionedThroughput'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $cosmosDb.Id; SubName = $Subscription.Name; ResourceGroup = $cosmosDb.ResourceGroup; Name = $cosmosDb.Name; Location = $cosmosDb.Location; Service = 'CosmosDB'; Series = 'false' })
        }
    }

    # Define Container Registry Metrics

    $ContainerRegistry = $Resources | Where-Object { $_.TYPE -eq 'microsoft.containerregistry/registries' }

    if ($ContainerRegistry)
    {
        foreach ($registry in $ContainerRegistry)
        {
            $Subscription = $SubLookup[$registry.subscriptionId]

            $MetricDefs.Add([RdaMetricDefinition]@{ MetricIndex = $MetricCountId++; MetricName = 'StorageUsed'; StartTime = $MetricTimeOneDay; EndTime = $MetricEndTime; Interval = '01:00:00'; Aggregation = 'Maximum'; Measure = 'Largest'; Id = $registry.Id; SubName = $Subscription.Name; ResourceGroup = $registry.ResourceGroup; Name = $registry.Name; Location = $registry.Location; Service = 'ContainerRegistry'; Series = 'false' })
        }
    }


    $MetricCount = $MetricDefs.Count

    # -Task 'Estimate' (Get-RdaMetricsRequestEstimate, before a run collects): how many
    # Azure Monitor requests the resources above ask for, counted with this file's own
    # lists, Group-MetricDefinition and New-MetricBatchPlan. Nothing is asked of Azure.
    # A resource can carry a whole number in EstimateWeight: it then stands for that
    # many resources of its subscription, region, type and kind, which all get the same
    # definitions. One object per subscription that has definitions:
    #   Requests       one per group, as the per-resource path sends them;
    #   BatchRequests  as -UseBatchMetrics plans them: a batch unit holds up to the plan's
    #                  own MaxResources resources, and a group the batch cannot express
    #                  stays one request per resource.
    if ($Task -eq 'Estimate')
    {
        $EstimateOf = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $EstimateSubIds = [System.Collections.Generic.List[string]]::new()
        foreach ($Resource in $Resources)
        {
            if ($null -eq $Resource -or [string]::IsNullOrEmpty([string]$Resource.Id)) { continue }
            $Weight = if ($null -ne $Resource.PSObject.Properties['EstimateWeight']) { [long]$Resource.EstimateWeight } else { 1 }
            $EstimateOf[([string]$Resource.Id).TrimEnd('/')] = [pscustomobject]@{ SubscriptionId = [string]$Resource.subscriptionId; Weight = $Weight }
            if (-not [string]::IsNullOrEmpty([string]$Resource.subscriptionId)) { $EstimateSubIds.Add([string]$Resource.subscriptionId) }
        }
        $EstimateGroups = if ($MetricCount -gt 0) { Group-MetricDefinition -MetricDefs $MetricDefs } else { [System.Collections.Generic.List[object]]::new() }
        $EstimatePlan = New-MetricBatchPlan -MetricGroups $EstimateGroups -AllowedSubscriptionIds $EstimateSubIds
        # The plan's own batch size: the default of its -MaxResources.
        $EstimateBatchSize = [int](@((Get-Command -Name 'New-MetricBatchPlan').ScriptBlock.Ast.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'MaxResources' })[0].DefaultValue.Value)
        $EstimateBySub = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $EstimateRow = {
            param([string]$SubId)
            if (-not $EstimateBySub.ContainsKey($SubId)) { $EstimateBySub[$SubId] = [pscustomobject]@{ SubscriptionId = $SubId; Requests = [long]0; BatchRequests = [long]0 } }
            $EstimateBySub[$SubId]
        }
        foreach ($Group in $EstimateGroups)
        {
            $Entry = $EstimateOf[([string]$Group[0].Id).TrimEnd('/')]
            $Row = & $EstimateRow $Entry.SubscriptionId
            $Row.Requests += $Entry.Weight
        }
        # Units that share a key are one run of batches: their resources are counted together.
        $EstimateUnits = [ordered]@{}
        foreach ($Item in $EstimatePlan)
        {
            if ($Item -is [System.Array])
            {
                $Entry = $EstimateOf[([string]$Item[0].Id).TrimEnd('/')]
                $Row = & $EstimateRow $Entry.SubscriptionId
                $Row.BatchRequests += $Entry.Weight
                continue
            }
            $UnitKey = '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}' -f $Item.SubscriptionId, $Item.Region, $Item.Namespace, ((@($Item.MetricNames) | ForEach-Object { $_.ToLowerInvariant() } | Sort-Object) -join ','), $Item.Aggregation, $Item.Interval, $Item.StartTime, $Item.EndTime
            if (-not $EstimateUnits.Contains($UnitKey)) { $EstimateUnits[$UnitKey] = [pscustomobject]@{ SubscriptionId = [string]$EstimateOf[[string]$Item.ResourceIds[0]].SubscriptionId; Resources = [long]0 } }
            foreach ($UnitResourceId in $Item.ResourceIds) { $EstimateUnits[$UnitKey].Resources += $EstimateOf[[string]$UnitResourceId].Weight }
        }
        foreach ($Unit in $EstimateUnits.Values)
        {
            $Row = & $EstimateRow $Unit.SubscriptionId
            $Row.BatchRequests += [long][math]::Ceiling($Unit.Resources / [double]$EstimateBatchSize)
        }
        return @($EstimateBySub.Values)
    }

    $WarningPreference = "SilentlyContinue"
    $MetricAzContext = $null

    try
    {
        $MetricAzContext = (Get-AzContext)
    }
    catch
    {
        Write-MetricsDiag "WARNING: could not capture Az context for parallel runspaces; metric calls will rely on per-runspace context autosave."
    }

    $MetricTimeoutSeconds = $MetricsCallTimeoutSeconds
    # RDA_BOUNDED_CALLS=0 turns off these time limits too, as it does in
    # Invoke-RdaBoundedCommand: 0 here means wait until each request ends
    # (Invoke-WebRequest -TimeoutSec 0, and Wait-Job -Timeout -1 below).
    if ($env:RDA_BOUNDED_CALLS -eq '0')
    {
        $MetricTimeoutSeconds = 0
    }
    $MetricMaxRetries = 3
    # Of those retries, at most this many follow an attempt that got no answer within
    # its time limit: a request Azure Monitor did not answer in 120 s rarely answers
    # on the third or fourth try, and each such try costs the whole time limit
    # (2 attempts: about 242 s, not about 487 s). Per-resource and batch.
    $MetricMaxTimeoutRetries = 1
    # Throttling (429) has its OWN retry budget and honours the server's Retry-After: a throttle wave used to exhaust
    # the 3 generic retries in ~28s and record the metric as failed, when waiting the directed few seconds would have succeeded.
    $MetricMaxThrottleRetries = 6
    # The most seconds of Retry-After one request waits in all, per-resource and batch.
    $MetricMaxRetryAfterSeconds = 600
    # Get-RdaRetryAfterSeconds (Functions/Common.Functions.ps1) is not visible inside -Parallel runspaces; ship its definition.
    $MetricRetryAfterFnDef = if (Get-Command Get-RdaRetryAfterSeconds -CommandType Function -ErrorAction SilentlyContinue) { ${function:Get-RdaRetryAfterSeconds}.ToString() } else { $null }
    # Network loss (Test-RdaNetworkFailure): a request that failed because the
    # network did not carry it ends at once, without using its retries, and is sent
    # again once Wait-RdaNetworkRecovery (on this thread, between passes) finds
    # Azure again. The classifier is shipped to the -Parallel runspaces the same
    # way. When the wait gives up, every request after it is not sent and its
    # metrics are recorded as failed, so the subscription is incomplete.
    $MetricNetworkFnDef = if ((Get-Command Test-RdaNetworkFailure -CommandType Function -ErrorAction SilentlyContinue) -and (Get-Command Get-RdaExceptionChain -CommandType Function -ErrorAction SilentlyContinue) -and (Get-Command Wait-RdaNetworkRecovery -CommandType Function -ErrorAction SilentlyContinue))
    {
        @{ Chain = ${function:Get-RdaExceptionChain}.ToString(); Test = ${function:Test-RdaNetworkFailure}.ToString() }
    }
    else { $null }
    # A wait that gave up earlier in the run (Test-RdaNetworkDown) counts here too, as
    # in the usage phase: the phase sends nothing and records its metrics as failed.
    $MetricNetworkGaveUp = if ($null -ne $MetricNetworkFnDef -and (Get-Command Test-RdaNetworkDown -CommandType Function -ErrorAction SilentlyContinue)) { [bool](Test-RdaNetworkDown) } else { $false }
    # At most this many waits for the network in one pass loop; after them a network
    # failure uses the request's own retries.
    $MetricNetworkMaxWaits = 3


    $MetricDiagnostics = [System.Collections.Concurrent.ConcurrentBag[psobject]]::new()
    # The process-wide list of given-up requests (Exit-RdaProcess reads it), for the workers below.
    $RdaAbandonedQueue = if (Get-Command -Name 'Get-RdaAbandonedCallQueue' -ErrorAction SilentlyContinue) { Get-RdaAbandonedCallQueue -Kind ThreadJob } else { [System.Collections.Concurrent.ConcurrentQueue[object]]::new() }

    # Running state for the phase summary. Each batch's call records are folded in
    # here and then dropped, so retained memory does not grow with the call count.
    $DiagTotal = 0
    $DiagOutcomeCounts = @{ Success = 0; Timeout = 0; Throttled = 0; Error = 0 }
    $DiagNonSuccess = [System.Collections.Generic.List[object]]::new()
    $DiagSlowest = @()

    # Get-AzMetric request counts for the summary: [0] every request, [1] single-metric
    # fallback requests. The parallel runspaces share this array and update it under a
    # lock (Monitor) on the array itself.
    $MetricRequestCounts = [long[]]::new(2)

    # The resource id of every request, grouped or for one metric, that still failed
    # after its retries for a reason other than BadRequest or NotFound (throttling,
    # timeout, server error). Their subscriptions are recorded as metrics incomplete
    # at the end of the phase.
    $MetricFailedGroupIds = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
    # For each of those requests, its resource id (Id) and why it failed (Reason, in
    # the fixed words of Get-MetricFailureReason), for the incomplete entry.
    $MetricFailedReasons = [System.Collections.Concurrent.ConcurrentBag[psobject]]::new()
    # The resource id of every request Azure answered with NotFound (404): Azure
    # Resource Manager finds no such resource, because it was deleted (or moved)
    # after discovery
    # (https://learn.microsoft.com/en-us/azure/azure-resource-manager/troubleshooting/error-not-found).
    # Azure Monitor gives the failure as an ErrorResponse with its code
    # (https://learn.microsoft.com/en-us/rest/api/monitor/metrics/list?view=rest-monitor-2023-10-01).
    # Such a resource is gone, not failed: its metrics are recorded as errors, and
    # it does not make its subscription metrics incomplete: a later run lists it only
    # if it was moved. A subscription of which two or more resources were asked for
    # and none was found is the exception (see the end of the phase).
    $MetricGoneIds = [System.Collections.Concurrent.ConcurrentBag[string]]::new()

    # The one copy of Add-MetricRecord, defined in each parallel runspace that builds
    # records (the per-resource requests and, with -UseBatchMetrics, the batch
    # requests), so both write exactly the same records. It reads $DiagBag,
    # $MetricBag and, when answers are kept on disk, $AnsweredBag from the
    # runspace that defines it. New-MetricRecord is the shape of a record, for a
    # new answer and for a saved one.
    $AddMetricRecordSource = @'
function New-MetricRecord
{
    param($Def, $Percentile, $Value, $Count, $TotalCount, $Series, [bool]$Failed)
    return @{
        'ID'                   = $Def.Id;
        'Subscription'         = $Def.SubName;
        'ResourceGroup'        = $Def.ResourceGroup;
        'Name'                 = $Def.Name;
        'Location'             = $Def.Location;
        'Service'              = $Def.Service;
        'Metric'               = $Def.MetricName;
        'MetricAggregate'      = $Def.Aggregation;
        'MetricTimeGrain'      = $Def.Interval;
        'MetricMeasure'        = $Def.Measure;
        'MetricPercentile'     = $Percentile;
        'MetricValue'          = $Value;
        'MetricCount'          = $Count;
        'MetricTotalCount'     = $TotalCount;
        'MetricSeries'         = $Series;
        'MetricError'          = $Failed;
    }
}

# Adds the result record and the diagnostics record for one definition.
# $MetricQuery is the response for this metric alone, whether it was
# requested on its own or together with other metrics of the resource.
# The reported time is $ExtraSeconds plus, when given, the time on
# $CallStopwatch when the record is added.
function Add-MetricRecord
{
    param($Def, $Request, $MetricQuery, [System.Diagnostics.Stopwatch]$CallStopwatch, [double]$ExtraSeconds = 0)

    $ElapsedSeconds = $ExtraSeconds
    $MetricError = $false
    $CallOutcome = $Request.Outcome
    $CallErrorMsg = $null
    $MetricTimeSeries = $null

    try
    {
        if (-not $Request.Succeeded)
        {
            throw $Request.ErrorMessage
        }

        $MetricTotalCount = @($MetricQuery.Data).Count

        $MetricQueryResults = 0
        $MetricTimeSeries = 0

        switch ($Def.Aggregation)
        {
            'Average'
            {
                $MetricQueryResults = $MetricQuery.Data.Average
            }
            'Maximum'
            {
                $MetricQueryResults = $MetricQuery.Data.Maximum
            }
            'Count'
            {
                # .Data has a Count of its own, the number of data points, so read the
                # property of each point. A point without one reads as $null, not as 1.
                $MetricQueryResults = foreach ($DataPoint in $MetricQuery.Data) { $DataPoint.PSObject.Properties['Count'].Value }
            }
            'Total'
            {
                $MetricQueryResults = $MetricQuery.Data.Total
            }
            'Minimum'
            {
                $MetricQueryResults = $MetricQuery.Data.Minimum
            }
        }

        $MetricQueryResultsCount = ($MetricQueryResults.Where({ $_ -ne $null }).Count)

        if ($MetricQueryResultsCount -eq 0)
        {
            $MetricQueryResults = 0
            $MetricQueryResultsCount = 0
            $MetricPercentileIndex = 0
            $MetricPercentile = 0
        }
        else
        {
            $MetricQueryResultsSorted = $MetricQueryResults | Sort-Object
            $MetricPercentileIndex = [math]::Ceiling(0.95 * $MetricQueryResultsSorted.Count) - 1
            $MetricPercentile = $MetricQueryResultsSorted[$MetricPercentileIndex]

            if ($Def.Series -eq 'true')
            {
                $MetricTimeSeries = $MetricQueryResults.Where({ $_ -ne $null })
            }

            switch ($Def.Measure)
            {
                'Average' { $MetricQueryResults = ($MetricQueryResults | Measure-Object -Average).Average }
                'Maximum' { $MetricQueryResults = ($MetricQueryResults | Measure-Object -Maximum).Maximum }
                'Sum' { $MetricQueryResults = ($MetricQueryResults | Measure-Object -Sum).Sum }
                'Minimum' { $MetricQueryResults = ($MetricQueryResults | Measure-Object -Minimum).Minimum }
                'Largest' { $MetricQueryResults = ($MetricQueryResults | Sort-Object -Descending)[0] }
            }
        }
    }
    catch
    {
        $MetricQueryResults = 0
        $MetricQueryResultsCount = 0
        $MetricTotalCount = 0
        $MetricPercentileIndex = 0
        $MetricPercentile = 0

        $MetricError = $true
        if ($CallOutcome -eq 'Success') { $CallOutcome = 'Error' }
        $CallErrorMsg = $_.Exception.Message
    }

    if ($null -ne $CallStopwatch)
    {
        $ElapsedSeconds += $CallStopwatch.Elapsed.TotalSeconds
    }

    $DiagBag.Add([PSCustomObject]@{
            MetricIndex = $Def.MetricIndex
            Service     = $Def.Service
            Name        = $Def.Name
            Metric      = $Def.MetricName
            Interval    = $Def.Interval
            Outcome     = $CallOutcome
            Attempts    = $Request.Attempts
            ElapsedSec  = [math]::Round($ElapsedSeconds, 2)
            Error       = $CallErrorMsg
            # For the summary only: a 404 on a resource Resource Graph lists as being deleted is said so in plain words.
            Id          = $Def.Id
            NotFound    = [bool]$Request.NotFound
        })


    $Obj = New-MetricRecord -Def $Def -Percentile $MetricPercentile -Value $MetricQueryResults -Count $MetricQueryResultsCount -TotalCount $MetricTotalCount -Series $MetricTimeSeries -Failed $MetricError

    $MetricBag.Add($Obj)
    # Only a good answer is kept, once its record is whole.
    if ($null -ne $AnsweredBag -and -not $MetricError) { $AnsweredBag.Add([pscustomobject]@{ Def = $Def; Record = $Obj }) }
}
'@

    # Writes the records collected so far as one Metrics_*.json file, masked when
    # the run is, and empties the list.
    $RangeIdx = 1
    function Write-MetricRecordFile
    {
        if ($Obfuscate)
        {
            Protect-RdaMetricRecord -Metrics $Tmp.Metrics -ResourceIdDictionary $ResourceIdDictionary -ResourceNameDictionary $ResourceNameDictionary -ResourceSubDictionary $ResourceSubDictionary -ResourceGroupDictionary $ResourceGroupDictionary
        }

        $OutputPath = $FilePath + "_" + $RangeIdx + ".json"
        $Tmp | ConvertTo-Json -depth 5 -compress | Out-File -LiteralPath $OutputPath -Encoding utf8
        $Tmp.Metrics.Clear()
    }

    # The answers an earlier start of this subscription saved: their records are
    # written as this run's own, one saved part at a time so that only one is in
    # memory, and only the other definitions are asked for. They count as the
    # answers they are, in every number below.
    $MetricDefsToAsk = $MetricDefs
    $SavedAnswers = 0
    if ($null -ne $MetricsProgress -and $MetricCount -gt 0)
    {
        . ([scriptblock]::Create($AddMetricRecordSource))
        Initialize-RdaMetricsProgress -Progress $MetricsProgress -MetricDefs $MetricDefs -LookbackStart $MetricStartTime -OneDayStart $MetricTimeOneDay -End $MetricEndTime
        $HasAnswer = [bool[]]::new($MetricCount)
        foreach ($PartFile in @(Get-RdaMetricsProgressFile -Progress $MetricsProgress -Kind 'part'))
        {
            foreach ($Answer in @(Read-RdaMetricsProgressPart -Progress $MetricsProgress -File $PartFile))
            {
                $HasAnswer[$Answer.Place] = $true
                $SavedAnswers++
                $Tmp.Metrics.Add((New-MetricRecord -Def $MetricDefs[$Answer.Place] -Percentile $Answer.Values[1] -Value $Answer.Values[2] -Count $Answer.Values[3] -TotalCount $Answer.Values[4] -Series $Answer.Values[5] -Failed $false))
            }
            if ($Tmp.Metrics.Count -eq 0) { continue }
            Write-MetricRecordFile
            $RangeIdx++
        }
        # Only the list of keys is this big, and nothing reads it after this.
        $MetricsProgress.Index = $null
        $MetricsProgress.Same = $null
        if ($SavedAnswers -gt 0)
        {
            $DiagTotal = $SavedAnswers
            $DiagOutcomeCounts['Success'] = $SavedAnswers
            $MetricDefsToAsk = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $MetricCount; $i++) { if (-not $HasAnswer[$i]) { $MetricDefsToAsk.Add($MetricDefs[$i]) } }
        }
        $OpenIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($Def in $MetricDefsToAsk) { [void]$OpenIds.Add([string]$Def.Id) }
        Write-RdaMetricsProgressLine -Progress $MetricsProgress -Restored ($MetricsProgress.Resources - $OpenIds.Count)
        $OpenIds = $null
    }

    # $MetricCount is $MetricDefs.Count, set above. The guard keeps a run with no
    # definitions from building groups or making any Get-AzMetric call.
    if ($MetricCount -gt 0 -and $MetricDefsToAsk.Count -gt 0)
    {
        $MetricGroups = Group-MetricDefinition -MetricDefs $MetricDefsToAsk
    }
    else
    {
        $MetricGroups = [System.Collections.Generic.List[object]]::new()
    }

    # Requests an earlier run in this PowerShell session gave up while they still
    # waited keep their Start-ThreadJob slots (the throttle is process-wide) until
    # they return. With every slot held, no request of this phase could start, and
    # each would be recorded as a failed Azure Monitor request although Azure was
    # never asked. So the phase sends nothing and says why: each subscription with
    # metrics is marked incomplete with that reason, and a run in a new PowerShell
    # window collects them.
    $HeldSlots = @($RdaAbandonedQueue | Where-Object { $null -ne $_ -and @('Completed', 'Failed', 'Stopped') -notcontains [string]$_.State }).Count
    if ($MetricGroups.Count -gt 0 -and [int]$ConcurrencyLimit -gt 0 -and $HeldSlots -ge [int]$ConcurrencyLimit)
    {
        $HeldMsg = ('Metrics not collected: {0} Azure Monitor request(s) given up earlier in this PowerShell session are still stuck and hold every request slot, so no request was sent. Run the tool again in a new PowerShell window.' -f $HeldSlots)
        $MetricsReportFolder = if ($Global:DefaultPath) { Split-Path -Path ($Global:DefaultPath.TrimEnd([IO.Path]::DirectorySeparatorChar, '/', '\')) -Leaf } else { $null }
        if ($null -eq $Global:MetricsFailedSubs) { $Global:MetricsFailedSubs = @() }
        # The subscriptions of the resources that have metric definitions.
        $DefIds = [System.Collections.Generic.HashSet[string]]::new([string[]]@($MetricDefs | ForEach-Object { [string]$_.Id }), [System.StringComparer]::OrdinalIgnoreCase)
        # Each subscription once, in order, compared as Ordinal text (Select-Object
        # -Unique compares with the culture).
        $HeldSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $HeldSubIds = @($Resources | Where-Object { $null -ne $_ -and -not [string]::IsNullOrEmpty([string]$_.subscriptionId) -and $DefIds.Contains([string]$_.Id) } | ForEach-Object { [string]$_.subscriptionId } | Where-Object { $HeldSeen.Add($_) })
        foreach ($HeldSubId in $HeldSubIds)
        {
            $HeldSub = $SubLookup[$HeldSubId]
            $HeldSubName = if ($null -ne $HeldSub -and -not [string]::IsNullOrEmpty([string]$HeldSub.Name)) { [string]$HeldSub.Name } else { '(subscription)' }
            $Global:MetricsFailedSubs += [pscustomobject]@{ Name = $HeldSubName; Id = $HeldSubId; Message = $HeldMsg; ReportFolder = $MetricsReportFolder; Complete = $false }
        }
        Write-MetricsDiag $HeldMsg
        Write-Log -Message $HeldMsg -Severity 'Warning'
        $MetricGroups = [System.Collections.Generic.List[object]]::new()
    }

    # -UseBatchMetrics: which subscriptions may use the batch API, and a token
    # for the metrics data plane per tenant. A subscription left out keeps the
    # per-resource path, with one line in the debug log saying why.
    $UseBatchApi = $false
    # Batch counts for the summary: [0] requests (retries not counted),
    # [1] attempts, [2] resources asked, [3] resources answered, [4] definitions
    # answered, [5] definitions sent on to the per-resource path. Shared by the
    # parallel batch runspaces under a lock (Monitor) on the array itself.
    $MetricBatchCounts = [long[]]::new(6)
    # Subscription id -> why batch was turned off for it during the phase (the
    # data plane refused the token or the caller: 401 or 403).
    $MetricBatchOffSubs = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $MetricBatchNotes = [System.Collections.Concurrent.ConcurrentBag[string]]::new()
    # Tenants whose token was renewed after a 401 and has not worked since: a
    # second 401 for one of them turns batch off for that tenant for the rest of
    # the phase. A request that works with the renewed token clears it.
    $MetricBatchTokenRenewed = @{}
    $MetricBatchTokens = @{}
    $MetricBatchTenantOfSub = @{}
    # Region -> why its batch endpoint is not used: a batch request there got no
    # HTTP answer at all (it timed out, or the connection failed) before any
    # batch request of that region was answered in this run.
    # Packets a firewall drops cost a full time limit per attempt, so the rest of
    # the run sends that region's metrics on the per-resource path, which talks
    # to Azure Resource Manager instead. Kept for the whole run, the next
    # subscriptions' too, and dropped when a new run starts: the wrapper and a
    # direct run of ResourceInventory.ps1 call Reset-RdaNetworkState once as
    # they start, which makes a new $Global:RdaAbandonedBaseline, so the list is
    # kept with the baseline it was made under. A stream process makes none
    # (it stays $null), and keeps the list for its whole life, which is its run.
    $OffRegionsRun = Get-Variable -Name 'RdaAbandonedBaseline' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    $OffRegionsHeld = Get-Variable -Name 'RdaMetricsBatchOffRegions' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ($null -eq $OffRegionsHeld -or $OffRegionsHeld.Regions -isnot [System.Collections.Concurrent.ConcurrentDictionary[string, string]] -or $OffRegionsHeld.Answered -isnot [System.Collections.Concurrent.ConcurrentDictionary[string, int]] -or -not [object]::ReferenceEquals($OffRegionsHeld.Run, $OffRegionsRun))
    {
        $Global:RdaMetricsBatchOffRegions = [pscustomobject]@{
            Run      = $OffRegionsRun
            Regions  = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            Answered = [System.Collections.Concurrent.ConcurrentDictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
        }
    }
    $MetricBatchOffRegions = $Global:RdaMetricsBatchOffRegions.Regions
    # The regions whose batch endpoint gave an HTTP answer (any status) in this
    # run, kept with the list above under the same run: a later request there
    # that gets no answer, in this subscription or the next, uses its retries.
    $MetricBatchRegionAnswered = $Global:RdaMetricsBatchOffRegions.Answered
    if ($UseBatchMetrics -and $MetricGroups.Count -gt 0)
    {
        $BatchEnvironment = if ($null -ne $MetricAzContext -and $null -ne $MetricAzContext.Environment) { [string]$MetricAzContext.Environment.Name } else { '' }
        # The token is sent to this host, so only the Azure Monitor endpoint (or a
        # loopback listener, for tests) is accepted.
        $EndpointOk = $MetricsBatchEndpointFormat -ceq 'https://{0}.metrics.monitor.azure.com' -or $MetricsBatchEndpointFormat -match '^http://(127\.0\.0\.1|localhost)(:\d+)?/'
        if (-not $EndpointOk)
        {
            Write-MetricsDiag "[batch] -UseBatchMetrics: the batch endpoint is not the Azure Monitor one; every metric uses the per-resource path."
        }
        elseif ($BatchEnvironment -ne 'AzureCloud')
        {
            Write-MetricsDiag ("[batch] -UseBatchMetrics: the Azure environment is '{0}', not AzureCloud; the batch endpoint is only known for AzureCloud, so every metric uses the per-resource path." -f $BatchEnvironment)
        }
        else
        {
            $BatchSubIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($Group in $MetricGroups)
            {
                $Target = Get-MetricBatchTarget -Id ([string]$Group[0].Id)
                if ($null -ne $Target) { [void]$BatchSubIds.Add($Target.SubscriptionId) }
            }
            $SubTenant = @{}
            foreach ($subItem in $Subscriptions)
            {
                if ($null -ne $subItem -and -not [string]::IsNullOrEmpty([string]$subItem.id))
                {
                    $TenantOfSub = [string]$subItem.tenantId
                    $SubTenant[([string]$subItem.id).ToLowerInvariant()] = $TenantOfSub
                }
            }
            $AllowedBatchSubs = [System.Collections.Generic.List[string]]::new()
            $PreflightPerCall = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($PerCallId in @($MetricsBatchPerCallSubscriptionIds)) { if (-not [string]::IsNullOrEmpty([string]$PerCallId)) { [void]$PreflightPerCall.Add([string]$PerCallId) } }
            foreach ($BatchSub in $BatchSubIds)
            {
                if ($PreflightPerCall.Contains($BatchSub))
                {
                    Write-MetricsDiag ("[batch] subscription {0} was left without Microsoft.Insights at the start of the run; its metrics use the per-resource path this run." -f $BatchSub)
                    continue
                }
                # The provider must be registered: the batch API answers 403 otherwise.
                # The preflight offered to register it; this only reads the state.
                $ProviderRead = Get-RdaInsightsProviderState -SubscriptionId $BatchSub
                if ($ProviderRead.State -ne 'Registered' -and $ProviderRead.State -ne 'Unknown')
                {
                    Write-MetricsDiag ("[batch] Microsoft.Insights is '{0}' on subscription {1}; its metrics use the per-resource path. Register it to batch: {2}" -f $ProviderRead.State, $BatchSub, (Get-RdaInsightsRegisterCommand -SubscriptionId $BatchSub))
                    continue
                }
                $TenantKey = [string]$SubTenant[$BatchSub.ToLowerInvariant()]
                if (-not $MetricBatchTokens.ContainsKey($TenantKey))
                {
                    $MetricBatchTokens[$TenantKey] = $null
                    try
                    {
                        $TokenArgs = @{ ResourceUrl = 'https://metrics.monitor.azure.com'; WarningAction = 'SilentlyContinue'; ErrorAction = 'Stop' }
                        if (-not [string]::IsNullOrEmpty($TenantKey)) { $TokenArgs['TenantId'] = $TenantKey }
                        $TokenObj = Get-RdaMetricsToken -TokenArgs $TokenArgs
                        $MetricBatchTokens[$TenantKey] = [pscustomobject]@{
                            Value     = $(if ($TokenObj.Token -is [securestring]) { [System.Net.NetworkCredential]::new('', $TokenObj.Token).Password } else { [string]$TokenObj.Token })
                            ExpiresOn = $TokenObj.ExpiresOn
                            Args      = $TokenArgs
                        }
                    }
                    catch
                    {
                        Write-MetricsDiag ("[batch] could not get a metrics data plane token ({0}); the subscriptions of that tenant use the per-resource path." -f $_.Exception.Message)
                    }
                }
                if ($null -eq $MetricBatchTokens[$TenantKey]) { continue }
                $MetricBatchTenantOfSub[$BatchSub.ToLowerInvariant()] = $TenantKey
                $AllowedBatchSubs.Add($BatchSub)
            }
            if ($AllowedBatchSubs.Count -gt 0 -and -not ('RdaBatchMetricPoint' -as [type]))
            {
                # One point of a batch answer. A compiled type, so the parallel runspaces
                # can make it (a PowerShell class does not resolve there), and far smaller
                # than a [PSCustomObject] per point.
                try
                {
                    Add-Type -TypeDefinition 'public sealed class RdaBatchMetricPoint { public System.Nullable<double> Average { get; set; } public System.Nullable<double> Minimum { get; set; } public System.Nullable<double> Maximum { get; set; } public System.Nullable<double> Total { get; set; } public System.Nullable<double> Count { get; set; } }' -ErrorAction Stop
                }
                catch
                {
                    # For example Constrained Language Mode, where Add-Type is not allowed.
                    Write-MetricsDiag ("[batch] -UseBatchMetrics: could not load the batch point type ({0}); every metric uses the per-resource path." -f $_.Exception.Message)
                    $AllowedBatchSubs.Clear()
                }
            }
            if ($AllowedBatchSubs.Count -gt 0)
            {
                $UseBatchApi = $true
                $MetricGroups = New-MetricBatchPlan -MetricGroups $MetricGroups -AllowedSubscriptionIds $AllowedBatchSubs
                $BatchUnitCount = @($MetricGroups | Where-Object { $_ -isnot [System.Array] }).Count
                Write-MetricsDiag ("[batch] -UseBatchMetrics: {0} batch request(s) planned for {1} subscription(s); {2} group(s) keep the per-resource path." -f $BatchUnitCount, $AllowedBatchSubs.Count, ($MetricGroups.Count - $BatchUnitCount))
            }
        }
    }

    $PhaseStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    Write-MetricsDiag ("Starting metrics collection: {0} metric definition(s), ThrottleLimit={1}, per-call timeout={2}s, max retries={3}, throttle retries={5} (honours Retry-After up to {6}s), lookback={4} day(s)." -f $MetricCount, $ConcurrencyLimit, $MetricTimeoutSeconds, $MetricMaxRetries, [math]::Abs($MetricsLookbackPeriodDays), $MetricMaxThrottleRetries, $MetricMaxRetryAfterSeconds)

    $RangeBatch = [math]::Min($MetricCount , 250)
    $MetricsProcessed = $SavedAnswers
    # The good answers not on disk yet, and their save: at the end of each batch,
    # and inside one when requests are slow (every 5 minutes), so that a stop
    # costs minutes. $null and nothing when no answers are kept.
    # (Not the value of an if statement, which would read the bag out.)
    $MetricAnsweredBag = $null
    if ($null -ne $MetricsProgress) { $MetricAnsweredBag = $MetricsProgress.Answered }
    function Save-MetricAnswer
    {
        param([switch]$IfDue)
        if ($null -ne $MetricsProgress) { Save-RdaMetricsProgress -Progress $MetricsProgress -IfDue:$IfDue }
    }
    $BatchGroups = [System.Collections.Generic.List[object]]::new()
    $BatchDefCount = 0
    # Phase seconds at the last progress line (none yet).
    $ProgressLineAt = 0.0

    # A batch is made of whole groups, so one call's metrics never land in different
    # Metrics_*.json files. A batch closes once it holds at least $RangeBatch
    # definitions, so it can exceed that by less than one group and there are never
    # more batches than with one definition at a time.
    for ($i = 0; $i -lt $MetricGroups.Count; $i++)
    {
        $BatchGroups.Add($MetricGroups[$i])
        $ItemDefCount = Get-MetricWorkItemDefCount -Item $MetricGroups[$i]
        $BatchDefCount += $ItemDefCount
        $MetricsProcessed += $ItemDefCount

        if ($BatchDefCount -ge $RangeBatch -or ($i + 1) -ge $MetricGroups.Count)
        {
            $BatchStopwatch = [System.Diagnostics.Stopwatch]::StartNew()

            Write-RdaProgress -Activity 'Metrics collection' -CurrentItem ("batch {0} ({1} request(s))" -f $RangeIdx, $BatchGroups.Count) -Index $MetricsProcessed -Total $MetricCount -BarOnly
            # Grouped requests only: the single-metric fallbacks a group may need are counted in the summary.
            Write-Verbose ("[Metrics] Batch {0}: dispatching {1} grouped request(s) for {2} metric definition(s) (processed {3}/{4})." -f $RangeIdx, $BatchGroups.Count, $BatchDefCount, $MetricsProcessed, $MetricCount)

            $DispatchItems = $BatchGroups
            if ($UseBatchApi)
            {
                # Renew a token that ends within 10 minutes, on this thread, before the batch.
                foreach ($TenantKey in @($MetricBatchTokens.Keys))
                {
                    $Held = $MetricBatchTokens[$TenantKey]
                    if ($null -ne $Held -and $null -ne $Held.ExpiresOn -and $Held.ExpiresOn -lt [DateTimeOffset]::UtcNow.AddMinutes(10))
                    {
                        try
                        {
                            $RenewArgs = $Held.Args
                            $TokenObj = Get-RdaMetricsToken -TokenArgs $RenewArgs
                            $Held.Value = if ($TokenObj.Token -is [securestring]) { [System.Net.NetworkCredential]::new('', $TokenObj.Token).Password } else { [string]$TokenObj.Token }
                            $Held.ExpiresOn = $TokenObj.ExpiresOn
                            # A new token: a 401 for it gets its own renewal.
                            $MetricBatchTokenRenewed.Remove($TenantKey)
                        }
                        catch
                        {
                            Write-MetricsDiag ("[batch] could not renew a metrics data plane token ({0}); the batch requests that use it fall back to the per-resource path when Azure refuses it." -f $_.Exception.Message)
                        }
                    }
                }
                $BatchUnits = @($BatchGroups | Where-Object { $_ -isnot [System.Array] })
                $DispatchItems = [System.Collections.Generic.List[object]]::new()
                foreach ($Item in $BatchGroups) { if ($Item -is [System.Array]) { $DispatchItems.Add($Item) } }
                $BatchOutcomes = [System.Collections.Concurrent.ConcurrentBag[object]]::new()

                # At most two passes. A request whose token is refused (401) on the first
                # pass is held back; its tenant's token is renewed once and the request is
                # sent again in the second pass. A 401 on the second pass, or for a tenant
                # renewed earlier whose new token has not worked since, sends its groups to
                # the per-resource path and stops batching that tenant this phase.
                $PassUnits = $BatchUnits
                $OffRegionsBefore = [System.Collections.Generic.HashSet[string]]::new([string[]]@($MetricBatchOffRegions.Keys), [System.StringComparer]::OrdinalIgnoreCase)
                for ($BatchPass = 1; $BatchPass -le 2 -and @($PassUnits).Count -gt 0; $BatchPass++)
                {
                    $LastBatchPass = ($BatchPass -eq 2)
                    $RenewedTenants = @{} + $MetricBatchTokenRenewed
                    $BatchTokenValues = @{}
                    foreach ($TenantKey in @($MetricBatchTokens.Keys)) { if ($null -ne $MetricBatchTokens[$TenantKey]) { $BatchTokenValues[$TenantKey] = $MetricBatchTokens[$TenantKey].Value } }
                    $HeldBack = [System.Collections.Concurrent.ConcurrentBag[object]]::new()
                    # A request the network did not carry on the first pass is held back too,
                    # and sent again on the second once Azure answers (below).
                    $NetworkHeld = [System.Collections.Concurrent.ConcurrentBag[object]]::new()
                    # The failures of those requests, for the network wait's first line.
                    $NetworkHeldFailures = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
                    $BatchNetworkWaitOn = -not $LastBatchPass -and -not $MetricNetworkGaveUp -and $null -ne $MetricNetworkFnDef
                    $TokenWorked = [System.Collections.Concurrent.ConcurrentDictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)
                    $TenantsOff = [System.Collections.Concurrent.ConcurrentDictionary[string, int]]::new([System.StringComparer]::OrdinalIgnoreCase)

                    # One getBatch request per unit, in parallel. A unit answers each of its
                    # definitions, or hands it (or its whole group) to the per-resource path
                    # below; it never drops one.
                    $PassUnits | ForEach-Object -Parallel {
                        $Unit = $_
                        $Outcomes = $using:BatchOutcomes
                        $Counts = $using:MetricBatchCounts
                        $OffSubs = $using:MetricBatchOffSubs
                        $Notes = $using:MetricBatchNotes
                        $Tokens = $using:BatchTokenValues
                        $TenantOfSub = $using:MetricBatchTenantOfSub
                        $HeldBackUnits = $using:HeldBack
                        $Worked = $using:TokenWorked
                        $Off = $using:TenantsOff
                        $IsLastPass = $using:LastBatchPass
                        $Renewed = $using:RenewedTenants
                        $EndpointFormat = $using:MetricsBatchEndpointFormat
                        $CallTimeoutSeconds = $using:MetricTimeoutSeconds
                        $CallMaxRetries = $using:MetricMaxRetries
                        $CallMaxTimeoutRetries = $using:MetricMaxTimeoutRetries
                        $CallMaxRetryAfterSeconds = $using:MetricMaxRetryAfterSeconds
                        $ThreadJobLimit = $using:ConcurrencyLimit
                        $DiagBag = $using:MetricDiagnostics
                        $AbandonedCalls = $using:RdaAbandonedQueue
                        $MetricBag = ($using:Tmp).Metrics
                        $AnsweredBag = $using:MetricAnsweredBag
                        $NetworkHeldUnits = $using:NetworkHeld
                        $NetworkHeldFailureQueue = $using:NetworkHeldFailures
                        $NetworkWaitOn = [bool]$using:BatchNetworkWaitOn
                        $NetFnDef = $using:MetricNetworkFnDef
                        $NetworkGaveUp = [bool]$using:MetricNetworkGaveUp
                        $OffRegions = $using:MetricBatchOffRegions
                        $RegionAnswered = $using:MetricBatchRegionAnswered
                        # Also when the wait is off: the text of a network failure is not read for its words.
                        if ($null -ne $NetFnDef)
                        {
                            Set-Item -Path function:Get-RdaExceptionChain -Value ([scriptblock]::Create($NetFnDef.Chain))
                            Set-Item -Path function:Test-RdaNetworkFailure -Value ([scriptblock]::Create($NetFnDef.Test))
                        }
                        # Add-MetricRecord, defined by the source text below, reads these.
                        $null = $DiagBag, $MetricBag, $AnsweredBag
                        . ([scriptblock]::Create($using:AddMetricRecordSource))

                        function Add-BatchCount([int]$Index, [long]$By)
                        {
                            [System.Threading.Monitor]::Enter($Counts)
                            try { $Counts[$Index] += $By } finally { [System.Threading.Monitor]::Exit($Counts) }
                        }

                        # Every group of the unit to the per-resource path, as without -UseBatchMetrics.
                        function Send-AllGroupsOn
                        {
                            foreach ($Group in $Unit.Groups)
                            {
                                $Outcomes.Add([pscustomobject]@{ Kind = 'Fallback'; Group = $Group })
                                Add-BatchCount 5 @($Group).Count
                            }
                        }

                        # The seconds a 429 answer asks to wait (Retry-After), or 0.
                        function Get-BatchRetryAfter([System.Exception]$Exception)
                        {
                            try
                            {
                                # Retry-After is either a number of seconds or an HTTP date.
                                $Header = $Exception.Response.Headers.RetryAfter
                                if ($null -ne $Header.Delta) { return [math]::Max(0, $Header.Delta.TotalSeconds) }
                                if ($null -ne $Header.Date) { return [math]::Max(0, ($Header.Date - [DateTimeOffset]::UtcNow).TotalSeconds) }
                            }
                            catch { }
                            return 0
                        }

                        # The wait before failed attempt $Attempt is sent again. Pure (no sleeping),
                        # so it is unit-testable. Returns @{ Send; SleepSeconds; PlannedSeconds }.
                        # 2^attempt s (at most 30), doubled for a throttled answer (at most 60).
                        # Azure does not serve a request sent before its Retry-After ends, so the
                        # full Retry-After is waited, from one budget of $MaxRetryAfterSeconds for
                        # the request ($RetryAfterWaited: what it has waited so far); a wait (the
                        # Retry-After, or the backoff when that is longer) longer than what is left
                        # ends the request, unsent. PlannedSeconds is that wait, sent or not.
                        # $JitterSeconds (drawn by the caller, under 1 s) is part of the wait:
                        # SleepSeconds is the exact sleep, and the budget counts it whole.
                        function Get-BatchRetryWait([int]$Attempt, [bool]$Throttled, [double]$RetryAfterSeconds, [double]$RetryAfterWaited, [double]$MaxRetryAfterSeconds, [double]$JitterSeconds = 0)
                        {
                            $Backoff = [math]::Min([math]::Pow(2, $Attempt), 30)
                            if (-not $Throttled) { return @{ Send = $true; SleepSeconds = $Backoff + $JitterSeconds; PlannedSeconds = $Backoff + $JitterSeconds } }
                            $Backoff = [math]::Min($Backoff * 2, 60)
                            if ($RetryAfterSeconds -le 0) { return @{ Send = $true; SleepSeconds = $Backoff + $JitterSeconds; PlannedSeconds = $Backoff + $JitterSeconds } }
                            $Planned = [math]::Max($Backoff, $RetryAfterSeconds) + $JitterSeconds
                            if ($RetryAfterWaited + $Planned -gt $MaxRetryAfterSeconds) { return @{ Send = $false; SleepSeconds = 0; PlannedSeconds = $Planned } }
                            return @{ Send = $true; SleepSeconds = $Planned; PlannedSeconds = $Planned }
                        }

                        # The HTTP status of a failed request, or $null.
                        function Get-BatchStatusCode([System.Exception]$Exception)
                        {
                            $Ex = $Exception
                            $Depth = 0
                            while ($null -ne $Ex -and $Depth -lt 10)
                            {
                                $Depth++
                                if ($null -ne $Ex.PSObject.Properties['Response'] -and $null -ne $Ex.Response -and $null -ne $Ex.Response.PSObject.Properties['StatusCode'])
                                {
                                    try { return [int]$Ex.Response.StatusCode } catch { }
                                }
                                if ($null -ne $Ex.PSObject.Properties['StatusCode'] -and $null -ne $Ex.StatusCode)
                                {
                                    try { return [int]$Ex.StatusCode } catch { }
                                }
                                $Ex = $Ex.InnerException
                            }
                            return $null
                        }

                        # Reads one batch answer with System.Text.Json into small objects: per resource
                        # its id and its metrics, per metric its name, its errorCode ($null when the API
                        # leaves it out) and Data, the first time series' points as RdaBatchMetricPoint
                        # (every aggregation field a double or null), or $null when there is no time
                        # series, as PSMetric.Data is. A point field is read as Azure writes it (lower
                        # case). Parsing this way keeps memory low: a 50-resource answer holds tens of
                        # thousands of points.
                        # The value of one key of a JSON object, matched without regard to case (as
                        # Invoke-RestMethod reads keys), or $null when the key is not there.
                        function Get-BatchJsonValue($Object, [string]$Name)
                        {
                            if ($Object -isnot [System.Text.Json.JsonElement] -or $Object.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
                            foreach ($Property in $Object.EnumerateObject())
                            {
                                if ([string]::Equals($Property.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $Property.Value }
                            }
                            return $null
                        }

                        function ConvertFrom-BatchAnswer([System.IO.Stream]$Stream)
                        {
                            $Answer = [System.Collections.Generic.List[object]]::new()
                            $Doc = [System.Text.Json.JsonDocument]::Parse($Stream)
                            try
                            {
                                $Kind = [System.Text.Json.JsonValueKind]
                                $Values = Get-BatchJsonValue $Doc.RootElement 'values'
                                if ($null -eq $Values -or $Values.ValueKind -ne $Kind::Array) { return , $Answer }
                                foreach ($Entry in $Values.EnumerateArray())
                                {
                                    if ($Entry.ValueKind -ne $Kind::Object) { continue }
                                    $Field = Get-BatchJsonValue $Entry 'resourceid'
                                    $EntryId = if ($null -ne $Field -and $Field.ValueKind -eq $Kind::String) { $Field.GetString() } else { '' }
                                    $Metrics = [System.Collections.Generic.List[object]]::new()
                                    $List = Get-BatchJsonValue $Entry 'value'
                                    if ($null -ne $List -and $List.ValueKind -eq $Kind::Array)
                                    {
                                        foreach ($Metric in $List.EnumerateArray())
                                        {
                                            $NameValue = Get-BatchJsonValue (Get-BatchJsonValue $Metric 'name') 'value'
                                            if ($null -eq $NameValue -or $NameValue.ValueKind -ne $Kind::String) { continue }
                                            $Field = Get-BatchJsonValue $Metric 'errorCode'
                                            $Code = if ($null -ne $Field -and $Field.ValueKind -eq $Kind::String) { $Field.GetString() } else { $null }
                                            # Data as PSMetric gives it: the FIRST time series' points, $null
                                            # when there is none or it has no data (null entries are not skipped,
                                            # as Timeseries.FirstOrDefault() does not skip them).
                                            $Data = $null
                                            $Series = Get-BatchJsonValue $Metric 'timeseries'
                                            if ($null -ne $Series -and $Series.ValueKind -eq $Kind::Array -and $Series.GetArrayLength() -gt 0)
                                            {
                                                $Points = Get-BatchJsonValue $Series.get_Item(0) 'data'
                                                if ($null -ne $Points -and $Points.ValueKind -eq $Kind::Array)
                                                {
                                                    $Data = [System.Collections.Generic.List[object]]::new()
                                                    foreach ($Point in $Points.EnumerateArray())
                                                    {
                                                        if ($Point.ValueKind -ne $Kind::Object) { continue }
                                                        $Value = [RdaBatchMetricPoint]::new()
                                                        foreach ($Property in $Point.EnumerateObject())
                                                        {
                                                            if ($Property.Value.ValueKind -ne $Kind::Number) { continue }
                                                            switch ($Property.Name)
                                                            {
                                                                # switch compares without case; the first key of a
                                                                # name wins, as in Get-BatchJsonValue.
                                                                'average' { if ($null -eq $Value.Average) { $Value.Average = $Property.Value.GetDouble() } }
                                                                'minimum' { if ($null -eq $Value.Minimum) { $Value.Minimum = $Property.Value.GetDouble() } }
                                                                'maximum' { if ($null -eq $Value.Maximum) { $Value.Maximum = $Property.Value.GetDouble() } }
                                                                'total' { if ($null -eq $Value.Total) { $Value.Total = $Property.Value.GetDouble() } }
                                                                'count' { if ($null -eq $Value.Count) { $Value.Count = $Property.Value.GetDouble() } }
                                                            }
                                                        }
                                                        $Data.Add($Value)
                                                    }
                                                }
                                            }
                                            $Metrics.Add([pscustomobject]@{ Name = $NameValue.GetString(); ErrorCode = $Code; Data = $Data })
                                        }
                                    }
                                    $Answer.Add([pscustomobject]@{ ResourceId = $EntryId; Metrics = $Metrics })
                                }
                            }
                            finally
                            {
                                $Doc.Dispose()
                            }
                            return , $Answer
                        }

                        $Reason = $null
                        if ($OffSubs.TryGetValue($Unit.SubscriptionId, [ref]$Reason) -or $OffRegions.ContainsKey([string]$Unit.Region))
                        {
                            Send-AllGroupsOn
                            return
                        }
                        $TenantKey = [string]$TenantOfSub[$Unit.SubscriptionId]
                        $Token = $Tokens[$TenantKey]
                        if ([string]::IsNullOrEmpty($Token))
                        {
                            Send-AllGroupsOn
                            return
                        }

                        $Uri = ('{0}/subscriptions/{1}/metrics:getBatch?api-version=2023-10-01&metricnamespace={2}&metricnames={3}&aggregation={4}&interval={5}&starttime={6}&endtime={7}' -f
                            ($EndpointFormat -f $Unit.Region), $Unit.SubscriptionId, [uri]::EscapeDataString($Unit.Namespace),
                            ((@($Unit.MetricNames) | ForEach-Object { [uri]::EscapeDataString($_) }) -join ','),
                            $Unit.Aggregation.ToLowerInvariant(), $Unit.Interval, $Unit.StartTime, $Unit.EndTime)
                        # The doc's rule: resource ids in the body in lower case.
                        $Body = ConvertTo-Json -InputObject @{ resourceids = [string[]]@($Unit.ResourceIds) } -Compress

                        # A request sent again after a 401 is not counted again.
                        if (-not $IsLastPass)
                        {
                            Add-BatchCount 0 1
                            Add-BatchCount 2 $Unit.ResourceIds.Count
                        }
                        $Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                        $Response = $null
                        $Attempt = 0
                        $LastError = $null
                        $Kind = $null
                        $RetryAfter = 0
                        $RetryAfterWaited = 0
                        $TimedOutAttempts = 0
                        # Same rules as one Get-AzMetric request: at most 1 + $CallMaxRetries
                        # attempts, of which at most 1 + $CallMaxTimeoutRetries run out of their
                        # time limit. When $CallTimeoutSeconds is positive, each attempt is bounded
                        # by it; 401, 403, 400 and 404 end at once (the same request is refused the
                        # same way again).
                        while ($Attempt -le $CallMaxRetries)
                        {
                            # Stuck requests left behind keep their Start-ThreadJob slot until they return, so with
                            # -ConcurrencyLimit of them a new job would never start and every request would wait
                            # out its time limit: fail it at once instead (the per-resource path does the same).
                            if (@($AbandonedCalls | Where-Object { @('Completed', 'Failed', 'Stopped') -notcontains [string]$_.State }).Count -ge $ThreadJobLimit)
                            {
                                $Kind = 'Error'
                                $LastError = ('Not sent: {0} earlier request(s) are still stuck and hold every request slot' -f $ThreadJobLimit)
                                break
                            }
                            # The network wait of this phase gave up: nothing more is sent.
                            if ($NetworkGaveUp)
                            {
                                $Kind = 'Error'
                                $LastError = 'Not sent: Azure could not be reached for the whole network wait'
                                break
                            }
                            Add-BatchCount 1 1
                            # The whole request, body included, runs in a thread job, as one Get-AzMetric
                            # request does: -TimeoutSec alone does not cover reading the body. Wait-Job
                            # bounds it when $CallTimeoutSeconds is positive; zero waits until it ends.
                            $Failure = $null
                            $Status = $null
                            $Job = Start-ThreadJob -ScriptBlock { param($RequestArgs) Invoke-WebRequest @RequestArgs } -ArgumentList @{ Method = 'Post'; Uri = $Uri; Headers = @{ Authorization = 'Bearer ' + $Token }; ContentType = 'application/json'; Body = $Body; TimeoutSec = $CallTimeoutSeconds; ErrorAction = 'Stop' } -ThrottleLimit $ThreadJobLimit
                            $WaitTimeoutSeconds = -1
                            if ($CallTimeoutSeconds -gt 0)
                            {
                                $WaitTimeoutSeconds = $CallTimeoutSeconds
                            }
                            if (Wait-Job -Job $Job -Timeout $WaitTimeoutSeconds)
                            {
                                try { $Response = Receive-Job -Job $Job -ErrorAction Stop } catch { $Failure = $_ }
                                Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue
                                if ($null -eq $Failure)
                                {
                                    $Kind = $null
                                    [void]$RegionAnswered.TryAdd([string]$Unit.Region, 1)
                                    break
                                }
                                $LastError = [string]$Failure.Exception.Message
                                $Status = Get-BatchStatusCode -Exception $Failure.Exception
                                # HTTP 407 comes from a proxy that asks for a sign-in, never from Azure: the
                                # region gave no answer, and the network did not carry the request.
                                $ProxyRefused = $Status -eq 407
                                if ($ProxyRefused) { $Status = $null }
                                if ($null -ne $Status) { [void]$RegionAnswered.TryAdd([string]$Unit.Region, 1) }
                                # Asked before the text is read: a proxy's refusal names the proxy's address,
                                # and a host or a user in it can hold one of the words below.
                                $NotCarried = $ProxyRefused -or ($null -eq $Status -and $null -ne $NetFnDef -and (Test-RdaNetworkFailure -Exception $Failure.Exception))
                                $RetryAfter = Get-BatchRetryAfter -Exception $Failure.Exception
                                $Kind = if ($Status -eq 401) { 'TokenRefused' }
                                elseif ($Status -eq 403) { 'Refused' }
                                elseif ($Status -in 400, 404) { 'BadRequest' }
                                elseif ($Status -in 429, 529 -or (-not $NotCarried -and $LastError -match '(?i)throttl|TooManyRequests|rate limit')) { 'Throttled' }
                                elseif ($NetworkWaitOn -and $NotCarried) { 'NetworkLost' }
                                else { 'Error' }
                                if ($null -ne $Status) { $LastError = ('HTTP {0}: {1}' -f $Status, $LastError) }
                            }
                            else
                            {
                                # Not Stop-Job / Remove-Job -Force: they wait for the stuck request to
                                # return, which on a dead connection is never. Told to stop and left.
                                $null = $Job.StopJobAsync()
                                $AbandonedCalls.Enqueue($Job)
                                $Kind = 'Error'
                                $LastError = ('Timed out after {0}s' -f $CallTimeoutSeconds)
                                $TimedOutAttempts++
                            }
                            if ($Kind -in 'Refused', 'TokenRefused', 'BadRequest', 'NetworkLost') { break }
                            # No HTTP answer at all (the request timed out, or the connection
                            # failed), and no batch request of this region has been answered in
                            # this run: its batch endpoint is taken as not reachable from here.
                            # Not retried; once this batch of requests ends, the rest of the run
                            # sends that region's metrics on the per-resource path (see
                            # $MetricBatchOffRegions).
                            if ($Kind -eq 'Error' -and $null -eq $Status -and -not $RegionAnswered.ContainsKey([string]$Unit.Region))
                            {
                                [void]$OffRegions.TryAdd([string]$Unit.Region, $LastError)
                                break
                            }
                            if ($TimedOutAttempts -gt $CallMaxTimeoutRetries) { break }
                            if ($Attempt -lt $CallMaxRetries)
                            {
                                $Throttled = $Kind -eq 'Throttled'
                                # Jitter so a wave of throttled calls does not retry in lockstep; drawn
                                # first, so the budget counts the exact sleep.
                                $Jitter = (Get-Random -Minimum 0 -Maximum 1000) / 1000.0
                                $Wait = Get-BatchRetryWait -Attempt $Attempt -Throttled $Throttled -RetryAfterSeconds $RetryAfter -RetryAfterWaited $RetryAfterWaited -MaxRetryAfterSeconds $CallMaxRetryAfterSeconds -JitterSeconds $Jitter
                                if (-not $Wait.Send)
                                {
                                    $LastError = ('{0}; Azure asked to wait {1} s (Retry-After), and the next wait of {2} s is more than the {3} s left of this request''s wait' -f $LastError, ([math]::Ceiling($RetryAfter)).ToString([cultureinfo]::InvariantCulture), ([math]::Ceiling($Wait.PlannedSeconds)).ToString([cultureinfo]::InvariantCulture), ([double]($CallMaxRetryAfterSeconds - $RetryAfterWaited)).ToString([cultureinfo]::InvariantCulture))
                                    break
                                }
                                $Backoff = $Wait.SleepSeconds
                                if ($Throttled -and $RetryAfter -gt 0) { $RetryAfterWaited += $Backoff }
                                Start-Sleep -Seconds $Backoff
                            }
                            $Attempt++
                        }
                        $Seconds = $Stopwatch.Elapsed.TotalSeconds
                        $Attempts = [math]::Min($Attempt, $CallMaxRetries) + 1

                        if ($Kind -eq 'NetworkLost')
                        {
                            # Sent again on the next pass once Azure answers; no retry is used.
                            if ($null -ne $Failure) { $NetworkHeldFailureQueue.Enqueue($Failure.Exception) }
                            $NetworkHeldUnits.Add($Unit)
                            return
                        }
                        if ($null -ne $Kind)
                        {
                            if ($Kind -eq 'TokenRefused')
                            {
                                if (-not $IsLastPass -and -not $Renewed.ContainsKey($TenantKey))
                                {
                                    # The token may have ended: renewed once, then this request is sent again.
                                    $HeldBackUnits.Add($Unit)
                                    return
                                }
                                if ($Off.TryAdd($TenantKey, 1))
                                {
                                    $Notes.Add(('The metrics data plane refused a renewed token (401) for subscription {0}; batch is off for its tenant for the rest of the phase.' -f $Unit.SubscriptionId))
                                }
                            }
                            if ($Kind -eq 'Refused' -and $OffSubs.TryAdd($Unit.SubscriptionId, $LastError))
                            {
                                $Notes.Add(('Batch turned off for subscription {0}: the data plane refused the request ({1}). Its metrics use the per-resource path. The batch API needs Monitoring Reader on the subscription itself (not only on its resource groups) and Microsoft.Insights registered there.' -f $Unit.SubscriptionId, $LastError))
                            }
                            $Notes.Add(('Batch request failed after {0} attempt(s) ({1}) for {2} resource(s) of {3} in {4}; their metrics use the per-resource path.' -f $Attempts, $LastError, $Unit.ResourceIds.Count, $Unit.Namespace, $Unit.Region))
                            Send-AllGroupsOn
                            return
                        }

                        [void]$Worked.TryAdd($TenantKey, 1)

                        # Each answer back to its resource, ids compared without case.
                        $Entries = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
                        try
                        {
                            # The raw bytes, not the Content string, so the answer is not copied again.
                            $Response.RawContentStream.Position = 0
                            $Parsed = ConvertFrom-BatchAnswer -Stream $Response.RawContentStream
                        }
                        catch
                        {
                            # Not readable JSON: the whole request goes per resource.
                            $Notes.Add(('Batch answer for {0} resource(s) of {1} in {2} could not be read ({3}); their metrics use the per-resource path.' -f $Unit.ResourceIds.Count, $Unit.Namespace, $Unit.Region, $_.Exception.Message))
                            Send-AllGroupsOn
                            return
                        }
                        $Response = $null
                        foreach ($Entry in $Parsed)
                        {
                            $EntryId = ([string]$Entry.ResourceId).TrimEnd('/')
                            if (-not [string]::IsNullOrEmpty($EntryId) -and -not $Entries.ContainsKey($EntryId)) { $Entries[$EntryId] = $Entry }
                        }
                        $Parsed = $null
                        $AnsweredIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                        $AnsweredDefs = 0
                        # The answer of a request that worked, for the records of the definitions it answered.
                        $Answered = [PSCustomObject]@{ Succeeded = $true; Query = $null; Outcome = 'Success'; Attempts = $Attempts; ErrorMessage = $null; BadRequest = $false; NotFound = $false }
                        foreach ($Group in $Unit.Groups)
                        {
                            $GroupKey = ([string]$Group[0].Id).TrimEnd('/')
                            if (-not $Entries.ContainsKey($GroupKey))
                            {
                                $Outcomes.Add([pscustomobject]@{ Kind = 'Fallback'; Group = $Group })
                                Add-BatchCount 5 @($Group).Count
                                continue
                            }
                            [void]$AnsweredIds.Add($GroupKey)
                            $ByName = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
                            foreach ($Metric in $Entries[$GroupKey].Metrics)
                            {
                                $MetricName = [string]$Metric.Name
                                if (-not [string]::IsNullOrEmpty($MetricName) -and -not $ByName.ContainsKey($MetricName)) { $ByName[$MetricName] = $Metric }
                            }
                            $Missing = [System.Collections.Generic.List[object]]::new()
                            $GroupAnswers = [System.Collections.Generic.List[object]]::new()
                            foreach ($Def in $Group)
                            {
                                $Metric = $null
                                # The live API leaves errorCode out of a metric it answered (the doc's
                                # sample shows 'Success'), so no code is a success too; any other code
                                # is not, and that metric gets a request of its own.
                                if ($ByName.TryGetValue([string]$Def.MetricName, [ref]$Metric) -and ([string]::IsNullOrEmpty([string]$Metric.ErrorCode) -or [string]$Metric.ErrorCode -eq 'Success'))
                                {
                                    $GroupAnswers.Add([pscustomobject]@{ Def = $Def; Metric = $Metric })
                                }
                                else
                                {
                                    $Missing.Add($Def)
                                }
                            }
                            if ($GroupAnswers.Count -eq 0)
                            {
                                # Nothing usable for this resource: its group as without -UseBatchMetrics.
                                $Outcomes.Add([pscustomobject]@{ Kind = 'Fallback'; Group = $Group })
                                Add-BatchCount 5 @($Group).Count
                                continue
                            }
                            # Each record is built now, so only this request's answer is held, never
                            # the answers of every request of the batch.
                            foreach ($Answer in $GroupAnswers)
                            {
                                Add-MetricRecord -Def $Answer.Def -Request $Answered -MetricQuery ([pscustomobject]@{ Name = [pscustomobject]@{ Value = $Answer.Metric.Name }; Data = $Answer.Metric.Data }) -ExtraSeconds $Seconds
                                $AnsweredDefs++
                            }
                            foreach ($Def in $Missing)
                            {
                                # A metric with an errorCode other than Success, or not in the answer: one request of its own.
                                $Outcomes.Add([pscustomobject]@{ Kind = 'Fallback'; Group = [object[]]@($Def) })
                                Add-BatchCount 5 1
                            }
                        }
                        Add-BatchCount 3 $AnsweredIds.Count
                        Add-BatchCount 4 $AnsweredDefs
                        $Response = $null
                        $Entries = $null
                        # One output for each request done: this thread then looks at the clock.
                        $true
                    } -ThrottleLimit $ConcurrencyLimit | ForEach-Object { Save-MetricAnswer -IfDue }

                    foreach ($TenantKey in @($TokenWorked.Keys)) { $MetricBatchTokenRenewed.Remove($TenantKey) }
                    foreach ($TenantKey in @($TenantsOff.Keys)) { $MetricBatchTokens[$TenantKey] = $null }
                    $PassUnits = @($HeldBack)
                    if ($PassUnits.Count -gt 0)
                    {
                        $RefusedTenants = @($PassUnits | ForEach-Object { [string]$MetricBatchTenantOfSub[$_.SubscriptionId] } | Sort-Object -Unique)
                        Write-MetricsDiag ("[batch] the metrics data plane refused the token (401) for {0} request(s); renewing the token of {1} tenant(s) once and sending them again." -f $PassUnits.Count, $RefusedTenants.Count)
                        foreach ($TenantKey in $RefusedTenants)
                        {
                            $MetricBatchTokenRenewed[$TenantKey] = $true
                            $Held = $MetricBatchTokens[$TenantKey]
                            if ($null -eq $Held) { continue }
                            try
                            {
                                $RenewArgs = $Held.Args
                                $TokenObj = Get-RdaMetricsToken -TokenArgs $RenewArgs
                                $Held.Value = if ($TokenObj.Token -is [securestring]) { [System.Net.NetworkCredential]::new('', $TokenObj.Token).Password } else { [string]$TokenObj.Token }
                                $Held.ExpiresOn = $TokenObj.ExpiresOn
                            }
                            catch
                            {
                                Write-MetricsDiag ("[batch] could not renew a metrics data plane token ({0}); those requests are sent again with the token held." -f $_.Exception.Message)
                            }
                        }
                    }
                    # The requests the network did not carry: sent again on the next pass once
                    # Azure answers; when it does not, their groups go to the per-resource path,
                    # which sends nothing more after the wait gave up.
                    $NetworkUnits = @($NetworkHeld)
                    if ($NetworkUnits.Count -gt 0)
                    {
                        $FirstFailure = $null
                        $null = $NetworkHeldFailures.TryPeek([ref]$FirstFailure)
                        # The wait asks the batch endpoint of one of their regions too, one that
                        # answered earlier in this run. A region that never answered may be blocked
                        # here for good: it gets the short wait and is turned off ($MetricBatchOffRegions).
                        # One batch endpoint that stayed silent for a whole wait is enough: no other
                        # region's is waited for after it.
                        $BatchHostUri = ''
                        $SilentHosts = Get-Variable -Name 'RdaSilentHosts' -Scope Global -ValueOnly -ErrorAction SilentlyContinue
                        $BatchHostSilent = $null -ne $SilentHosts -and @($MetricBatchRegionAnswered.Keys | Where-Object { $SilentHosts.ContainsKey(([uri]($MetricsBatchEndpointFormat -f $_)).Authority) }).Count -gt 0
                        $AnsweredUnit = @($NetworkUnits | Where-Object { $MetricBatchRegionAnswered.ContainsKey([string]$_.Region) } | Sort-Object -Property Region | Select-Object -First 1)
                        if (-not $BatchHostSilent -and $AnsweredUnit.Count -gt 0) { $BatchHostUri = $MetricsBatchEndpointFormat -f $AnsweredUnit[0].Region }
                        if (Wait-RdaNetworkRecovery -Activity 'Azure Monitor batch metric requests' -Exception $FirstFailure -HostUri $BatchHostUri)
                        {
                            $PassUnits = @(@($PassUnits) + $NetworkUnits)
                        }
                        else
                        {
                            $MetricNetworkGaveUp = $true
                            foreach ($NetworkUnit in $NetworkUnits)
                            {
                                foreach ($Group in $NetworkUnit.Groups)
                                {
                                    $BatchOutcomes.Add([pscustomobject]@{ Kind = 'Fallback'; Group = $Group })
                                    $MetricBatchCounts[5] += @($Group).Count
                                }
                            }
                        }
                    }
                }

                # A region turned off in this batch of requests: one line on the console.
                foreach ($OffRegion in @($MetricBatchOffRegions.Keys | Sort-Object))
                {
                    if ($OffRegionsBefore.Contains($OffRegion)) { continue }
                    $OffLine = ('Metrics: the Azure Monitor batch endpoint for region {0} ({1}) did not answer ({2}). The rest of this run collects the metrics of that region one resource at a time, as without -UseBatchMetrics. To batch them, let this computer reach {1} over HTTPS.' -f $OffRegion, ($MetricsBatchEndpointFormat -f $OffRegion), $MetricBatchOffRegions[$OffRegion])
                    Write-MetricsDiag ('[batch] ' + $OffLine)
                    Write-Log -Message $OffLine -Severity 'Warning'
                }
                foreach ($Outcome in $BatchOutcomes) { $DispatchItems.Add($Outcome.Group) }
                $BatchOutcomes = $null
                $BatchUnits = $null
            }

            # Each parallel item is one group of definitions (with -UseBatchMetrics: one the
            # batch requests did not answer, or could not express). A pass sends them all;
            # the groups the network did not carry are sent again in the next pass once
            # Wait-RdaNetworkRecovery finds Azure. After $MetricNetworkMaxWaits waits, or
            # once a wait gave up, a pass hands nothing back, so the loop ends.
            # The work of one group, for ForEach-Object -Parallel below ($using: values
            # are read when each pass starts).
            $PerResourceWork = {
                $AzContext = $using:MetricAzContext
                $CallTimeoutSeconds = $using:MetricTimeoutSeconds
                $CallMaxRetries = $using:MetricMaxRetries
                $CallMaxTimeoutRetries = $using:MetricMaxTimeoutRetries
                $CallMaxThrottleRetries = $using:MetricMaxThrottleRetries
                $CallMaxRetryAfterSeconds = $using:MetricMaxRetryAfterSeconds
                $RetryAfterFnDef = $using:MetricRetryAfterFnDef
                if ($RetryAfterFnDef) { Set-Item -Path function:Get-RdaRetryAfterSeconds -Value ([scriptblock]::Create($RetryAfterFnDef)) }
                $DiagBag = $using:MetricDiagnostics
                $AbandonedCalls = $using:RdaAbandonedQueue
                $MetricBag = ($using:Tmp).Metrics
                $AnsweredBag = $using:MetricAnsweredBag
                $RequestCounts = $using:MetricRequestCounts
                $FailedGroupIds = $using:MetricFailedGroupIds
                $GoneIds = $using:MetricGoneIds
                $FailedReasons = $using:MetricFailedReasons
                # Network loss: the group goes in this list, unrecorded, and is sent again
                # after the wait on the main thread (see $MetricNetworkFnDef).
                $NetworkRetryGroups = $using:NetworkRetry
                $NetworkRetryFailureQueue = $using:NetworkRetryFailures
                $NetworkWaitOn = [bool]$using:MetricNetworkWaitOn
                $NetworkGaveUp = [bool]$using:MetricNetworkGaveUp
                $NetFnDef = $using:MetricNetworkFnDef
                # Also when the wait is off: Get-MetricFailureReason reads a network failure with it.
                if ($null -ne $NetFnDef)
                {
                    Set-Item -Path function:Get-RdaExceptionChain -Value ([scriptblock]::Create($NetFnDef.Chain))
                    Set-Item -Path function:Test-RdaNetworkFailure -Value ([scriptblock]::Create($NetFnDef.Test))
                }
                # Start-ThreadJob has its own process-wide throttle (5 by default), so the
                # run's limit is passed to it too; otherwise no more than 5 calls are in
                # flight whatever -ConcurrencyLimit says.
                $ThreadJobLimit = $using:ConcurrencyLimit

                # Retry decision for one failed Get-AzMetric attempt. Pure (no sleeping) so it is unit-testable.
                # Throttled attempts draw on their own budget and wait at least Azure's Retry-After; every
                # other failure uses the generic budget and 2^attempt backoff. Returns @{ Retry; SleepSeconds }.
                # Azure does not serve a request sent before its Retry-After ends, so the full Retry-After is
                # waited, from one budget of $MaxRetryAfterSeconds for the request ($RetryAfterWaited: the
                # Retry-After seconds it has waited so far); a wait (the Retry-After, or the backoff when that is
                # longer) longer than what is left ends it, unsent.
                # $JitterSeconds (drawn by the caller, under 1 s) is part of the wait: SleepSeconds is
                # the exact sleep, and the budget counts it whole.
                # An attempt that ran out of its time limit ($TimedOut; $TimedOutAttempts counts this
                # one too) is retried only while at most $MaxTimeoutRetries of them have been
                # retried, within the generic budget.
                function Get-RdaMetricRetryPlan
                {
                    param(
                        [int]$Attempt, [bool]$Throttled, [int]$ThrottledAttempts, [double]$RetryAfterSeconds, [bool]$Permanent,
                        [int]$MaxRetries, [int]$MaxThrottleRetries, [double]$MaxRetryAfterSeconds, [double]$RetryAfterWaited = 0, [double]$JitterSeconds = 0,
                        [bool]$TimedOut = $false, [int]$TimedOutAttempts = 0, [int]$MaxTimeoutRetries = [int]::MaxValue
                    )
                    if ($Permanent) { return @{ Retry = $false; SleepSeconds = 0 } }
                    if ($TimedOut -and $TimedOutAttempts -gt $MaxTimeoutRetries) { return @{ Retry = $false; SleepSeconds = 0 } }
                    $Retry = if ($Throttled) { $ThrottledAttempts -le $MaxThrottleRetries } else { $Attempt -lt $MaxRetries }
                    if (-not $Retry) { return @{ Retry = $false; SleepSeconds = 0 } }
                    $Backoff = [math]::Min([math]::Pow(2, $Attempt), 30)
                    if ($Throttled)
                    {
                        $Backoff = [math]::Min($Backoff * 2, 60)
                        if ($RetryAfterSeconds -gt 0)
                        {
                            $Backoff = [math]::Max($RetryAfterSeconds, $Backoff) + $JitterSeconds
                            if ($RetryAfterWaited + $Backoff -gt $MaxRetryAfterSeconds) { return @{ Retry = $false; SleepSeconds = 0 } }
                            return @{ Retry = $true; SleepSeconds = $Backoff }
                        }
                    }
                    return @{ Retry = $true; SleepSeconds = $Backoff + $JitterSeconds }
                }

                # The exception and the ones it wraps (inner exceptions and a wrapped error
                # record's exception), outermost first, at most 10.
                function Get-MetricExceptionChain
                {
                    param([System.Exception]$Exception)

                    $Chain = [System.Collections.Generic.List[object]]::new()
                    $Pending = [System.Collections.Generic.Queue[object]]::new()
                    $Pending.Enqueue($Exception)
                    while ($Pending.Count -gt 0 -and $Chain.Count -lt 10)
                    {
                        $Ex = $Pending.Dequeue()
                        if ($null -eq $Ex) { continue }
                        $Chain.Add($Ex)
                        $Pending.Enqueue($Ex.InnerException)
                        if ($null -ne $Ex.PSObject.Properties['ErrorRecord'] -and $null -ne $Ex.ErrorRecord -and -not [object]::ReferenceEquals($Ex.ErrorRecord.Exception, $Ex))
                        {
                            $Pending.Enqueue($Ex.ErrorRecord.Exception)
                        }
                    }
                    return , $Chain
                }

                # The HTTP status an exception carries itself (its response's, else its own), as
                # text ('404' or 'NotFound' style), or $null when it carries none.
                function Get-MetricExceptionStatus
                {
                    param($Ex)

                    $StatusCode = $null
                    if ($null -ne $Ex.PSObject.Properties['Response'] -and $null -ne $Ex.Response -and $null -ne $Ex.Response.PSObject.Properties['StatusCode'])
                    {
                        $StatusCode = $Ex.Response.StatusCode
                    }
                    # A response with no status value does not hide the exception's own status.
                    if ($null -eq $StatusCode -and $null -ne $Ex.PSObject.Properties['StatusCode'])
                    {
                        $StatusCode = $Ex.StatusCode
                    }
                    if ($null -eq $StatusCode) { return $null }
                    return [string]$StatusCode
                }

                # True when Azure answered HTTP 400 (BadRequest), as it does when a requested
                # metric name is not valid for the resource. The status code and the message
                # of the exception and of every exception it wraps are checked, because an
                # outer exception can report a different status than the 400 it wraps.
                function Test-MetricBadRequest
                {
                    param([System.Exception]$Exception)

                    foreach ($Ex in (Get-MetricExceptionChain -Exception $Exception))
                    {
                        if ((Get-MetricExceptionStatus -Ex $Ex) -in @('400', 'BadRequest'))
                        {
                            return $true
                        }
                        if ([string]$Ex.Message -match 'BadRequest')
                        {
                            return $true
                        }
                    }
                    return $false
                }

                # True when Azure answered HTTP 404 (NotFound): the resource is not there any more
                # (deleted, or being deleted, after discovery) or is not in this subscription. The
                # same request is refused the same way on every retry, so it gets one attempt.
                # A status code decides: the outermost exception in the chain that carries one is
                # read, so a 5xx that wraps or quotes a 404 keeps its retries. Only when no
                # exception carries a status is the text read: Get-AzMetric reports a 404 as
                # "invalid status code 'NotFound'" with no status code on the exception (quotes
                # optional, the literal 'invalid status code ' prefix is the anchor), and a newer
                # SDK may give the error code 'ResourceNotFound' instead. Ported from fork old-main.
                function Test-MetricNotFound
                {
                    param([System.Exception]$Exception)

                    $Chain = Get-MetricExceptionChain -Exception $Exception
                    foreach ($Ex in $Chain)
                    {
                        $Status = Get-MetricExceptionStatus -Ex $Ex
                        if ($null -ne $Status) { return ($Status -in @('404', 'NotFound')) }
                    }
                    foreach ($Ex in $Chain)
                    {
                        if ([string]$Ex.Message -match "invalid status code '?NotFound\b|^\s*\[ResourceNotFound\]")
                        {
                            return $true
                        }
                        if ($null -ne $Ex.PSObject.Properties['Body'] -and $null -ne $Ex.Body -and $null -ne $Ex.Body.PSObject.Properties['Code'] -and [string]$Ex.Body.Code -eq 'ResourceNotFound')
                        {
                            return $true
                        }
                    }
                    return $false
                }

                # Why a request still failed after its retries, in fixed words for the metrics
                # incomplete entry and the banners (no error text, which can hold names and
                # ids): 'timeout', 'throttling', 'not sent' (every request slot held by stuck
                # requests), 'network' (the network did not carry it, or the network wait gave
                # up), 'server error' (HTTP 5xx), 'sign-in refused' (HTTP 401), 'access refused'
                # (HTTP 403), 'HTTP <code>' for another status, 'sign-in' (the Az sign-in could
                # not give a token), or 'other error'.
                function Get-MetricFailureReason
                {
                    param([bool]$TimedOut, [bool]$Throttled, [string]$LastError, $Exception)

                    if ($LastError -like 'Not sent: Azure could not be reached*') { return 'network' }
                    if ($LastError -like 'Not sent:*') { return 'not sent' }
                    if ($TimedOut) { return 'timeout' }
                    if ($Throttled) { return 'throttling' }
                    if ($Exception -isnot [System.Exception]) { return 'other error' }
                    $Code = $null
                    $Chain = Get-MetricExceptionChain -Exception $Exception
                    foreach ($Ex in $Chain)
                    {
                        $Status = Get-MetricExceptionStatus -Ex $Ex
                        # Get-AzMetric names the status only in its message: "invalid status code 'InternalServerError'".
                        if ($null -eq $Status -and [string]$Ex.Message -match "invalid status code '?(\w+)") { $Status = $Matches[1] }
                        if ($null -eq $Status) { continue }
                        $Number = 0
                        if ([int]::TryParse([string]$Status, [ref]$Number)) { $Code = $Number }
                        else { try { $Code = [int]([System.Net.HttpStatusCode][string]$Status) } catch { $Code = $null } }
                        if ($null -ne $Code -and $Code -gt 0) { break }
                        $Code = $null
                    }
                    if ($null -ne $Code)
                    {
                        if ($Code -ge 500) { return 'server error' }
                        if ($Code -eq 401) { return 'sign-in refused' }
                        if ($Code -eq 403) { return 'access refused' }
                        return ('HTTP {0}' -f $Code)
                    }
                    if ((Get-Command -Name 'Test-RdaNetworkFailure' -ErrorAction SilentlyContinue) -and (Test-RdaNetworkFailure -Exception $Exception)) { return 'network' }
                    foreach ($Ex in $Chain)
                    {
                        # Az.Accounts asks to run Connect-AzAccount when it has no token to give; Entra ID errors carry an AADSTS code.
                        if ([string]$Ex.Message -match 'Connect-AzAccount|AADSTS\d+') { return 'sign-in' }
                    }
                    return 'other error'
                }

                # One line for the debug log about a failed Get-AzMetric attempt. Get-AzMetric
                # reports an Azure Monitor error as an exception whose message holds the SDK
                # exception's full text, stack trace included, with "Code: Null, Status
                # code:Null". The SDK exception it wraps carries Azure's answer: the HTTP status
                # (Response.StatusCode) and Azure's own error code and message (Body, else the
                # JSON in Response.Content). So that exception is looked for in the chain
                # (inner exceptions and a wrapped error record's exception, outermost first, at
                # most 10). With no HTTP answer in the chain (a network or client failure) the
                # text is the message of the first exception that is not PowerShell's own and the
                # messages under it, outer first, joined with ' -> ' (for a timeout: the
                # HttpClient reason, then the socket's), without stack traces; if they are all
                # empty, the deepest message that is not. Either way only one line is kept.
                function Get-MetricFailureText
                {
                    param([System.Exception]$Exception)

                    $Chain = [System.Collections.Generic.List[object]]::new()
                    $Innermost = $null
                    $InnermostDepth = -1
                    $FirstMessage = $null
                    $Pending = [System.Collections.Generic.Queue[object]]::new()
                    $Pending.Enqueue(@($Exception, 0))
                    while ($Pending.Count -gt 0 -and $Chain.Count -lt 10)
                    {
                        $Ex, $Depth = $Pending.Dequeue()
                        if ($null -eq $Ex) { continue }
                        $Chain.Add($Ex)
                        $HasMessage = -not [string]::IsNullOrWhiteSpace([string]$Ex.Message)
                        if ($HasMessage -and $null -eq $FirstMessage) { $FirstMessage = [string]$Ex.Message }
                        if ($HasMessage -and $Depth -gt $InnermostDepth) { $Innermost = $Ex; $InnermostDepth = $Depth }
                        if ($Ex -is [System.AggregateException])
                        {
                            foreach ($Inner in $Ex.InnerExceptions) { $Pending.Enqueue(@($Inner, ($Depth + 1))) }
                        }
                        else
                        {
                            $Pending.Enqueue(@($Ex.InnerException, ($Depth + 1)))
                        }
                        # An error record's exception, unless it is the exception itself or only a
                        # copy of its message (ParentContainsErrorRecordException).
                        if ($null -ne $Ex.PSObject.Properties['ErrorRecord'] -and $null -ne $Ex.ErrorRecord -and -not [object]::ReferenceEquals($Ex.ErrorRecord.Exception, $Ex) -and $Ex.ErrorRecord.Exception -isnot [System.Management.Automation.ParentContainsErrorRecordException])
                        {
                            $Pending.Enqueue(@($Ex.ErrorRecord.Exception, ($Depth + 1)))
                        }
                    }
                    $Text = $null
                    foreach ($Ex in $Chain)
                    {
                        $Response = if ($null -ne $Ex.PSObject.Properties['Response']) { $Ex.Response } else { $null }
                        if ($null -eq $Response -or $null -eq $Response.PSObject.Properties['StatusCode'] -or $null -eq $Response.StatusCode) { continue }

                        $Status = $Response.StatusCode
                        $Text = if ($Status -is [System.Enum] -and [System.Enum]::IsDefined($Status.GetType(), $Status)) { 'HTTP {0} {1}' -f [int]$Status, $Status } elseif ($Status -is [System.Enum]) { 'HTTP {0}' -f [int]$Status } else { 'HTTP ' + [string]$Status }

                        $Code = $null
                        $Message = $null
                        $Body = if ($null -ne $Ex.PSObject.Properties['Body']) { $Ex.Body } else { $null }
                        if ($null -ne $Body)
                        {
                            if ($null -ne $Body.PSObject.Properties['Code']) { $Code = [string]$Body.Code }
                            if ($null -ne $Body.PSObject.Properties['Message']) { $Message = [string]$Body.Message }
                        }
                        if ([string]::IsNullOrWhiteSpace($Code) -and [string]::IsNullOrWhiteSpace($Message) -and $null -ne $Response.PSObject.Properties['Content'] -and -not [string]::IsNullOrWhiteSpace([string]$Response.Content))
                        {
                            # Azure's error JSON: {"code":..,"message":..}, or the same under "error".
                            try
                            {
                                $Json = [string]$Response.Content | ConvertFrom-Json -ErrorAction Stop
                                if ($null -ne $Json.PSObject.Properties['error'] -and $null -ne $Json.error) { $Json = $Json.error }
                                if ($null -ne $Json.PSObject.Properties['code']) { $Code = [string]$Json.code }
                                if ($null -ne $Json.PSObject.Properties['message']) { $Message = [string]$Json.message }
                            }
                            catch
                            {
                                $Code = $null
                                $Message = $null
                            }
                        }
                        if (-not [string]::IsNullOrWhiteSpace($Code)) { $Text += ', Azure error ' + $Code }
                        if (-not [string]::IsNullOrWhiteSpace($Message)) { $Text += ': ' + $Message }
                        break
                    }
                    if ($null -eq $Text)
                    {
                        # The exception Get-AzMetric's wrapper wraps: the first one that is not a
                        # PowerShell type. Then its own inner exceptions, each message once.
                        $Wrapped = $null
                        foreach ($Ex in $Chain)
                        {
                            if (-not $Ex.GetType().FullName.StartsWith('System.Management.Automation.', [System.StringComparison]::Ordinal)) { $Wrapped = $Ex; break }
                        }
                        # Depth first, so each branch of an AggregateException is followed down
                        # before the next one.
                        $Parts = [System.Collections.Generic.List[string]]::new()
                        $Walk = [System.Collections.Generic.Stack[object]]::new()
                        if ($null -ne $Wrapped) { $Walk.Push($Wrapped) }
                        while ($Walk.Count -gt 0 -and $Parts.Count -lt 10)
                        {
                            $Ex = $Walk.Pop()
                            # A stack trace and everything after it are dropped.
                            $Part = (([string]$Ex.Message) -split '\r?\n\s+at ', 2)[0].Trim()
                            if ($Part.Length -gt 0 -and -not $Parts.Contains($Part)) { $Parts.Add($Part) }
                            $Inners = if ($Ex -is [System.AggregateException]) { @($Ex.InnerExceptions) } else { @($Ex.InnerException) }
                            for ($k = $Inners.Count - 1; $k -ge 0; $k--) { if ($null -ne $Inners[$k]) { $Walk.Push($Inners[$k]) } }
                        }
                        if ($Parts.Count -gt 0)
                        {
                            $Text = [string]::Join(' -> ', $Parts)
                        }
                        else
                        {
                            $Text = if ($null -ne $Innermost) { [string]$Innermost.Message } else { [string]$FirstMessage }
                            $Text = ($Text -split '\r?\n\s+at ', 2)[0]
                        }
                    }

                    # One line: any line break becomes a space.
                    return (($Text -replace '\s*(\r\n|\r|\n)\s*', ' ').Trim())
                }

                # One Get-AzMetric request with the per-call timeout and retry/backoff.
                # Returns the outcome rather than throwing, so the caller decides how a
                # failure is recorded for each definition. BadRequest is true when the
                # last attempt failed with BadRequest. With -StopOnBadRequest a
                # BadRequest answer ends the request at once: the same name set is
                # rejected the same way on every retry.
                function Invoke-MetricRequest
                {
                    param($Def, $MetricNames, [string]$Kind, [switch]$StopOnBadRequest)

                    [System.Threading.Monitor]::Enter($RequestCounts)
                    try
                    {
                        $RequestCounts[0]++
                        if ($Kind -eq 'Fallback') { $RequestCounts[1]++ }
                    }
                    finally
                    {
                        [System.Threading.Monitor]::Exit($RequestCounts)
                    }
                    $CallOutcome = 'Success'
                    $CallAttempts = 0
                    $Request = [PSCustomObject]@{ Succeeded = $false; Query = $null; Outcome = $null; Attempts = 0; ErrorMessage = $null; BadRequest = $false; NotFound = $false; NetworkLost = $false; Reason = $null }

                    $MetricArgs = @{
                        ResourceId      = $Def.Id
                        MetricName      = $MetricNames
                        StartTime       = $Def.StartTime
                        EndTime         = $Def.EndTime
                        TimeGrain       = $Def.Interval
                        AggregationType = $Def.Aggregation
                        ErrorAction     = 'Stop'
                        WarningAction   = 'SilentlyContinue'
                    }
                    if ($null -ne $AzContext)
                    {
                        $MetricArgs['DefaultProfile'] = $AzContext
                    }

                    try
                    {
                        $Attempt = 0
                        $ThrottledAttempts = 0
                        $TimedOutAttempts = 0
                        $RetryAfterWaited = 0
                        $Succeeded = $false
                        $LastError = $null
                        $LastException = $null
                        $MetricQuery = $null

                        while (-not $Succeeded)
                        {
                            $CallAttempts = $Attempt + 1
                            $AttemptStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                            $TimedOut = $false
                            $Throttled = $false
                            $RetryAfterSeconds = 0
                            $BadRequest = $false
                            $NotFound = $false
                            $NetworkLost = $false

                            # As in the batch path: with every slot held by a stuck request, a new job never starts.
                            if (@($AbandonedCalls | Where-Object { @('Completed', 'Failed', 'Stopped') -notcontains [string]$_.State }).Count -ge $ThreadJobLimit)
                            {
                                $LastError = ('Not sent: {0} earlier request(s) are still stuck and hold every request slot' -f $ThreadJobLimit)
                                $CallOutcome = 'Error'
                                break
                            }
                            # The network wait of this phase gave up: nothing more is sent.
                            if ($NetworkGaveUp)
                            {
                                $LastError = 'Not sent: Azure could not be reached for the whole network wait'
                                $CallOutcome = 'Error'
                                break
                            }
                            $Job = Start-ThreadJob -ScriptBlock {
                                param($mArgs)
                                Get-AzMetric @mArgs
                            } -ArgumentList $MetricArgs -ThrottleLimit $ThreadJobLimit

                            # Wait-Job -Timeout -1 waits until the job ends (RDA_BOUNDED_CALLS=0).
                            $WaitTimeoutSeconds = -1
                            if ($CallTimeoutSeconds -gt 0)
                            {
                                $WaitTimeoutSeconds = $CallTimeoutSeconds
                            }
                            if (Wait-Job -Job $Job -Timeout $WaitTimeoutSeconds)
                            {
                                try
                                {
                                    $MetricQuery = Receive-Job -Job $Job -ErrorAction Stop
                                    $Succeeded = $true
                                }
                                catch
                                {
                                    $LastError = $_.Exception.Message
                                    $LastException = $_.Exception
                                    # Asked before the text is read: a proxy's refusal (HTTP 407) names the
                                    # proxy's address, and a user, a host or a port in it can hold '429' or a
                                    # word below. An answer of Azure with a status is never one.
                                    $NotCarried = $null -ne $NetFnDef -and (Test-RdaNetworkFailure -Exception $_.Exception)
                                    # Check BadRequest first: a 400 message can hold '429'
                                    # inside an id and must not be retried as throttled.
                                    if ($StopOnBadRequest -and -not $NotCarried)
                                    {
                                        $BadRequest = Test-MetricBadRequest -Exception $_.Exception
                                    }
                                    # NotFound before the throttle match, which is a loose substring
                                    # test that text inside a 404 message could meet by chance.
                                    if (-not $BadRequest -and (Test-MetricNotFound -Exception $_.Exception))
                                    {
                                        $NotFound = $true
                                    }
                                    elseif (-not $BadRequest -and -not $NotCarried -and $LastError -match '429|throttl|TooManyRequests|rate limit')
                                    {
                                        $Throttled = $true
                                        $ThrottledAttempts++
                                        # Server-directed wait (Retry-After header) when present; 0 means fall back to our own backoff.
                                        if (Get-Command Get-RdaRetryAfterSeconds -ErrorAction SilentlyContinue)
                                        {
                                            try { $RetryAfterSeconds = [double](Get-RdaRetryAfterSeconds -ErrorRecord $_) } catch { $RetryAfterSeconds = 0 }
                                        }
                                    }
                                    elseif (-not $BadRequest -and $NetworkWaitOn -and $NotCarried)
                                    {
                                        $NetworkLost = $true
                                        # For the network wait's first line on the main thread.
                                        $NetworkRetryFailureQueue.Enqueue($_.Exception)
                                    }
                                    # The checks above read the message as Get-AzMetric gave it; the
                                    # debug log gets one line. Should building it fail, that message is kept.
                                    try { $LastError = Get-MetricFailureText -Exception $_.Exception } catch { $null = $_ }
                                }
                                finally
                                {
                                    Remove-Job -Job $Job -Force -ErrorAction SilentlyContinue
                                }
                            }
                            else
                            {
                                # Timed out: treat as a failed attempt.
                                $TimedOut = $true
                                $TimedOutAttempts++
                                $LastError = ("Timed out after {0}s" -f $CallTimeoutSeconds)
                                $LastException = $null
                                # Not Stop-Job / Remove-Job -Force: they wait for the stuck call to
                                # return, which on a dead connection is never. Told to stop and left.
                                # shortcut: a left job keeps its Start-ThreadJob slot until its call ends, and
                                # once -ConcurrencyLimit are left the rest of the process sends no metrics
                                # request; upgrade to a replaceable runspace pool if that cuts metrics short.
                                $null = $Job.StopJobAsync()
                                $AbandonedCalls.Enqueue($Job)
                            }

                            $AttemptStopwatch.Stop()

                            if ($Succeeded)
                            {
                                break
                            }

                            if ($BadRequest -and $StopOnBadRequest)
                            {
                                $CallOutcome = 'Error'
                                break
                            }

                            # Not carried by the network: ends without using a retry; the caller
                            # hands the request back to be sent again after the network wait.
                            if ($NetworkLost)
                            {
                                $CallOutcome = 'Error'
                                break
                            }

                            # A BadRequest under -StopOnBadRequest has already left the loop above. A
                            # NotFound (404) is permanent: no retry can find the resource, so it ends
                            # after this attempt and is recorded as an Error, as before.
                            # Jitter so a wave of throttled calls does not retry in lockstep; drawn first,
                            # so the budget counts the exact sleep.
                            $Jitter = (Get-Random -Minimum 0 -Maximum 1000) / 1000.0
                            $Plan = Get-RdaMetricRetryPlan -Attempt $Attempt -Throttled $Throttled -ThrottledAttempts $ThrottledAttempts -RetryAfterSeconds $RetryAfterSeconds -Permanent $NotFound `
                                -MaxRetries $CallMaxRetries -MaxThrottleRetries $CallMaxThrottleRetries -MaxRetryAfterSeconds $CallMaxRetryAfterSeconds -RetryAfterWaited $RetryAfterWaited -JitterSeconds $Jitter `
                                -TimedOut $TimedOut -TimedOutAttempts $TimedOutAttempts -MaxTimeoutRetries $CallMaxTimeoutRetries
                            if ($Plan.Retry)
                            {
                                if ($Throttled -and $RetryAfterSeconds -gt 0) { $RetryAfterWaited += $Plan.SleepSeconds }
                                Start-Sleep -Seconds $Plan.SleepSeconds
                            }
                            else
                            {
                                $CallOutcome = if ($TimedOut) { 'Timeout' } elseif ($Throttled) { 'Throttled' } else { 'Error' }
                                # Budget exhausted: leave the loop; the throw below records the metric as having no data.
                                break
                            }

                            $Attempt++
                        }

                        if (-not $Succeeded)
                        {
                            $Request.BadRequest = $BadRequest
                            $Request.NotFound = $NotFound
                            $Request.NetworkLost = $NetworkLost
                            $Request.Reason = Get-MetricFailureReason -TimedOut $TimedOut -Throttled $Throttled -LastError $LastError -Exception $LastException
                            throw ("Get-AzMetric failed after {0} attempt(s): {1}" -f $CallAttempts, $LastError)
                        }

                        $Request.Succeeded = $true
                        $Request.Query = $MetricQuery
                    }
                    catch
                    {
                        if ($CallOutcome -eq 'Success') { $CallOutcome = 'Error' }
                        $Request.ErrorMessage = $_.Exception.Message
                    }

                    $Request.Outcome = $CallOutcome
                    $Request.Attempts = $CallAttempts
                    return $Request
                }

                # Add-MetricRecord, defined by the source text below, reads these.
                $null = $DiagBag, $MetricBag, $AnsweredBag
                . ([scriptblock]::Create($using:AddMetricRecordSource))

                $GroupDefs = @($_)
                $CallStopwatch = [System.Diagnostics.Stopwatch]::StartNew()

                if ($GroupDefs.Count -eq 1)
                {
                    $Request = Invoke-MetricRequest -Def $GroupDefs[0] -MetricNames $GroupDefs[0].MetricName -Kind 'Request' -StopOnBadRequest
                    if ($Request.NetworkLost)
                    {
                        # Sent again after the network wait; nothing is recorded for it in this pass.
                        $NetworkRetryGroups.Add([object[]]$GroupDefs)
                        return
                    }
                    if ($Request.NotFound)
                    {
                        $GoneIds.Add([string]$GroupDefs[0].Id)
                    }
                    elseif (-not $Request.Succeeded -and -not $Request.BadRequest)
                    {
                        $FailedGroupIds.Add([string]$GroupDefs[0].Id)
                        $FailedReasons.Add([pscustomobject]@{ Id = [string]$GroupDefs[0].Id; Reason = [string]$Request.Reason })
                    }
                    Add-MetricRecord -Def $GroupDefs[0] -Request $Request -MetricQuery $Request.Query -CallStopwatch $CallStopwatch
                }
                else
                {
                    $MetricNames = [string[]]@($GroupDefs | ForEach-Object { [string]$_.MetricName } | Select-Object -Unique)
                    $Request = Invoke-MetricRequest -Def $GroupDefs[0] -MetricNames $MetricNames -Kind 'Request' -StopOnBadRequest
                    if ($Request.NetworkLost)
                    {
                        # The whole group is sent again after the network wait.
                        $NetworkRetryGroups.Add([object[]]$GroupDefs)
                        return
                    }
                    # The group request's own duration, read once: a metric answered by it
                    # reports this time even when it is recorded after a fallback request
                    # for another metric of the group.
                    $GroupSeconds = $CallStopwatch.Elapsed.TotalSeconds
                    if ($Request.NotFound)
                    {
                        $GoneIds.Add([string]$GroupDefs[0].Id)
                    }
                    elseif (-not $Request.Succeeded -and -not $Request.BadRequest)
                    {
                        $FailedGroupIds.Add([string]$GroupDefs[0].Id)
                        $FailedReasons.Add([pscustomobject]@{ Id = [string]$GroupDefs[0].Id; Reason = [string]$Request.Reason })
                    }

                    # Index the response by metric name so each definition gets its own metric.
                    $ReturnedMetrics = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
                    if ($Request.Succeeded)
                    {
                        foreach ($ReturnedMetric in $Request.Query)
                        {
                            $ReturnedName = [string]$ReturnedMetric.Name.Value
                            if (-not [string]::IsNullOrEmpty($ReturnedName) -and -not $ReturnedMetrics.ContainsKey($ReturnedName))
                            {
                                $ReturnedMetrics[$ReturnedName] = $ReturnedMetric
                            }
                        }
                    }

                    foreach ($Def in $GroupDefs)
                    {
                        if ($Request.Succeeded -and $ReturnedMetrics.ContainsKey([string]$Def.MetricName))
                        {
                            Add-MetricRecord -Def $Def -Request $Request -MetricQuery $ReturnedMetrics[[string]$Def.MetricName] -ExtraSeconds $GroupSeconds
                        }
                        elseif (-not $Request.Succeeded -and -not $Request.BadRequest)
                        {
                            # The group failed after its retries for a reason that does not depend
                            # on the metric names (throttling, timeout, server error). Requesting
                            # each metric again would repeat the same failure once per metric, so
                            # every metric of the group records the group request's outcome.
                            Add-MetricRecord -Def $Def -Request $Request -MetricQuery $null -ExtraSeconds $GroupSeconds
                        }
                        else
                        {
                            # One invalid metric name makes Azure reject the whole request with
                            # BadRequest, so a rejected group is not retried and falls back to one
                            # request per metric; only a metric that also fails on its own is
                            # marked as an error. A metric missing from a successful response is
                            # requested on its own too. A BadRequest on that single request is not
                            # retried either: Azure rejects the same name the same way every time.
                            # Its elapsed time includes the group request.
                            $SingleStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                            $SingleRequest = Invoke-MetricRequest -Def $Def -MetricNames $Def.MetricName -Kind 'Fallback' -StopOnBadRequest
                            if ($SingleRequest.NetworkLost)
                            {
                                # This metric alone is sent again after the network wait.
                                $NetworkRetryGroups.Add([object[]]@($Def))
                                continue
                            }
                            if ($SingleRequest.NotFound)
                            {
                                $GoneIds.Add([string]$Def.Id)
                            }
                            elseif (-not $SingleRequest.Succeeded -and -not $SingleRequest.BadRequest)
                            {
                                $FailedGroupIds.Add([string]$Def.Id)
                                $FailedReasons.Add([pscustomobject]@{ Id = [string]$Def.Id; Reason = [string]$SingleRequest.Reason })
                            }
                            Add-MetricRecord -Def $Def -Request $SingleRequest -MetricQuery $SingleRequest.Query -CallStopwatch $SingleStopwatch -ExtraSeconds $GroupSeconds
                        }
                    }
                }

                $Request = $null
                $ReturnedMetrics = $null
                $SingleRequest = $null
                # One output for each group done: this thread then looks at the clock.
                $true
            }

            $NetworkWaits = 0
            while (@($DispatchItems).Count -gt 0)
            {
                $NetworkRetry = [System.Collections.Concurrent.ConcurrentBag[object]]::new()
                $NetworkRetryFailures = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
                $MetricNetworkWaitOn = -not $MetricNetworkGaveUp -and $null -ne $MetricNetworkFnDef -and $NetworkWaits -lt $MetricNetworkMaxWaits
                $DispatchItems | ForEach-Object -Parallel $PerResourceWork -ThrottleLimit $ConcurrencyLimit | ForEach-Object { Save-MetricAnswer -IfDue }
                $DispatchItems = @($NetworkRetry.ToArray())
                if ($DispatchItems.Count -gt 0)
                {
                    $NetworkWaits++
                    $FirstFailure = $null
                    $null = $NetworkRetryFailures.TryPeek([ref]$FirstFailure)
                    if (-not (Wait-RdaNetworkRecovery -Activity 'Azure Monitor metric requests' -Exception $FirstFailure)) { $MetricNetworkGaveUp = $true }
                }
            }

            $BatchGroups.Clear()
            $BatchDefCount = 0

            $BatchStopwatch.Stop()

            # Fold on the main thread, after every worker of the batch has finished.
            $BatchDiag = @($MetricDiagnostics)
            $MetricDiagnostics.Clear()
            foreach ($rec in $BatchDiag)
            {
                $DiagTotal++
                $DiagOutcomeCounts[$rec.Outcome]++
                if ($rec.Outcome -ne 'Success') { $DiagNonSuccess.Add($rec) }
            }
            $DiagSlowest = @($DiagSlowest + $BatchDiag | Sort-Object ElapsedSec -Descending | Select-Object -First 5)
            # A batch with metric definitions that failed says so in the debug log when it
            # ends, so a phase stopped before its summary still shows them; the summary
            # lists each one.
            $BatchFailed = @($BatchDiag | Where-Object { $_.Outcome -ne 'Success' })
            if ($BatchFailed.Count -gt 0)
            {
                $BatchSlowestFailed = @($BatchFailed | Sort-Object ElapsedSec -Descending)[0]
                Write-MetricsDiag ("Batch {0}: {1} of {2} metric definition(s) failed in {3}s (Timeout: {4}, Throttled: {5}, Error: {6}); the slowest: {7} idx={8} {9}/{10}/{11} interval={12}: {13}" -f $RangeIdx, $BatchFailed.Count, $BatchDiag.Count, [math]::Round($BatchStopwatch.Elapsed.TotalSeconds, 1), @($BatchFailed | Where-Object { $_.Outcome -eq 'Timeout' }).Count, @($BatchFailed | Where-Object { $_.Outcome -eq 'Throttled' }).Count, @($BatchFailed | Where-Object { $_.Outcome -eq 'Error' }).Count, $BatchSlowestFailed.Outcome, $BatchSlowestFailed.MetricIndex, $BatchSlowestFailed.Service, $BatchSlowestFailed.Name, $BatchSlowestFailed.Metric, $BatchSlowestFailed.Interval, $BatchSlowestFailed.Error)
            }
            $BatchFailed = $null
            $BatchDiag = $null

            Write-Verbose ("[Metrics] Batch {0} complete in {1}s. Cumulative diagnostics: {2} metric definition record(s) so far." -f $RangeIdx, [math]::Round($BatchStopwatch.Elapsed.TotalSeconds, 1), $DiagTotal)

            Save-MetricAnswer
            Write-MetricRecordFile

            # With metrics left, the time limit of the run can end the step here.
            if ($null -ne $MetricsProgress -and $MetricsProcessed -lt $MetricCount) { Stop-RdaMetricsAtTimeLimit -Progress $MetricsProgress }

            # The bar is not drawn in every host (a stream process, a transcript), so a
            # long phase also says where it is, on the console and in the debug log: at
            # the end of a batch, once $MetricsProgressSeconds have passed since the
            # start or the last such line. The last batch is followed by the summary.
            $PhaseSeconds = $PhaseStopwatch.Elapsed.TotalSeconds
            if ($MetricsProcessed -lt $MetricCount -and ($PhaseSeconds - $ProgressLineAt) -ge $MetricsProgressSeconds)
            {
                $ProgressLineAt = $PhaseSeconds
                $PhaseElapsed = $PhaseStopwatch.Elapsed
                Write-Log -Message ('Metrics: {0} of {1} metric definition(s) done ({2}%), {3} failed so far; {4}:{5:D2}:{6:D2} elapsed.' -f $MetricsProcessed, $MetricCount, [int][math]::Floor(100 * $MetricsProcessed / $MetricCount), ($DiagTotal - $DiagOutcomeCounts['Success']), [int][math]::Floor($PhaseElapsed.TotalHours), $PhaseElapsed.Minutes, $PhaseElapsed.Seconds) -Severity 'Info' -ToDebugLog
            }

            $RangeIdx++
        }
    }

    # Clear the progress bar now that every batch has been dispatched.
    Write-RdaProgress -Activity 'Metrics collection' -Completed

    $PhaseStopwatch.Stop()
    $OkCount = $DiagOutcomeCounts['Success']
    $TimeoutCount = $DiagOutcomeCounts['Timeout']
    $ThrottledCount = $DiagOutcomeCounts['Throttled']
    $ErrorCount = $DiagOutcomeCounts['Error']

    Write-MetricsDiag ("===== Metrics phase summary =====")
    # Outcomes are recorded per metric definition; one request can answer several,
    # so the request count is reported on the next line.
    Write-MetricsDiag ("Metric definitions: {0} | Success: {1} | Timeout: {2} | Throttled: {3} | Error: {4} | Elapsed: {5}s" -f $DiagTotal, $OkCount, $TimeoutCount, $ThrottledCount, $ErrorCount, [math]::Round($PhaseStopwatch.Elapsed.TotalSeconds, 1))
    Write-MetricsDiag ("Azure Monitor requests: {0} for {1} metric definition(s), of which {2} single-metric fallback request(s); retries not counted" -f $MetricRequestCounts[0], ($MetricCount - $SavedAnswers), $MetricRequestCounts[1])
    if ($UseBatchMetrics)
    {
        # The per-resource requests above include those made for what the batch could not answer.
        Write-MetricsDiag ("Metrics batch (-UseBatchMetrics): {0} getBatch request(s) ({1} attempt(s)) for {2} resource(s); {3} resource(s) answered, {4} metric definition(s) answered, {5} sent on to the per-resource path." -f $MetricBatchCounts[0], $MetricBatchCounts[1], $MetricBatchCounts[2], $MetricBatchCounts[3], $MetricBatchCounts[4], $MetricBatchCounts[5])
        foreach ($Note in @($MetricBatchNotes | Sort-Object))
        {
            Write-MetricsDiag ('[batch] ' + $Note)
        }
    }

    if (($TimeoutCount + $ThrottledCount + $ErrorCount) -gt 0)
    {
        Write-MetricsDiag ("Non-success metric definitions (where it got stuck):")
        # A 404 (NotFound, not retried) on a resource Resource Graph lists as being deleted is said so.
        $DeletingStates = Get-MetricDeletingState -Resources $Resources -Ids @($DiagNonSuccess | Where-Object { $_.NotFound } | ForEach-Object { [string]$_.Id } | Select-Object -Unique)
        foreach ($rec in ($DiagNonSuccess | Sort-Object ElapsedSec -Descending))
        {
            $Line = "  {0} idx={1} {2}/{3}/{4} interval={5} attempts={6} {7}s {8}" -f $rec.Outcome, $rec.MetricIndex, $rec.Service, $rec.Name, $rec.Metric, $rec.Interval, $rec.Attempts, $rec.ElapsedSec, $rec.Error
            if ($rec.NotFound -and $DeletingStates.ContainsKey([string]$rec.Id))
            {
                $Line += (" - not found because the resource is being deleted (its state is '{0}'); not retried" -f $DeletingStates[[string]$rec.Id])
            }
            Write-MetricsDiag $Line
        }
    }

    $GoneIdSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($MetricGoneIds), [System.StringComparer]::OrdinalIgnoreCase)
    if ($GoneIdSet.Count -gt 0)
    {
        Write-MetricsDiag ("Not found by Azure Monitor (HTTP 404, not retried): {0} resource(s), most likely deleted or moved after discovery. Their metrics are recorded as errors." -f $GoneIdSet.Count)

        # A subscription of which two or more resources were asked for, and every metric
        # of every one of them was answered with NotFound: Azure Monitor may not find the
        # subscription itself, and the report holds no metric of it, so it is recorded as
        # metrics incomplete, with the entry of a failed request (below) and its own
        # reason. Resources are counted, not requests or metrics. The next run reads the
        # subscription's resources from Azure again, so those really deleted are not
        # asked for then, and the subscription is no longer incomplete for them.
        $NotFoundCounts = @{}
        foreach ($rec in $DiagNonSuccess) { if ($rec.NotFound) { $NotFoundCounts[[string]$rec.Id] = 1 + [int]$NotFoundCounts[[string]$rec.Id] } }
        $AskedCounts = @{}
        foreach ($Def in $MetricDefs) { $AskedCounts[[string]$Def.Id] = 1 + [int]$AskedCounts[[string]$Def.Id] }
        $AskedSubs = [ordered]@{}
        foreach ($Resource in @($Resources | Where-Object { $null -ne $_ -and $AskedCounts.ContainsKey([string]$_.Id) }))
        {
            $AskedSubId = [string]$Resource.subscriptionId
            if (-not $AskedSubs.Contains($AskedSubId)) { $AskedSubs[$AskedSubId] = @{} }
            $AskedSubs[$AskedSubId][[string]$Resource.Id] = [int]$NotFoundCounts[[string]$Resource.Id] -eq $AskedCounts[[string]$Resource.Id]
        }
        foreach ($AskedSubId in @($AskedSubs.Keys))
        {
            $AskedResources = $AskedSubs[$AskedSubId]
            if ($AskedResources.Count -lt 2 -or $AskedResources.Values -contains $false) { continue }
            foreach ($AskedId in $AskedResources.Keys) { [void]$GoneIdSet.Remove($AskedId) }
            $NoneFoundSub = $SubLookup[$AskedSubId]
            $NoneFoundName = if ($null -ne $NoneFoundSub -and -not [string]::IsNullOrEmpty([string]$NoneFoundSub.Name)) { [string]$NoneFoundSub.Name } else { '(subscription)' }
            $NoneFoundFolder = if ($Global:DefaultPath) { Split-Path -Path ($Global:DefaultPath.TrimEnd([IO.Path]::DirectorySeparatorChar, '/', '\')) -Leaf } else { $null }
            $NoneFoundMsg = ('Azure Monitor found none of the {0} resources it was asked for (HTTP 404); their metrics are recorded as errors.' -f $AskedResources.Count)
            if ($null -eq $Global:MetricsFailedSubs) { $Global:MetricsFailedSubs = @() }
            $Global:MetricsFailedSubs += [pscustomobject]@{ Name = $NoneFoundName; Id = $AskedSubId; Message = $NoneFoundMsg; ReportFolder = $NoneFoundFolder; Complete = $false }
            Write-MetricsDiag ("Metrics incomplete for 1 subscription(s): {0}" -f $NoneFoundMsg)
            Write-Log -Message ('Metrics incomplete: {0}' -f $NoneFoundMsg) -Severity 'Warning'
        }

        # The other resources not found get one line on the console, with their number and
        # no name; those of a subscription above are left out, as its own line speaks for them.
        if ($GoneIdSet.Count -gt 0)
        {
            $GoneFormat = if ($GoneIdSet.Count -eq 1) { '{0} resource not found by Azure Monitor (HTTP 404), most likely deleted or moved after discovery; its metrics are recorded as errors.' } else { '{0} resources not found by Azure Monitor (HTTP 404), most likely deleted or moved after discovery; their metrics are recorded as errors.' }
            Write-Log -Message ($GoneFormat -f $GoneIdSet.Count) -Severity 'Warning'
        }
    }

    if ($DiagSlowest.Count -gt 0)
    {
        $Slowest = $DiagSlowest
        Write-MetricsDiag ("Slowest 5 metric definitions:")
        foreach ($rec in $Slowest)
        {
            Write-MetricsDiag ("  {0}s idx={1} {2}/{3}/{4} interval={5} ({6})" -f $rec.ElapsedSec, $rec.MetricIndex, $rec.Service, $rec.Name, $rec.Metric, $rec.Interval, $rec.Outcome)
        }
    }

    # A subscription with a request that still failed after its retries (not
    # BadRequest, not NotFound) is metrics incomplete, as is one of which none of two
    # or more resources was found (above): one entry in $Global:MetricsFailedSubs,
    # as for metrics skipped for the sign-in, with Complete = $false so the wrapper
    # tells the two apart. The wrapper lists it at the end of the run and keeps it
    # on the retry list; the failed records stay in the report with MetricError true.
    if ($MetricFailedGroupIds.Count -gt 0)
    {
        $FailedIdSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($MetricFailedGroupIds), [System.StringComparer]::OrdinalIgnoreCase)
        $FailedResources = @($Resources | Where-Object { $null -ne $_ -and $FailedIdSet.Contains([string]$_.Id) })
        $FailedSubIds = @($FailedResources | ForEach-Object { [string]$_.subscriptionId } | Select-Object -Unique)
        $MetricsReportFolder = if ($Global:DefaultPath) { Split-Path -Path ($Global:DefaultPath.TrimEnd([IO.Path]::DirectorySeparatorChar, '/', '\')) -Leaf } else { $null }
        # Why they failed, each reason once: the words of Get-MetricFailureReason in
        # this order, then any other ('HTTP <code>', 'other error') in sort order.
        # $Ids: the resources to read the reasons of ($null: all of them).
        $ReasonOrder = @('timeout', 'throttling', 'server error', 'network', 'sign-in refused', 'sign-in', 'access refused', 'not sent')
        $ReasonsOf = {
            param([System.Collections.Generic.HashSet[string]]$Ids)
            $Seen = @($MetricFailedReasons | Where-Object { $null -eq $Ids -or $Ids.Contains([string]$_.Id) } | ForEach-Object { if ([string]::IsNullOrEmpty([string]$_.Reason)) { 'other error' } else { [string]$_.Reason } } | Sort-Object -Unique)
            $Known = @($ReasonOrder | Where-Object { $Seen -contains $_ })
            $Other = @($Seen | Where-Object { $ReasonOrder -notcontains $_ })
            $Words = @($Known) + @($Other)
            if ($Words.Count -eq 0) { $Words = @('other error') }
            $Words -join ', '
        }
        $IncompleteFormat = 'Azure Monitor requests for {0} resource(s) still failed after their retries ({1}); their metrics are recorded as errors.'
        $IncompleteMsg = ($IncompleteFormat -f $FailedIdSet.Count, (& $ReasonsOf $null))
        if ($null -eq $Global:MetricsFailedSubs) { $Global:MetricsFailedSubs = @() }
        foreach ($FailedSubId in $FailedSubIds)
        {
            $FailedSub = $SubLookup[$FailedSubId]
            $FailedSubName = if ($null -ne $FailedSub -and -not [string]::IsNullOrEmpty([string]$FailedSub.Name)) { [string]$FailedSub.Name } else { '(subscription)' }
            # Each subscription's entry counts only its own failed resources.
            $SubFailedIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($FailedResource in $FailedResources)
            {
                if ([string]$FailedResource.subscriptionId -eq $FailedSubId) { [void]$SubFailedIds.Add([string]$FailedResource.Id) }
            }
            $SubIncompleteMsg = ($IncompleteFormat -f $SubFailedIds.Count, (& $ReasonsOf $SubFailedIds))
            $Global:MetricsFailedSubs += [pscustomobject]@{ Name = $FailedSubName; Id = $FailedSubId; Message = $SubIncompleteMsg; ReportFolder = $MetricsReportFolder; Complete = $false }
        }
        Write-MetricsDiag ("Metrics incomplete for {0} subscription(s): {1}" -f $FailedSubIds.Count, $IncompleteMsg)
        Write-Log -Message ('Metrics incomplete: {0}' -f $IncompleteMsg) -Severity 'Warning'
    }

    $WarningPreference = "Continue"

    $MetricDefs = $null;
    $MetricDefsToAsk = $null
    $MetricGroups = $null
    $MetricBatchTokens = $null
    $BatchTokenValues = $null
}
