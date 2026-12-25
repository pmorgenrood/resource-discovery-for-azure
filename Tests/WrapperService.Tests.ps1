# End to end: Run-AllSubscriptions.ps1 -Service <names>.
#
#   - Every subscription the wrapper selects is collected, and each
#     ResourceInventory.ps1 call gets the same -Service names: on the
#     sequential path, on the parallel streams, on a run that continues an
#     interrupted one and on -ResumeFailedOnly.
#   - A name that is no collector, an empty list, -Obfuscate without the
#     earlier run's dictionary, or a dictionary of another subscription stop
#     the run with exit 1 before it creates any file or collects anything.
#   - Its resume state is its own (key: tenant, -SubscriptionID and the
#     names), so a -Service run never marks a subscription completed for a run
#     of every collector, never continues one, and the reverse.
#   - Printed commands carry -Service.
#
# Every end-to-end run is Run-AllSubscriptions.ps1 itself, as its own pwsh
# process, from a copy of the tool whose ResourceInventory.ps1 is a stand-in
# that records its arguments, with stand-in Az modules answering from a
# scenario file (the harness of WrapperSubscriptionId.Tests.ps1). On Windows
# the wrapper writes to C:\InventoryReports instead, so the end-to-end tests do
# not run there.
#
# Run with: Invoke-Pester ./Tests/WrapperService.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('WrapperServiceTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:CaseRuns = [System.Collections.Generic.List[object]]::new()
    $script:ErrorMark = $Error.Count
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    $script:Pwsh = Join-Path $PSHOME 'pwsh'

    # --- The tool: the wrapper and its helpers as they are, and a stand-in
    # ResourceInventory.ps1 that writes one report folder and zip per call, as
    # the real one does under the inventory root.
    $script:ToolRoot = Join-Path $script:TestBase 'tool'
    New-Item -ItemType Directory -Path $script:ToolRoot -Force | Out-Null
    foreach ($Item in @('Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $script:ToolRoot -Recurse -Force
    }
    $script:Wrapper = Join-Path $script:ToolRoot 'Run-AllSubscriptions.ps1'
    $StandInInner = @'
param([string]$TenantID, [string]$SubscriptionID, [switch]$RunAllSubs, [switch]$Obfuscate, [switch]$SkipMetrics, [switch]$SkipConsumption, [switch]$DeviceLogin, [int]$ConcurrencyLimit, [string]$ConsumptionWindowStart, [string]$ConsumptionWindowEnd, [string[]]$Service, [string]$ObfuscationDictionary)
# One file per call (streams run at once, so one shared file could lose a line):
# the subscription, the settings and the cost window it was given.
# The services as one text per value, joined by ';', so a list and a single text with a comma differ.
Set-Content -LiteralPath (Join-Path $HOME ('call-' + [guid]::NewGuid().ToString() + '.log')) -Value ('{0}|Obfuscate={1}|SkipMetrics={2}|SkipConsumption={3}|Window={4}..{5}|Service={6}|Dictionary={7}' -f $SubscriptionID, [bool]$Obfuscate, [bool]$SkipMetrics, [bool]$SkipConsumption, $ConsumptionWindowStart, $ConsumptionWindowEnd, (@($Service) -join ';'), $ObfuscationDictionary)
$Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
if (@($Scenario.FailIds) -contains $SubscriptionID) { throw 'stand-in failure for this subscription' }
# The AVD user counts of this subscription were not all read after their retries: the entry the real
# ResourceInventory.ps1 adds for a collector that wrote its rows but not all of them (CreateResourceJobs).
if (@($Scenario.IncompleteIds) -contains $SubscriptionID)
{
    if ($null -eq $Global:CollectorFailures) { $Global:CollectorFailures = @() }
    $Global:CollectorFailures += [pscustomobject]@{ Id = $SubscriptionID; Module = 'AVDUsers'; Message = 'AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).'; Facts = ''; Incomplete = $true }
}
# Collection of this subscription hangs; the marker file tells the test it started.
if (@($Scenario.HangIds) -contains $SubscriptionID) { Set-Content -LiteralPath (Join-Path $HOME ('hang-' + $SubscriptionID)) -Value $PID; Start-Sleep -Seconds 600 }
$Root = Join-Path $HOME 'InventoryReports'
$Stamp = (Get-Date -Format 'yyyyMMddHHmmssfff') + $SubscriptionID
$Folder = Join-Path $Root ('ResourcesReport' + $Stamp)
$Stage = Join-Path $Root ('stage-' + $Stamp)
New-Item -ItemType Directory -Path $Folder, $Stage -Force | Out-Null
Set-Content -LiteralPath (Join-Path $Stage ('Inventory_ResourcesReport_{0}.json' -f $Stamp)) -Value ('{"VirtualMachines":[{"Name":"vm","Subscription":"' + $SubscriptionID + '"}]}') -Encoding utf8
Set-Content -LiteralPath (Join-Path $Stage ('ResourcesReport_{0}.html' -f $Stamp)) -Value '<html></html>' -Encoding utf8
$Zip = Join-Path $Folder ('ResourcesReport_{0}.zip' -f $Stamp)
Compress-Archive -Path (Join-Path $Stage '*') -DestinationPath $Zip -Force
Copy-Item -Path (Join-Path $Stage '*') -Destination $Folder
Remove-Item -LiteralPath $Stage -Recurse -Force
$Global:ZipOutputFile = $Zip
$Global:Resources = @(1)
$Global:ResourceCount = 1
'@
    Set-Content -LiteralPath (Join-Path $script:ToolRoot 'ResourceInventory.ps1') -Value $StandInInner -Encoding utf8

    # --- Stand-in Azure ------------------------------------------------------
    # Az.Accounts answers sign-in, context, token and subscription calls, and
    # the Resource Manager paths a run reads: the resource group list, role
    # assignments and their definitions, caller permissions, Resource Graph
    # resource counts and usage aggregates (one row above zero). Every
    # subscription can be read.
    $script:Modules = Join-Path $script:TestBase 'modules'
    $Accounts = @'
function Get-RdaStandInScenario { Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json }
function Get-RdaStandInContext
{
    [pscustomobject]@{
        Account      = [pscustomobject]@{ Id = 'operator@example.com'; Type = 'User' }
        Tenant       = [pscustomobject]@{ Id = (Get-RdaStandInScenario).Tenant }
        Subscription = $null
        Environment  = [pscustomobject]@{ Name = 'AzureCloud'; ResourceManagerUrl = 'https://management.azure.com/' }
    }
}
function Get-AzContext { [CmdletBinding()] param() Get-RdaStandInContext }
function Set-AzContext { [CmdletBinding()] param($Subscription, $Tenant, $Context) Get-RdaStandInContext }
function Import-AzContext { [CmdletBinding()] param($Path) Get-RdaStandInContext }
function Save-AzContext { [CmdletBinding()] param($Path, [switch]$Force) Set-Content -LiteralPath $Path -Value '{}' }
function Disable-AzContextAutosave { [CmdletBinding()] param($Scope) }
function Get-AzContextAutosaveSetting { [CmdletBinding()] param($Scope) [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
function Connect-AzAccount { [CmdletBinding()] param($Tenant, [switch]$UseDeviceAuthentication) throw 'stand-in: no sign-in expected' }
function Get-AzAccessToken
{
    [CmdletBinding()] param($TenantId, $ResourceUrl, [switch]$AsSecureString)
    $Claims = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"stand-in-caller"}')).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    [pscustomobject]@{ Token = ('e30.{0}.c2ln' -f $Claims); Type = 'Bearer'; ExpiresOn = (Get-Date).AddHours(1) }
}
function Get-AzSubscription
{
    [CmdletBinding()] param($TenantId, $SubscriptionId)
    $Scenario = Get-RdaStandInScenario
    @($Scenario.Subscriptions | ForEach-Object { [pscustomobject]@{ Id = $_.Id; SubscriptionId = $_.Id; Name = $_.Name; State = $_.State; TenantId = $Scenario.Tenant } })
}
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Payload)
    $Answer = { param([int]$Status, $Body) [pscustomobject]@{ StatusCode = $Status; Content = (ConvertTo-Json -InputObject $Body -Depth 8 -Compress); Headers = @{} } }
    if ($Path -match '^/subscriptions/([^/?]+)/resourcegroups\?')
    {
        return & $Answer 200 @{ value = @() }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/roleAssignments\?')
    {
        $Id = $Matches[1]
        $Role = 'stand-in-reader'
        return & $Answer 200 @{ value = @(@{ properties = @{ scope = "/subscriptions/$Id"; principalId = 'stand-in-caller'; roleDefinitionId = "/subscriptions/$Id/providers/Microsoft.Authorization/roleDefinitions/$Role" } }) }
    }
    if ($Path -match '/providers/Microsoft\.Authorization/roleDefinitions/[^/?]+\?')
    {
        return & $Answer 200 @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/permissions\?')
    {
        return & $Answer 200 @{ value = @(@{ actions = @('*/read'); notActions = @() }) }
    }
    if ($Method -eq 'POST' -and $Path -like '/providers/Microsoft.ResourceGraph/resources*')
    {
        $Ids = @(($Payload | ConvertFrom-Json).subscriptions)
        return & $Answer 200 @{ data = @($Ids | ForEach-Object { @{ subscriptionId = $_; ResourceCount = 1 } }) }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Commerce/UsageAggregates\?')
    {
        Set-Content -LiteralPath (Join-Path $HOME ('usage-' + [guid]::NewGuid().ToString() + '.log')) -Value $Path
        return & $Answer 200 @{ value = @(@{ properties = @{ quantity = 1.5; meterCategory = 'Stand-in'; instanceData = '' } }) }
    }
    return & $Answer 404 @{ error = @{ code = 'NotFound'; message = 'stand-in: no answer for this path' } }
}
'@
    $Billing = @'
function Get-UsageAggregates
{
    [CmdletBinding()] param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, [switch]$ShowDetails, $ContinuationToken)
    [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }
}
'@
    foreach ($Module in @(@{ Name = 'Az.Accounts'; Body = $Accounts }, @{ Name = 'Az.Billing'; Body = $Billing }, @{ Name = 'Az.Compute'; Body = '' }, @{ Name = 'Az.Monitor'; Body = '' }))
    {
        $Dir = Join-Path $script:Modules (Join-Path $Module.Name '99.0.0')
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir ($Module.Name + '.psm1')) -Value $Module.Body -Encoding utf8
        Set-Content -LiteralPath (Join-Path $Dir ($Module.Name + '.psd1')) -Value ("@{{ ModuleVersion = '99.0.0'; RootModule = '{0}.psm1'; FunctionsToExport = '*' }}" -f $Module.Name) -Encoding utf8
    }



    # Subscriptions by letter. Their ids are GUIDs, as -SubscriptionID takes.
    $script:Subs = @{}
    $N = 0
    foreach ($Letter in 'A', 'B', 'C', 'D')
    {
        $N++
        $script:Subs[$Letter] = @{ Id = ('{0}{0}{0}{0}{0}{0}{0}{0}-0000-4000-8000-00000000000{1}' -f $Letter.ToLowerInvariant(), $N); Name = ('Sub ' + $Letter) }
    }
    $script:GuidPattern = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

    # The file key of a text, as Get-TenantFileKey makes it.
    function script:Get-Key
    {
        param([string]$Text)
        [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text.Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()
    }

    function script:New-Case
    {
        $script:CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:CaseHome -Force | Out-Null
        $script:Root = Join-Path $script:CaseHome 'InventoryReports'
        $script:Scenario = Join-Path $script:CaseHome 'scenario.json'
        # The resume state file of a run of the whole tenant.
        $script:State = Join-Path $script:Root ('.resume-state-{0}.json' -f (script:Get-Key $script:Tenant))
        $script:CaseRuns = [System.Collections.Generic.List[object]]::new()
        $script:ErrorMark = $Error.Count
    }

    # The resume state file of a -Service run ($Names as the run's key holds
    # them: small letters, sorted, split by commas), optionally of one subscription.
    function script:Get-ServiceState
    {
        param([string]$Names, [string]$Letter)
        $Key = $script:Tenant
        if ($Letter) { $Key += '/subscriptions/' + $script:Subs[$Letter].Id }
        Join-Path $script:Root ('.resume-state-{0}.json' -f (script:Get-Key ($Key + '/service/' + $Names)))
    }

    function script:Write-FailedCaseRuns
    {
        if ($null -eq $script:CaseRuns -or $script:CaseRuns.Count -eq 0) { return }
        $New = @($Error | Select-Object -First ([math]::Max(0, $Error.Count - $script:ErrorMark)))
        if (@($New | Where-Object { $_.FullyQualifiedErrorId -eq 'PesterAssertionFailed' -or $_.CategoryInfo.Category -eq 'OperationStopped' }).Count -eq 0) { return }
        Write-Host ('--- The wrapper runs of this test ({0}), in order:' -f $script:CaseRuns.Count)
        $I = 0
        foreach ($Run in $script:CaseRuns)
        {
            $I++
            Write-Host ('--- run {0}: {1} | exit {2} | ended by the test: {3}' -f $I, $Run.Arguments, $Run.ExitCode, $Run.Ended)
            foreach ($Line in @($Run.Text)) { Write-Host ('  | ' + $Line) }
            foreach ($Line in @(([string]$Run.Error) -split "`r?`n" | Where-Object { $_ })) { Write-Host ('  ! ' + $Line) }
        }
    }

    function script:Set-Scenario
    {
        param([string[]]$Subs, [string[]]$Fail = @(), [string[]]$Hang = @(), [string[]]$Incomplete = @())
        $Id = { param($L) $script:Subs[$L].Id }
        [pscustomobject]@{
            Tenant        = $script:Tenant
            Subscriptions = @($Subs | ForEach-Object { [pscustomobject]@{ Id = $script:Subs[$_].Id; Name = $script:Subs[$_].Name; State = 'Enabled' } })
            FailIds       = @($Fail | ForEach-Object { & $Id $_ })
            HangIds       = @($Hang | ForEach-Object { & $Id $_ })
            IncompleteIds = @($Incomplete | ForEach-Object { & $Id $_ })
        } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:Scenario -Encoding utf8
    }

    # One run of the wrapper as its own process, stdin closed (as in
    # ResumeByDefault.Tests.ps1). -EndWhen is polled; once true the process tree
    # is killed and its run lock removed, as a user would after a closed window.
    function script:Invoke-Wrapper
    {
        param([string[]]$Arguments = @(), [int]$Streams = 1, [scriptblock]$EndWhen, [int]$TimeoutSeconds = 300)
        $All = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $script:Wrapper, '-TenantID', $script:Tenant)
        if ($Streams -gt 0) { $All += @('-ParallelStreams', [string]$Streams) }
        $All += @($Arguments)
        $Label = (@($All | Select-Object -Skip 7) -join ' ')
        $Info = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        foreach ($Arg in @($All)) { $Info.ArgumentList.Add($Arg) }
        $Info.UseShellExecute = $false
        $Info.RedirectStandardInput = $true
        $Info.RedirectStandardOutput = $true
        $Info.RedirectStandardError = $true
        $Info.Environment['HOME'] = $script:CaseHome
        $Info.Environment['PSModulePath'] = $script:Modules
        $Info.Environment['RDA_STANDIN_AZURE'] = $script:Scenario
        $Info.Environment['NO_COLOR'] = '1'
        # A temp folder of the case's own, so a test can see what a run leaves there.
        $CaseTemp = Join-Path $script:CaseHome 'tmp'
        New-Item -ItemType Directory -Path $CaseTemp -Force | Out-Null
        $Info.Environment['TMPDIR'] = $CaseTemp
        $Proc = [System.Diagnostics.Process]::Start($Info)
        $Proc.StandardInput.Close()
        $Out = $Proc.StandardOutput.ReadToEndAsync()
        $Err = $Proc.StandardError.ReadToEndAsync()
        $Deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        $Ended = $false
        if ($EndWhen)
        {
            while (-not $Proc.HasExited -and (Get-Date) -lt $Deadline)
            {
                if (& $EndWhen) { $Proc.Kill($true); $Ended = $true; break }
                Start-Sleep -Milliseconds 250
            }
        }
        if (-not $Proc.WaitForExit([int][math]::Max(1000, ($Deadline - (Get-Date)).TotalMilliseconds)))
        {
            $Proc.Kill($true)
            $Proc.WaitForExit()
            throw ('The wrapper run did not end within {0} seconds.' -f $TimeoutSeconds)
        }
        $Proc.WaitForExit()
        if ($Ended)
        {
            foreach ($Lock in @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter '.run-lock-*.json' -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $Lock.FullName -Force }
        }
        $Text = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n")
        $script:CaseRuns.Add([pscustomobject]@{ Arguments = $Label; ExitCode = $Proc.ExitCode; Ended = $Ended; Text = $Text; Error = [string]$Err.Result })
        if ($EndWhen -and -not $Ended) { throw 'The run ended before the point at which the test ends it.' }
        return [pscustomobject]@{ ExitCode = $Proc.ExitCode; Text = $Text; Error = [string]$Err.Result }
    }

    function script:Test-Hanging
    {
        param([string[]]$Letters)
        @($Letters | Where-Object { -not (Test-Path -LiteralPath (Join-Path $script:CaseHome ('hang-' + $script:Subs[$_].Id))) }).Count -eq 0
    }

    # A resume state file as { Completed; Failed; FailedCount (by id); TenantID }, or $null.
    function script:Read-StateAt
    {
        param([string]$Path)
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        $Raw = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        $Counts = @{}
        foreach ($Entry in @($Raw.FailedAttempts | Where-Object { $_ })) { $Counts[[string]$Entry.Id] = $Entry }
        return [pscustomobject]@{
            Completed = @($Raw.CompletedSubscriptionIds | Where-Object { $_ } | Sort-Object)
            Failed    = @($Raw.FailedAttempts | Where-Object { $_ } | ForEach-Object { [string]$_.Id } | Sort-Object)
            Entries   = $Counts
            TenantID  = [string]$Raw.TenantID
        }
    }

    # The ids of the subscriptions a run started collecting, sorted.
    function script:Get-Collected
    {
        param($Run)
        @($Run.Text | ForEach-Object { if ($_ -match ('^(?:\[stream-\d+\] processing \(\d+ of \d+\): |Processing subscription: ).+ \((' + $script:GuidPattern + ')\)$')) { $Matches[1] } } | Sort-Object)
    }
    function script:Get-Ids { param([string[]]$Letters) @($Letters | ForEach-Object { $script:Subs[$_].Id } | Sort-Object) }

    # The subscription ids of the per-subscription reports inside the newest
    # consolidated zip, sorted.
    function script:Get-NewestBundleReportIds
    {
        $Newest = @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter 'AllSubscriptions_*.zip' | Sort-Object LastWriteTimeUtc | Select-Object -Last 1)
        if ($Newest.Count -eq 0) { return @() }
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Newest[0].FullName)
        try { @($Archive.Entries | Where-Object { $_.FullName -like 'ResourcesReport_*.zip' } | ForEach-Object { $_.FullName -replace ('^.*\d(' + $script:GuidPattern + ')\.zip$'), '$1' } | Sort-Object) }
        finally { $Archive.Dispose() }
    }
    function script:Get-Calls { @(Get-ChildItem -LiteralPath $script:CaseHome -File -Filter 'call-*.log' | ForEach-Object { (Get-Content -LiteralPath $_.FullName) -replace '\|.*$', '' }) }
    function script:Clear-Calls { Get-ChildItem -LiteralPath $script:CaseHome -File -Filter 'call-*.log' | Remove-Item -Force }
    # Every call's line: id|Obfuscate=..|SkipMetrics=..|SkipConsumption=..|Window=..|Service=..|Dictionary=.., sorted by id.
    function script:Get-CallLines { @(Get-ChildItem -LiteralPath $script:CaseHome -File -Filter 'call-*.log' | ForEach-Object { [string](Get-Content -LiteralPath $_.FullName) } | Sort-Object) }
    function script:Get-FileHashOrNone { param([string]$Path) if (Test-Path -LiteralPath $Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash } else { 'none' } }
}

AfterAll {
    if ($script:TestBase -and (Test-Path $script:TestBase)) { Remove-Item -Path $script:TestBase -Recurse -Force }
}

Describe 'The -Service helpers' {
    BeforeAll {
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        $script:DictDir = Join-Path $script:TestBase 'dicts'
        New-Item -ItemType Directory -Path $script:DictDir -Force | Out-Null
        # A dictionary file whose ResourceIdMap holds $Counts ids of each subscription ({ id = count }).
        function script:New-Dictionary
        {
            param([hashtable]$Counts, [string]$Body)
            $File = Join-Path $script:DictDir ([guid]::NewGuid().ToString('N') + '.json')
            if ($Body) { Set-Content -LiteralPath $File -Value $Body -Encoding utf8; return $File }
            $Map = [ordered]@{}
            foreach ($Sub in $Counts.Keys) { for ($i = 0; $i -lt $Counts[$Sub]; $i++) { $Map[('/subscriptions/prod_s{0}/resourcegroups/prod_g/providers/microsoft.compute/virtualmachines/prod_{1}' -f $Sub.Substring(0, 4), [guid]::NewGuid().ToString('N'))] = ('/subscriptions/{0}/resourcegroups/rg/providers/microsoft.compute/virtualmachines/vm{1}' -f $Sub, $i) } }
            [ordered]@{ GeneratedAt = '2026-12-01 00:00:00'; ResourceIdMap = $Map; ResourceNameMap = @{} } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $File -Encoding utf8
            return $File
        }
    }

    It 'keys a -Service run''s resume state by the tenant and the names, never as another run''s' {
        $T = '12345678-1234-1234-1234-123456789012'
        Get-ResumeStateScope -Tenant $T -Service @() | Should -BeExactly $T
        Get-ResumeStateScope -Tenant $T -Service @('AVD') | Should -BeExactly "$T/service/avd"
        Get-ResumeStateScope -Tenant $T -Service @('VMDisk', 'avd') | Should -BeExactly "$T/service/avd,vmdisk"
        Get-ResumeStateScope -Tenant $T -Service @('avd,VMDisk') | Should -BeExactly "$T/service/avd,vmdisk"
        Get-ResumeStateScope -Tenant $T -SubscriptionID 'AAAAAAAA-0000-4000-8000-000000000001' -Service @('AVD') | Should -BeExactly "$T/subscriptions/aaaaaaaa-0000-4000-8000-000000000001/service/avd"
        Get-ResumeStateScope -Tenant $T -SubscriptionID 'aaaaaaaa-0000-4000-8000-000000000001' | Should -BeExactly "$T/subscriptions/aaaaaaaa-0000-4000-8000-000000000001"
    }

    It 'puts -Service and -ObfuscationDictionary in the printed commands, never as switches' {
        $T = '12345678-1234-1234-1234-123456789012'
        $S = Get-RetryCommandSettings -Settings ([ordered]@{ Obfuscate = $true; SkipMetrics = $true }) -DeviceLogin $false -SubscriptionID 'aaaaaaaa-0000-4000-8000-000000000001' -Service @('AVD') -ObfuscationDictionary '/x/Obfuscation Dictionary.json'
        Get-WrapperRunCommand -TenantID $T -Mode '-Resume' -Settings $S | Should -BeExactly "./Run-AllSubscriptions.ps1 -TenantID $T -SubscriptionID aaaaaaaa-0000-4000-8000-000000000001 -Service 'AVD' -ObfuscationDictionary '/x/Obfuscation Dictionary.json' -Resume -Obfuscate -SkipMetrics"
        Get-DirectRunRetryCommand -TenantID $T -SubscriptionID 'aaaaaaaa-0000-4000-8000-000000000001' -Settings $S | Should -BeExactly "./ResourceInventory.ps1 -TenantID $T -SubscriptionID aaaaaaaa-0000-4000-8000-000000000001 -Service 'AVD' -ObfuscationDictionary '/x/Obfuscation Dictionary.json' -Obfuscate -SkipMetrics"
        $Plain = Get-RetryCommandSettings -Settings ([ordered]@{ Obfuscate = $false }) -DeviceLogin $false -Service @('AVD', 'VMDisk')
        Get-WrapperRunCommand -TenantID $T -Settings $Plain | Should -BeExactly "./Run-AllSubscriptions.ps1 -TenantID $T -Service 'AVD','VMDisk'"
        $None = Get-RetryCommandSettings -Settings ([ordered]@{ Obfuscate = $false }) -DeviceLogin $false
        $None.Contains('Service') | Should -BeFalse
        $None.Contains('ObfuscationDictionary') | Should -BeFalse
    }

    It 'takes the dictionary of the subscription''s own run' {
        $A = 'aaaaaaaa-0000-4000-8000-000000000001'; $B = 'bbbbbbbb-0000-4000-8000-000000000002'
        Get-ObfuscationDictionaryProblem -Path (script:New-Dictionary @{ $B = 5; $A = 1 }) -SubscriptionID $B | Should -BeNullOrEmpty
        Get-ObfuscationDictionaryProblem -Path (script:New-Dictionary @{ $B = 2 }) -SubscriptionID $B.ToUpperInvariant() | Should -BeNullOrEmpty
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a file that is not there'; Make = { Join-Path $script:DictDir 'none.json' }; Want = 'the file * is not there' }
        @{ Case = 'a file that is not JSON'; Make = { script:New-Dictionary -Body '{ not json' }; Want = '* is not valid JSON' }
        @{ Case = 'JSON with no ResourceIdMap'; Make = { script:New-Dictionary -Body '{"ResourceNameMap":{}}' }; Want = '* holds no ResourceIdMap, so it is no ObfuscationDictionary_*.json file' }
        @{ Case = 'a dictionary with no id of the subscription'; Make = { script:New-Dictionary @{ 'aaaaaaaa-0000-4000-8000-000000000001' = 3 } }; Want = '* holds no id of subscription bbbbbbbb-0000-4000-8000-000000000002, so it is not the dictionary of that subscription''s run' }
        @{ Case = 'a dictionary mostly of another subscription'; Make = { script:New-Dictionary @{ 'aaaaaaaa-0000-4000-8000-000000000001' = 3; 'bbbbbbbb-0000-4000-8000-000000000002' = 1 } }; Want = 'most ids in * are of subscription aaaaaaaa-0000-4000-8000-000000000001, not bbbbbbbb-0000-4000-8000-000000000002, so it is the dictionary of another subscription''s run' }
    ) {
        Get-ObfuscationDictionaryProblem -Path (& $Make) -SubscriptionID 'bbbbbbbb-0000-4000-8000-000000000002' | Should -BeLike $Want
    }

    It 'keeps a subscription on the retry list when a collector left its rows incomplete, and only then' {
        $Incomplete = [pscustomobject]@{ Id = 's1'; Module = 'AVDUsers'; Message = 'AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled).'; Facts = ''; Incomplete = $true }
        $Threw = [pscustomobject]@{ Id = 's1'; Module = 'VirtualMachines'; Message = 'stand-in: the collector threw'; Facts = '' }
        $Earlier = [pscustomobject]@{ Id = 's0'; Module = 'AVDUsers'; Message = 'an earlier subscription''s entry'; Facts = ''; Incomplete = $true }
        Get-IncompleteDataReason -CollectorEntries @($Earlier, $Incomplete) -CollectorBefore 1 | Should -BeExactly 'AVDUsers incomplete: AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled).'
        # A collector that threw does not: its run is complete without that collector (exit 4, as before).
        Get-IncompleteDataReason -CollectorEntries @($Threw) | Should -BeNullOrEmpty
        # Entries from before this subscription's call are not its own.
        Get-IncompleteDataReason -CollectorEntries @($Earlier) -CollectorBefore 1 | Should -BeNullOrEmpty
        # With metrics too; an entry that names no collector is named for the inventory.
        $Metrics = [pscustomobject]@{ Name = 'Sub'; Id = 's1'; Message = 'metrics stand-in.'; Complete = $false }
        $NoModule = [pscustomobject]@{ Id = 's1'; Message = 'stand-in.'; Incomplete = $true }
        Get-IncompleteDataReason -MetricsEntries @($Metrics) -CollectorEntries @($NoModule) | Should -BeExactly 'Metrics and Inventory incomplete: metrics stand-in. stand-in.'
    }

    It 'shows the dictionary of a seeded run as a placeholder in RunSummary.log, never its path (<Shape> path)' -ForEach @(
        @{ Shape = 'Unix'; Path = '/home/jane.sentinel/InventoryReports/ResourcesReport202612/ObfuscationDictionary_ResourcesReport_202612.json' }
        @{ Shape = 'Windows'; Path = 'C:\Users\jane.sentinel\InventoryReports\ResourcesReport202612\ObfuscationDictionary_ResourcesReport_202612.json' }
    ) {
        $Settings = Get-RetryCommandSettings -Settings ([ordered]@{ Obfuscate = $true; SkipMetrics = $true; SkipConsumption = $true }) -DeviceLogin $false -SubscriptionID 'bbbbbbbb-0000-4000-8000-000000000002' -Service @('AVD') -ObfuscationDictionary $Path
        $Text = (Get-RunSummaryLogContent -CommandSettings $Settings -WorkLeft -Obfuscated) -join "`n"
        $Text | Should -Match 'Which flag to use \(this run is not complete\):'
        $Text.IndexOf('jane.sentinel', [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        $Text.IndexOf($Path, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
        $Text.Contains("-ObfuscationDictionary '<dictionary file>'", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Text.Contains('-SubscriptionID <subscription id>', [System.StringComparison]::Ordinal) | Should -BeTrue
        # The settings themselves are left as they are, so the console's own commands still name the file.
        $Settings['ObfuscationDictionary'] | Should -BeExactly $Path
    }

    It 'keeps -Service, -ObfuscationDictionary and then -TimeLimitMinutes as the last parameters of the wrapper, and the stream worker''s new ones last' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Names = @($Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $Names[-4..-1] | Should -Be @('RetryLimitReached', 'Service', 'ObfuscationDictionary', 'TimeLimitMinutes')
        $Worker = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.Stream.ps1'), [ref]$null, [ref]$null)
        $WNames = @($Worker.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $WNames[-10..-1] | Should -Be @('MetricsBatchPerCallSubscriptionIds', 'Service', 'ObfuscationDictionary', 'ResumeScope', 'MetricsProgressFolder', 'TimeLimitMinutes', 'TimeLimitEnd', 'PrivateNamesPath', 'TenantToken', 'SubscriptionTokens')
    }

    It 'the Windows PowerShell relaunch passes a list as one text split by commas' {
        $Text = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Relaunch = $Text.Substring(0, $Text.IndexOf('Re-launching under PowerShell 7', [System.StringComparison]::Ordinal))
        $Relaunch | Should -Match '\$BoundValue -is \[array\]'
        $Relaunch | Should -Match "\`$ForwardArgs \+= \(\`$BoundValue -join ','\)"
    }

    It 'holds no helper, scenario setting or run option in its end-to-end harness that no test uses' {
        $Path = Join-Path $script:RepoRoot 'Tests/WrapperService.Tests.ps1'
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        $Text = Get-Content -LiteralPath $Path -Raw
        $Calls = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))
        $Called = @($Calls | ForEach-Object { [string]$_.GetCommandName() -replace '^script:', '' })
        $Helpers = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -like 'script:*' }, $true))
        $Helpers.Count | Should -BeGreaterThan 10
        foreach ($Helper in $Helpers)
        {
            $Called | Should -Contain ($Helper.Name -replace '^script:', '') -Because ('{0} is defined here, so a test calls it' -f $Helper.Name)
        }
        # Every option of the scenario and of a wrapper run is passed by a test.
        foreach ($Name in 'Set-Scenario', 'Invoke-Wrapper')
        {
            $Def = @($Helpers | Where-Object { $_.Name -eq ('script:' + $Name) })
            $Def.Count | Should -Be 1
            $Params = @($Def[0].Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $Params.Count | Should -BeGreaterThan 0
            $Passed = @($Calls | Where-Object { ([string]$_.GetCommandName() -replace '^script:', '') -eq $Name } | ForEach-Object { $_.CommandElements } | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            foreach ($P in $Params) { $Passed | Should -Contain $P -Because ('-{0} is an option of {1}, so a test passes it' -f $P, $Name) }
        }
        # Every setting the scenario file holds is read by the stand-ins.
        $Scenario = @($Helpers | Where-Object { $_.Name -eq 'script:Set-Scenario' })[0]
        $Keys = @($Scenario.Body.Find({ param($N) $N -is [System.Management.Automation.Language.HashtableAst] }, $true).KeyValuePairs | ForEach-Object { [string]$_.Item1.Value })
        $Keys.Count | Should -BeGreaterThan 0
        foreach ($Key in $Keys)
        {
            $Text | Should -Match ('(?:\$Scenario|\(Get-RdaStandInScenario\))\.' + [regex]::Escape($Key) + '\b') -Because ('the scenario holds {0}, so a stand-in reads it' -f $Key)
        }
    }
}

Describe 'A run with -Service' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'collects every subscription, each with the -Service names, and keeps no state of a run of every collector (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        script:Set-Scenario -Subs 'A', 'B', 'C'
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption') -Streams $Streams
        $R.ExitCode | Should -Be 0
        $R.Text | Should -Contain '-Service: every subscription the run collects gets only these collectors: AVD, AVDUsers.'
        script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C')
        $Lines = @(script:Get-CallLines)
        $Lines.Count | Should -Be 3
        $Lines | ForEach-Object { $_ | Should -BeLike '*|SkipMetrics=True|SkipConsumption=True|*|Service=AVD|Dictionary=' }
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C')
        Test-Path -LiteralPath $script:State | Should -BeFalse -Because 'a -Service run writes no state of a run of every collector'
        script:Read-StateAt (script:Get-ServiceState 'avd') | Should -BeNullOrEmpty -Because 'a clean run clears its own state'
    }

    It 'passes names given as one text split by commas as two names' {
        script:Set-Scenario -Subs 'A'
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD,VirtualMachines', '-SkipMetrics', '-SkipConsumption')
        $R.ExitCode | Should -Be 0
        @(script:Get-CallLines) | Should -HaveCount 1
        @(script:Get-CallLines)[0] | Should -BeLike '*|Service=AVD;VirtualMachines|*'
    }

    It 'stops with exit 1 before creating any file for <Case>' -ForEach @(
        @{ Case = 'a name that is no collector'; Arguments = @('-Service', 'AVD,Avdx'); Line = 'ERROR: -Service cannot be used: these names are no collector: Avdx. The run stopped before creating or writing any file (exit 1).' }
        @{ Case = 'a list that names nothing'; Arguments = @('-Service', ','); Line = 'ERROR: -Service cannot be used: it names no collector. The run stopped before creating or writing any file (exit 1).' }
        @{ Case = '-Obfuscate without the earlier run''s dictionary'; Arguments = @('-Service', 'AVD', '-Obfuscate'); Line = 'ERROR: -Obfuscate with -Service needs -SubscriptionID and -ObfuscationDictionary:*' }
        @{ Case = 'a dictionary without -SubscriptionID'; Arguments = @('-Service', 'AVD', '-Obfuscate', '-ObfuscationDictionary', 'x.json'); Line = 'ERROR: -ObfuscationDictionary cannot be used: it needs -SubscriptionID:*' }
        @{ Case = 'a dictionary without -Obfuscate'; Arguments = @('-Service', 'AVD', '-SubscriptionID', 'bbbbbbbb-0000-4000-8000-000000000002', '-ObfuscationDictionary', 'x.json'); Line = 'ERROR: -ObfuscationDictionary cannot be used: it needs -Obfuscate:*' }
    ) {
        script:Set-Scenario -Subs 'A', 'B'
        $R = script:Invoke-Wrapper -Arguments $Arguments
        $R.ExitCode | Should -Be 1
        @($R.Text | Where-Object { $_ -like $Line }) | Should -HaveCount 1
        Test-Path -LiteralPath $script:Root | Should -BeFalse
        script:Get-Calls | Should -BeNullOrEmpty
    }

    It 'a masked run reuses the dictionary of the subscription''s earlier run, and refuses another subscription''s' {
        script:Set-Scenario -Subs 'A', 'B'
        $Dict = { param($Letter) $F = Join-Path $script:CaseHome ('dict-' + $Letter + '.json'); [ordered]@{ ResourceIdMap = [ordered]@{ '/subscriptions/prod_s/resourcegroups/prod_g/providers/microsoft.compute/virtualmachines/prod_v' = ('/subscriptions/{0}/resourcegroups/rg/providers/microsoft.compute/virtualmachines/vm' -f $script:Subs[$Letter].Id) } } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $F -Encoding utf8; $F }
        $DictA = & $Dict 'A'
        $DictB = & $Dict 'B'

        $Refused = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-Obfuscate', '-SubscriptionID', $script:Subs['B'].Id, '-ObfuscationDictionary', $DictA)
        $Refused.ExitCode | Should -Be 1
        @($Refused.Text | Where-Object { $_ -like ('ERROR: -ObfuscationDictionary cannot be used: * holds no id of subscription {0}*' -f $script:Subs['B'].Id) }) | Should -HaveCount 1
        script:Get-Calls | Should -BeNullOrEmpty

        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-Obfuscate', '-SubscriptionID', $script:Subs['B'].Id, '-ObfuscationDictionary', $DictB, '-SkipMetrics', '-SkipConsumption')
        $R.ExitCode | Should -Be 0
        $Lines = @(script:Get-CallLines)
        $Lines | Should -HaveCount 1
        $Lines[0] | Should -BeLike ('{0}|Obfuscate=True|*|Service=AVD|Dictionary={1}' -f $script:Subs['B'].Id, (Resolve-Path -LiteralPath $DictB).ProviderPath)
        script:Read-StateAt (script:Get-ServiceState 'avd' 'B') | Should -BeNullOrEmpty
    }

    It 'an interrupted -Service run continues where it stopped, with the same names, and the whole tenant''s state is not touched' {
        script:Set-Scenario -Subs 'A', 'B', 'C' -Hang 'B'
        $ServiceState = script:Get-ServiceState 'avd'
        $null = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption') -EndWhen { (script:Test-Hanging 'B') -and ((script:Read-StateAt $ServiceState).Completed -join ',') -eq $script:Subs['A'].Id }
        (script:Read-StateAt $ServiceState).TenantID | Should -BeExactly ('{0}/service/avd' -f $script:Tenant) -Because 'every write of the state, the count before a subscription is collected too, keeps the run''s own key'
        Test-Path -LiteralPath $script:State | Should -BeFalse

        script:Set-Scenario -Subs 'A', 'B', 'C'
        script:Clear-Calls
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption')
        $R.ExitCode | Should -Be 0
        @($R.Text | Where-Object { $_ -like 'Continuing the run started*' }) | Should -HaveCount 1
        script:Get-Collected $R | Should -Be (script:Get-Ids 'B', 'C')
        @(script:Get-CallLines) | ForEach-Object { $_ | Should -BeLike '*|Service=AVD|*' }
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C')
        script:Read-StateAt $ServiceState | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    It 'does not take the state file of a run whose names are in another order: it collects every subscription, and the run after it finds its own file' {
        # A version that sorted the names by the language of the computer could write such a file.
        $Arguments = @('-Service', 'MySQLflexible,MySQL', '-SkipMetrics', '-SkipConsumption')
        $OwnState = script:Get-ServiceState 'mysql,mysqlflexible'
        $OtherState = script:Get-ServiceState 'mysqlflexible,mysql'
        $AfterA = { (script:Test-Hanging 'B') -and ((script:Read-StateAt $OwnState).Completed -join ',') -eq $script:Subs['A'].Id }
        script:Set-Scenario -Subs 'A', 'B', 'C' -Hang 'B'
        $null = script:Invoke-Wrapper -Arguments $Arguments -EndWhen $AfterA
        $Raw = Get-Content -LiteralPath $OwnState -Raw
        $Raw.Contains('/service/mysql,mysqlflexible', [System.StringComparison]::Ordinal) | Should -BeTrue
        Set-Content -LiteralPath $OtherState -Value $Raw.Replace('/service/mysql,mysqlflexible', '/service/mysqlflexible,mysql') -Encoding utf8 -NoNewline
        Remove-Item -LiteralPath $OwnState -Force
        Remove-Item -LiteralPath (Join-Path $script:CaseHome ('hang-' + $script:Subs['B'].Id)) -Force
        $OtherHash = script:Get-FileHashOrNone $OtherState

        script:Set-Scenario -Subs 'A', 'B', 'C'
        script:Clear-Calls
        $R = script:Invoke-Wrapper -Arguments $Arguments
        $R.ExitCode | Should -Be 0
        $R.Text | Should -Contain 'Starting a new run.'
        script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C')
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C')
        script:Read-StateAt $OwnState | Should -BeNullOrEmpty

        # The next run is stopped too, and the one after it goes on from its own file.
        script:Set-Scenario -Subs 'A', 'B', 'C' -Hang 'B'
        $null = script:Invoke-Wrapper -Arguments $Arguments -EndWhen $AfterA
        script:Set-Scenario -Subs 'A', 'B', 'C'
        script:Clear-Calls
        $R2 = script:Invoke-Wrapper -Arguments $Arguments
        $R2.ExitCode | Should -Be 0
        @($R2.Text | Where-Object { $_ -like 'Continuing the run started*' }) | Should -HaveCount 1
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'B', 'C')
        script:Read-StateAt $OwnState | Should -BeNullOrEmpty

        # No run read or changed the other file, and no order of the names on the command line leads to it.
        script:Get-FileHashOrNone $OtherState | Should -Be $OtherHash
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        foreach ($Order in 'MySQL,MySQLflexible', 'MySQLflexible,MySQL') { Get-ResumeStateScope -Tenant $script:Tenant -Service $Order | Should -BeExactly ($script:Tenant + '/service/mysql,mysqlflexible') }
    }

    It 'an interrupted parallel -Service run names its stream state files with its own key, and continues with the same names' {
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'C', 'D'
        $ServiceFilter = '.resume-state-{0}-stream-*.json' -f (script:Get-Key ('{0}/service/avd' -f $script:Tenant))
        $TenantFilter = '.resume-state-{0}-stream-*.json' -f (script:Get-Key $script:Tenant)
        $null = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption') -Streams 2 -TimeoutSeconds 240 -EndWhen { (script:Test-Hanging 'C', 'D') -and @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter $ServiceFilter | Where-Object { $Raw = Get-Content -LiteralPath $_.FullName -Raw -ErrorAction SilentlyContinue; $Raw -and @(($Raw | ConvertFrom-Json -ErrorAction SilentlyContinue).Completed | Where-Object { $_ }).Count -gt 0 }).Count -eq 2 }
        @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter $TenantFilter) | Should -BeNullOrEmpty

        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        script:Clear-Calls
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption') -Streams 2
        $R.ExitCode | Should -Be 0
        @($R.Text | Where-Object { $_ -like 'Recovered per-stream state from an interrupted parallel run*' }) | Should -HaveCount 1
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-CallLines) | ForEach-Object { $_ | Should -BeLike '*|Service=AVD|*' }
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter $ServiceFilter) | Should -BeNullOrEmpty
    }

    It '-ResumeFailedOnly retries only the failed subscription, with the same names' {
        script:Set-Scenario -Subs 'A', 'B', 'C' -Fail 'B'
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption')
        $R.ExitCode | Should -Not -Be 0

        script:Set-Scenario -Subs 'A', 'B', 'C'
        script:Clear-Calls
        $R2 = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption', '-ResumeFailedOnly')
        # As for any -ResumeFailedOnly run: its zip holds only what it collected, so it ends with exit 2.
        $R2.ExitCode | Should -Be 2
        $R2.Text | Should -Contain 'Exit code 2: the reports of subscriptions completed earlier in the run are not in this -ResumeFailedOnly zip (see Not finished above).'
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'B')
        @(script:Get-CallLines) | Should -HaveCount 1
        @(script:Get-CallLines)[0] | Should -BeLike ('{0}|*|Service=AVD|*' -f $script:Subs['B'].Id)

        # The same command without the switch then builds the zip of the whole -Service run.
        script:Clear-Calls
        $R3 = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption')
        $R3.ExitCode | Should -Be 0
        script:Get-Calls | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C')
        script:Read-StateAt (script:Get-ServiceState 'avd') | Should -BeNullOrEmpty
    }

    It 'its printed commands carry -Service, so they go on with the same run (at the retry limit)' {
        script:Set-Scenario -Subs 'A', 'B' -Fail 'B'
        foreach ($Try in 1..3) { $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption'); $R.ExitCode | Should -Not -Be 0 }
        $Commands = @($R.Text | Where-Object { $_ -like ('*./Run-AllSubscriptions.ps1 -TenantID {0}*' -f $script:Tenant) })
        @($Commands | Where-Object { $_ -like '*-Resume -RetryLimitReached*' }) | Should -Not -BeNullOrEmpty -Because ($R.Text -join "`n")
        $Commands | ForEach-Object { $_ | Should -BeLike ("*./Run-AllSubscriptions.ps1 -TenantID {0} -Service 'AVD' *-SkipMetrics -SkipConsumption*" -f $script:Tenant) }

        # The printed way on collects B with the same names.
        script:Set-Scenario -Subs 'A', 'B'
        script:Clear-Calls
        $R2 = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption', '-Resume', '-RetryLimitReached')
        $R2.ExitCode | Should -Be 0
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'B')
        @(script:Get-CallLines)[0] | Should -BeLike '*|Service=AVD|*'
    }

    It 'a -Service run neither continues nor changes an interrupted run of every collector, which then continues as before' {
        script:Set-Scenario -Subs 'A', 'B', 'C' -Hang 'B'
        $null = script:Invoke-Wrapper -EndWhen { (script:Test-Hanging 'B') -and ((script:Read-StateAt $script:State).Completed -join ',') -eq $script:Subs['A'].Id }
        $WholeHash = script:Get-FileHashOrNone $script:State

        script:Set-Scenario -Subs 'A', 'B', 'C'
        script:Clear-Calls
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption')
        $R.ExitCode | Should -Be 0
        $R.Text | Should -Contain 'Starting a new run.'
        script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C')
        script:Get-FileHashOrNone $script:State | Should -Be $WholeHash

        script:Clear-Calls
        $R2 = script:Invoke-Wrapper
        $R2.ExitCode | Should -Be 0
        @($R2.Text | Where-Object { $_ -like 'Continuing the run started*' }) | Should -HaveCount 1
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'B', 'C')
        @(script:Get-CallLines) | ForEach-Object { $_ | Should -BeLike '*|Service=|*' }
    }

    It 'keeps a subscription whose AVD user counts are incomplete after their retries on the retry list, ends with exit 4, and the next run collects it again (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        script:Set-Scenario -Subs 'A', 'B' -Incomplete 'B'
        $ServiceState = script:Get-ServiceState 'avd'
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption') -Streams $Streams
        $R.ExitCode | Should -Be 4
        $R.Text | Should -Contain '=================== FAILED (collectors) ==================='
        # The rows it read are in the inventory file of the report, so it is named as partly collected, never as missing.
        $R.Text | Should -Contain 'One or more collectors are partly collected: the rows they read are in the inventory files of the reports; the rest were not read after their retries, or the collector wrote errors that did not stop it.'
        $R.Text | Should -Contain '  A collector marked (partly collected) above could not read all of its rows after its retries, or wrote errors that did not stop it: the rows it read are in the inventory file of the report, and the subscription is on the retry list.'
        $R.Text | Should -Contain '      AVDUsers (partly collected): AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).'
        @($R.Text | Where-Object { $_ -cmatch 'MISSING|missing \(not empty\)' }) | Should -BeNullOrEmpty
        $State = script:Read-StateAt $ServiceState
        $State | Should -Not -BeNullOrEmpty -Because 'work is left, so the resume state is kept'
        $State.Completed | Should -Be (script:Get-Ids 'A')
        $State.Failed | Should -Be (script:Get-Ids 'B')
        [string]$State.Entries[$script:Subs['B'].Id].Reason | Should -BeExactly 'AVDUsers incomplete: AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).'
        # Its report is still in the zip: the rows that were read are kept.
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B')

        script:Set-Scenario -Subs 'A', 'B'
        script:Clear-Calls
        $R2 = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipMetrics', '-SkipConsumption') -Streams $Streams
        $R2.ExitCode | Should -Be 0
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'B')
        @(script:Get-CallLines)[0] | Should -BeLike ('{0}|*|Service=AVD|*' -f $script:Subs['B'].Id)
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-StateAt $ServiceState | Should -BeNullOrEmpty
    }

    It '-PreflightOnly with -Service checks and stops, writing nothing' {
        script:Set-Scenario -Subs 'A', 'B'
        $R = script:Invoke-Wrapper -Arguments @('-Service', 'AVD', '-SkipConsumption', '-PreflightOnly')
        $R.ExitCode | Should -Be 0
        $R.Text | Should -Contain 'Every check passed.'
        script:Get-Calls | Should -BeNullOrEmpty
        # Nothing written: the inventory folder (its state, lock, transcript and reports) is not made.
        Test-Path -LiteralPath $script:Root | Should -BeFalse
    }
}
