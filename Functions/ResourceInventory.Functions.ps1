#Requires -Version 7.2
# =============================================================================
# ResourceInventory.Functions.ps1
#
# Shared helper functions for ResourceInventory.ps1. Dot-sourced from the top
# of that script so they load into its scope. Moved out of the main script to
# keep the orchestration flow (Variables / RunInventorySetup /
# ExecuteInventoryProcessing / FinalizeOutputs) readable. No top-level code
# lives here - definitions only.
#
# NOTE: Protect-FreeTextValue is defined Global: on purpose so it stays
# reachable from the Services/*/*.ps1 collectors, which the orchestrator
# invokes via '& $Module' (a call operator does NOT inherit the caller's
# non-Global function table). Keep the Global: scope modifier.
# =============================================================================
# Write-Log moved to Functions/Common.Functions.ps1 (defined Global: there) so a
# single logger is in scope for every entry script AND the Services/*/*.ps1
# collectors (reached via '& $Module', which only see Global functions).
# ResourceInventory.ps1 dot-sources Common.Functions.ps1 at startup, so Write-Log
# is available here exactly as before. Its default behavior is unchanged; it
# gained additive -NoConsole / -ToDebugLog switches. See that file for detail.
# Write-InventoryJson moved to Functions/InventoryJson.Functions.ps1, so
# Functions/RecoveryMerge.Functions.ps1 can load it without this file.

# The network helpers Invoke-AzGraphPage uses (Invoke-RdaBoundedCommand,
# Test-RdaNetworkFailure, Wait-RdaNetworkRecovery) live in Common.Functions.ps1,
# which ResourceInventory.ps1 loads next; a caller that loads only this file
# (a test) gets them here, as Extension/Metrics.ps1 does. This guard is the one
# statement in this file that is not a definition; it defines functions only.
if (-not (Get-Command -Name 'Test-RdaNetworkFailure' -ErrorAction SilentlyContinue))
{
    $CommonFunctionsFile = Join-Path $PSScriptRoot 'Common.Functions.ps1'
    if (Test-Path -LiteralPath $CommonFunctionsFile -PathType Leaf) { . $CommonFunctionsFile }
}

function GetLocalVersion()
{
    # Version.json sits next to ResourceInventory.ps1, one level above this file,
    # so the run does not depend on the folder it was started from.
    $VersionJsonPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Version.json'
    if (Test-Path -LiteralPath $VersionJsonPath -PathType Leaf)
    {
        $LocalVersionJson = Get-Content -LiteralPath $VersionJsonPath | ConvertFrom-Json
        return ('{0}.{1}.{2}' -f $LocalVersionJson.MajorVersion, $LocalVersionJson.MinorVersion, $LocalVersionJson.BuildVersion)
    }
    else
    {
        Write-Host ("Local Version.json not found at {0}. Clone the full repo and run the script from it. Exiting." -f $VersionJsonPath) -ForegroundColor Red
        exit 1
    }
}

# Deterministically tokenize a free-text / identity value into
# $Global:FreeTextDictionary and return the token, so collectors can replace
# free-form fields (Description, FriendlyName, CreatedBy, RoleName, container
# image, etc.) with a reversible token instead of dropping them. Same real value
# always yields the same prod_/nonprod_ token within a run. Null/empty input
# returns $null (preserving the previous "absent" shape); when obfuscation is off
# the dictionary is $null and the original value is returned unchanged. Defined
# Global so it is reachable from the collectors invoked via '& $Module'.
Function Global:Protect-FreeTextValue([string]$Value)
{
    if ([string]::IsNullOrEmpty($Value)) { return $null }
    if ($null -eq $Global:FreeTextDictionary) { return $Value }
    if (-not $Global:FreeTextDictionary.ContainsKey($Value))
    {
        $TfPrefix = if ($Value -match '(?<![^\W_])(dev|test|qa|tst|development|non-prod|uat|nonprod|np|stg|stag[iI]ng|sandbox|sbx|demo|perf)(?![^\W_])' -or $Value -match '(^|[-_])([dts])[-_]') { 'nonprod_' } else { 'prod_' }
        $Global:FreeTextDictionary[$Value] = $TfPrefix + [guid]::NewGuid().ToString()
    }
    return $Global:FreeTextDictionary[$Value]
}

# The token a resource's masked id holds at part $Part (the id split at '/'): the name of
# the resource, or of a resource it is in. Part 8 is the first name after the provider, 10
# and 12 the names below it. A field that names the row's own resource or its parent takes
# its token from here, so it equals that part of the row's ID and that resource's own Name.
# 'obfuscated' when $Dictionary holds no masked id with that part for $Id. Defined Global
# for the collectors, as Protect-FreeTextValue is.
Function Global:Get-RdaMaskedIdPart($Dictionary, [string]$Id, [int]$Part)
{
    if ([string]::IsNullOrEmpty($Id) -or $null -eq $Dictionary -or -not $Dictionary.ContainsKey($Id)) { return 'obfuscated' }
    $Parts = ([string]$Dictionary[$Id]).Split('/')
    if ($Parts.Count -le $Part -or [string]::IsNullOrEmpty($Parts[$Part])) { return 'obfuscated' }
    return $Parts[$Part]
}

# Azure's fixed words in an App Service's siteProperties, by where they stand. A word is kept
# only in its place, so a real name that is also one of these words elsewhere is masked.
#   SettingNames: a whole value that names a setting (LinuxFxVersion).
#   StackWords:   a whole value, or the part before '|' (DOCKER|..., DOTNETCORE|8.0).
#   HostWords:    the registry host of a container image (myreg.azurecr.io).
#   VersionWords: a word of a runtime version after '|' (18-lts, 17-java17, 3.x).
$Global:RdaSiteWords = @{
    SettingNames = [System.Collections.Generic.HashSet[string]]::new([string[]]@('linuxfxversion', 'windowsfxversion', 'current_stack'), [System.StringComparer]::OrdinalIgnoreCase)
    StackWords   = [System.Collections.Generic.HashSet[string]]::new([string[]]@('docker', 'compose', 'kube', 'sitecontainers', 'dotnet', 'dotnet-isolated', 'dotnetcore', 'aspnet', 'node', 'python', 'php', 'java', 'javase', 'tomcat', 'jboss', 'jbosseap', 'wildfly', 'ruby', 'go', 'powershell', 'static'), [System.StringComparer]::OrdinalIgnoreCase)
    HostWords    = [System.Collections.Generic.HashSet[string]]::new([string[]]@('azurecr', 'io', 'mcr', 'microsoft', 'com', 'docker'), [System.StringComparer]::OrdinalIgnoreCase)
    VersionWords = [System.Collections.Generic.HashSet[string]]::new([string[]]@('lts', 'x', 'latest', 'isolated', 'preview'), [System.StringComparer]::OrdinalIgnoreCase)
}

# One text of siteProperties masked: each run of letters or digits (any script) is kept when
# $Keep says so, else it is one free-text token; separator runs stay. A GUID or an IP
# address, with the letters or digits it runs into, is one token. So is a 4-part version
# (1.0.0.123), which reads as an IPv4 address.
function Global:Protect-RdaSiteText([string]$Text, [scriptblock]$Keep)
{
    $Out = [System.Text.StringBuilder]::new()
    # A run is letters, digits and marks of any script, and any character outside the
    # Basic Multilingual Plane (a surrogate pair), so none of them passes as a separator.
    # Group 'one' is one real part whatever its parts: a GUID, an IPv4 address, a bracketed
    # IPv6 one, each with the letters or digits it runs into (host10.20.30.40), and a bare
    # IPv6 one (with '::', or all 8 groups).
    $W = '[\p{L}\p{N}\p{M}\p{Cs}]'
    $One = $W + '*(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|(?<![0-9])[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?![0-9])|\[(?=[0-9A-Fa-f.]*:[0-9A-Fa-f.]*:)[0-9A-Fa-f:.]+\])' + $W + '*'
    # A bare IPv6 address: with '::', or all 8 groups, or 6 groups and an IPv4 tail
    # (::ffff:192.0.2.128), with the letters or digits it runs into (host2001:db8::1).
    # Its lookaheads are bounded (an address is at most 45 characters), so a long run of
    # hex letters costs one short look per character. Words joined by '::' (std::string) are one
    # token too: more is masked, nothing leaks.
    $Bare6 = '(?<![\p{L}\p{N}\p{M}\p{Cs}:])' + $W + '*?(?=[0-9A-Fa-f:.]{0,45}[0-9A-Fa-f])(?=[0-9A-Fa-f:]{0,40}::|(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}|(?:[0-9A-Fa-f]{1,4}:){6}[0-9]{1,3}\.)(?:[0-9A-Fa-f]{0,4}:){2,7}(?:[0-9]{1,3}(?:\.[0-9]{1,3}){3}(?![0-9])|[0-9A-Fa-f]{1,4})?' + $W + '*'
    # A ':' is a separator of its own, so a run of separators cannot take the '::' an IPv6 address starts with.
    $Pattern = '(?<one>' + $One + '|' + $Bare6 + ')|' + $W + '+|[^\p{L}\p{N}\p{M}\p{Cs}:]+|:'
    foreach ($M in [regex]::Matches($Text, $Pattern))
    {
        $Part = $M.Value
        $IsRun = $Part -match '^[\p{L}\p{N}\p{M}\p{Cs}]'
        $IsOne = $M.Groups['one'].Success
        $Out.Append($(if ($IsOne) { Protect-FreeTextValue $Part } elseif (-not $IsRun -or (& $Keep $Part)) { $Part } else { Protect-FreeTextValue $Part })) | Out-Null
    }
    $Out.ToString()
}

# True for an ISO time that is a real time (invariant): it holds no real text.
function Global:Test-RdaSiteTime([string]$Text)
{
    $D = [DateTimeOffset]::MinValue
    # The pull lower-cases Resource Graph's text, so a time can read 2026-11-15t09:00:00z.
    $Text -cmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt ][0-9]{2}:[0-9]{2}(?::[0-9]{2}(?:\.[0-9]{1,7})?)?(?:[Zz]|[+-][0-9]{2}:[0-9]{2})?\z' -and [DateTimeOffset]::TryParse($Text, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$D)
}

# The masked form of an App Service's siteProperties under -Obfuscate:
# keys, null and empty values, numbers and booleans are
# kept, and a time; in each text value only Azure's own words in their place and short ASCII
# numbers (up to 6 digits) where Azure writes one (a runtime version after '|', an image tag,
# a registry port; anywhere else, an app setting's value too, a number can be the customer's) are kept,
# every other run of letters or digits (any script) and every GUID is one free-text token
# (Protect-FreeTextValue: the same for the same real part in every file, so Reveal gives it
# back); separators stay. A text is a setting name, a stack word, 'STACK|version', or
# 'DOCKER|<image>' (registry host words kept, path and tag parts masked, a digit tag or
# 'latest' kept). One rule for the whole object, walked to its last value. Used by the
# AppServices collector and by Protect-RdaReport.ps1, so both mask it the same way.
# Returns the value as it is when obfuscation is off.
# $Context: 'Setting' for the siteProperties object itself and for the value of a setting
# Azure names ({name = LinuxFxVersion, WindowsFxVersion or CURRENT_STACK; value = ...} in its
# 'properties' or 'metadata' list, or a text given alone), where Azure's stack, host and
# version words stay; 'List' for those lists; 'Other' for every other value (an app
# setting's value or key, any other key), where only a time stays and every other part is
# a token.
Function Global:Protect-SitePropertiesValue($Value, [string]$Context = 'Setting')
{
    if ($null -eq $Global:FreeTextDictionary -or $null -eq $Value) { return $Value }
    $None = { param($P) $false }
    if ($Value -is [string] -and $Context -ne 'Setting')
    {
        if ($Value -eq '' -or (Test-RdaSiteTime $Value)) { return $Value }
        return (Protect-RdaSiteText $Value $None)
    }
    if ($Value -is [string])
    {
        # A time holds no real text (a [datetime] is kept below; a time's text here).
        if ($Value -eq '' -or $Global:RdaSiteWords.SettingNames.Contains($Value) -or $Global:RdaSiteWords.StackWords.Contains($Value) -or (Test-RdaSiteTime $Value)) { return $Value }
        # A number is kept only where Azure writes one: a runtime version, an image tag, a port.
        # Anywhere else (an app setting's value, an image path) it can be the customer's.
        $Bar = $Value.IndexOf([char]'|')
        if ($Bar -lt 0) { return (Protect-RdaSiteText $Value $None) }
        $Stack = $Value.Substring(0, $Bar)
        $Rest = $Value.Substring($Bar + 1)
        # A head that is not a stack word: the whole value is the customer's, version and all.
        if (-not $Global:RdaSiteWords.StackWords.Contains($Stack)) { return ((Protect-RdaSiteText $Stack $None) + '|' + (Protect-RdaSiteText $Rest $None)) }
        $Head = $Stack
        if ($Stack -iin 'docker', 'compose', 'kube', 'sitecontainers')
        {
            # <host>/<path>[:<tag>]: the host's Azure words, a tag of digits or 'latest'.
            $Slash = $Rest.IndexOf([char]'/')
            $HostPart = if ($Slash -gt 0 -and ($Rest.Substring(0, $Slash).Contains('.') -or $Rest.StartsWith('['))) { $Rest.Substring(0, $Slash) } else { '' }
            $PathPart = $Rest.Substring($HostPart.Length)
            $Colon = $PathPart.LastIndexOf([char]':')
            $Tag = if ($Colon -ge 0 -and $PathPart.IndexOf([char]'/', $Colon) -lt 0) { $PathPart.Substring($Colon + 1) } else { $null }
            if ($null -ne $Tag) { $PathPart = $PathPart.Substring(0, $Colon) }
            # The host's labels are masked but Azure's (a numeric one too: an IP is real); a port stays.
            $Port = ''
            if ($HostPart -cmatch '^(.*)(:[0-9]{1,5})\z') { $HostPart = $Matches[1]; $Port = $Matches[2] }
            $Masked = (Protect-RdaSiteText $HostPart { param($P) $Global:RdaSiteWords.HostWords.Contains($P) }) + $Port + (Protect-RdaSiteText $PathPart $None)
            if ($null -ne $Tag) { $Masked += ':' + (Protect-RdaSiteText $Tag { param($P) $P -cmatch '^[0-9]{1,6}\z' -or $P -ieq 'latest' }) }
            return ($Head + '|' + $Masked)
        }
        # A runtime version (8.0, 18-lts, 17-java17).
        return ($Head + '|' + (Protect-RdaSiteText $Rest { param($P) $P -cmatch '^[0-9]{1,6}\z' -or $Global:RdaSiteWords.VersionWords.Contains($P) -or $P -cmatch '^(?:java|jre|jdk)[0-9]{1,3}\z' }))
    }
    # The object Azure writes ($Context 'Setting': the siteProperties object itself, or a
    # setting given alone) keeps its keys; its 'properties' and 'metadata' lists hold the
    # settings ('List'). An object {name, value} there (or given alone) whose name is a setting
    # Azure names keeps its name and its value is a setting's. Every other value is 'Other';
    # in an 'Other' object (an app setting's dictionary) the keys are the customer's too.
    $Pairs = $null
    if ($Value -is [System.Collections.IDictionary]) { $Pairs = @(foreach ($Key in @($Value.Keys)) { , @($Key, $Value[$Key]) }) }
    elseif ($Value -is [System.Management.Automation.PSCustomObject]) { $Pairs = @(foreach ($P in $Value.PSObject.Properties) { , @($P.Name, $P.Value) }) }
    if ($null -ne $Pairs)
    {
        $SettingName = $null
        if ($Context -ne 'Other') { foreach ($Pair in $Pairs) { if ([string]$Pair[0] -ieq 'name' -and $Pair[1] -is [string] -and $Global:RdaSiteWords.SettingNames.Contains($Pair[1])) { $SettingName = $Pair[1] } } }
        $Masked = if ($Value -is [System.Collections.Specialized.OrderedDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) { [ordered]@{} } else { @{} }
        foreach ($Pair in $Pairs)
        {
            $Key = [string]$Pair[0]
            $OutKey = if ($Context -eq 'Setting' -or ($Context -eq 'List' -and $Key -iin 'name', 'value') -or $Key -eq '') { $Pair[0] } else { Protect-RdaSiteText $Key { param($P) $false } }
            $Masked[$OutKey] = if ($null -ne $SettingName -and $Key -ieq 'name') { $Pair[1] }
            elseif ($null -ne $SettingName -and $Key -ieq 'value') { Protect-SitePropertiesValue $Pair[1] 'Setting' }
            elseif ($Context -eq 'Setting' -and $Key -iin 'properties', 'metadata') { Protect-SitePropertiesValue $Pair[1] 'List' }
            else { Protect-SitePropertiesValue $Pair[1] 'Other' }
        }
        if ($Value -is [System.Management.Automation.PSCustomObject]) { return [pscustomobject]$Masked }
        return $Masked
    }
    if ($Value -is [System.Collections.IEnumerable])
    {
        # The comma keeps a list of one (or none) a list.
        return , @(foreach ($Item in $Value) { , (Protect-SitePropertiesValue $Item $Context) })
    }
    return $Value
}

# The shareable diagnostics log keeps no failure message text. An error's text can name
# anything (a resource the report does not hold, a user, a host, a credential), and no
# scrub of free text can be proved complete, so none is attempted: a failure line holds
# its collector, its subscription token and only the closed-list facts read from the
# error OBJECT, never parsed out of its message: the .NET exception type name, the HTTP
# status number, and the Azure error code when it is in $Global:RdaDiagnosticErrorCodes.
# Anything else is dropped. A run and an offline mask write the same line from the same
# functions. The plain local log (the run's debug log) is not changed.
$Global:RdaDiagnosticErrorCodes = @(
    'AuthorizationFailed', 'AuthenticationFailed', 'InvalidAuthenticationToken', 'ExpiredAuthenticationToken',
    'LinkedAuthorizationFailed', 'TooManyRequests', 'Throttled', 'RateLimitExceeded', 'QuotaExceeded',
    'ResourceNotFound', 'ResourceGroupNotFound', 'SubscriptionNotFound', 'NotFound', 'Forbidden', 'BadRequest',
    'Conflict', 'RequestTimeout', 'GatewayTimeout', 'BadGateway', 'ServiceUnavailable', 'InternalServerError',
    'MissingSubscriptionRegistration', 'SubscriptionNotRegistered', 'NoRegisteredProviderFound',
    'InvalidResourceType', 'InvalidApiVersionParameter'
)

# The exception types a line may name: this exact list, nothing else (a type from a customer's
# own assembly, or any other name, is not kept).
$Global:RdaDiagnosticExceptionTypes = @(
    'System.Exception', 'System.AggregateException', 'System.ArgumentException', 'System.ArgumentNullException',
    'System.ArgumentOutOfRangeException', 'System.FormatException', 'System.InvalidCastException',
    'System.InvalidOperationException', 'System.NotSupportedException', 'System.NullReferenceException',
    'System.OperationCanceledException', 'System.OutOfMemoryException', 'System.TimeoutException',
    'System.UnauthorizedAccessException', 'System.Collections.Generic.KeyNotFoundException',
    'System.IO.DirectoryNotFoundException', 'System.IO.FileNotFoundException', 'System.IO.InvalidDataException',
    'System.IO.IOException', 'System.Net.WebException', 'System.Net.Http.HttpRequestException',
    'System.Net.Sockets.SocketException', 'System.Security.Authentication.AuthenticationException',
    'System.Threading.Tasks.TaskCanceledException', 'System.Text.Json.JsonException',
    'System.Management.Automation.CmdletInvocationException', 'System.Management.Automation.ItemNotFoundException',
    'System.Management.Automation.MethodInvocationException', 'System.Management.Automation.ParameterBindingException',
    'System.Management.Automation.PSInvalidOperationException', 'System.Management.Automation.RemoteException',
    'System.Management.Automation.RuntimeException', 'System.Management.Automation.ActionPreferenceStopException',
    'Microsoft.Azure.Commands.Common.Exceptions.AzPSException', 'Azure.RequestFailedException',
    'Azure.Identity.AuthenticationFailedException', 'Microsoft.Rest.Azure.CloudException',
    'Microsoft.Identity.Client.MsalClientException', 'Microsoft.Identity.Client.MsalServiceException',
    'Microsoft.Identity.Client.MsalUiRequiredException', 'Newtonsoft.Json.JsonReaderException',
    'Newtonsoft.Json.JsonSerializationException'
)

# The facts of an error object, as the text a log line holds: 'exception=<type> status=<n> code=<code>',
# each only when the object gives it and it is on the closed list; '' when none.
Function Global:Get-RdaErrorFacts($ErrorRecord)
{
    # Called in a catch block: whatever the object does (a throwing getter, a value that does not
    # fit), the failure being handled must go on, so any error here is 'no facts'.
    try
    {
        $Facts = [System.Collections.Generic.List[string]]::new()
        $Ex = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
        if ($null -eq $Ex) { return '' }
        $Read = { param($Object, [string[]]$Path)
            $Cur = $Object
            foreach ($Name in $Path)
            {
                if ($null -eq $Cur) { return $null }
                $Prop = $Cur.psobject.Properties[$Name]
                if ($null -eq $Prop) { return $null }
                try { $Cur = $Prop.Value } catch { return $null }
            }
            return $Cur
        }
        $TypeName = $Ex.GetType().FullName
        if ($TypeName -cin $Global:RdaDiagnosticExceptionTypes) { $Facts.Add('exception=' + $TypeName) }
        foreach ($Path in @(@('Response', 'StatusCode'), @('StatusCode'), @('Status')))
        {
            $Value = & $Read $Ex $Path
            if ($null -eq $Value -or -not ($Value -is [int] -or $Value -is [System.Enum])) { continue }
            $Number = 0L
            try { $Number = [Convert]::ToInt64($Value) } catch { continue }
            if ($Number -ge 100 -and $Number -le 599) { $Facts.Add('status=' + $Number); break }
        }
        foreach ($Path in @(@('Body', 'Code'), @('Error', 'Code'), @('ErrorCode'), @('Code')))
        {
            $Value = & $Read $Ex $Path
            if ($Value -is [string] -and $Value -cin $Global:RdaDiagnosticErrorCodes) { $Facts.Add('code=' + $Value); break }
        }
        return ($Facts -join ' ')
    }
    catch { return '' }
}

# Facts text as a log line may hold it: each token in the closed grammar, in order, else dropped.
Function Global:Test-RdaDiagnosticFacts([string]$Facts)
{
    # The writer's form only: single-space-separated tokens in this order, each at most once,
    # page and records together; canonical whole numbers; no leading or trailing space.
    if ([string]::IsNullOrEmpty($Facts)) { return $true }
    $Order = @('exception', 'status', 'code', 'page', 'records')
    $At = -1
    foreach ($Part in $Facts.Split(' '))
    {
        if ($Part -cnotmatch '^(exception|status|code|page|records)=(.+)\z') { return $false }
        $Name = $Matches[1]; $Value = $Matches[2]
        $Next = [array]::IndexOf($Order, $Name)
        if ($Next -le $At) { return $false }
        $Valid = switch ($Name)
        {
            'exception' { $Value -cin $Global:RdaDiagnosticExceptionTypes }
            'status' { $Value -cmatch '^[1-5][0-9]{2}\z' }
            'code' { $Value -cin $Global:RdaDiagnosticErrorCodes }
            'page' { $Value -cmatch '^(?:0|[1-9][0-9]{0,8})\z' }
            'records' { $Value -cmatch '^(?:0|[1-9][0-9]{0,11})\z' }
        }
        if (-not $Valid) { return $false }
        $At = $Next
    }
    # page and records come as a pair (the order above puts nothing between them).
    if (($Facts -cmatch '(?:^| )page=') -ne ($Facts -cmatch '(?:^| )records=')) { return $false }
    return $true
}

# What a failure entry prints where its message was: the text is never kept.
Function Global:Get-RdaDiagnosticMessage($Entry)
{
    $Facts = $null
    if ($null -ne $Entry -and $null -ne $Entry.psobject.Properties['Facts']) { $Facts = [string]$Entry.Facts }
    # Where a consumption pull stopped: two whole numbers of the entry, not text.
    if ($null -ne $Entry -and $Facts -cnotmatch 'page=' -and $null -ne $Entry.psobject.Properties['PageAtFailure'] -and $null -ne $Entry.psobject.Properties['RecordsCollected'])
    {
        $Page = 0; $Records = 0L
        if ([int]::TryParse([string]$Entry.PageAtFailure, [ref]$Page) -and [long]::TryParse([string]$Entry.RecordsCollected, [ref]$Records) -and $Page -ge 0 -and $Records -ge 0 -and $Page -le 999999999 -and $Records -le 999999999999)
        {
            $Facts = (($Facts + (' page={0} records={1}' -f $Page, $Records))).Trim()
        }
    }
    if ([string]::IsNullOrEmpty($Facts) -or -not (Test-RdaDiagnosticFacts $Facts)) { return '(message not kept)' }
    return ('(message not kept: {0})' -f $Facts)
}

# A failure entry's subscription as the log writes it: its token when the run has one,
# a label a writer gives ('(auth)', '(unknown)') or nothing, else '<guid>'.
Function Global:Get-RdaDiagnosticSubLabel([string]$Id, [System.Collections.IDictionary]$SubMap)
{
    if ($Id -ceq '(auth)' -or $Id -ceq '(unknown)' -or [string]::IsNullOrEmpty($Id)) { return $Id }
    if ($null -ne $SubMap -and $SubMap.Contains($Id.ToLowerInvariant())) { return [string]$SubMap[$Id.ToLowerInvariant()] }
    return '<guid>'
}

# Resource Graph (the inventory's data path) through Invoke-AzRestMethod, so
# the tool needs only the Az PowerShell modules it already loads: no Azure CLI
# and no Az.ResourceGraph. Invoke-AzRestMethod returns the raw response text,
# which keeps two things `az graph query` gave the callers: -Lowercase can
# lowercase the text before it is parsed (the collectors compare against
# lowercase strings), and a resource whose definition holds an empty-string
# property key ("": ..., user-authored Logic App / policy / template
# definitions) can still be returned. PowerShell 7's ConvertFrom-Json refuses
# such a key, so it is renamed to '_rda_emptykey' before parsing.

# Request one page of a Resource Graph query. Returns a result object instead
# of throwing, because the production $ErrorActionPreference of
# 'SilentlyContinue' suppresses a bare `throw`: { Ok; Content; PageSize;
# Attempts; Error }. Bounded: at most $MaxAttempts transient failures (408,
# 429, 5xx, a request that throws), waiting Retry-After or an exponential
# backoff with jitter between them. Azure does not serve a request sent before
# its Retry-After ends, so the full Retry-After is waited, from one budget of
# $MaxRetryAfterSeconds for the page; a Retry-After longer than what is left
# of it ends the page at once, without sending early.
# 400/401/403/404 and any other non-2xx status fail at once. An answer too
# large for one page (ResponsePayloadTooLarge) is asked for again with half
# the page size, down to one row; the size that was answered is returned, and
# Invoke-AzGraphQuerySafe sets the size of the next page from it.
function Invoke-AzGraphPage
{
    param(
        [Parameter(Mandatory = $true)][string]$Query,
        [Parameter(Mandatory = $true)][string[]]$SubscriptionId,
        [int]$PageSize = 1000,
        [string]$SkipToken,
        [int]$MaxAttempts = 4,
        # The most seconds of Retry-After this page waits in all.
        [int]$MaxRetryAfterSeconds = 600
    )
    $RetryAfterWaited = 0

    $GraphPath = '/providers/Microsoft.ResourceGraph/resources?api-version=2021-03-01'
    $Transient = 0
    $NetworkWaits = 0
    $TimeoutWaits = 0
    $Requests = 0
    $LastError = $null
    # Every transient attempt plus every halving of the page size down to one row.
    $RequestCap = $MaxAttempts + [int][math]::Ceiling([math]::Log([math]::Max($PageSize, 1), 2)) + 1

    for ($Try = 1; $Try -le $RequestCap; $Try++)
    {
        $Options = [ordered]@{ resultFormat = 'objectArray'; '$top' = $PageSize }
        if (-not [string]::IsNullOrEmpty($SkipToken)) { $Options['$skipToken'] = $SkipToken }
        $Body = [ordered]@{ subscriptions = @($SubscriptionId); query = $Query; options = $Options } | ConvertTo-Json -Depth 5 -Compress

        $Requests++
        $Response = $null
        $Thrown = $null
        try { $Response = Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'POST'; Path = $GraphPath; Payload = $Body } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Graph) }
        catch { $Thrown = $_.Exception }

        # A network failure (DNS, a dropped connection, no answer in time) waits for
        # Azure and asks for the same page again; it uses up no attempt. Capped so a
        # page that keeps timing out while Azure answers health checks still ends; a
        # page that only ran out of its time limit is repeated so once.
        $OwnTimeout = $null -ne $Thrown -and (Test-RdaBoundedTimeout -Exception $Thrown)
        if ($null -ne $Thrown -and $NetworkWaits -lt 5 -and -not ($OwnTimeout -and $TimeoutWaits -ge 1) -and (Test-RdaNetworkFailure -Exception $Thrown) -and (Wait-RdaNetworkRecovery -Activity 'a Resource Graph query' -Exception $Thrown))
        {
            $NetworkWaits++
            if ($OwnTimeout) { $TimeoutWaits++ }
            $Requests--
            $Try--
            continue
        }
        # Azure was not reachable for the whole wait: more tries would each wait out
        # their time limit on the same lost network.
        if ($null -ne $Thrown -and (Test-RdaNetworkDown) -and (Test-RdaNetworkFailure -Exception $Thrown))
        {
            return [pscustomobject]@{ Ok = $false; Content = $null; PageSize = $PageSize; Attempts = $Requests; Error = ('request failed: {0}; Azure could not be reached for the whole network wait' -f $Thrown.Message) }
        }

        $RetryAfter = $null
        $Throttled = $false
        if ($null -eq $Thrown -and $null -ne $Response)
        {
            $Status = [int]$Response.StatusCode
            if ($Status -ge 200 -and $Status -lt 300)
            {
                return [pscustomobject]@{ Ok = $true; Content = [string]$Response.Content; PageSize = $PageSize; Attempts = $Requests; Error = $null }
            }

            $Err = Get-AzGraphErrorInfo -Content ([string]$Response.Content)
            $Described = 'HTTP {0} {1}: {2}' -f $Status, $Err.Code, $Err.Message
            if ($Err.Codes -contains 'ResponsePayloadTooLarge')
            {
                if ($PageSize -le 1)
                {
                    return [pscustomobject]@{ Ok = $false; Content = $null; PageSize = $PageSize; Attempts = $Requests; Error = ('the answer is too large even one row per page (ResponsePayloadTooLarge) after {0} attempt(s): {1}' -f $Requests, $Described) }
                }
                $PageSize = [int][math]::Floor($PageSize / 2)
                continue
            }

            $IsTransient = $Status -eq 408 -or $Status -eq 429 -or $Status -ge 500
            if (-not $IsTransient)
            {
                return [pscustomobject]@{ Ok = $false; Content = $null; PageSize = $PageSize; Attempts = $Requests; Error = ('{0} after {1} attempt(s)' -f $Described, $Requests) }
            }
            $LastError = $Described
            $Throttled = $Status -eq 429
            $RetryAfter = Get-AzGraphRetryAfterSeconds -Headers $Response.Headers
        }
        else
        {
            $LastError = if ($null -ne $Thrown) { 'request failed: ' + $Thrown.Message } else { 'request returned no response' }
        }

        $Transient++
        if ($Transient -ge $MaxAttempts) { break }

        if ($null -ne $RetryAfter)
        {
            $Wait = [math]::Max([math]::Ceiling($RetryAfter), 1)
            if ($RetryAfterWaited + $Wait -gt $MaxRetryAfterSeconds)
            {
                return [pscustomobject]@{ Ok = $false; Content = $null; PageSize = $PageSize; Attempts = $Requests; Error = ('{0} after {1} attempt(s); Azure asked to wait {2} s (Retry-After), more than the {3} s left of this page''s wait, so it was not asked again' -f $LastError, $Requests, $Wait, ($MaxRetryAfterSeconds - $RetryAfterWaited)) }
            }
            $RetryAfterWaited += $Wait
        }
        else
        {
            # Exponential backoff (1, 2, 4 ...) plus jitter so a wave of
            # throttled calls does not retry in lockstep; throttled calls wait
            # twice as long.
            $Backoff = [math]::Min([math]::Pow(2, $Transient - 1), 30)
            if ($Throttled) { $Backoff = [math]::Min($Backoff * 2, 60) }
            $Wait = [math]::Round($Backoff + (Get-Random -Minimum 0 -Maximum 1000) / 1000.0, 2)
        }
        Start-Sleep -Seconds $Wait
    }

    return [pscustomobject]@{ Ok = $false; Content = $null; PageSize = $PageSize; Attempts = $Requests; Error = ('{0} after {1} attempt(s)' -f $LastError, $Requests) }
}

# The error code and message of a Resource Graph error answer
# ({ error: { code, message, details: [{ code, message }] } }), and every code
# in it (Codes), so a detail code such as ResponsePayloadTooLarge is seen.
function Get-AzGraphErrorInfo
{
    param([string]$Content)
    $Info = [pscustomobject]@{ Code = 'Unknown'; Message = ''; Codes = @() }
    if ([string]::IsNullOrWhiteSpace($Content)) { return $Info }
    try { $Parsed = ConvertFrom-Json -InputObject $Content -ErrorAction Stop }
    catch { $Info.Message = $Content; return $Info }
    $ErrorNode = $Parsed.error
    if ($null -eq $ErrorNode) { $Info.Message = $Content; return $Info }
    $Codes = [System.Collections.Generic.List[string]]::new()
    $Messages = [System.Collections.Generic.List[string]]::new()
    if ($ErrorNode.code) { $Codes.Add([string]$ErrorNode.code) }
    if ($ErrorNode.message) { $Messages.Add([string]$ErrorNode.message) }
    foreach ($Detail in @($ErrorNode.details))
    {
        if ($null -eq $Detail) { continue }
        if ($Detail.code) { $Codes.Add([string]$Detail.code) }
        if ($Detail.message) { $Messages.Add(('{0}: {1}' -f $Detail.code, $Detail.message)) }
    }
    if ($Codes.Count -gt 0) { $Info.Code = ($Codes -join '/') }
    $Info.Message = ($Messages -join ' | ')
    $Info.Codes = $Codes.ToArray()
    return $Info
}

# Get-RdaRetryAfterSeconds moved to Functions/Common.Functions.ps1 (Global:), so
# the VM size lookup the collectors call can read Retry-After too.

# Seconds Azure asks to wait before a retry, from Retry-After (seconds or an
# HTTP date) or Resource Graph's x-ms-user-quota-resets-after (hh:mm:ss);
# $null when neither is present. Accepts the HttpResponseHeaders of an
# Invoke-AzRestMethod answer or a dictionary.
function Get-AzGraphRetryAfterSeconds
{
    param($Headers)
    if ($null -eq $Headers) { return $null }
    if ($Headers -is [System.Net.Http.Headers.HttpResponseHeaders] -and $null -ne $Headers.RetryAfter)
    {
        if ($null -ne $Headers.RetryAfter.Delta) { return $Headers.RetryAfter.Delta.TotalSeconds }
        if ($null -ne $Headers.RetryAfter.Date) { return [math]::Max(0, ($Headers.RetryAfter.Date - [DateTimeOffset]::UtcNow).TotalSeconds) }
    }
    foreach ($Name in 'Retry-After', 'x-ms-user-quota-resets-after')
    {
        $Value = $null
        if ($Headers -is [System.Collections.IDictionary])
        {
            foreach ($Key in $Headers.Keys) { if ([string]$Key -ieq $Name) { $Value = @($Headers[$Key])[0] } }
        }
        elseif ($Headers -is [System.Net.Http.Headers.HttpHeaders])
        {
            $Values = $null
            if ($Headers.TryGetValues($Name, [ref]$Values)) { $Value = @($Values)[0] }
        }
        if ([string]::IsNullOrWhiteSpace([string]$Value)) { continue }
        $Text = ([string]$Value).Trim()
        $Seconds = 0.0
        if ([double]::TryParse($Text, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$Seconds)) { return $Seconds }
        $Span = [timespan]::Zero
        if ([timespan]::TryParse($Text, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$Span)) { return $Span.TotalSeconds }
        $When = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($Text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$When)) { return [math]::Max(0, ($When - [DateTimeOffset]::UtcNow).TotalSeconds) }
    }
    return $null
}

# Rename every empty-string property KEY ("": ...) in JSON text to
# "_rda_emptykey". JSON strings are matched whole (escapes included), so an
# empty string value, or a "": inside a string, is left alone. When the text
# already holds that name (in any case, since -Lowercase lowercases the text
# afterwards), a numeric suffix is added until the name is unused, so the
# renamed key never collides with a real one and no value is dropped.
function Protect-AzGraphEmptyKey
{
    param([string]$Json)
    if ($Json -notmatch '""\s*:') { return $Json }
    $Sentinel = '_rda_emptykey'
    for ($Suffix = 1; $Json.IndexOf($Sentinel, [System.StringComparison]::OrdinalIgnoreCase) -ge 0; $Suffix++) { $Sentinel = '_rda_emptykey' + $Suffix }
    $Replacement = '"' + $Sentinel + '"'
    return [regex]::Replace($Json, '"(?:[^"\\]|\\.)*"(?=\s*:)', {
            param($Match)
            if ($Match.Value -eq '""') { return $Replacement }
            return $Match.Value
        })
}

# Parse a JSON array of rows (raw text) into PSCustomObjects, rows in order.
function ConvertFrom-AzGraphRowText
{
    param([string]$Json)
    return @(ConvertFrom-Json -InputObject $Json -NoEnumerate -Depth 1024 -ErrorAction Stop)
}

# Parse one Resource Graph answer: { Rows; SkipToken; Truncated; Total }. Total is
# the answer's totalRecords ("Number of total records matching the query":
# https://learn.microsoft.com/en-us/rest/api/azureresourcegraph/resourcegraph/resources/resources),
# or -1 when it gives no whole number of 0 or more. The skip
# token is read from the untouched text (it is case-sensitive). -Lowercase
# lowercases the rows' text with invariant-culture rules before parsing, as
# the az CLI path did to its output; a row whose lowercased text does not
# parse is kept as returned.
function ConvertFrom-AzGraphPage
{
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content, [switch]$Lowercase)

    # Same nesting limit as ConvertFrom-Json (the JsonDocument default is 64).
    $DocumentOptions = [System.Text.Json.JsonDocumentOptions]::new()
    $DocumentOptions.MaxDepth = 1024
    $Document = [System.Text.Json.JsonDocument]::Parse($Content, $DocumentOptions)
    try
    {
        $Root = $Document.RootElement
        if ($Root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { throw 'the answer is not a JSON object' }
        $Element = [System.Text.Json.JsonElement]::new()
        $SkipToken = $null
        if ($Root.TryGetProperty('$skipToken', [ref]$Element) -and $Element.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $SkipToken = $Element.GetString() }
        $Truncated = $false
        if ($Root.TryGetProperty('resultTruncated', [ref]$Element))
        {
            $Truncated = ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::True) -or ($Element.ValueKind -eq [System.Text.Json.JsonValueKind]::String -and $Element.GetString() -ieq 'true')
        }
        $Total = [long]-1
        if ($Root.TryGetProperty('totalRecords', [ref]$Element))
        {
            $TotalRead = [long]0
            if ([long]::TryParse($Element.ToString(), [System.Globalization.NumberStyles]::None, [cultureinfo]::InvariantCulture, [ref]$TotalRead)) { $Total = $TotalRead }
        }
        if (-not $Root.TryGetProperty('data', [ref]$Element) -or $Element.ValueKind -ne [System.Text.Json.JsonValueKind]::Array) { throw 'the answer has no data array' }
        $RowTexts = @(foreach ($Row in $Element.EnumerateArray()) { $Row.GetRawText() })
    }
    finally
    {
        $Document.Dispose()
    }

    $Rows = $null
    $DataText = Protect-AzGraphEmptyKey -Json ('[' + ($RowTexts -join ',') + ']')
    if ($Lowercase)
    {
        try { $Rows = ConvertFrom-AzGraphRowText -Json $DataText.ToLowerInvariant() }
        catch
        {
            $Rows = @(foreach ($RowText in $RowTexts)
                {
                    $Safe = Protect-AzGraphEmptyKey -Json $RowText
                    try { ConvertFrom-Json -InputObject $Safe.ToLowerInvariant() -NoEnumerate -Depth 1024 -ErrorAction Stop }
                    catch { ConvertFrom-Json -InputObject $Safe -NoEnumerate -Depth 1024 -ErrorAction Stop }
                })
        }
    }
    else
    {
        $Rows = ConvertFrom-AzGraphRowText -Json $DataText
    }

    return [pscustomobject]@{ Rows = $Rows; SkipToken = $SkipToken; Truncated = $Truncated; Total = $Total }
}

# Runs a Resource Graph query over the given subscriptions and returns every
# row, in the shape the inventory read from `az graph query`:
# { count; data; skip_token; total_records }, .data holding one PSCustomObject
# per row (none for an empty answer). The subscriptions are always named,
# in batches of at most 1000 (Resource Graph's limit per request); each batch
# is read page by page with the skip token, so the rows come back in the
# query's order within a batch and in batch order across batches. A
# subscription listed twice is queried once; with no subscription no request
# is made. A failure (see Invoke-AzGraphPage) or an answer that cannot be
# parsed throws with the status, the error code and message and the query, so
# the subscription fails loudly (see #22) and never continues with a partial
# or empty page; the throw stops the script even under the production
# 'SilentlyContinue' preference. -Lowercase lowercases each row's text before
# parsing, culture-invariantly (collectors compare against lowercase strings).
# A parse error quotes at most the first 500 characters of the page, and none
# of it with -HideRawOutput (the inventory passes it under -Obfuscate).
# Every page says how many rows the whole query has. When every page of a batch
# gave that number and the rows read are fewer than the lowest or more than the
# highest of them, one warning says so. Nothing else changes: a resource made or
# deleted while the pages are read moves the count too, so the difference does not
# prove a lost row, and an equal number does not prove that none was lost.
function Invoke-AzGraphQuerySafe
{
    param(
        [Parameter(Mandatory = $true)][string]$Query,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowEmptyString()][string[]]$SubscriptionId,
        [switch]$Lowercase,
        [switch]$HideRawOutput,
        [ValidateRange(1, 1000)][int]$PageSize = 1000,
        [ValidateRange(1, 1000)][int]$BatchSize = 1000
    )

    # A throw here must not be suppressed by the caller's preference.
    $ErrorActionPreference = 'Stop'
    # How much of an unparseable page a parse error quotes.
    $RawOutputLimit = 500

    $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $Ids = @($SubscriptionId | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $Seen.Add($_) })

    $All = [System.Collections.Generic.List[object]]::new()
    # Far above any real answer (10 million rows at 1000 a page); stops a
    # service that never stops handing out skip tokens.
    $MaxPages = 10000
    for ($Offset = 0; $Offset -lt $Ids.Count; $Offset += $BatchSize)
    {
        $Batch = @($Ids[$Offset..([math]::Min($Offset + $BatchSize, $Ids.Count) - 1)])
        $Size = $PageSize
        $ReadBefore = $All.Count
        $Totals = [System.Collections.Generic.List[long]]::new()
        $Grew = $false
        $RefusedGrows = 0
        $Token = $null
        $UsedTokens = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        for ($PageNumber = 1; $PageNumber -le $MaxPages; $PageNumber++)
        {
            $Page = Invoke-AzGraphPage -Query $Query -SubscriptionId $Batch -PageSize $Size -SkipToken $Token
            if (-not $Page.Ok)
            {
                throw ("Resource Graph query failed: {0}`nQuery: {1}" -f $Page.Error, $Query)
            }

            # A page that was too large halves the size. The large rows may all be
            # in that one page, so the next page asks for twice the size again, up
            # to the first size, when twice this answer stays under three quarters
            # of the 16 MB an answer may have. Resource Graph takes a new size with
            # a skip token: $top "Overrides the page size when $skipToken property
            # is present."
            # https://learn.microsoft.com/en-us/rest/api/azureresourcegraph/resourcegraph/resources/resources
            # After 3 larger pages that were refused the size stays for the rest of
            # the batch, so the asking for more ends. A refused larger page costs one
            # request, and one more each time its half is refused too.
            if ($Grew -and $Page.PageSize -lt $Size) { $RefusedGrows++ }
            $Size = $Page.PageSize
            $Grew = $Size -lt $PageSize -and $RefusedGrows -lt 3 -and [System.Text.Encoding]::UTF8.GetByteCount([string]$Page.Content) * 2 -le 12MB
            if ($Grew) { $Size = [math]::Min($Size * 2, $PageSize) }

            try { $Parsed = ConvertFrom-AzGraphPage -Content $Page.Content -Lowercase:$Lowercase }
            catch
            {
                # The page goes to the log: only its start, and none of it
                # with -HideRawOutput, since it holds resource names and ids.
                # The JSON parser quotes the text it failed on, so its
                # message is shortened (or replaced by the position) too.
                $Raw = [string]$Page.Content
                $Cause = $_.Exception
                while ($null -ne $Cause.InnerException) { $Cause = $Cause.InnerException }
                if ($HideRawOutput)
                {
                    $Reason = if ($Cause -is [System.Text.Json.JsonException]) { 'invalid JSON at line {0}, byte {1}' -f $Cause.LineNumber, $Cause.BytePositionInLine }
                    elseif ($Cause.Message -like 'the answer *') { $Cause.Message }
                    else { $Cause.GetType().FullName }
                    $RawNote = '(not shown: obfuscated run)'
                }
                else
                {
                    $Reason = [string]$Cause.Message
                    if ($Reason.Length -gt $RawOutputLimit) { $Reason = $Reason.Substring(0, $RawOutputLimit) + '...' }
                    $RawNote = if ($Raw.Length -gt $RawOutputLimit) { '{0}... (first {1} of {2} characters)' -f $Raw.Substring(0, $RawOutputLimit), $RawOutputLimit, $Raw.Length } else { $Raw }
                }
                throw ("Resource Graph returned output that could not be parsed as JSON: {0}`nQuery: {1}`nRaw output: {2}" -f $Reason, $Query, $RawNote)
            }
            foreach ($Row in $Parsed.Rows) { $All.Add($Row) }
            $Totals.Add($Parsed.Total)

            if ([string]::IsNullOrEmpty($Parsed.SkipToken))
            {
                if ($Parsed.Truncated) { throw ("Resource Graph truncated the answer and gave no skip token to read the rest; refusing a partial result.`nQuery: {0}" -f $Query) }
                break
            }
            if (-not $UsedTokens.Add($Parsed.SkipToken)) { throw ("Resource Graph handed back a skip token it had already given; stopping instead of reading the same page forever.`nQuery: {0}" -f $Query) }
            $Token = $Parsed.SkipToken
            if ($PageNumber -eq $MaxPages) { throw ("Resource Graph answer is longer than {0} pages; stopping.`nQuery: {1}" -f $MaxPages, $Query) }
        }

        $Read = $All.Count - $ReadBefore
        $Lowest = [System.Linq.Enumerable]::Min($Totals)
        $Highest = [System.Linq.Enumerable]::Max($Totals)
        if ($Lowest -ge 0 -and ($Read -lt $Lowest -or $Read -gt $Highest))
        {
            $Counted = if ($Lowest -eq $Highest) { [string]$Lowest } else { '{0} to {1}' -f $Lowest, $Highest }
            # A log that cannot be written must not end the read (Stop above).
            try { Write-Log -Message ('Resource Graph counted {0} row(s) for a query and {1} were read. Resources that were made or deleted during the read can be the reason; if not, the report can lack resources, so collect it again.' -f $Counted, $Read) -Severity 'Warning' }
            catch { $null = $_ }
        }
    }

    return [pscustomobject]@{ count = $All.Count; data = $All.ToArray(); skip_token = $null; total_records = $All.Count }
}

# The total of a count probe (`... | summarize count()`) across every row of an
# Invoke-AzGraphQuerySafe result: one row per subscription batch. 0 for none.
# A row that is null, or whose count_ is missing, null or not a whole number of
# 0 or more, ends the function with an error, as a failure in
# Invoke-AzGraphQuerySafe does, instead of being read as 0 (or skipped, which
# counts too few), rounded or added as a negative number. An answer with no
# rows at all is still 0. 'Stop' here for the same reason as there: the
# inventory's SilentlyContinue would otherwise let the function go on past the
# throw.
function Get-AzGraphCount
{
    param([Parameter(Mandatory = $true)]$Result)
    $ErrorActionPreference = 'Stop'
    $Total = [long]0
    # Not `$Rows = if ...`: a statement's output is unrolled, so a lone null
    # row would come out as no rows at all.
    $Rows = @()
    if ($null -ne $Result.data) { $Rows = @($Result.data) }
    foreach ($Row in $Rows)
    {
        if ($null -eq $Row) { throw 'Resource Graph returned a count row that is null.' }
        $HasCount = if ($Row -is [System.Collections.IDictionary]) { $Row.Contains('count_') } else { $null -ne $Row.PSObject.Properties['count_'] }
        $Value = [long]0
        if (-not $HasCount -or $null -eq $Row.count_ -or -not [long]::TryParse([string]$Row.count_, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$Value) -or $Value -lt 0)
        {
            # Only the kind of value goes in the message, never the value.
            $Kind = if (-not $HasCount) { 'missing' } elseif ($null -eq $Row.count_) { 'null' } else { 'a {0}' -f $Row.count_.GetType().Name }
            throw ("Resource Graph returned a count (count_, {0}) that is not a whole number of 0 or more." -f $Kind)
        }
        $Total += $Value
    }
    return $Total
}

# The network resource types the Resource Graph pull leaves out. No collector
# reads them (Tests/SkipNetworkResources.Tests.ps1 fails if one ever does),
# they have no Inventory section, and network costs come from the consumption
# data, which is fetched apart from this pull. They are the bulk of the rows
# and of the memory on a large tenant: a virtual network carries every subnet
# with the ip configuration of every network interface in it.
# This is the one copy of the list. -IncludeNetworkResources turns the skip off.
function Get-RdaNetworkSkipList
{
    return @(
        'microsoft.network/virtualnetworks'
        'microsoft.network/networksecuritygroups'
        'microsoft.network/networkinterfaces'
        'microsoft.network/privateendpoints'
        'microsoft.network/privatednszones'
        'microsoft.network/privatednszones/virtualnetworklinks'
        'microsoft.network/routetables'
        'microsoft.network/networkwatchers'
        'microsoft.network/networkwatchers/flowlogs'
        'microsoft.network/applicationsecuritygroups'
        'microsoft.network/ddosprotectionplans'
        'microsoft.network/ipgroups'
        'microsoft.network/connections'
        'microsoft.network/localnetworkgateways'
        'microsoft.network/firewallpolicies'
        'microsoft.network/networkintentpolicies'
        'microsoft.network/privatelinkservices'
    )
}

# The skipped types as a KQL list: ('a', 'b', ...).
function Get-RdaSkippedNetworkTypeList
{
    return '(' + ((Get-RdaNetworkSkipList | ForEach-Object { "'$_'" }) -join ', ') + ')'
}

# The filter the count query and the page query both carry, so the paging
# stays in step with the count. Empty with -IncludeNetworkResources.
function Get-RdaNetworkSkipFilter
{
    param([switch]$IncludeNetworkResources)
    if ($IncludeNetworkResources) { return '' }
    return ' | where type !in~ ' + (Get-RdaSkippedNetworkTypeList)
}

# The fields of a resource the -Obfuscate token loop of ResourceInventory.ps1
# reads: the id (the name hint and the masked id, which Get-ObfuscatedResourceId
# builds from the id alone), the name (its prod_/nonprod_ prefix), the
# subscription id (the subscription name's token) and the resource group (its
# token). Nothing else, so the rows stay small.
function Get-RdaNetworkTokenField
{
    return @('id', 'name', 'resourceGroup', 'subscriptionId')
}

# The id query for the skipped types under -Obfuscate: the same where clause
# as the pull, the opposite type filter, so the pull and this query together
# hold every row the pull held before the skip; only the token loop's fields,
# sorted by the id in lower case like the pull, so the skip-token paging is
# stable. $Where is the scope's own where clause, without 'resources |'.
function Get-RdaNetworkTokenQuery
{
    param([Parameter(Mandatory = $true)][string]$Where)
    return ('resources | where {0} | where type in~ {1} | project {2} | order by tolower(id) asc' -f $Where, (Get-RdaSkippedNetworkTypeList), ((Get-RdaNetworkTokenField) -join ','))
}

# One cheap query: how many rows of each skipped type the scope holds. It only
# feeds the log, so a failure warns once and returns $null; it never fails the
# run and is never retried here (Invoke-AzGraphQuerySafe has its own capped
# retries). $Where is the scope's own where clause, without 'resources |'.
# $ExcludeSubscriptionId: the subscriptions the access check skipped, whose
# rows the pull drops after it is read, so they are not counted either.
# Returns { Total; ByType } with the types lowercase and summed across
# subscription batches.
function Get-RdaSkippedNetworkCount
{
    param(
        [Parameter(Mandatory = $true)][string]$Where,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$SubscriptionId,
        [AllowEmptyCollection()][string[]]$ExcludeSubscriptionId = @(),
        [switch]$HideRawOutput
    )

    $Query = 'resources | where {0} | where type in~ {1} | summarize count() by type, subscriptionId' -f $Where, (Get-RdaSkippedNetworkTypeList)
    try
    {
        $Result = Invoke-AzGraphQuerySafe -Query $Query -SubscriptionId $SubscriptionId -HideRawOutput:$HideRawOutput
    }
    catch
    {
        # The first line only: the rest repeats the query.
        $Reason = ([string]$_.Exception.Message -split "`r?`n")[0]
        Write-Log -Message ("Could not count the skipped network resources ({0}). The run carries on; the log just leaves the skipped count out." -f $Reason) -Severity 'Warning'
        return $null
    }

    $ByType = [ordered]@{}
    $Total = [long]0
    foreach ($Row in @($Result.data))
    {
        if ($null -eq $Row -or $null -eq $Row.count_ -or [string]::IsNullOrEmpty([string]$Row.type)) { continue }
        if (@($ExcludeSubscriptionId) -contains [string]$Row.subscriptionId) { continue }
        $Type = ([string]$Row.type).ToLowerInvariant()
        if (-not $ByType.Contains($Type)) { $ByType[$Type] = [long]0 }
        $ByType[$Type] += [long]$Row.count_
        $Total += [long]$Row.count_
    }
    return [pscustomobject]@{ Total = $Total; ByType = $ByType }
}

# The resource type an ARM id names, lowercase: the provider namespace after
# the last /providers/, then every type segment (the 1st, 3rd, ... segment
# after it). '.../providers/microsoft.network/privatednszones/z/virtualnetworklinks/l'
# gives 'microsoft.network/privatednszones/virtualnetworklinks'. $null when the
# id names no provider type.
function Get-RdaResourceTypeFromId
{
    param([AllowEmptyString()][AllowNull()][string]$Id)
    if ([string]::IsNullOrEmpty($Id)) { return $null }
    $Lower = $Id.ToLowerInvariant()
    $At = $Lower.LastIndexOf('/providers/', [StringComparison]::Ordinal)
    if ($At -lt 0) { return $null }
    $Parts = @($Lower.Substring($At + '/providers/'.Length).Trim('/') -split '/' | Where-Object { $_ })
    if ($Parts.Count -lt 3) { return $null }
    $Type = [System.Collections.Generic.List[string]]::new()
    $Type.Add($Parts[0])
    for ($i = 1; $i -lt $Parts.Count; $i += 2) { $Type.Add($Parts[$i]) }
    return ($Type -join '/')
}

# The skipped-network count from the id rows of the -Obfuscate id query, which
# already holds every skipped row of the scope: the same { Total; ByType } as
# Get-RdaSkippedNetworkCount, with no extra query. The type comes from the id.
# $ExcludeSubscriptionId: the subscriptions the access check skipped.
function Get-RdaSkippedNetworkCountFromRow
{
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Row,
        [AllowEmptyCollection()][string[]]$ExcludeSubscriptionId = @()
    )
    $ByType = [ordered]@{}
    $Total = [long]0
    foreach ($R in @($Row))
    {
        if ($null -eq $R) { continue }
        if (@($ExcludeSubscriptionId) -contains [string]$R.subscriptionId) { continue }
        $Type = Get-RdaResourceTypeFromId -Id ([string]$R.id)
        if ([string]::IsNullOrEmpty($Type)) { continue }
        if (-not $ByType.Contains($Type)) { $ByType[$Type] = [long]0 }
        $ByType[$Type] += 1
        $Total += 1
    }
    return [pscustomobject]@{ Total = $Total; ByType = $ByType }
}



# Build + write the shareable Diagnostics_*.log that ships INSIDE the per-sub
# report zip. Extracted from ResourceInventory.ps1's packaging section so it can
# run for BOTH obfuscated and default (non-obfuscated) runs - the operator asked
# for a diagnostic log on every run, not just obfuscated ones.
#
# No failure message text is written (see Get-RdaDiagnosticMessage): a line holds
# its collector, its subscription token and the closed-list facts of the error
# object. The subscription is its token in an obfuscated run, '<guid>' otherwise. Written as a HUMAN-READABLE .log (NOT .json) so it is not read
# as report data; the caller adds it to the zip Path array explicitly.
#
# Wrapped in try/catch and returns the written file path on success or $null on
# failure: the diagnostics log is a troubleshooting aid, not the report, so a
# construction/write error must never break packaging of the actual inventory.
# Reads the health globals ($Global:CollectorFailures / $Global:MetricsFailedSubs
# / $Global:ConsumptionFailedSubs) and obfuscation dictionaries directly; the
# per-run scalars (report name, timestamp, version) and the phase-timing table
# are passed in so the function is self-contained and unit-testable.
function Write-RdaShareableDiagnosticsLog
{
    param(
        [string]$DefaultPath,
        [string]$ReportName,
        [string]$RunDateTime,
        [string]$Version,
        $PhaseTimings,
        [switch]$Obfuscated,
        # How many entries each health list held when this run started. The log
        # lists only the entries added after them: under Run-AllSubscriptions.ps1
        # the lists keep the entries of every subscription collected before this
        # one, and this run's dictionaries hold none of their names.
        [int]$CollectorFailuresFrom = 0,
        [int]$MetricsFailedSubsFrom = 0,
        [int]$ConsumptionFailedSubsFrom = 0
    )

    try
    {
        # Subscription GUID -> token, for the entries' subscription label (no failure
        # text is written, so nothing else is looked up). Empty in a default run.
        $DiagSubMap = @{}
        if ($null -ne $Global:ResourceIdDictionary -and $null -ne $Global:ResourceSubscriptionDictionary)
        {
            foreach ($realId in $Global:ResourceIdDictionary.Keys)
            {
                if ($realId -match '(?i)/subscriptions/([^/]+)' -and $Global:ResourceSubscriptionDictionary.ContainsKey($realId) -and -not $DiagSubMap.ContainsKey($Matches[1].ToLowerInvariant()))
                {
                    $DiagSubMap[$Matches[1].ToLowerInvariant()] = $Global:ResourceSubscriptionDictionary[$realId]
                }
            }
        }

        # Phase durations rendered as "Nmin SS sec" (zero-padded seconds), e.g.
        # 245.3s -> "4min 05 sec". Kept as pre-formatted strings so the emit
        # below just prints them.
        $PhaseTimingsText = [ordered]@{}
        if ($null -ne $PhaseTimings)
        {
            foreach ($PhaseName in $PhaseTimings.Keys)
            {
                $PhaseTotalSec = [int][math]::Round(([TimeSpan]$PhaseTimings[$PhaseName]).TotalSeconds)
                $PhaseTimingsText[$PhaseName] = ('{0}min {1:D2} sec' -f [int][math]::Floor($PhaseTotalSec / 60), ($PhaseTotalSec % 60))
            }
        }

        # Health globals. Where-Object { $null -ne $_ } guards the standalone-run
        # case: these are only nil-initialized by the wrapper, so in a direct
        # ResourceInventory.ps1 run they can be $null, and @($null) is a ONE-element
        # array (the single $null) that would otherwise render a phantom "failure"
        # line. Filtering nulls yields a genuine "0" when there were none. Then the
        # entries the lists held before this run (the *From counts) are skipped.
        $CollectorFails = @(@($Global:CollectorFailures) | Where-Object { $null -ne $_ } | Select-Object -Skip $CollectorFailuresFrom)
        $MetricsThisRun = @(@($Global:MetricsFailedSubs) | Where-Object { $null -ne $_ } | Select-Object -Skip $MetricsFailedSubsFrom)
        # Metrics skipped for the sign-in, and metrics left incomplete because Azure
        # Monitor kept failing (Complete = $false), each with its own count.
        $MetricsSkips = @($MetricsThisRun | Where-Object { -not (Test-MetricsIncompleteEntry -Entry $_) })
        # VM size lookups that still failed (Source = 'VmSizes') get their own section.
        $MetricsIncomplete = @(Get-MetricsIncompleteEntries -Entries @($MetricsThisRun | Where-Object { -not (Test-VmSizesIncompleteEntry -Entry $_) }))
        $SizesIncomplete = @(Get-MetricsIncompleteEntries -Entries @($MetricsThisRun | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }))
        $ConsumpSkips = @(@($Global:ConsumptionFailedSubs) | Where-Object { $null -ne $_ } | Select-Object -Skip $ConsumptionFailedSubsFrom)

        $DiagLines = [System.Collections.Generic.List[string]]::new()
        if ($Obfuscated)
        {
            $DiagLines.Add('Resource Discovery for Azure - shareable diagnostics (obfuscated run)')
            $DiagLines.Add('Safe to share: identifiers are obfuscated/masked. Human-readable')
            $DiagLines.Add('troubleshooting log - NOT report data, do not ingest into tables.')
        }
        else
        {
            $DiagLines.Add('Resource Discovery for Azure - diagnostics (default/non-obfuscated run)')
            $DiagLines.Add('NOTE: this bundle is NOT obfuscated - the report itself contains real')
            $DiagLines.Add('identifiers. This log masks GUIDs/emails but treat the whole bundle as')
            $DiagLines.Add('sensitive. Human-readable troubleshooting log - NOT report data, do not')
            $DiagLines.Add('ingest into tables.')
        }
        $DiagLines.Add(('Generated (UTC) : {0}' -f (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)))
        $DiagLines.Add(('Tool version    : {0}' -f [string]$Version))
        $DiagLines.Add('')
        $DiagLines.Add('Phase timings:')
        if ($PhaseTimingsText.Count -gt 0)
        {
            foreach ($PhaseName in $PhaseTimingsText.Keys) { $DiagLines.Add(('  {0}: {1}' -f $PhaseName, $PhaseTimingsText[$PhaseName])) }
        }
        else
        {
            $DiagLines.Add('  (none recorded)')
        }
        $DiagLines.Add('')
        $DiagLines.Add(('Collector failures: {0}' -f $CollectorFails.Count))
        foreach ($cfItem in $CollectorFails)
        {
            # A collector that wrote its rows but could not read some of them after its retries (Incomplete) did
            # not throw: the rows it read are in the inventory file, so it is named partly collected, as the wrapper
            # names it.
            $CfPartly = if ($null -ne $cfItem.PSObject.Properties['Incomplete'] -and $cfItem.Incomplete -eq $true) { ' (partly collected)' } else { '' }
            $DiagLines.Add(('  [sub {0}] {1}{2}: {3}' -f (Get-RdaDiagnosticSubLabel ([string]$cfItem.Id) $DiagSubMap), [string]$cfItem.Module, $CfPartly, (Get-RdaDiagnosticMessage $cfItem)))
        }
        $DiagLines.Add('')
        $DiagLines.Add(('Metrics auth-skipped subscriptions: {0}' -f $MetricsSkips.Count))
        foreach ($msItem in $MetricsSkips)
        {
            $DiagLines.Add(('  [sub {0}] {1}' -f (Get-RdaDiagnosticSubLabel ([string]$msItem.Id) $DiagSubMap), (Get-RdaDiagnosticMessage $msItem)))
        }
        $DiagLines.Add('')
        $DiagLines.Add(('Metrics incomplete subscriptions: {0}' -f $MetricsIncomplete.Count))
        foreach ($miItem in $MetricsIncomplete)
        {
            $DiagLines.Add(('  [sub {0}] {1}' -f (Get-RdaDiagnosticSubLabel ([string]$miItem.Id) $DiagSubMap), (Get-RdaDiagnosticMessage $miItem)))
        }
        $DiagLines.Add('')
        $DiagLines.Add(('Consumption failed/incomplete subscriptions: {0}' -f $ConsumpSkips.Count))
        foreach ($csItem in $ConsumpSkips)
        {
            $DiagLines.Add(('  [sub {0}] {1}' -f (Get-RdaDiagnosticSubLabel ([string]$csItem.Id) $DiagSubMap), (Get-RdaDiagnosticMessage $csItem)))
        }
        # Last, so the five sections before it keep the places a reader of earlier
        # logs expects (ConvertFrom-RdaDiagnosticsText reads both).
        $DiagLines.Add('')
        $DiagLines.Add(('VM sizes incomplete subscriptions: {0}' -f $SizesIncomplete.Count))
        foreach ($siItem in $SizesIncomplete)
        {
            $DiagLines.Add(('  [sub {0}] {1}' -f (Get-RdaDiagnosticSubLabel ([string]$siItem.Id) $DiagSubMap), (Get-RdaDiagnosticMessage $siItem)))
        }

        $DiagnosticsFile = ($DefaultPath + "Diagnostics_" + $ReportName + "_" + $RunDateTime + ".log")
        Write-RdaDataFile -Path $DiagnosticsFile -Text ($DiagLines -join [Environment]::NewLine)
        Write-Log -Message ('Shareable diagnostics log written: {0}' -f (Split-Path -Path $DiagnosticsFile -Leaf)) -Severity 'Info'
        return $DiagnosticsFile
    }
    catch
    {
        Write-Log -Message ('Could not build/write shareable diagnostics log: {0}' -f $_.Exception.Message) -Severity 'Warning'
        return $null
    }
}

# Zips the report files with the same entries Compress-Archive -Path produces
# (same path resolution, entry names and order), but streams each file into a
# NEW archive. Compress-Archive opens its archive in ZipArchiveMode.Update,
# which keeps every entry's uncompressed bytes in memory until the archive is
# closed, so a large set of metrics JSON files can exhaust memory.
# ZipArchiveMode.Create with CreateEntryFromFile copies each file from disk
# into the archive in chunks.
# The archive is built under a temporary name (.rda-<guid>.partial) in the
# destination folder and moved into place only once complete, so a failure
# never leaves a partial zip at the final name. The temporary name does not end
# in .zip, so the wrapper's *.zip sweep of the output folders never picks one
# up. Like Compress-Archive without -Force, an existing destination is an error
# and is left untouched.
function Compress-RdaReportArchive
{
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Path,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$DestinationPath,

        [ValidateSet('Optimal', 'NoCompression', 'Fastest')]
        [string]$CompressionLevel = 'Optimal'
    )

    # Any failure must reach the caller, whatever its own error preference.
    $ErrorActionPreference = 'Stop'
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.ZipFile

    $DestinationPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($DestinationPath)
    if (Test-Path -LiteralPath $DestinationPath -PathType Leaf)
    {
        throw [System.IO.IOException]::new(('The archive file {0} already exists.' -f $DestinationPath))
    }

    $SeenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($Item in $Path)
    {
        if (-not $SeenPaths.Add($Item))
        {
            throw [System.IO.IOException]::new(("The input to the Path parameter contains a duplicate path '{0}'." -f $Item))
        }
    }

    # Wildcards are expanded by Resolve-Path, as in Compress-Archive, so hidden
    # files and matching directories are treated the same way.
    $SourceFiles = [System.Collections.Generic.List[string]]::new()
    $SourceDirs = [System.Collections.Generic.List[string]]::new()
    foreach ($Item in $Path)
    {
        foreach ($Resolved in @(Resolve-Path -Path $Item -ErrorAction Stop))
        {
            $FullPath = $Resolved.ProviderPath
            if (-not ([System.IO.File]::Exists($FullPath) -or [System.IO.Directory]::Exists($FullPath)))
            {
                throw [System.IO.IOException]::new(("The path '{0}' either does not exist or is not a valid file system path." -f $FullPath))
            }
            if (Test-Path -LiteralPath $FullPath -PathType Leaf) { $SourceFiles.Add($FullPath) } else { $SourceDirs.Add($FullPath) }
        }
    }

    # Directory contents come first, named relative to the directory's parent
    # exactly as Compress-Archive 1.2 names them, with empty folders as their
    # own entries; then the files, by file name.
    $Entries = [System.Collections.Generic.List[object]]::new()
    foreach ($SourceDir in $SourceDirs)
    {
        $ParentPath = ([System.IO.DirectoryInfo]::new($SourceDir)).Parent.FullName
        $Prefix = if ($ParentPath.Length -eq 3) { $ParentPath } else { $ParentPath + [System.IO.Path]::DirectorySeparatorChar }
        # -ErrorAction Stop: a folder it cannot list stops the zip, as in Compress-Archive,
        # so a zip is never made without that folder's files.
        foreach ($Child in @(Get-ChildItem -LiteralPath $SourceDir -Recurse -ErrorAction Stop))
        {
            $IsDirectory = $Child -is [System.IO.DirectoryInfo]
            if ($IsDirectory -and $Child.GetFiles().Count -ne 0) { continue }
            $ChildPath = if ($IsDirectory) { $Child.FullName + [System.IO.Path]::DirectorySeparatorChar } else { $Child.FullName }
            $Index = $ChildPath.IndexOf($Prefix, [System.StringComparison]::OrdinalIgnoreCase)
            $RelativePath = $ChildPath.Replace($ChildPath.Substring($Index, $Prefix.Length), '').Trim()
            $Entries.Add([pscustomobject]@{
                    Source      = $Child.FullName
                    Name        = $RelativePath.Replace([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
                    IsDirectory = $IsDirectory
                })
        }
    }
    foreach ($SourceFile in $SourceFiles)
    {
        $Entries.Add([pscustomobject]@{ Source = $SourceFile; Name = [System.IO.Path]::GetFileName($SourceFile); IsDirectory = $false })
    }

    $Level = [System.IO.Compression.CompressionLevel]$CompressionLevel
    # The temporary name has a fixed length (45 characters) that does not
    # depend on the destination name, so any final name the file system
    # accepts also works here.
    $TempName = '.rda-{0}.partial' -f [guid]::NewGuid().ToString('N')
    $TempPath = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($DestinationPath), $TempName)
    $ArchiveStream = $null
    $Archive = $null
    $Moved = $false
    try
    {
        $ArchiveStream = [System.IO.File]::Open($TempPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $Archive = [System.IO.Compression.ZipArchive]::new($ArchiveStream, [System.IO.Compression.ZipArchiveMode]::Create, $false)

        foreach ($Entry in $Entries)
        {
            if ($Entry.IsDirectory)
            {
                $null = $Archive.CreateEntry($Entry.Name, $Level)
            }
            else
            {
                $null = [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($Archive, $Entry.Source, $Entry.Name, $Level)
            }
        }

        # Disposing the archive writes the central directory.
        $Archive.Dispose()
        $ArchiveStream.Dispose()

        # As with Compress-Archive, an archive with no entries is not kept.
        if ($Entries.Count -gt 0)
        {
            [System.IO.File]::Move($TempPath, $DestinationPath)
            # The last step that may fail: from here on nothing may fail the call.
            $Moved = $true
        }
    }
    finally
    {
        # Closing twice is harmless after success. After a failure the partial
        # archive is deleted, so an error while closing it must not replace the
        # original error.
        foreach ($Disposable in @($Archive, $ArchiveStream))
        {
            if ($null -eq $Disposable) { continue }
            try { $Disposable.Dispose() } catch { Write-Verbose ('Closing the partial archive failed: {0}' -f $_.Exception.Message) }
        }
        # After the move there is no temporary file to remove. Before it, a failed clean-up
        # only warns, so it never replaces the original error.
        if (-not $Moved)
        {
            try
            {
                if (Test-Path -LiteralPath $TempPath)
                {
                    Remove-Item -LiteralPath $TempPath -Force -ErrorAction SilentlyContinue
                    if (Test-Path -LiteralPath $TempPath) { Write-Warning ("Compress-RdaReportArchive: could not remove the temporary file '{0}'; delete it by hand." -f $TempPath) }
                }
            }
            catch
            {
                Write-Warning ("Compress-RdaReportArchive: could not check or remove the temporary file '{0}': {1}; delete it by hand if it is there." -f $TempPath, $_.Exception.Message)
            }
        }
    }
}

# Get-UsageAggregates gives Marketplace usage at most as bare rows, with a meter ID
# and no category, offer, plan or tags, so Claude and other partner models come
# from the Microsoft.Consumption/marketplaces API. Claude consumption-unit records
# name their model and token type only in their tags. $null for a record without a
# meter id, unless -AllowNoMeterId is given: its row then has an empty MeterId, and
# a MeterName that ends where the meter id goes (Complete-MarketplaceWaitingRow).
function ConvertTo-MarketplaceConsumptionRow
{
    param(
        [Parameter(Mandatory)] $Record,
        [hashtable] $DeploymentSkus = @{},
        [switch] $Obfuscate,
        [switch] $AllowNoMeterId
    )

    $Properties = $Record.properties
    $MeterId = [string]$Properties.meterId
    if ([string]::IsNullOrWhiteSpace($MeterId))
    {
        if (-not $AllowNoMeterId.IsPresent) { return $null }
        $MeterId = ''
    }

    $Tags = [ordered]@{}
    if ($null -ne $Record.tags)
    {
        foreach ($Tag in $Record.tags.psobject.Properties)
        {
            if (-not $Obfuscate.IsPresent -or $Tag.Name -in @('model', 'usage_type'))
            {
                $Tags[$Tag.Name] = [string]$Tag.Value
            }
        }
    }

    $ResourceId = [string]$Properties.instanceId
    $DeploymentSku = ''
    $Deployment = if ($null -ne $Record.tags) { $Record.tags.deployment } else { $null }
    if (-not [string]::IsNullOrEmpty($ResourceId) -and -not [string]::IsNullOrEmpty($Deployment))
    {
        $Key = ('{0}/deployments/{1}' -f $ResourceId, $Deployment).ToLowerInvariant()
        if ($DeploymentSkus.ContainsKey($Key)) { $DeploymentSku = $DeploymentSkus[$Key] }
    }

    # ConvertFrom-Json turns the ISO times of the API into [datetime]
    # values. Write them as the usage rows of the CSV do, in the invariant
    # culture, so the text does not follow the time pattern of the host.
    $UsageStart = $Properties.usageStart
    $UsageEnd = $Properties.usageEnd
    if ($UsageStart -is [datetime]) { $UsageStart = $UsageStart.ToString('M/d/yyyy h:mm:ss tt', [cultureinfo]::InvariantCulture) }
    if ($UsageEnd -is [datetime]) { $UsageEnd = $UsageEnd.ToString('M/d/yyyy h:mm:ss tt', [cultureinfo]::InvariantCulture) }

    $OfferName = [string]$Properties.offerName
    $InstanceData = [PSCustomObject]@{
        'Microsoft.Resources' = [PSCustomObject]@{
            ResourceUri    = $ResourceId
            Location       = ''
            additionalInfo = [PSCustomObject]@{}
        }
    }

    [PSCustomObject]@{
        InstanceData       = $InstanceData | ConvertTo-Json -Compress -Depth 5
        MeterCategory      = 'SaaS'
        MeterId            = $MeterId
        MeterName          = ('{0} - {1} - {2}' -f $OfferName, $Properties.planName, $MeterId)
        MeterRegion        = ''
        MeterSubCategory   = $OfferName
        Quantity           = $Properties.consumedQuantity
        Unit               = [string]$Properties.unitOfMeasure
        UsageStartTime     = $UsageStart
        UsageEndTime       = $UsageEnd
        ResourceId         = $ResourceId
        ResourceLocation   = ''
        ConsumptionMeter   = ''
        ReservationId      = ''
        ReservationOrderId = ''
        Tags               = if ($Tags.Count -gt 0) { $Tags | ConvertTo-Json -Compress } else { '' }
        DeploymentSku      = $DeploymentSku
    }
}

# One GET of $Path through Invoke-AzRestMethod, on the Resource Manager endpoint
# of the Azure context, with the time limit of its $TimeoutKind
# (Invoke-RdaBoundedCommand). A network failure waits for Azure
# (Wait-RdaNetworkRecovery) and sends the same GET again, at most 5 times and
# without using an attempt; a GET that only ran out of its time limit waits so
# once. An answer of 408, 429 or 5xx, and a failure with no answer that a retry
# can change (Get-ConsumptionErrorKind), is asked again, at most $MaxAttempts
# times in all: after the Retry-After Azure gives, waited in full from one
# budget of $MaxRetryAfterSeconds, else after 2, 4, 8 s. Returns the last
# answer, whatever its status: one outside 2xx once a retry cannot change it,
# its retries are spent, or its Retry-After is more than the budget has left.
# Throws a failure that brought no answer once it is not retried. Once the
# network wait has given up in this run (Test-RdaNetworkDown), nothing is sent.
function Invoke-ArmBoundedGet
{
    param(
        [Parameter(Mandatory)] [string] $Path,
        [ValidateSet('Graph', 'Consumption')] [string] $TimeoutKind = 'Graph',
        [string] $Activity = 'an Azure call',
        [int] $MaxAttempts = 4,
        [int] $MaxRetryAfterSeconds = 600
    )

    $Attempt = 0
    $NetworkWaits = 0
    $TimeoutWaits = 0
    $RetryAfterWaited = 0
    while ($true)
    {
        if (Test-RdaNetworkDown) { throw [System.InvalidOperationException]::new('Not sent: Azure could not be reached for the whole network wait earlier in this run.') }
        $Attempt++
        $Response = $null
        try
        {
            $Response = Invoke-RdaBoundedCommand -CommandName 'Invoke-AzRestMethod' -Parameters @{ Method = 'GET'; Path = $Path } -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind $TimeoutKind)
        }
        catch
        {
            $Failure = $_.Exception
            if (Test-RdaNetworkFailure -Exception $Failure)
            {
                $OwnTimeout = Test-RdaBoundedTimeout -Exception $Failure
                if ($NetworkWaits -lt 5 -and -not ($OwnTimeout -and $TimeoutWaits -ge 1) -and (Wait-RdaNetworkRecovery -Activity $Activity -Exception $Failure))
                {
                    $NetworkWaits++
                    if ($OwnTimeout) { $TimeoutWaits++ }
                    $Attempt--
                    continue
                }
                # Azure was not reachable for the whole wait: another try would wait out
                # its time limit on the same lost network.
                if (Test-RdaNetworkDown) { throw $Failure }
            }
            if ($Attempt -ge $MaxAttempts -or (Get-ConsumptionErrorKind -Exception $Failure) -ne 'Transient') { throw $Failure }
            Start-Sleep -Seconds ([int][math]::Pow(2, $Attempt))
            continue
        }

        $Status = [int]$Response.StatusCode
        if (-not ($Status -eq 408 -or $Status -eq 429 -or $Status -ge 500) -or $Attempt -ge $MaxAttempts) { return $Response }
        # Read only when there, so Set-StrictMode allows an answer without headers.
        $RetryAfter = Get-AzGraphRetryAfterSeconds -Headers $(if ($null -ne $Response.PSObject.Properties['Headers']) { $Response.Headers })
        if ($null -ne $RetryAfter)
        {
            # Azure does not serve a request sent before its Retry-After ends.
            $Wait = [int][math]::Max([math]::Ceiling($RetryAfter), 1)
            if ($RetryAfterWaited + $Wait -gt $MaxRetryAfterSeconds) { return $Response }
            $RetryAfterWaited += $Wait
        }
        else
        {
            $Wait = [int][math]::Pow(2, $Attempt)
        }
        Start-Sleep -Seconds $Wait
    }
}

# Puts back the text of each tag value of $Body, an answer of an Azure list, that
# ConvertFrom-Json turned into a [datetime]: a tag is text, and written from a date it
# would have another form than the tag has. $Content is the text of the answer.
# (ConvertFrom-Json -DateKind String needs PowerShell 7.5.)
function Restore-ArmTagText
{
    param($Body, [string] $Content)

    if ($null -eq $Body -or $null -eq $Body.PSObject.Properties['value']) { return }
    $Items = @($Body.value)
    $Dated = @(for ($At = 0; $At -lt $Items.Count; $At++)
        {
            if ($null -eq $Items[$At] -or $null -eq $Items[$At].PSObject.Properties['tags'] -or $null -eq $Items[$At].tags) { continue }
            if (@($Items[$At].tags.PSObject.Properties | Where-Object { $_.Value -is [datetime] }).Count -gt 0) { $At }
        })
    if ($Dated.Count -eq 0) { return }

    $Document = [System.Text.Json.JsonDocument]::Parse($Content)
    try
    {
        $List = @(foreach ($Part in $Document.RootElement.EnumerateObject()) { if ($Part.Name -eq 'value') { foreach ($Item in $Part.Value.EnumerateArray()) { $Item } } })
        foreach ($At in $Dated)
        {
            foreach ($Part in $List[$At].EnumerateObject())
            {
                if ($Part.Name -ne 'tags') { continue }
                foreach ($Tag in $Part.Value.EnumerateObject())
                {
                    $Known = $Items[$At].tags.PSObject.Properties[$Tag.Name]
                    if ($null -ne $Known -and $Known.Value -is [datetime]) { $Known.Value = $Tag.Value.GetString() }
                }
            }
        }
    }
    finally
    {
        $Document.Dispose()
    }
}

# Every page of the Azure list at $Path ({ value; nextLink }), each one read by
# Invoke-ArmBoundedGet. A 204 answer (no content) is a list with no items. Any
# other answer than 200 or 204 throws an HttpRequestException that carries its
# HTTP status (New-ConsumptionHttpException, so on PowerShell 7.0 too), with the
# Azure error codes of its body in Data['RdaArmErrorCodes']
# (Get-AzGraphErrorInfo). Only the path and query of nextLink are followed, on
# the Resource Manager endpoint of the Azure context like every other call
# here, so the token never goes to a host named in the answer. It throws on a
# nextLink that is not an absolute http(s) URL with a path (one starting with
# '//' names a host), on one that names a page already read (the list would
# never end), and when the list offers more than $MaxPages pages. With -Failed (a
# table) that HttpRequestException is not thrown: it is put there as Error, and what
# is returned is not the list. PowerShell writes each error that leaves a function into
# a running transcript, caught or not, also one the caller then finds to be no failure.
function Invoke-ArmGetAllPages
{
    param(
        [Parameter(Mandatory)] [string] $Path,
        [ValidateSet('Graph', 'Consumption')] [string] $TimeoutKind = 'Graph',
        [string] $Activity = 'an Azure list',
        [int] $MaxPages = 10000,
        [hashtable] $Failed
    )

    $Records = [System.Collections.Generic.List[object]]::new()
    $Asked = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $null = $Asked.Add($Path)
    $Target = $Path
    for ($Page = 1; $true; $Page++)
    {
        $Response = Invoke-ArmBoundedGet -Path $Target -TimeoutKind $TimeoutKind -Activity $Activity
        $Status = [int]$Response.StatusCode
        if ($Status -eq 204) { break }
        if ($Status -ne 200)
        {
            $Failure = New-ConsumptionHttpException -Message ("GET {0} returned HTTP {1}: {2}" -f $Target, $Response.StatusCode, $Response.Content) -Status $Status
            $Failure.Data['RdaArmErrorCodes'] = @((Get-AzGraphErrorInfo -Content ([string]$Response.Content)).Codes)
            if ($null -ne $Failed) { $Failed['Error'] = $Failure; break }
            throw $Failure
        }

        $Body = $Response.Content | ConvertFrom-Json -Depth 50
        Restore-ArmTagText -Body $Body -Content ([string]$Response.Content)
        foreach ($Item in @($Body.value)) { if ($null -ne $Item) { $Records.Add($Item) } }
        # A last page has no nextLink; read it so Set-StrictMode allows that.
        $Next = if ($null -ne $Body -and $null -ne $Body.PSObject.Properties['nextLink']) { [string]$Body.nextLink } else { '' }
        if ([string]::IsNullOrEmpty($Next)) { break }
        $NextUri = $null
        if (-not [uri]::TryCreate($Next, [System.UriKind]::Absolute, [ref]$NextUri) -or $NextUri.Scheme -notin @('https', 'http') -or $NextUri.AbsolutePath -notmatch '^/[^/]')
        {
            throw ("GET {0}: the answer's next-page link is not a valid URL, so the rest of the list was not read" -f $Target)
        }
        if ($Page -ge $MaxPages)
        {
            throw ("GET {0}: the list has more than {1:N0} pages; the pages after them were not read" -f $Path, $MaxPages)
        }
        $Target = $NextUri.PathAndQuery
        if (-not $Asked.Add($Target))
        {
            throw ("GET {0}: the answer's next-page link names a page already read, so the list would never end; the rest of it was not read" -f $Path)
        }
    }

    return , $Records
}

# True for the resource ID of a Foundry account,
# /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.CognitiveServices/accounts/<name>,
# compared without case. Only such a resource has the region and model
# deployments Get-FoundryAccountDetails reads; the instanceId of a Marketplace
# record can name any resource.
function Test-FoundryAccountId
{
    param([string] $ResourceId)

    return $ResourceId -match '^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.CognitiveServices/accounts/[^/]+$'
}

function Get-FoundryAccountDetails
{
    param([string[]] $AccountIds)

    $Details = @{ DeploymentSkus = @{}; Locations = @{} }
    foreach ($AccountId in @($AccountIds | Where-Object { -not [string]::IsNullOrEmpty($_) } | Sort-Object -Unique))
    {
        try
        {
            $Account = Invoke-ArmBoundedGet -Path ('{0}?api-version=2024-10-01' -f $AccountId) -Activity 'the read of a Foundry account for Marketplace usage'
            if ($Account.StatusCode -eq 200)
            {
                $Details.Locations[$AccountId.ToLowerInvariant()] = [string]($Account.Content | ConvertFrom-Json -Depth 20).location
            }

            foreach ($Deployment in (Invoke-ArmGetAllPages -Path ('{0}/deployments?api-version=2024-10-01' -f $AccountId) -Activity 'the read of a Foundry account for Marketplace usage'))
            {
                $Details.DeploymentSkus[('{0}/deployments/{1}' -f $AccountId, $Deployment.name).ToLowerInvariant()] = [string]$Deployment.sku.name
            }
        }
        catch
        {
            Write-Log -Message ("Marketplace consumption: could not read the Foundry account {0}, so its region or deployment types can be left blank: {1}" -f $AccountId, $_.Exception.Message) -Severity 'Warning'
        }
    }

    return $Details
}

# True when a failed Marketplace read ($Exception, from Invoke-ArmGetAllPages)
# is the answer Azure gives for a subscription whose offer the
# Microsoft.Consumption/marketplaces API does not serve. The API serves EA and
# WebDirect subscriptions
# (https://learn.microsoft.com/en-us/azure/role-based-access-control/permissions/management-and-governance)
# and, of the others, Enterprise Agreement, MSDN, pay-as-you-go and Visual
# Studio ones
# (https://learn.microsoft.com/en-us/azure/cost-management-billing/automate/migrate-consumption-marketplaces-api),
# so not, for example, a Microsoft Customer Agreement or CSP subscription.
# Microsoft shows no answer the API gives such a subscription. Its Cost
# Management error codes for an offer it does not support are
# SubscriptionTypeNotSupported and DisallowedOperation
# (https://learn.microsoft.com/en-us/azure/cost-management-billing/costs/cost-management-error-codes),
# so only an HTTP 4xx answer (not 408 or 429) whose error code, or the code of
# one of its details, is one of those counts. Every other failure is a failed
# read.
function Test-MarketplaceOfferUnsupported
{
    param([object] $Exception)

    $Status = Get-ConsumptionErrorStatusCode -Exception $Exception
    if ($null -eq $Status -or $Status -lt 400 -or $Status -ge 500 -or $Status -eq 408 -or $Status -eq 429) { return $false }
    if ($Exception -isnot [System.Exception] -or -not $Exception.Data.Contains('RdaArmErrorCodes')) { return $false }
    foreach ($Code in @($Exception.Data['RdaArmErrorCodes']))
    {
        if ([string]$Code -in (Get-MarketplaceUnsupportedOfferCode)) { return $true }
    }
    return $false
}

# The Marketplace usage of one subscription for the window $Start to $End, as
# consumption rows. $Outcome, when given, is filled with how the read ended:
# Read is 'Ok'; 'Unsupported' for a subscription whose offer has no
# Marketplace usage API (Test-MarketplaceOfferUnsupported, or a refusal and a billing
# agreement without the list, Get-MarketplaceUnlistedPlan), with two Info lines and
# Plan, that agreement's name or '';
# or 'Failed' with the failure's Message and its Facts (Get-RdaErrorFacts), with
# one Warning line. Either of the last two returns no rows; so does a failure
# while the rows are built. A -ResourceGroup run keeps a record by the test the
# usage rows are kept by (Test-ConsumptionResourceUriInResourceGroup), and only
# the Foundry accounts of the records kept are read (Test-FoundryAccountId).
# Each row also carries RawResourceId and UsageDay (Get-ConsumptionUsageDay),
# which are not written to the file. After a good read $Outcome also has
# RecordsRead, the number of records kept; PlanCharges, how many of them are
# monthly plan charges (isRecurringCharge, no meter id), which have no usage;
# Estimated, how many Azure marks as an estimate (isEstimated: it can change); and
# Waiting, the rows of the other records without a meter id, which are not
# returned: they are written for their usage rows (New-MarketplaceMatcher).
# https://learn.microsoft.com/en-us/rest/api/consumption/marketplaces/list
function Get-MarketplaceConsumptionRows
{
    param(
        [Parameter(Mandatory)] [string] $SubscriptionId,
        [string] $SubscriptionName,
        [Parameter(Mandatory)] [datetime] $Start,
        [Parameter(Mandatory)] [datetime] $End,
        [hashtable] $Outcome = @{}
    )

    $Outcome['Read'] = 'Ok'
    $Failed = @{}
    try
    {
        # In the invariant culture, so the dates are the Gregorian ones the API
        # takes whatever the culture of the host.
        $Filter = [uri]::EscapeDataString([string]::Format([cultureinfo]::InvariantCulture, "properties/usageStart ge '{0:yyyy-MM-ddTHH:mm:ssZ}' and properties/usageEnd le '{1:yyyy-MM-ddTHH:mm:ssZ}'", $Start, $End))
        $Records = Invoke-ArmGetAllPages -Path ("/subscriptions/{0}/providers/Microsoft.Consumption/marketplaces?api-version=2024-08-01&`$filter={1}" -f $SubscriptionId, $Filter) -TimeoutKind 'Consumption' -Activity ('the Marketplace usage read of {0}' -f $SubscriptionName) -Failed $Failed
        if ($null -ne $Failed['Error']) { throw $Failed['Error'] }

        $Kept = [System.Collections.Generic.List[object]]::new()
        foreach ($Record in $Records)
        {
            if (-not [string]::IsNullOrEmpty($ResourceGroup) -and -not (Test-ConsumptionResourceUriInResourceGroup -ResourceUri ([string]$Record.properties.instanceId) -ResourceGroup $ResourceGroup))
            {
                continue
            }
            $Kept.Add($Record)
        }

        $Accounts = Get-FoundryAccountDetails -AccountIds @($Kept | ForEach-Object { [string]$_.properties.instanceId } | Where-Object { Test-FoundryAccountId -ResourceId $_ })
        $Rows = [System.Collections.Generic.List[object]]::new()
        $Waiting = [System.Collections.Generic.List[object]]::new()
        $PlanCharges = 0
        foreach ($Record in $Kept)
        {
            $NoMeterId = [string]::IsNullOrWhiteSpace([string]$Record.properties.meterId)
            if ($NoMeterId -and $Record.properties.isRecurringCharge -eq $true)
            {
                $PlanCharges++
                continue
            }
            $Row = ConvertTo-MarketplaceConsumptionRow -Record $Record -DeploymentSkus $Accounts.DeploymentSkus -Obfuscate:$Obfuscate.IsPresent -AllowNoMeterId
            if ($null -eq $Row) { continue }

            $Row | Add-Member -MemberType NoteProperty -Name RawResourceId -Value $Row.ResourceId
            $Row | Add-Member -MemberType NoteProperty -Name UsageDay -Value (Get-ConsumptionUsageDay -Value $Record.properties.usageStart)
            $Location = $Accounts.Locations[[string]$Row.ResourceId.ToLowerInvariant()]
            if (-not [string]::IsNullOrEmpty($Location))
            {
                $Row.ResourceLocation = $Location
                $Instance = $Row.InstanceData | ConvertFrom-Json
                $Instance.'Microsoft.Resources'.Location = $Location
                $Row.InstanceData = $Instance | ConvertTo-Json -Compress -Depth 5
            }

            # Masked when its usage row is found (Complete-MarketplaceWaitingRow), so
            # a record that is not written adds no name to the dictionary.
            if ($NoMeterId)
            {
                $Waiting.Add($Row)
                continue
            }

            Protect-MarketplaceConsumptionRow -Row $Row
            $Rows.Add($Row)
        }
    }
    catch
    {
        $Failure = $_
        $Status = Get-ConsumptionErrorStatusCode -Exception $Failure.Exception
        $Plan = ''
        $Unsupported = Test-MarketplaceOfferUnsupported -Exception $Failure.Exception
        if (-not $Unsupported -and $null -ne $Status -and (Test-MarketplacePlanOpen -Status $Status -Codes @($Failure.Exception.Data['RdaArmErrorCodes'])))
        {
            try
            {
                $Plan = Get-MarketplaceUnlistedPlan -Response (Invoke-ArmBoundedGet -Path (Get-BillingAgreementPath -SubscriptionId $SubscriptionId) -TimeoutKind 'Consumption' -Activity ('the read of the billing agreement of {0}' -f $SubscriptionName))
            }
            catch
            {
                Write-Verbose ('Billing agreement of {0}: no answer ({1}).' -f $SubscriptionId, $_.Exception.GetType().Name)
            }
            $Unsupported = $Plan -ne ''
        }
        if ($Unsupported)
        {
            $Outcome['Read'] = 'Unsupported'
            $Outcome['Plan'] = $Plan
            Write-Log -Message ("Marketplace consumption: the offer of {0} has no Marketplace usage API (Azure answered HTTP {1}), so it has no Marketplace rows; this is not a failed read." -f $SubscriptionName, $Status) -Severity 'Info'
            Write-Log -Message ("Marketplace consumption: Microsoft gives no Marketplace usage list for the plan of {0}{1}, so its Marketplace usage is not in the file." -f $SubscriptionName, $(if ($Plan) { ' ({0})' -f $Plan })) -Severity 'Info'
            return , [System.Collections.Generic.List[object]]::new()
        }
        $Outcome['Read'] = 'Failed'
        $Outcome['Message'] = [string]$Failure.Exception.Message
        $Outcome['Facts'] = Get-RdaErrorFacts $Failure
        Write-Log -Message ("Marketplace consumption: could not read Marketplace usage for '{0}', so Claude and other Marketplace models are missing from its consumption: {1}" -f $SubscriptionName, $Failure.Exception.Message) -Severity 'Warning'
        return , [System.Collections.Generic.List[object]]::new()
    }

    $Outcome['RecordsRead'] = $Kept.Count
    $Outcome['PlanCharges'] = $PlanCharges
    $Outcome['Estimated'] = @($Kept | Where-Object { $_.properties.isEstimated -eq $true }).Count
    $Outcome['Waiting'] = $Waiting
    Write-Log -Message ("Marketplace records found: {0}..." -f $Kept.Count) -Severity 'Info'
    return , $Rows
}

# Masks the resource id of the Marketplace row $Row in a -Obfuscate run, through
# the run's dictionary; the row is left as it is in a plain run and when it has no
# id.
function Protect-MarketplaceConsumptionRow
{
    param([Parameter(Mandatory)] $Row)

    if (-not $Obfuscate.IsPresent -or [string]::IsNullOrEmpty($Row.ResourceId)) { return }

    $RawUri = $Row.ResourceId
    if (-not $ResourceIdDictionary.ContainsKey($RawUri))
    {
        $ResourceIdDictionary[$RawUri] = Get-ObfuscatedResourceId -ResourceId $RawUri
    }
    $Row.ResourceId = $ResourceIdDictionary[$RawUri]
    $Instance = $Row.InstanceData | ConvertFrom-Json
    $Instance.'Microsoft.Resources'.ResourceUri = $Row.ResourceId
    $Row.InstanceData = $Instance | ConvertTo-Json -Compress -Depth 5
}

# The UTC day, as yyyy-MM-dd, that the usage time $Value starts on: a
# [datetime] of kind Local is turned to UTC first, and one of kind Utc or
# Unspecified is taken as it is. Text is read in the invariant culture, as UTC
# unless it names its offset. '' when $Value is not a time.
function Get-ConsumptionUsageDay
{
    param($Value)

    $Time = $null
    if ($Value -is [datetime])
    {
        $Time = $Value
    }
    elseif ($Value -is [string] -and -not [string]::IsNullOrWhiteSpace($Value))
    {
        $Parsed = [datetime]::MinValue
        $Styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ([datetime]::TryParse($Value, [cultureinfo]::InvariantCulture, $Styles, [ref]$Parsed)) { $Time = $Parsed }
    }
    if ($null -eq $Time) { return '' }
    if ($Time.Kind -eq [System.DateTimeKind]::Local) { $Time = $Time.ToUniversalTime() }
    elseif ($Time.Kind -eq [System.DateTimeKind]::Unspecified -and $Time.TimeOfDay -ne [timespan]::Zero)
    {
        # Usage is asked for by the day, and such a row starts at midnight UTC. A time
        # with no zone that is midnight UTC only as a local time of the host is one.
        $AsLocal = [datetime]::SpecifyKind($Time, [System.DateTimeKind]::Local).ToUniversalTime()
        if ($AsLocal.TimeOfDay -eq [timespan]::Zero) { $Time = $AsLocal }
    }
    return $Time.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
}

# The key that ties a bare usage row (no MeterCategory) to the Marketplace row
# of the same resource, meter and usage day (Get-ConsumptionUsageDay), so the
# usage is not counted twice; a bare row of a day the Marketplace answer has no
# row for is kept.
function Get-MarketplaceUsageKey
{
    param([string] $ResourceId, [string] $MeterId, [string] $Day = '')

    return ('{0}|{1}|{2}' -f $ResourceId, $MeterId, $Day).ToLowerInvariant()
}

# The amount $Value as text to compare by: the number to 15 digits, so the same
# amount gives the same text whether it came as a [decimal], a [double], a whole
# number or text. '' when $Value is not a number.
function Get-MarketplaceAmountText
{
    param($Value)

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) { return '' }
    $Number = $Value -as [double]
    if ($null -eq $Number) { return '' }
    return $Number.ToString('G15', [cultureinfo]::InvariantCulture)
}

# What the usage pages are matched against: the Marketplace rows with a meter id
# ($Rows) and the rows of the records Azure sent without one ($Waiting).
# A waiting row takes its meter id from a bare usage row (no MeterCategory) of the
# same resource, UTC day and amount, and is written for it; each waiting row
# and each bare row is used once. Waiting rows with the same resource, day and
# amount that differ in anything else that is written, such as the plan, are matched
# only when the whole pull has as many bare rows for them, all of one meter: then each
# is written once whichever row it takes. Else nothing tells which of them a bare row is.
#   UsageKeys      the keys (Get-MarketplaceUsageKey) of the rows with a meter id
#   WaitingRows    the waiting rows by resource, day and amount
#   MixedKeys      the keys of WaitingRows whose rows differ, such as in their plan
#   WaitingGroups  each resource and day that has a record without a meter id
#   MeteredRows    in those groups, the rows with a meter id by key and amount
#   KeptKeys       in those groups, the usage keys that have both a bare row and a row
#                  with a meter id: their usage is what the bare rows hold
#   BareGroups     those groups that have a bare row that stays in the file
#   LeftOutKeys    in the other groups, the usage keys that have a bare row that was left out,
#                  each with the quantity of these rows
#   PlanMeters     for each offer and plan, its meter ids and the usage days they are seen on
function New-MarketplaceMatcher
{
    param([object[]] $Rows, [object[]] $Waiting)

    $Matcher = @{
        UsageKeys     = [System.Collections.Generic.HashSet[string]]::new()
        WaitingRows   = @{}
        MixedKeys     = [System.Collections.Generic.HashSet[string]]::new()
        WaitingGroups = [System.Collections.Generic.HashSet[string]]::new()
        MeteredRows   = @{}
        KeptKeys      = [System.Collections.Generic.HashSet[string]]::new()
        BareGroups    = [System.Collections.Generic.HashSet[string]]::new()
        LeftOutKeys   = @{}
        PlanMeters    = @{}
    }

    foreach ($Row in $Waiting)
    {
        if ([string]::IsNullOrEmpty($Row.RawResourceId) -or [string]::IsNullOrEmpty($Row.UsageDay)) { continue }
        $Group = Get-MarketplaceUsageKey -ResourceId $Row.RawResourceId -Day $Row.UsageDay
        $null = $Matcher.WaitingGroups.Add($Group)
        $Amount = Get-MarketplaceAmountText -Value $Row.Quantity
        if ($Amount -eq '') { continue }
        $Key = '{0}|{1}' -f $Group, $Amount
        if (-not $Matcher.WaitingRows.ContainsKey($Key)) { $Matcher.WaitingRows[$Key] = [System.Collections.Generic.Queue[object]]::new() }
        $Matcher.WaitingRows[$Key].Enqueue($Row)
    }
    foreach ($Key in @($Matcher.WaitingRows.Keys))
    {
        $Written = @($Matcher.WaitingRows[$Key] | ForEach-Object { $_ | Select-Object -Property * -ExcludeProperty Quantity, UsageStartTime, UsageEndTime, InstanceData, ResourceId, RawResourceId | ConvertTo-Json -Compress })
        if (@($Written | Select-Object -Unique).Count -gt 1) { $null = $Matcher.MixedKeys.Add($Key) }
    }

    foreach ($Row in $Rows)
    {
        $UsageKey = Get-MarketplaceUsageKey -ResourceId $Row.RawResourceId -MeterId $Row.MeterId -Day $Row.UsageDay
        $null = $Matcher.UsageKeys.Add($UsageKey)
        if ($Matcher.WaitingGroups.Count -gt 0) { Add-MarketplacePlanMeter -Matcher $Matcher -Row $Row }
        if (-not $Matcher.WaitingGroups.Contains((Get-MarketplaceUsageKey -ResourceId $Row.RawResourceId -Day $Row.UsageDay))) { continue }
        $Key = '{0}|{1}' -f $UsageKey, (Get-MarketplaceAmountText -Value $Row.Quantity)
        if (-not $Matcher.MeteredRows.ContainsKey($Key)) { $Matcher.MeteredRows[$Key] = [System.Collections.Generic.Queue[object]]::new() }
        $Matcher.MeteredRows[$Key].Enqueue($Row)
    }

    return $Matcher
}

# What becomes of one bare usage row. Keep: it is written with its page. Neither Keep nor
# Held: a Marketplace row with a meter id covers it. Held: a waiting row may be written
# for it, so the caller holds it until the last usage page is read; what the caller fills
# in is UsageRow, Location, BareRow (the row as it is written if no waiting row takes it)
# and Instance (the object of its InstanceData).
# A row with a meter id covers every bare row of its resource, meter and day, except
# in a group that also has records without a meter id: there it covers one bare row
# of the same amount, so the bare row of a waiting record is not left out for it.
function Select-MarketplaceMatch
{
    param(
        [Parameter(Mandatory)] [hashtable] $Matcher,
        [string] $ResourceId,
        [string] $MeterId,
        [string] $Day,
        $Quantity
    )

    $UsageKey = Get-MarketplaceUsageKey -ResourceId $ResourceId -MeterId $MeterId -Day $Day
    $Covered = $Matcher.UsageKeys.Contains($UsageKey)
    $Group = Get-MarketplaceUsageKey -ResourceId $ResourceId -Day $Day
    if (-not $Matcher.WaitingGroups.Contains($Group))
    {
        if ($Covered) { $Matcher.LeftOutKeys[$UsageKey] = [decimal]$Matcher.LeftOutKeys[$UsageKey] + [decimal]($Quantity -as [decimal]) }
        return [pscustomobject]@{ Keep = -not $Covered; Held = $null }
    }

    # The usage of this key is what its bare rows hold, whatever becomes of this one.
    if ($Covered) { $null = $Matcher.KeptKeys.Add($UsageKey) }
    $Amount = Get-MarketplaceAmountText -Value $Quantity
    $Metered = $Matcher.MeteredRows['{0}|{1}' -f $UsageKey, $Amount]
    if ($null -ne $Metered -and $Metered.Count -gt 0)
    {
        $Metered.Dequeue() | Add-Member -MemberType NoteProperty -Name BareRowLeftOut -Value $true
        return [pscustomobject]@{ Keep = $false; Held = $null }
    }
    $Key = '{0}|{1}' -f $Group, $Amount
    $Waiting = $Matcher.WaitingRows[$Key]
    if ($null -ne $Waiting -and $Waiting.Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($MeterId))
    {
        return [pscustomobject]@{ Keep = $false; Held = [pscustomobject]@{ Key = $Key; Group = $Group; MeterId = $MeterId; UsageRow = $null; Location = $null; BareRow = $null; Instance = $null; Row = $null } }
    }
    $null = $Matcher.BareGroups.Add($Group)
    return [pscustomobject]@{ Keep = $true; Held = $null }
}

# Matches the held bare rows $Held (Select-MarketplaceMatch) with the waiting rows, all at
# once, and returns what to write: Rows, in the order of $Held, each the waiting row for
# its bare row or the bare row itself; and Matched, how many are waiting rows.
# When Azure sent more bare rows of one resource, day and amount than there are waiting
# rows, and they name different meters, the rows of the meter that the plan has on another
# day of this bill are taken first, if only one of the meters is one; else the first rows.
# -Partial: more bare rows may come (or were not read), so no count of them is final and
# waiting rows that differ (MixedKeys) are not matched, not in a later call either.
function Resolve-MarketplaceHeldRow
{
    param([Parameter(Mandatory)] [hashtable] $Matcher, [object[]] $Held, [switch] $Partial)

    if ($Partial.IsPresent) { foreach ($Key in $Matcher.MixedKeys) { $Matcher.WaitingRows.Remove($Key) } }
    $Groups = [ordered]@{}
    foreach ($One in $Held)
    {
        if (-not $Groups.Contains($One.Key)) { $Groups[$One.Key] = [System.Collections.Generic.List[object]]::new() }
        $Groups[$One.Key].Add($One)
    }
    # First the rows that leave no choice of a meter: they tell which meter a plan has.
    $Turns = @($Groups.Keys | Where-Object { @($Groups[$_].MeterId | Select-Object -Unique).Count -eq 1 }) + @($Groups.Keys | Where-Object { @($Groups[$_].MeterId | Select-Object -Unique).Count -gt 1 })
    $Matched = 0
    foreach ($Key in $Turns)
    {
        $Waiting = $Matcher.WaitingRows[$Key]
        $Candidates = @($Groups[$Key])
        if ($null -eq $Waiting -or $Waiting.Count -eq 0) { continue }
        $Plan = Get-MarketplacePlanText -Row $Waiting.Peek()
        $Day = $Waiting.Peek().UsageDay
        $Meters = @($Candidates.MeterId | Select-Object -Unique)
        if ($Matcher.MixedKeys.Contains($Key) -and ($Meters.Count -gt 1 -or $Candidates.Count -ne $Waiting.Count)) { continue }
        if ($Meters.Count -gt 1 -and $Candidates.Count -gt $Waiting.Count)
        {
            $Known = $Matcher.PlanMeters[$Plan]
            $Fitting = @($Meters | Where-Object { $null -ne $Known -and $Known.ContainsKey($_) -and @($Known[$_] | Where-Object { $_ -cne $Day }).Count -gt 0 })
            if ($Fitting.Count -eq 1) { $Candidates = @($Candidates | Where-Object { $_.MeterId -eq $Fitting[0] }) + @($Candidates | Where-Object { $_.MeterId -ne $Fitting[0] }) }
        }
        foreach ($One in $Candidates)
        {
            if ($Waiting.Count -eq 0) { break }
            $One.Row = $Waiting.Dequeue()
            Complete-MarketplaceWaitingRow -Row $One.Row -UsageRow $One.UsageRow -Location $One.Location
            Add-MarketplacePlanMeter -Matcher $Matcher -Row $One.Row
            $Matched++
        }
    }

    $Rows = @(foreach ($One in $Held)
        {
            if ($null -ne $One.Row) { $One.Row; continue }
            $null = $Matcher.BareGroups.Add($One.Group)
            if ($Obfuscate.IsPresent) { Protect-RdaUsageRow -Row $One.BareRow -InstanceObject $One.Instance }
            $One.BareRow.InstanceData = $One.Instance | ConvertTo-Json -Compress
            $One.BareRow
        })
    return [pscustomobject]@{ Rows = $Rows; Matched = $Matched }
}

# The offer and plan of the Marketplace row $Row: its MeterName without the meter id at
# its end.
function Get-MarketplacePlanText
{
    param([Parameter(Mandatory)] $Row)

    $Name = [string]$Row.MeterName
    return $Name.Substring(0, [math]::Max(0, $Name.Length - ([string]$Row.MeterId).Length))
}

# Notes in PlanMeters that the plan of $Row has the meter of $Row on its usage day.
function Add-MarketplacePlanMeter
{
    param([Parameter(Mandatory)] [hashtable] $Matcher, [Parameter(Mandatory)] $Row)

    $Plan = Get-MarketplacePlanText -Row $Row
    if (-not $Matcher.PlanMeters.ContainsKey($Plan)) { $Matcher.PlanMeters[$Plan] = @{} }
    if (-not $Matcher.PlanMeters[$Plan].ContainsKey([string]$Row.MeterId)) { $Matcher.PlanMeters[$Plan][[string]$Row.MeterId] = [System.Collections.Generic.HashSet[string]]::new() }
    $null = $Matcher.PlanMeters[$Plan][[string]$Row.MeterId].Add([string]$Row.UsageDay)
}

# Fills the waiting row $Row from $UsageRow, the bare usage row it is written for:
# its meter id, its quantity and its times, so the file holds the values
# Azure gave there; and its region ($Location) when the account gave none. Then
# masks it in a -Obfuscate run.
function Complete-MarketplaceWaitingRow
{
    param(
        [Parameter(Mandatory)] $Row,
        [Parameter(Mandatory)] $UsageRow,
        [string] $Location
    )

    $Row.MeterId = [string]$UsageRow.MeterId
    $Row.MeterName += $Row.MeterId
    $Row.Quantity = $UsageRow.Quantity
    foreach ($Column in 'UsageStartTime', 'UsageEndTime')
    {
        $Time = $UsageRow.$Column
        # Written as every usage row of the CSV is: the invariant culture, no time-zone
        # conversion.
        $Row.$Column = if ($Time -is [datetime]) { $Time.ToString('M/d/yyyy h:mm:ss tt', [cultureinfo]::InvariantCulture) } else { $Time }
    }
    if ([string]::IsNullOrEmpty($Row.ResourceLocation) -and -not [string]::IsNullOrEmpty($Location))
    {
        $Row.ResourceLocation = $Location
        $Instance = $Row.InstanceData | ConvertFrom-Json
        $Instance.'Microsoft.Resources'.Location = $Location
        $Row.InstanceData = $Instance | ConvertTo-Json -Compress -Depth 5
    }
    Protect-MarketplaceConsumptionRow -Row $Row
}

# The rows with a meter id to write after the last usage page: all of $Rows, except
# one that found no bare row of its amount while the pages have another bare row of
# its key (KeptKeys), as the file then holds the usage of that key without it.
# With -Stopped, after a pull that stopped part-way: only the rows for which a bare row
# was left out of the pages read, as the file holds that usage in no other form.
function Get-MarketplaceRowsToWrite
{
    param([Parameter(Mandatory)] [hashtable] $Matcher, [object[]] $Rows, [switch] $Stopped)

    if ($Stopped.IsPresent)
    {
        return @(foreach ($Row in $Rows)
            {
                if ($null -ne $Row.PSObject.Properties['BareRowLeftOut'] -or
                    $Matcher.LeftOutKeys.Contains((Get-MarketplaceUsageKey -ResourceId $Row.RawResourceId -MeterId $Row.MeterId -Day $Row.UsageDay))) { $Row }
            })
    }

    $Left = @($Matcher.MeteredRows.Values | ForEach-Object { $_ })
    return @(foreach ($Row in $Rows)
        {
            if ($Matcher.KeptKeys.Count -gt 0 -and
                $Matcher.KeptKeys.Contains((Get-MarketplaceUsageKey -ResourceId $Row.RawResourceId -MeterId $Row.MeterId -Day $Row.UsageDay)) -and
                @($Left | Where-Object { [object]::ReferenceEquals($_, $Row) }).Count -gt 0) { continue }
            $Row
        })
}

# What the bare rows left out for the rows with a meter id $Rows (LeftOutKeys) hold on top of
# them, once the usage pages are read: '' when it is nothing, else how many resources and days
# have it, and how much by meter. A row with a meter id that holds more than its bare rows is as
# it should be: the window can have only a part of a day.
function Get-MarketplaceUsageOverText
{
    param([Parameter(Mandatory)] [hashtable] $Matcher, [object[]] $Rows)

    $Held = @{}
    $Meters = @{}
    foreach ($Row in $Rows)
    {
        $Key = Get-MarketplaceUsageKey -ResourceId $Row.RawResourceId -MeterId $Row.MeterId -Day $Row.UsageDay
        $Held[$Key] = [decimal]$Held[$Key] + (ConvertTo-RdaDecimal ($Row.Quantity -as [decimal]))
        $Meters[$Key] = [string]$Row.MeterId
    }
    $Pairs = 0
    $Over = @{}
    foreach ($Key in $Matcher.LeftOutKeys.Keys)
    {
        $Rest = $Matcher.LeftOutKeys[$Key] - $Held[$Key]
        if ($Rest -le [math]::Abs($Held[$Key]) * 1e-9) { continue }
        $Pairs++
        $Over[$Meters[$Key]] = [decimal]$Over[$Meters[$Key]] + $Rest
    }
    if ($Pairs -eq 0) { return '' }
    return '{0} resource and day pair(s), {1}' -f $Pairs, (@($Over.Keys | Sort-Object | ForEach-Object { '{0} of meter {1}' -f (Get-MarketplaceAmountText -Value $Over[$_]), $_ }) -join ', ')
}

# The records that found no usage row, once the usage pages are read, by what is true
# of them: the waiting rows still without a meter id and the rows of $Rows that are
# not in $Written (Get-MarketplaceRowsToWrite, in the order of $Rows).
#   LastDay   of $LastDay (yyyy-MM-dd), the last day of the window
#   NoRow     of an earlier day, with no bare usage row of their resource and day left:
#             Azure sent none, or other records took each one
#   OtherRow  of an earlier day, with a bare row of their resource and day that stays
# One that names no resource or no day is in none of the three.
function Get-MarketplaceUnmatchedCount
{
    param([Parameter(Mandatory)] [hashtable] $Matcher, [object[]] $Waiting, [object[]] $Rows, [object[]] $Written, [string] $LastDay)

    $Unmatched = [System.Collections.Generic.List[object]]::new()
    foreach ($Row in $Waiting) { if ([string]::IsNullOrEmpty($Row.MeterId)) { $Unmatched.Add($Row) } }
    $Next = 0
    foreach ($Row in $Rows)
    {
        if ($Next -lt @($Written).Count -and [object]::ReferenceEquals($Row, $Written[$Next])) { $Next++ } else { $Unmatched.Add($Row) }
    }

    $Count = @{ LastDay = 0; NoRow = 0; OtherRow = 0 }
    foreach ($Row in $Unmatched)
    {
        if ([string]::IsNullOrEmpty($Row.RawResourceId) -or [string]::IsNullOrEmpty($Row.UsageDay)) { continue }
        if ($Row.UsageDay -ceq $LastDay) { $Count.LastDay++ }
        elseif ($Matcher.BareGroups.Contains((Get-MarketplaceUsageKey -ResourceId $Row.RawResourceId -Day $Row.UsageDay))) { $Count.OtherRow++ }
        else { $Count.NoRow++ }
    }
    return $Count
}

# The line on what became of the $Read Marketplace records of $Name: how many were
# written and why the others were not, with $Unmatched (Get-MarketplaceUnmatchedCount)
# for those with no matching usage row. With -Stopped, how many were written when the
# usage pull stopped. Ends with how many are an estimate ($Estimated), when some are.
function Get-MarketplaceUsageSummary
{
    param([string] $Name, [int] $Read, [int] $Written, [int] $PlanCharges, [hashtable] $Unmatched = @{}, [switch] $Stopped, [int] $Estimated)

    $Text = 'Marketplace usage of {0}: {1} record(s) read, {2} written' -f $Name, $Read, $Written
    $Estimate = if ($Estimated -gt 0) { ' Azure marks {0} of these records as an estimate, which can still change.' -f $Estimated } else { '' }
    if ($Stopped.IsPresent) { return ($Text + ' before the usage pull stopped.' + $Estimate) }
    $NotWritten = $Read - $Written
    if ($NotWritten -le 0) { return ($Text + '.' + $Estimate) }
    $NoMatch = $NotWritten - $PlanCharges
    $Text += ', {0} not written: {1} monthly plan charge(s), {2} with no matching usage row.' -f $NotWritten, $PlanCharges, $NoMatch
    if ($NoMatch -le 0) { return ($Text + $Estimate) }
    if ($Unmatched.LastDay -eq $NoMatch) { return ($Text + ' This is normal on the last day, when the usage rows can hold only part of the day: a usage row Azure sent for such a record stays in the file as it came.' + $Estimate) }
    if ($Unmatched.LastDay -gt 0) { $Text += ' {0} of the last day: this is normal, as the usage rows can hold only part of that day, and a usage row Azure sent for such a record stays in the file as it came.' -f $Unmatched.LastDay }
    if ($Unmatched.NoRow -gt 0) { $Text += ' {0} of an earlier day with no usage row left for it, so that usage is not in the file.' -f $Unmatched.NoRow }
    if ($Unmatched.OtherRow -gt 0) { $Text += ' {0} of an earlier day for which Azure sent usage rows of the same resource, but none that can be matched: those rows stay in the file as they came.' -f $Unmatched.OtherRow }
    return ($Text + $Estimate)
}

# One usage page of the subscription $Subscription: Get-UsageAggregates with $Parameters,
# in the time limit of a usage page (Invoke-RdaBoundedCommand). Throws what the call
# throws once it is not asked again. With -RetryOnce it is asked again once at most, by
# the same rule. With -Failed (a table) no error of the call is thrown, for a caller that
# goes on without the page: the last one is put there as Error. A page with
# no usage is an answer with no row: the cmdlet gives an answer object for each HTTP 200 and
# an error for any other status
# (https://github.com/Azure/azure-sdk-for-net/blob/6fe785ef9f703b5133eb4d40b360c4c62cf1e697/src/ResourceManagement/Commerce/UsageAggregates/Generated/UsageAggregationManagementClient.cs),
# so nothing at all is no answer, and the page is asked for again.
function Read-ConsumptionUsagePage
{
    param(
        [Parameter(Mandatory)] $Subscription,
        [Parameter(Mandatory)] [hashtable] $Parameters,
        [bool] $UsageTakesProfile,
        [string] $Activity = 'a usage page',
        [switch] $RetryOnce,
        [hashtable] $Failed
    )

    # Each page is read in this subscription's context, checked here and
    # handed to the call (-DefaultProfile): a switch given up earlier is
    # left running (Invoke-RdaBoundedCommand) and, should it still land, would
    # move the process's context, and a page read in another subscription's
    # context would be written under this one. On a mismatch the pull stops,
    # and the subscription's usage is incomplete.
    $PageContext = try { Get-AzContext -ErrorAction Stop } catch { $null }
    $PageSubscription = if ($null -ne $PageContext -and $null -ne $PageContext.PSObject.Properties['Subscription'] -and $null -ne $PageContext.Subscription) { [string]$PageContext.Subscription.Id } else { '' }
    if ($PageSubscription -ne [string]$Subscription.Id)
    {
        throw [System.InvalidOperationException]::new(('the Azure context is on subscription {0}, not this one, so no usage page was read in it' -f $(if ($PageSubscription) { $PageSubscription } else { '(none)' })))
    }
    if ($UsageTakesProfile) { $Parameters.DefaultProfile = $PageContext }

    $ConsumptionMaxRetries = if ($RetryOnce) { 1 } else { 3 }
    $ConsumptionAttempt = 0
    $ConsumptionAsked = 0
    # Waits for the network that ended well, for this page; capped so a page that
    # times out while Azure answers health checks still ends in the retries below.
    $ConsumptionNetworkWaits = 0
    $ConsumptionTimeoutWaits = 0
    while ($true)
    {
        try
        {
            if ($null -ne $Failed) { $Failed.Clear() }
            $Page = Invoke-RdaBoundedCommand -CommandName 'Get-UsageAggregates' -Parameters $Parameters -TimeoutSeconds (Get-RdaCallTimeoutSeconds -Kind Consumption) -Failed $Failed
            # Thrown and caught in this function, so the rules below are the same for both forms.
            if ($null -ne $Failed -and $null -ne $Failed['Error']) { throw $Failed['Error'] }
            if ($null -eq $Page) { throw 'Azure gave back nothing' }
            # The library reads a quantity as a [double] and gives it as a [decimal].
            foreach ($Row in $Page.UsageAggregations.Properties)
            {
                if ($null -ne $Row -and $Row.Quantity -is [decimal]) { $Row.Quantity = ConvertTo-RdaDecimal $Row.Quantity }
            }
            return $Page
        }
        catch
        {
            $ConsumptionAsked++
            if ($null -ne $Failed) { $Failed['Error'] = $_ }
            if ($RetryOnce -and $ConsumptionAsked -gt 1) { if ($null -ne $Failed) { return }; throw }
            # A network failure (DNS, a dropped connection, a page that did not answer in
            # time) waits for Azure and asks for the same page with the same token again:
            # it uses up no attempt, and the page is written once, after it is read.
            # A page that only ran out of its time limit (no DNS or connection error) is
            # repeated so once: a slow answer does not prove the network was down.
            $OwnTimeout = Test-RdaBoundedTimeout -Exception $_.Exception
            $NetworkFailure = Test-RdaNetworkFailure -Exception $_.Exception
            if ($ConsumptionNetworkWaits -lt 5 -and -not ($OwnTimeout -and $ConsumptionTimeoutWaits -ge 1) -and $NetworkFailure -and (Wait-RdaNetworkRecovery -Activity $Activity -Exception $_.Exception))
            {
                $ConsumptionNetworkWaits++
                if ($OwnTimeout) { $ConsumptionTimeoutWaits++ }
                continue
            }
            # Azure was not reachable for the whole wait: more tries of this page would
            # each wait out their time limit on the same lost network.
            if ($NetworkFailure -and (Test-RdaNetworkDown)) { if ($null -ne $Failed) { return }; throw }
            $ConsumptionAttempt++
            # Retried unless a retry cannot change the outcome, as the up-front
            # check retries (Invoke-ConsumptionCallWithRetry): a refusal (401, 403,
            # access denied), a sign-in that cannot be used, a bad request (400) or
            # not found (404) fails the same way again. Any other failure, including one not recognised, is retried.
            if ($ConsumptionAttempt -gt $ConsumptionMaxRetries -or (Get-ConsumptionErrorKind -Exception $_.Exception) -ne 'Transient') { if ($null -ne $Failed) { return }; throw }
            $ConsumptionBackoffSeconds = [int][math]::Pow(2, $ConsumptionAttempt)
            Write-Log -Message ("Consumption page query failed for {0} (attempt {1}/{2}): {3}. Retrying in {4}s..." -f $Subscription.Name, $ConsumptionAttempt, $ConsumptionMaxRetries, $_.Exception.Message, $ConsumptionBackoffSeconds) -Severity 'Warning'
            Start-Sleep -Seconds $ConsumptionBackoffSeconds
        }
    }
}

# The sums of usage rows, one for each row Azure can give for them: meter, usage time and
# instance text. Azure adds the usage of one of these up by usage day inside the window
# asked for, so usage reported on two days can be one row of a long window and two rows of
# its days, with the same sum. $Sums has the first 16 bytes of the key's SHA-256 for each,
# so the size of an instance text does not count. Full: more than $Most of them, so none is
# kept. Broken: a row that cannot be added was read. Such sums prove nothing. -CountRows:
# Rows has how many rows each of them was read from, and Plain what each is without the rest
# of its instance text (Get-ConsumptionPlainKey).
function New-ConsumptionRowSum
{
    param([int] $Most = 1000000, [switch] $CountRows)
    return [pscustomobject]@{ Sums = [System.Collections.Generic.Dictionary[guid, decimal]]::new(); Rows = $(if ($CountRows) { [System.Collections.Generic.Dictionary[guid, int]]::new() }); Plain = $(if ($CountRows) { [System.Collections.Generic.Dictionary[guid, string]]::new() }); Most = $Most; Full = $false; Broken = $false }
}

# A usage row by its meter and usage time ($Head) and its resource id, in lower case. The rest
# of an instance text, such as a tag, can change in a day, and Azure can write an id in
# another letter case. A row that names no resource is known by its whole instance text.
function Get-ConsumptionPlainKey
{
    param([string] $Head, [string] $InstanceData)

    $Uri = Get-ConsumptionRowResourceUri -InstanceData $InstanceData
    if ([string]::IsNullOrEmpty($Uri)) { return $Head + '|' + $InstanceData }
    return $Head + '|' + $Uri.ToLowerInvariant()
}

# The plain keys of the rows of $RowSum (made with -CountRows) that are usage: a sum of zero
# is none, and Azure can leave such a row out of a longer window.
function Get-ConsumptionUsagePlainKey
{
    param([Parameter(Mandatory)] $RowSum)

    $Plain = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($Key in $RowSum.Sums.Keys) { if ($RowSum.Sums[$Key] -ne 0) { $null = $Plain.Add($RowSum.Plain[$Key]) } }
    return , $Plain
}

# What a pull is to bring of the reported day $RowSum (made with -CountRows).
#   Wanted  the keys of its rows, but for a sum of zero, that the pull has not brought
#           (Add-ConsumptionRowSum)
#   Heads   the meters and usage times of these rows
#   Seen    the plain keys of the rows of the pull with one of these meters and usage times
function New-ConsumptionAwaitedRow
{
    param([Parameter(Mandatory)] $RowSum)

    $Awaited = [pscustomobject]@{ Wanted = [System.Collections.Generic.HashSet[guid]]::new(); Heads = [System.Collections.Generic.HashSet[string]]::new(); Seen = [System.Collections.Generic.HashSet[string]]::new() }
    foreach ($Key in $RowSum.Sums.Keys)
    {
        if ($RowSum.Sums[$Key] -eq 0) { continue }
        $null = $Awaited.Wanted.Add($Key)
        $null = $Awaited.Heads.Add(($RowSum.Plain[$Key].Split('|', 4)[0..2] -join '|'))
    }
    return $Awaited
}

# Adds the usage rows $Rows, as Azure sent them, to $RowSum, and takes them out of
# $Awaited (New-ConsumptionAwaitedRow).
function Add-ConsumptionRowSum
{
    param([Parameter(Mandatory)] $RowSum, $Rows, $Awaited)

    $Waits = $null -ne $Awaited -and $Awaited.Wanted.Count -gt 0
    if ($RowSum.Full -and -not $Waits) { return }
    $Hash = [System.Security.Cryptography.SHA256]::Create()
    $Half = [byte[]]::new(16)
    foreach ($Row in $Rows)
    {
        if ($null -eq $Row) { continue }
        $Quantity = $Row.Quantity -as [decimal]
        if ($null -eq $Row.Quantity -or $null -eq $Quantity -or $Row.UsageStartTime -isnot [datetime] -or $Row.UsageEndTime -isnot [datetime]) { $RowSum.Broken = $true; continue }
        $Head = '{0}|{1}|{2}' -f ([string]$Row.MeterId).ToLowerInvariant(), $Row.UsageStartTime.Ticks, $Row.UsageEndTime.Ticks
        $Text = $Head + '|' + [string]$Row.InstanceData
        [System.Array]::Copy($Hash.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)), $Half, 16)
        $Key = [guid]::new($Half)
        if ($Waits -and $Awaited.Heads.Contains($Head))
        {
            $null = $Awaited.Wanted.Remove($Key)
            $null = $Awaited.Seen.Add((Get-ConsumptionPlainKey -Head $Head -InstanceData $Row.InstanceData))
        }
        if ($RowSum.Full) { continue }
        $Sum = [decimal]0
        $null = $RowSum.Sums.TryGetValue($Key, [ref]$Sum)
        $RowSum.Sums[$Key] = $Sum + $Quantity
        if ($null -ne $RowSum.Rows)
        {
            $Count = 0
            $null = $RowSum.Rows.TryGetValue($Key, [ref]$Count)
            $RowSum.Rows[$Key] = $Count + 1
            if ($Count -eq 0) { $RowSum.Plain[$Key] = Get-ConsumptionPlainKey -Head $Head -InstanceData $Row.InstanceData }
        }
        if ($RowSum.Sums.Count -gt $RowSum.Most)
        {
            $RowSum.Full = $true
            $RowSum.Sums = [System.Collections.Generic.Dictionary[guid, decimal]]::new()
            if (-not $Waits) { break }
        }
    }
    $Hash.Dispose()
}

# How many sums of $Left and $Right are not the same: in one of the two only, or apart by
# more than one part in 1,000,000,000 (Azure rounds the parts of a sum, so the last digits
# can differ). A refund is held against its own size. Zero is the same as zero only.
function Compare-ConsumptionRowSum
{
    param([Parameter(Mandatory)] $Left, [Parameter(Mandatory)] $Right)

    $Apart = 0
    foreach ($Key in $Left.Sums.Keys)
    {
        $Other = [decimal]0
        if (-not $Right.Sums.TryGetValue($Key, [ref]$Other)) { $Apart++; continue }
        $One = $Left.Sums[$Key]
        if ($One -ne $Other -and [math]::Abs($One - $Other) / [math]::Max([math]::Abs($One), [math]::Abs($Other)) -gt 1e-9) { $Apart++ }
    }
    foreach ($Key in $Right.Sums.Keys) { if (-not $Left.Sums.ContainsKey($Key)) { $Apart++ } }
    return $Apart
}

# The usage of the reported days from $Start to $End, each day read on its own: a window of
# one day has its own pages and its own end, so it does not end where a longer one does.
# "callers can query every hour and deterministically get all the usage events recorded in
# the billing system in the previous hour, and then keep shifting the reported DateTime
# parameters forward"
# (https://learn.microsoft.com/en-us/previous-versions/azure/reference/mt219001(v=azure.100)).
# Settled is $true only when every day ends on a page that is not full, with no next-page
# marker sent twice, below $MaxPages pages in all. Else Reason says why not, and the days
# after that one are not read. RowSum has the rows read (Add-ConsumptionRowSum), with -CountRows
# as New-ConsumptionRowSum gives it. -RetryOnce: each page is asked
# for again once at most, and Reason has no text of the error. Never throws.
function Read-ConsumptionDay
{
    param(
        [Parameter(Mandatory)] $Subscription,
        [Parameter(Mandatory)] [datetime] $Start,
        [Parameter(Mandatory)] [datetime] $End,
        [bool] $UsageTakesProfile,
        [int] $MaxPages = 10000,
        [int] $FullPageRows = 1000,
        [switch] $CountRows,
        [switch] $RetryOnce
    )

    $Read = [pscustomobject]@{ Settled = $false; Reason = ''; RowSum = New-ConsumptionRowSum -CountRows:$CountRows; Days = 0 }
    $Pages = 0
    $Failed = @{}
    for ($Day = $Start; $Day -lt $End; $Day = $Day.AddDays(1))
    {
        $DayText = $Day.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        $Seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $PageFull = $false
        $Marker = $null
        do
        {
            if ($Pages -ge $MaxPages) { $Read.Reason = 'the days have more than {0:N0} pages' -f $MaxPages; return $Read }
            $Pages++
            try
            {
                $Parameters = @{ ReportedStartTime = $Day; ReportedEndTime = $Day.AddDays(1); AggregationGranularity = 'Daily'; ShowDetails = $true; ContinuationToken = $Marker }
                $Data = Read-ConsumptionUsagePage -Subscription $Subscription -Parameters $Parameters -UsageTakesProfile $UsageTakesProfile -Activity ('consumption page {0} of {1}, reported on {2}' -f $Pages, $Subscription.Name, $DayText) -RetryOnce:$RetryOnce -Failed $Failed
                if ($null -ne $Failed['Error'])
                {
                    $Status = Get-ConsumptionErrorStatusCode -Exception $Failed['Error'].Exception
                    $Read.Reason = 'no answer for {0}{1}' -f $DayText, $(if (-not $RetryOnce) { ' ({0})' -f $Failed['Error'].Exception.Message } elseif ($null -ne $Status) { ' (HTTP {0})' -f $Status })
                    return $Read
                }
                $Rows = @($Data.UsageAggregations.Properties | Where-Object { $null -ne $_ })
                Add-ConsumptionRowSum -RowSum $Read.RowSum -Rows $Rows
                if ($Read.RowSum.Full) { $Read.Reason = 'more than {0:N0} usage rows by {1}' -f $Read.RowSum.Most, $DayText; return $Read }
            }
            catch { $Read.Reason = 'no answer for {0} ({1})' -f $DayText, $_.Exception.Message; return $Read }
            if ($Rows.Count -gt 0) { $PageFull = $Rows.Count -ge $FullPageRows }
            $Marker = if ($null -ne $Data -and $null -ne $Data.PSObject.Properties['ContinuationToken']) { [string]$Data.ContinuationToken } else { '' }
            if ($Marker -and -not $Seen.Add($Marker)) { $Read.Reason = 'Azure sent a next-page marker of {0} a second time' -f $DayText; return $Read }
        } while ($Marker)
        if ($PageFull) { $Read.Reason = 'the usage of {0} ended on a full page with no next-page marker' -f $DayText; return $Read }
        $Read.Days++
    }
    $Read.Settled = $true
    return $Read
}

# Whether the pull whose rows are in $RowSum is whole, although it ended with $Doubt: only
# when each reported day of the window, read on its own ($DayRead, the parameters of
# Read-ConsumptionDay), leaves no doubt and together they hold the same usage, both ways.
# One line in the debug log says which it is.
function Test-ConsumptionPullWhole
{
    param([Parameter(Mandatory)] $RowSum, [Parameter(Mandatory)] [hashtable] $DayRead, [string] $Doubt)

    $Reason = ''
    $Name = $DayRead.Subscription.Name
    if ($RowSum.Full) { $Reason = 'the pull has more than {0:N0} usage rows, so the days are not read' -f $RowSum.Most }
    elseif ($RowSum.Broken) { $Reason = 'a usage row has no quantity or no usage time' }
    else
    {
        $Days = Read-ConsumptionDay @DayRead
        if (-not $Days.Settled) { $Reason = $Days.Reason }
        elseif ($Days.RowSum.Broken) { $Reason = 'the rows of the days cannot be added up' }
        else
        {
            $Apart = Compare-ConsumptionRowSum -Left $RowSum -Right $Days.RowSum
            if ($Apart -gt 0) { $Reason = '{0} usage row(s) are not the same' -f $Apart }
        }
    }
    if ($Reason)
    {
        Write-Log -Message ('Consumption for {0}: {1}. The reported days, read one by one, do not settle it: {2}.' -f $Name, $Doubt, $Reason) -Severity 'Info' -NoConsole -ToDebugLog
        return $false
    }
    Write-Log -Message ('Consumption for {0}: {1}. The {2} reported days, read one by one, hold the same usage as the pull.' -f $Name, $Doubt, $Days.Days) -Severity 'Info' -NoConsole -ToDebugLog
    return $true
}

# How many of the consumption rows $Rows have a negative Quantity, by the test for a row
# of the usage pages.
function Get-NegativeQuantityCount
{
    param([object[]] $Rows)

    return @($Rows | Where-Object { ($_.Quantity -is [ValueType] -and $_.Quantity -lt 0) -or ($_.Quantity -is [string] -and $_.Quantity.StartsWith('-')) }).Count
}

function Export-MarketplaceConsumption
{
    param([object[]] $Rows)

    $Rows = @($Rows)
    if ($Rows.Count -gt 0)
    {
        $Rows | Select-Object InstanceData, MeterCategory, MeterId, MeterName, MeterRegion, MeterSubCategory, Quantity, Unit, UsageStartTime, UsageEndTime, ResourceId, ResourceLocation, ConsumptionMeter, ReservationId, ReservationOrderId, Tags, DeploymentSku |
            Export-CsvRow -LiteralPath $Global:ConsumptionFileCsv
    }

    return $Rows.Count
}

# The error of a step of ResourceInventory.ps1, printed and logged as $Message ({0} is the
# error) so that the run goes on to its own end. With -PassOn (a run under -RunAllSubs) it
# goes to the caller instead: Run-AllSubscriptions.ps1 names the subscription as failed.
function Write-RdaStepError
{
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.ErrorRecord]$ErrorRecord,
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$Severity = 'Error',
        [switch]$PassOn
    )
    if ($PassOn) { throw $ErrorRecord }
    Write-Log -Message ($Message -f ([string]$ErrorRecord.Exception.Message -replace '\s*[\r\n]+\s*', ' ')) -Severity $Severity
}
