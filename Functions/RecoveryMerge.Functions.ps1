#Requires -Version 7.2
# =============================================================================
# RecoveryMerge.Functions.ps1
#
# Merge-RecoveryData: splice a scoped recovery run's output back into an earlier
# (incomplete) report bundle and re-package the result as a single clean bundle
# that looks like the original run completed successfully.
#
# Recovers THREE independent dimensions, each from the recovery bundle:
#   - Inventory service key(s)   : always (selected by -Service; default = all).
#   - Consumption CSV            : opt-in via -RecoverConsumption (whole-file
#                                  replace; use when the gap run's consumption is
#                                  missing/incomplete/truncated).
#   - Metrics file(s)            : opt-in via -RecoverMetrics (whole-file replace,
#                                  rebased to the output bundle name).
# Consumption/metrics default to being carried forward from the gap bundle
# unchanged (byte-for-byte the prior behaviour) unless their switch is set.
#
# Context: when a collector fails (or is intentionally scoped out with -Service)
# a report bundle is produced that is MISSING one or more service types. Rather
# than re-run the whole tenant (hours), the operator re-collects only the missing
# service(s) with:
#     ResourceInventory.ps1 -Service <name> -Obfuscate -ObfuscationDictionary <gap dict>
# The -ObfuscationDictionary seed guarantees the recovery run's obfuscated tokens
# match the gap bundle's tokens exactly, so the recovered rows can be spliced in
# with no remapping. This function performs that splice + re-package.
#
# Dot-source this file, then call Merge-RecoveryData. On load it runs one step:
# it checks that Functions/InventoryJson.Functions.ps1 is next to it (throws if
# not, and the throw stops the caller under any $ErrorActionPreference) and
# dot-sources it, which defines Write-InventoryJson. So it works when
# dot-sourced on its own. The rest is definitions. Merge-RecoveryData has no
# dependency on ResourceInventory.ps1's globals; it only reads/writes files and
# re-invokes Extension/Summary.ps1 to regenerate the HTML report.
# =============================================================================

# InventoryJson.Functions.ps1 defines only Write-InventoryJson, so loading it
# sets no variable and leaves the caller's other functions as they were.
if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'InventoryJson.Functions.ps1') -PathType Leaf))
{
    # A plain throw here, even one re-thrown from a catch, is skipped when the caller
    # runs with $ErrorActionPreference = 'SilentlyContinue' or 'Ignore'. Thrown from a
    # child scope set to Stop, it stops the caller under any preference. The child
    # scope ends here, so the caller's own preference is left as it was.
    & {
        $ErrorActionPreference = 'Stop'
        throw ("RecoveryMerge.Functions.ps1: required file not found: {0}. Keep the Functions folder together." -f (Join-Path $PSScriptRoot 'InventoryJson.Functions.ps1'))
    }
}
. (Join-Path $PSScriptRoot 'InventoryJson.Functions.ps1')

# Whether a masked run drops every id of $ResourceIdMap (masked id -> real id) when
# -ObfuscationDictionary gives it that dictionary, because all of them are the flat
# ids of an older version: one token for the whole id, not a masked path. A recovery
# run with such a dictionary shares no id with it, whatever it is given. The rule is
# the one of the seed check in ResourceInventory.ps1 (Test-ObfuscatedIdShape for a
# real id that is an ARM path; for any other real id a flat token is kept), which is
# not loaded here; Tests/RecoveryMerge.Tests.ps1 holds the two to the same answers.
function Test-RecoverySeedDropped
{
    param($ResourceIdMap)

    $Entries = @(if ($null -ne $ResourceIdMap) { $ResourceIdMap.PSObject.Properties | Where-Object { $_.Name } })
    foreach ($Entry in $Entries)
    {
        if ($Entry.Name.StartsWith('/', [System.StringComparison]::Ordinal)) { return $false }
        $IsArmPath = [string]$Entry.Value -match '(?i)^/(subscriptions/[^/]|providers/[^/]+/[^/]+/[^/])'
        if (-not $IsArmPath -and $Entry.Name -cmatch '^(prod|nonprod)_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') { return $false }
    }
    return ($Entries.Count -gt 0)
}

function Merge-RecoveryData
{
    [CmdletBinding()]
    param(
        # Folder of the incomplete run (the "gap" bundle). Must contain an
        # Inventory_*.json; may also contain Consumption_*.csv, Metrics_*.json,
        # and the local ObfuscationDictionary_*.json.
        [Parameter(Mandatory)][string]$GapBundlePath,

        # Folder of the scoped recovery run (produced with -Service + the gap
        # bundle's dictionary as -ObfuscationDictionary). Must contain an
        # Inventory_*.json holding the recovered service key(s).
        [Parameter(Mandatory)][string]$RecoveryBundlePath,

        # Folder to write the rebuilt bundle into (created if absent).
        [Parameter(Mandatory)][string]$OutputPath,

        # Optional: which collector key(s) to take from the recovery inventory.
        # Defaults to every service key present in the recovery inventory (i.e.
        # exactly what the scoped recovery run collected), excluding 'Version'.
        # AVD also takes AVDUsers, as -Service AVD collects both.
        [string[]]$Service,

        # Whole-file replace the CONSUMPTION CSV with the recovery bundle's copy
        # instead of carrying the gap bundle's forward. Use when the gap run's
        # consumption is missing/incomplete (e.g. truncated by a transient
        # "copying content to a stream" error). Consumption is a per-subscription
        # whole file, so this is a clean replace, not a row-merge. The recovery
        # bundle MUST contain a Consumption_*.csv or the function fails loud.
        [switch]$RecoverConsumption,

        # Whole-file replace the METRICS file(s) with the recovery bundle's copy
        # instead of carrying the gap bundle's forward. Use when the gap run's
        # metrics are missing/incomplete. The recovery bundle MUST contain at
        # least one Metrics_*.json or the function fails loud. Recovered metrics
        # files are rebased to the output bundle name so they stay consistent
        # with the rest of the rebuilt bundle.
        [switch]$RecoverMetrics
    )

    $ErrorActionPreference = 'Stop'

    # Non-fatal advisories. Each is emitted via Write-Warning for the operator AND
    # collected here so it is returned in the result's .Warnings property (lets
    # callers/tests assert them). These guards catch operator-discipline traps
    # that would otherwise produce a bundle that LOOKS complete but is subtly
    # wrong (a shifted billing window, a silent record downgrade). They never
    # block the merge - they surface the risk. Masking that differs between
    # the two bundles is not a warning: it stops the merge (below).
    $MergeWarnings = [System.Collections.Generic.List[string]]::new()
    function Add-MergeWarning([string]$Message)
    {
        Write-Warning ('Merge-RecoveryData: ' + $Message)
        $MergeWarnings.Add($Message)
    }

    # -- Summarise a consumption CSV (row count + billing window endpoints) so
    #    the -RecoverConsumption path can flag a shrunk row set or a shifted
    #    billing period. Endpoints are compared as strings only (same tool, same
    #    format on both sides), so equality/inequality is a reliable drift signal
    #    without needing culture-aware date parsing. -----------------------------
    function Get-ConsumptionCsvStats([string]$Path)
    {
        $Rows = @(Import-Csv -Path $Path -ErrorAction Stop)
        $Starts = @($Rows | ForEach-Object { $_.UsageStartTime } | Where-Object { $_ } | Sort-Object -Unique)
        $Ends = @($Rows | ForEach-Object { $_.UsageEndTime } | Where-Object { $_ } | Sort-Object -Unique)
        [PSCustomObject]@{
            RowCount = @($Rows).Count
            MinStart = ($Starts | Select-Object -First 1)
            MaxEnd   = ($Ends | Select-Object -Last 1)
        }
    }

    # -- The DISTINCT masked tokens in one inventory file's text. The pattern
    #    counts every prod_/nonprod_<guid> token that is not joined to a letter,
    #    digit or '_' on either side (\b).
    function Get-InventoryMaskedToken
    {
        param([string]$InventoryPath)

        $InventoryText = Get-Content -Path $InventoryPath -Raw
        $InventoryTokens = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($TokenMatch in [regex]::Matches($InventoryText, '(?i)\b(?:prod|nonprod)_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b'))
        {
            [void]$InventoryTokens.Add($TokenMatch.Value)
        }
        # The comma keeps PowerShell from unrolling the set into its items.
        return , $InventoryTokens
    }

    # -- Verify an ObfuscationDictionary actually BELONGS to a given inventory.
    #    An obfuscated inventory holds per-resource tokens (prod_/nonprod_<guid>);
    #    each one is a KEY of one of the dictionary's maps (token -> real).
    #    So the dictionary that goes with an inventory must contain (almost) all of
    #    that inventory's tokens as keys. If someone points at the WRONG dictionary
    #    (a different run/subscription), the inventory's tokens are absent and
    #    coverage collapses to ~0. Returns matched/total counts plus a few sample
    #    unmatched tokens. Tokens are already obfuscated, so they are safe to
    #    surface in diagnostics; the dictionary VALUES (real IDs) are never touched.
    function Test-DictionaryMatchesInventory
    {
        param([string]$DictionaryPath, [string]$InventoryPath)

        $DictKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $Dict = Get-Content -Path $DictionaryPath -Raw | ConvertFrom-Json
        foreach ($MapProp in $Dict.PSObject.Properties)
        {
            # Only object-valued properties are token maps; skip scalar metadata
            # such as GeneratedAt.
            if ($MapProp.Value -is [System.Management.Automation.PSCustomObject])
            {
                foreach ($TokenKey in $MapProp.Value.PSObject.Properties.Name) { [void]$DictKeys.Add($TokenKey) }
            }
        }

        # Each distinct token in the inventory must be a key of one of the
        # dictionary's maps.
        $InventoryTokens = Get-InventoryMaskedToken -InventoryPath $InventoryPath

        $Unmatched = @($InventoryTokens | Where-Object { -not $DictKeys.Contains($_) })
        [PSCustomObject]@{
            TokenCount   = $InventoryTokens.Count
            MatchedCount = ($InventoryTokens.Count - @($Unmatched).Count)
            Unmatched    = $Unmatched
        }
    }

    # -- Locate the newest file matching a filter in a bundle folder ----------
    function Get-BundleFile
    {
        param([string]$Directory, [string]$Filter, [switch]$Optional)
        $MatchingFiles = @(Get-ChildItem -Path $Directory -Filter $Filter -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending)
        if (@($MatchingFiles).Count -gt 1)
        {
            # More than one match means the folder is probably NOT a single
            # per-subscription bundle (e.g. -GapBundlePath was pointed at the
            # InventoryRoot that holds many sub folders/runs). Newest-wins is a
            # silent guess, so make it loud.
            Add-MergeWarning ("{0} files match '{1}' in '{2}'; using the newest ('{3}'). If this is not a single per-subscription bundle folder, point the path at one subscription's folder instead. Matches: [{4}]" -f @($MatchingFiles).Count, $Filter, $Directory, $MatchingFiles[0].Name, (($MatchingFiles | ForEach-Object { $_.Name }) -join ', '))
        }
        $Found = $MatchingFiles | Select-Object -First 1
        if (-not $Found -and -not $Optional)
        {
            throw ("Merge-RecoveryData: required file '{0}' not found in '{1}'." -f $Filter, $Directory)
        }
        return $Found
    }

    if (-not (Test-Path -Path $GapBundlePath -PathType Container)) { throw ("Merge-RecoveryData: GapBundlePath not found: {0}" -f $GapBundlePath) }
    if (-not (Test-Path -Path $RecoveryBundlePath -PathType Container)) { throw ("Merge-RecoveryData: RecoveryBundlePath not found: {0}" -f $RecoveryBundlePath) }
    # Full path with every link (symbolic link or junction) on it followed,
    # so a link and its target compare equal. Parts that do not exist yet are
    # kept as written. Read against the PowerShell location, '~' expanded.
    function Resolve-MergeRealPath([string]$Path)
    {
        $Sep = [System.IO.Path]::DirectorySeparatorChar
        $Full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
        for ($Hop = 0; $Hop -lt 40; $Hop++)
        {
            $Root = [System.IO.Path]::GetPathRoot($Full)
            $Parts = @($Full.Substring($Root.Length).Split([char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar), [System.StringSplitOptions]::RemoveEmptyEntries))
            $Current = $Root
            $Followed = $false
            for ($i = 0; $i -lt $Parts.Count; $i++)
            {
                $Current = [System.IO.Path]::Combine($Current, $Parts[$i])
                $Item = Get-Item -LiteralPath $Current -Force -ErrorAction SilentlyContinue
                if ($null -eq $Item) { $Current = [System.IO.Path]::Combine([string[]](@($Current) + @($Parts | Select-Object -Skip ($i + 1)))); break }
                if ($Item.LinkType -in @('SymbolicLink', 'Junction'))
                {
                    $LinkTarget = [string](@($Item.Target)[0])
                    if (-not [System.IO.Path]::IsPathRooted($LinkTarget)) { $LinkTarget = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($Current), $LinkTarget) }
                    $Full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine([string[]](@($LinkTarget) + @($Parts | Select-Object -Skip ($i + 1)))))
                    $Followed = $true
                    break
                }
            }
            if (-not $Followed)
            {
                $Real = [System.IO.Path]::GetFullPath($Current)
                if ($Real.Length -gt [System.IO.Path]::GetPathRoot($Real).Length) { $Real = $Real.TrimEnd($Sep, [System.IO.Path]::AltDirectorySeparatorChar) }
                return $Real
            }
        }
        throw ("Merge-RecoveryData: too many links on path '{0}'." -f $Path)
    }

    # The merge writes a new bundle; written into a source folder it would
    # replace that bundle's own files. A new empty folder is the way out.
    # Relative, absolute, '~' and linked forms of one folder compare equal.
    $OutFull = Resolve-MergeRealPath $OutputPath
    foreach ($Source in @($GapBundlePath, $RecoveryBundlePath))
    {
        $SourceFull = Resolve-MergeRealPath $Source
        if ([string]::Equals($OutFull, $SourceFull, [System.StringComparison]::OrdinalIgnoreCase))
        {
            throw ("Merge-RecoveryData: -OutputPath '{0}' is a source bundle folder. Use a new empty folder. Nothing was written." -f $OutputPath)
        }
    }

    $GapInventoryFile = Get-BundleFile -Directory $GapBundlePath      -Filter 'Inventory_*.json'
    $RecoveryInventoryFile = Get-BundleFile -Directory $RecoveryBundlePath -Filter 'Inventory_*.json'
    $GapConsumptionFile = Get-BundleFile -Directory $GapBundlePath      -Filter 'Consumption_*.csv'  -Optional
    $GapDictionaryFile = Get-BundleFile -Directory $GapBundlePath      -Filter 'ObfuscationDictionary_*.json' -Optional
    $RecoveryDictionaryFile = Get-BundleFile -Directory $RecoveryBundlePath -Filter 'ObfuscationDictionary_*.json' -Optional

    # Some paths reach a source folder in ways the path text does not show
    # (bind mounts, mapped or substituted drives, short names). So when the
    # output folder already exists, a file with a new random name is made in
    # it and looked for in each source folder; it is removed straight after.
    # A copy of a source bundle is a different folder and is not refused.
    if (Test-Path -LiteralPath $OutputPath -PathType Container)
    {
        $ProbeName = '.rda-merge-probe-' + [guid]::NewGuid().ToString('N')
        $Probe = Join-Path $OutputPath $ProbeName
        $SharedSource = $null
        try
        {
            $null = New-Item -ItemType File -Path $Probe -ErrorAction Stop
            foreach ($Source in @($GapBundlePath, $RecoveryBundlePath))
            {
                if (Test-Path -LiteralPath (Join-Path $Source $ProbeName)) { $SharedSource = $Source; break }
            }
        }
        catch
        {
            throw ("Merge-RecoveryData: -OutputPath '{0}' cannot be written: {1} Nothing was written." -f $OutputPath, $_.Exception.Message)
        }
        finally
        {
            Remove-Item -LiteralPath $Probe -Force -ErrorAction SilentlyContinue
        }
        if ($null -ne $SharedSource)
        {
            throw ("Merge-RecoveryData: -OutputPath '{0}' is a source bundle folder ('{1}'). Use a new empty folder. Nothing was written." -f $OutputPath, $SharedSource)
        }
    }

    # -- Guard: obfuscation-dictionary compatibility --------------------------
    # The whole "recovered rows splice in cleanly" guarantee rests on the recovery
    # run having been SEEDED with the gap bundle's dictionary
    # (-ObfuscationDictionary <gap dict>), so identical real values map to identical
    # tokens. If the operator forgets that seed, the recovery run mints fresh random
    # tokens and the recovered service's cross-references to OTHER services'
    # resources will not join - silent referential corruption in a bundle that
    # otherwise looks complete. We cannot repair that here, but we CAN detect the
    # tell-tale: a seeded recovery's ResourceIdMap shares (almost) all of the gap's
    # tokens, whereas an unseeded one shares none. Zero overlap STOPS the merge.
    # Every guard in this block runs before the output folder is created, so a
    # stopped merge writes, zips and leaves nothing; the way out is to fix the
    # named bundle and run the same merge again.
    # What both stops below say when the gap dictionary is an older version's: a
    # recovery run with it would only lead to the same stop again.
    $CollectGapAgain = "The gap bundle is from an older version of this tool whose masked ids are not kept, so a recovery run with its dictionary gets new ids every time. Collect the gap bundle again with -Obfuscate into a new folder (the default when -OutputDirectory is not set; a reused folder still holds the old files), run the recovery with -Obfuscate -ObfuscationDictionary and the new gap bundle's ObfuscationDictionary_*.json into another new folder, then run this merge again with -GapBundlePath and -RecoveryBundlePath pointing at those two."
    if ($GapDictionaryFile -and $RecoveryDictionaryFile)
    {
        # Counted inside the try, thrown after it, so the stop is never turned
        # into the "could not compare" warning below.
        $SharedIdKeyCount = $null
        try
        {
            $GapDictCheck = Get-Content -Path $GapDictionaryFile.FullName -Raw | ConvertFrom-Json
            $RecoveryDictCheck = Get-Content -Path $RecoveryDictionaryFile.FullName -Raw | ConvertFrom-Json
            # Drop the $null that an empty or missing map yields, so an empty
            # ResourceIdMap (a run that found no resources) counts as 0 keys and
            # the check below is skipped instead of stopping a merge that no
            # re-run could ever get past.
            $GapIdKeys = @($GapDictCheck.ResourceIdMap.PSObject.Properties.Name | Where-Object { $_ })
            $RecoveryIdKeys = @($RecoveryDictCheck.ResourceIdMap.PSObject.Properties.Name | Where-Object { $_ })
            if (@($GapIdKeys).Count -gt 0 -and @($RecoveryIdKeys).Count -gt 0)
            {
                $SharedIdKeyCount = @($RecoveryIdKeys | Where-Object { $_ -in $GapIdKeys }).Count
            }
        }
        catch
        {
            Add-MergeWarning ('could not compare the gap/recovery obfuscation dictionaries for compatibility (seed check skipped): {0}' -f $_.Exception.Message)
        }
        if ($SharedIdKeyCount -eq 0 -and (Test-RecoverySeedDropped -ResourceIdMap $GapDictCheck.ResourceIdMap))
        {
            throw ("Merge-RecoveryData: the recovery bundle's dictionary '{0}' and the gap bundle's dictionary '{1}' share no ResourceIdMap token, so the same resource would carry different tokens in different files of the merged bundle. Nothing was written to '{2}'. {3}" -f $RecoveryDictionaryFile.Name, $GapDictionaryFile.Name, $OutputPath, $CollectGapAgain)
        }
        if ($SharedIdKeyCount -eq 0)
        {
            throw ("Merge-RecoveryData: the recovery bundle's dictionary '{0}' and the gap bundle's dictionary '{1}' share no ResourceIdMap token. The recovery run was almost certainly not seeded with the gap dictionary, so the same resource would carry different tokens in different files of the merged bundle. Nothing was written to '{2}'. Re-run the recovery with -Obfuscate -ObfuscationDictionary '{3}' into a new folder (the default when -OutputDirectory is not set; a reused folder still holds the old files), then run this merge again with -RecoveryBundlePath pointing at it. If the recovery already used that dictionary, collect the gap bundle again with -Obfuscate into a new folder, then run the recovery with the new bundle's dictionary." -f $RecoveryDictionaryFile.Name, $GapDictionaryFile.Name, $OutputPath, $GapDictionaryFile.FullName)
        }
    }
    elseif ($GapDictionaryFile)
    {
        # Masked gap, recovery without a dictionary: the recovery inventory may
        # hold real names and ids, which would ship inside a masked zip.
        # A gap dictionary that cannot be read is left to the usual advice.
        $GapIdMap = try { (Get-Content -LiteralPath $GapDictionaryFile.FullName -Raw | ConvertFrom-Json).ResourceIdMap } catch { $null }
        if (Test-RecoverySeedDropped -ResourceIdMap $GapIdMap)
        {
            throw ("Merge-RecoveryData: the recovery bundle '{0}' has no ObfuscationDictionary_*.json, but the gap bundle has '{1}'. The recovery run was probably not masked, so its real names and ids would ship inside a masked bundle. Nothing was written to '{2}'. {3} If the recovery run was masked and its dictionary was moved, put it back in that folder." -f $RecoveryBundlePath, $GapDictionaryFile.Name, $OutputPath, $CollectGapAgain)
        }
        throw ("Merge-RecoveryData: the recovery bundle '{0}' has no ObfuscationDictionary_*.json, but the gap bundle has '{1}'. The recovery run was probably not masked, so its real names and ids would ship inside a masked bundle. Nothing was written to '{2}'. Re-run the recovery with -Obfuscate -ObfuscationDictionary '{3}' into a new folder (the default when -OutputDirectory is not set; a reused folder still holds the old files), then run this merge again with -RecoveryBundlePath pointing at it. If the recovery already used that dictionary, collect the gap bundle again with -Obfuscate into a new folder, then run the recovery with the new bundle's dictionary. If the recovery run was masked and its dictionary was moved, put it back in that folder." -f $RecoveryBundlePath, $GapDictionaryFile.Name, $OutputPath, $GapDictionaryFile.FullName)
    }
    elseif ($RecoveryDictionaryFile)
    {
        # Masked recovery, gap without a dictionary: the gap inventory may hold
        # real names and ids next to masked recovered rows.
        throw ("Merge-RecoveryData: the gap bundle '{0}' has no ObfuscationDictionary_*.json, but the recovery bundle has '{1}'. The gap run was probably not masked, so real names and ids would sit next to masked rows in one bundle. Nothing was written to '{2}'. If the gap run was masked and its dictionary was moved, put it back in that folder. Otherwise re-run the gap bundle with -Obfuscate -ObfuscationDictionary '{3}', or re-run the recovery without -Obfuscate to match it, into a new folder (the default when -OutputDirectory is not set; a reused folder still holds the old files), then run this merge again pointed at the new folder." -f $GapBundlePath, $RecoveryDictionaryFile.Name, $OutputPath, $RecoveryDictionaryFile.FullName)
    }
    else
    {
        # Neither bundle has a dictionary. A masked run writes its dictionary
        # in its report folder, outside the report zip, so a masked bundle can
        # come here without one; its inventory still holds prod_/nonprod_
        # tokens. Merged with a plain bundle, real names and ids would sit next
        # to masked rows; and with no dictionary the masked rows cannot be
        # revealed or checked against each other.
        $MaskedSides = @(foreach ($Side in @(
                    @{ Label = 'gap'; Path = $GapBundlePath; Inv = $GapInventoryFile },
                    @{ Label = 'recovery'; Path = $RecoveryBundlePath; Inv = $RecoveryInventoryFile }
                ))
            {
                $MaskedCount = (Get-InventoryMaskedToken -InventoryPath $Side.Inv.FullName).Count
                if ($MaskedCount -gt 0) { "the {0} bundle '{1}' ({2} masked token(s) in '{3}')" -f $Side.Label, $Side.Path, $MaskedCount, $Side.Inv.Name }
            })
        if ($MaskedSides.Count -gt 0)
        {
            throw ("Merge-RecoveryData: neither bundle has an ObfuscationDictionary_*.json, but masked names and ids were found in {0}. Merged without a dictionary, masked rows could sit next to real names and ids, and could not be revealed. Nothing was written to '{1}'. Put each masked run's ObfuscationDictionary_*.json back in its bundle folder (a masked run writes it in its report folder, outside the report zip), then run this merge again. If a dictionary is lost, re-run that bundle into a new folder (the default when -OutputDirectory is not set), masked the same way as the other bundle, then run this merge again pointed at it." -f ($MaskedSides -join ' and '), $OutputPath)
        }
    }

    # -- Guard: dictionary-belongs-to-its-inventory (HARD FAIL) ---------------
    # Distinct from the seed-overlap check above. That one asks "was the recovery
    # seeded from the gap?"; this one asks "does the dictionary sitting in each
    # folder actually belong to THAT folder's inventory?". A wrong dictionary
    # (operator pointed at a different run's / subscription's folder, or passed the
    # wrong -ObfuscationDictionary) would be carried forward silently and make the
    # merged bundle impossible to Reveal - the tokens in the report would map to
    # nothing. We detect it by coverage: (almost) every obfuscated token in an
    # inventory must exist as a key in the dictionary beside it. Zero coverage over
    # a meaningful sample is unambiguous (right dict ~= 100%, wrong dict = 0%), so
    # we HARD FAIL with a diagnostic naming the files, the counts, sample tokens,
    # and the fix. Partial coverage is only suspicious, so it warns.
    foreach ($DictPair in @(
            @{ Label = 'gap'; Dict = $GapDictionaryFile; Inv = $GapInventoryFile; ParamName = '-GapBundlePath' },
            @{ Label = 'recovery'; Dict = $RecoveryDictionaryFile; Inv = $RecoveryInventoryFile; ParamName = '-RecoveryBundlePath' }
        ))
    {
        if (-not $DictPair.Dict) { continue }
        try
        {
            $DictMatch = Test-DictionaryMatchesInventory -DictionaryPath $DictPair.Dict.FullName -InventoryPath $DictPair.Inv.FullName
        }
        catch
        {
            Add-MergeWarning ("could not verify the {0} bundle's dictionary matches its inventory (check skipped): {1}" -f $DictPair.Label, $_.Exception.Message)
            continue
        }
        # No tokens = non-obfuscated inventory (or empty); nothing to verify.
        if ($DictMatch.TokenCount -eq 0) { continue }

        $SampleUnmatched = (@($DictMatch.Unmatched | Select-Object -First 3) -join ', ')
        if ($DictMatch.TokenCount -ge 3 -and $DictMatch.MatchedCount -eq 0)
        {
            throw ("Merge-RecoveryData: the {0} bundle's ObfuscationDictionary does NOT match its inventory - 0 of {1} obfuscated token(s) in '{2}' were found as keys in '{3}'. That dictionary is almost certainly from a DIFFERENT run or subscription; carrying it forward would make the merged bundle impossible to reveal (its tokens would map to nothing). Point {4} at the folder whose ObfuscationDictionary matches its Inventory, or supply the correct dictionary. Example unmatched tokens: [{5}]." -f $DictPair.Label, $DictMatch.TokenCount, $DictPair.Inv.Name, $DictPair.Dict.Name, $DictPair.ParamName, $SampleUnmatched)
        }
        elseif ($DictMatch.MatchedCount -lt $DictMatch.TokenCount -and ($DictMatch.MatchedCount / $DictMatch.TokenCount) -lt 0.5)
        {
            Add-MergeWarning ("the {0} bundle's dictionary covers only {1} of {2} obfuscated inventory token(s). It may be a partial or slightly-mismatched dictionary; a later reveal will leave the uncovered tokens unresolved. Confirm the dictionary belongs to this inventory. Example unmatched tokens: [{3}]." -f $DictPair.Label, $DictMatch.MatchedCount, $DictMatch.TokenCount, $SampleUnmatched)
        }
    }

    # -- Load inventories -----------------------------------------------------
    $GapInventory = Get-Content -Path $GapInventoryFile.FullName -Raw | ConvertFrom-Json
    $RecoveryInventory = Get-Content -Path $RecoveryInventoryFile.FullName -Raw | ConvertFrom-Json

    # Determine which service keys to splice in. Default = every collector key the
    # recovery run produced (excluding the 'Version' marker); -Service narrows it.
    $RecoveryKeys = @($RecoveryInventory.PSObject.Properties.Name | Where-Object { $_ -ne 'Version' })
    if ($Service -and @($Service).Count -gt 0)
    {
        # AVD also takes AVDUsers when the recovery inventory holds it: -Service AVD collects both (the AVD user
        # counts of the same host pools; Select-RdaServiceCollector in Common.Functions.ps1, which this file does
        # not load), so the merge of that run takes both. It is not a name the caller gave, so a recovery
        # inventory without it (an earlier version's run) is merged without it, as before.
        $Wanted = @($Service)
        if (@($Wanted | Where-Object { $_ -eq 'AVD' }).Count -gt 0 -and $RecoveryKeys -contains 'AVDUsers') { $Wanted += 'AVDUsers' }
        $MergeKeys = @($RecoveryKeys | Where-Object { $_ -in $Wanted })
    }
    else
    {
        $MergeKeys = $RecoveryKeys
    }
    # Guard the inventory splice. Fail-loud rules:
    #   - If -Service was EXPLICITLY named, EVERY requested name must be present
    #     in the recovery inventory. Throw on ANY unmatched name - a TOTAL miss
    #     (none matched) OR a PARTIAL miss (e.g. -Service A,B where A exists but B
    #     does not). Silently splicing only the subset that happened to be there
    #     would drop a dimension the caller explicitly asked for (a typo or the
    #     wrong/incomplete recovery bundle), even if a recover switch is set.
    #   - With no explicit -Service, MergeKeys defaults to "all recovery keys".
    #     Only an empty recovery inventory reaches the error below; that is an
    #     error unless the caller asked to rebuild consumption/metrics only
    #     (leaving the already-complete gap inventory untouched).
    $ServiceExplicit = ($Service -and @($Service).Count -gt 0)
    if ($ServiceExplicit)
    {
        $UnmatchedServices = @($Service | Where-Object { $_ -notin $RecoveryKeys })
        if (@($UnmatchedServices).Count -gt 0)
        {
            throw ("Merge-RecoveryData: -Service name(s) not found in the recovery inventory: [{0}]. Present keys: [{1}]. Check the names or point at the correct recovery bundle." -f ($UnmatchedServices -join ', '), ($RecoveryKeys -join ', '))
        }
    }
    elseif (@($MergeKeys).Count -eq 0 -and -not ($RecoverConsumption -or $RecoverMetrics))
    {
        throw "Merge-RecoveryData: nothing to merge - the recovery inventory has no service keys."
    }

    # Splice each recovered service key into the gap inventory (add if missing,
    # replace if already present). -Force overwrites any existing property.
    foreach ($Key in $MergeKeys)
    {
        # Guard: whole-key replace can silently DOWNGRADE. If the recovery run
        # came back thinner than the gap bundle for this key (its own throttling,
        # a partial collection), replacing wholesale drops the extra gap records
        # with no trace. Compare counts and warn; do not block (the operator may
        # know the gap key was itself corrupt and the smaller recovery set is the
        # correct one).
        $GapKeyCount = if ($GapInventory.PSObject.Properties.Name -contains $Key) { @($GapInventory.$Key).Count } else { 0 }
        $RecoveryKeyCount = @($RecoveryInventory.$Key).Count
        if ($GapKeyCount -gt 0 -and $RecoveryKeyCount -lt $GapKeyCount)
        {
            Add-MergeWarning ("service '{0}' is being REPLACED with FEWER records than the gap bundle held ({1} from recovery vs {2} in gap). Whole-key replace will drop the extra gap records. Confirm the recovery run for '{0}' completed fully (no throttling / partial collection) before shipping the merged bundle." -f $Key, $RecoveryKeyCount, $GapKeyCount)
        }
        $GapInventory | Add-Member -NotePropertyName $Key -NotePropertyValue $RecoveryInventory.$Key -Force
    }

    # -- Compute output naming (mirror ResourceInventory.ps1's bundle names) ---
    # Gap inventory file is "Inventory_<ReportName>_<stamp>.json"; reuse that
    # "<ReportName>_<stamp>" base so the rebuilt bundle keeps the run's identity.
    $BundleBase = $GapInventoryFile.BaseName -replace '^Inventory_', ''

    # -- Every requested recovery source is checked before anything is
    #    written, so a stop never leaves a partial output folder.
    #    Each is looked up once here and used below.
    $RecoveryConsumptionFile = $null
    if ($RecoverConsumption)
    {
        $RecoveryConsumptionFile = Get-BundleFile -Directory $RecoveryBundlePath -Filter 'Consumption_*.csv' -Optional
        if (-not $RecoveryConsumptionFile)
        {
            throw ("Merge-RecoveryData: -RecoverConsumption was requested but the recovery bundle '{0}' has no Consumption_*.csv. Re-run the recovery WITHOUT -SkipConsumption. Nothing was written." -f $RecoveryBundlePath)
        }
    }
    $RecoveryMetricsFiles = @()
    if ($RecoverMetrics)
    {
        $RecoveryMetricsFiles = @(Get-ChildItem -Path $RecoveryBundlePath -Filter 'Metrics_*.json' -File -ErrorAction SilentlyContinue)
        if ($RecoveryMetricsFiles.Count -eq 0)
        {
            throw ("Merge-RecoveryData: -RecoverMetrics was requested but the recovery bundle '{0}' has no Metrics_*.json. Re-run the recovery WITHOUT -SkipMetrics. Nothing was written." -f $RecoveryBundlePath)
        }
    }
    $SummaryScript = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'Extension/Summary.ps1'
    if (-not (Test-Path -Path $SummaryScript -PathType Leaf))
    {
        throw ("Merge-RecoveryData: report generator not found at '{0}'. Keep the Extension folder with the Functions folder. Nothing was written." -f $SummaryScript)
    }

    if (-not (Test-Path -Path $OutputPath -PathType Container))
    {
        New-Item -Path $OutputPath -ItemType Directory -Force | Out-Null
    }

    $OutInventoryFile = Join-Path $OutputPath ("Inventory_{0}.json" -f $BundleBase)
    $OutConsumptionFile = Join-Path $OutputPath ("Consumption_{0}.csv" -f $BundleBase)
    $OutMetricsFile = Join-Path $OutputPath ("Metrics_{0}.json" -f $BundleBase)
    $OutHtmlFile = Join-Path $OutputPath ("{0}.html" -f $BundleBase)
    $OutZipFile = Join-Path $OutputPath ("{0}.zip" -f $BundleBase)
    $OutDictionaryFile = Join-Path $OutputPath ("ObfuscationDictionary_{0}.json" -f $BundleBase)

    # -- Write the merged inventory with Write-InventoryJson, as
    #    ResourceInventory.ps1 does: one collector at a time, so the whole
    #    document is never one string, and the same bytes as
    #    'ConvertTo-Json -Depth 100 -Compress | Out-File'. A failed write stops
    #    the merge and leaves no new, empty or partial inventory; an inventory
    #    already at $OutInventoryFile is left unchanged. -------------------------
    Write-InventoryJson -InputObject $GapInventory -Path $OutInventoryFile

    # -- Consumption source. By default carry the gap bundle's CSV forward: an
    #    inventory gap does not affect the whole-subscription consumption file.
    #    With -RecoverConsumption, whole-file REPLACE it with the recovery
    #    bundle's CSV instead (used when the gap run's consumption is missing or
    #    incomplete - e.g. truncated by a transient "copying content to a stream"
    #    error). Consumption ResourceUris keep the ARM path structure for
    #    categorisation. A ResourceUri that matches an inventory id exactly
    #    takes that resource's whole masked path from the run's ResourceIdMap;
    #    any other ResourceUri gets the tokens the run's own consumption
    #    masking gives it (how they relate to the inventory's tokens is that
    #    code's rule, in ResourceInventory.ps1, not this merge's). So a
    #    replaced consumption file categorises correctly, and its tokens match
    #    the gap run's only when the recovery run was seeded with the gap
    #    bundle's dictionary. If the chosen
    #    source has none, write a canonical empty file so the bundle is
    #    structurally complete. --------------------------------------------------
    $ConsumptionSource = 'gap'
    $ConsumptionSourceFile = $GapConsumptionFile
    if ($RecoverConsumption)
    {
        $ConsumptionSource = 'recovery'
        $ConsumptionSourceFile = $RecoveryConsumptionFile

        # Guard: consumption row-shrink and billing-window drift. The recovery run
        # pulls a NOW-relative billing window, so a recovery done later than the
        # original run covers a DIFFERENT period; a whole-file replace then swaps
        # in that different window silently. Also flag a smaller row set (a
        # partial recovery pull). Both are warnings only - the replace is still
        # the right call for a truncated gap CSV.
        if ($GapConsumptionFile)
        {
            try
            {
                $GapConsumptionStats = Get-ConsumptionCsvStats -Path $GapConsumptionFile.FullName
                $RecoveryConsumptionStats = Get-ConsumptionCsvStats -Path $RecoveryConsumptionFile.FullName
                if ($GapConsumptionStats.RowCount -gt 0 -and $RecoveryConsumptionStats.RowCount -lt $GapConsumptionStats.RowCount)
                {
                    Add-MergeWarning ('the recovery consumption CSV has FEWER rows than the gap CSV ({0} vs {1}). -RecoverConsumption whole-file-replaces, so the extra gap rows will be dropped. Confirm the recovery consumption pull completed fully before shipping.' -f $RecoveryConsumptionStats.RowCount, $GapConsumptionStats.RowCount)
                }
                if ($GapConsumptionStats.RowCount -gt 0 -and $RecoveryConsumptionStats.RowCount -gt 0 -and ($GapConsumptionStats.MinStart -ne $RecoveryConsumptionStats.MinStart -or $GapConsumptionStats.MaxEnd -ne $RecoveryConsumptionStats.MaxEnd))
                {
                    Add-MergeWarning ('the recovery consumption billing window differs from the gap bundle''s (gap: {0}..{1}; recovery: {2}..{3}). The recovery run pulls a NOW-relative window, so the merged bundle''s consumption will reflect the recovery date, not the original run''s. Re-run recovery close to the original run date if the billing period must match.' -f $GapConsumptionStats.MinStart, $GapConsumptionStats.MaxEnd, $RecoveryConsumptionStats.MinStart, $RecoveryConsumptionStats.MaxEnd)
                }
            }
            catch
            {
                Add-MergeWarning ('could not compare the gap/recovery consumption CSVs (row-count/window check skipped): {0}' -f $_.Exception.Message)
            }
        }
    }
    if ($ConsumptionSourceFile)
    {
        Copy-Item -Path $ConsumptionSourceFile.FullName -Destination $OutConsumptionFile -Force
    }
    else
    {
        "InstanceData,MeterCategory,MeterId,MeterName,MeterRegion,MeterSubCategory,Quantity,Unit,UsageStartTime,UsageEndTime,ResourceId,ResourceLocation,ConsumptionMeter,ReservationId,ReservationOrderId" | Out-File -FilePath $OutConsumptionFile -Encoding utf8
    }
    # -- Metrics source. By default carry ALL gap Metrics_*.json forward verbatim.
    #    The metrics phase writes one file per batch (Metrics_<base>__<idx>.json),
    #    so picking only the newest would silently drop batches; the gap files
    #    already carry this rebuilt bundle's <ReportName>_<stamp> base. With
    #    -RecoverMetrics, whole-file REPLACE them with the recovery bundle's
    #    metrics instead, REBASED to the output bundle name so the batch files
    #    stay consistent with the rest of the bundle. Metrics IDs are obfuscated
    #    via the seeded ResourceIdMap, so a recovery run seeded with the gap
    #    dictionary yields metrics tokens that match the merged inventory. Write a
    #    canonical empty file only if the chosen source has none.
    $OutMetricsFiles = [System.Collections.Generic.List[string]]::new()
    if ($RecoverMetrics)
    {
        # Recovery metrics carry the recovery run's base; rebase to $BundleBase.
        $RecoveryBase = $RecoveryInventoryFile.BaseName -replace '^Inventory_', ''
        foreach ($MetricsFile in $RecoveryMetricsFiles)
        {
            $Suffix = $MetricsFile.BaseName -replace ('^Metrics_' + [regex]::Escape($RecoveryBase)), ''
            $RebasedName = 'Metrics_' + $BundleBase + $Suffix + '.json'
            Copy-Item -Path $MetricsFile.FullName -Destination (Join-Path $OutputPath $RebasedName) -Force
            $OutMetricsFiles.Add((Join-Path $OutputPath $RebasedName))
        }
        $MetricsSource = 'recovery'
        # Advisory: the regenerated HTML does not render metrics (Summary.ps1
        # consumes inventory + consumption only), so recovering metrics updates
        # the zipped Metrics_*.json but leaves the HTML visually unchanged. Set
        # the operator's expectation so a "the report still looks the same"
        # observation is not mistaken for the recovery having failed.
        Add-MergeWarning ('recovered metrics were written to the bundle''s Metrics_*.json, but the regenerated HTML report does not render metrics (it uses inventory + consumption only). The zipped metrics JSON is updated; the HTML will look unchanged for metrics.')
    }
    else
    {
        $GapMetricsFiles = @(Get-ChildItem -Path $GapBundlePath -Filter 'Metrics_*.json' -File -ErrorAction SilentlyContinue)
        if ($GapMetricsFiles.Count -gt 0)
        {
            foreach ($MetricsFile in $GapMetricsFiles)
            {
                Copy-Item -Path $MetricsFile.FullName -Destination (Join-Path $OutputPath $MetricsFile.Name) -Force
                $OutMetricsFiles.Add((Join-Path $OutputPath $MetricsFile.Name))
            }
        }
        else
        {
            @{ Metrics = @() } | ConvertTo-Json -Depth 5 -Compress | Out-File -FilePath $OutMetricsFile -Encoding utf8
            $OutMetricsFiles.Add($OutMetricsFile)
        }
        $MetricsSource = 'gap'
    }

    # -- Merge the obfuscation dictionaries (LOCAL only, never zipped). Both runs
    #    share identical tokens (the recovery was seeded from the gap dict), so
    #    this is a union: start from the gap dictionary (a superset - the gap run
    #    extracted every resource) and add any map entries the recovery holds that
    #    the gap does not. Only meaningful for obfuscated bundles. ------------
    $DictionaryMerged = $false
    if ($GapDictionaryFile)
    {
        $MergedDictionary = Get-Content -Path $GapDictionaryFile.FullName -Raw | ConvertFrom-Json
        if ($RecoveryDictionaryFile)
        {
            $RecoveryDictionary = Get-Content -Path $RecoveryDictionaryFile.FullName -Raw | ConvertFrom-Json
            foreach ($MapProp in $RecoveryDictionary.PSObject.Properties)
            {
                $MapName = $MapProp.Name
                if ($MapName -eq 'GeneratedAt') { continue }
                if ($null -eq $MergedDictionary.$MapName)
                {
                    $MergedDictionary | Add-Member -NotePropertyName $MapName -NotePropertyValue $MapProp.Value -Force
                    continue
                }
                foreach ($Entry in $MapProp.Value.PSObject.Properties)
                {
                    if ($null -eq $MergedDictionary.$MapName.$($Entry.Name))
                    {
                        $MergedDictionary.$MapName | Add-Member -NotePropertyName $Entry.Name -NotePropertyValue $Entry.Value -Force
                    }
                }
            }
        }
        $MergedDictionary | ConvertTo-Json -Depth 5 | Out-File -FilePath $OutDictionaryFile -Encoding utf8
        $DictionaryMerged = $true
    }

    # -- Regenerate the HTML report from the merged inventory via Summary.ps1.
    #    Located relative to this functions file (Functions/ -> ../Extension);
    #    checked before anything was written (above). --
    $ReportVersion = if ($GapInventory.PSObject.Properties.Name -contains 'Version') { $GapInventory.Version } else { $null }
    & $SummaryScript -JsonFile $OutInventoryFile -HtmlFile $OutHtmlFile -Title 'Azure Resource Inventory' -Version $ReportVersion -ConsumptionFile $OutConsumptionFile | Out-Null

    # -- Re-zip only the files this call wrote: HTML + consumption CSV + merged
    #    inventory + metrics. An existing -OutputPath can hold another bundle's
    #    files (another report's inventory, or an earlier merge's metrics
    #    batches), and those must not ship in this zip. The dictionary is
    #    deliberately NOT zipped. ---
    $ZipPaths = @($OutHtmlFile, $OutConsumptionFile, $OutInventoryFile) + @($OutMetricsFiles)
    if (Test-Path -Path $OutZipFile) { Remove-Item -Path $OutZipFile -Force }
    Compress-Archive -Path $ZipPaths -CompressionLevel Fastest -DestinationPath $OutZipFile

    # -- Report what was done -------------------------------------------------
    return [PSCustomObject]@{
        MergedServiceKeys = $MergeKeys
        ConsumptionSource = $ConsumptionSource
        MetricsSource     = $MetricsSource
        OutputInventory   = $OutInventoryFile
        OutputHtml        = $OutHtmlFile
        OutputZip         = $OutZipFile
        OutputDictionary  = if ($DictionaryMerged) { $OutDictionaryFile } else { $null }
        BundleBase        = $BundleBase
        Warnings          = @($MergeWarnings)
    }
}
