# End to end: resume by default.
#
#   - A run without -Resume continues the unfinished run the resume state file
#     holds, as -Resume does, and its start line says so: when that run
#     started, how many subscriptions are done and its settings. With no
#     unfinished run, or with -Fresh, it starts a new run, which collects every
#     subscription; a new run that is interrupted in turn is continued without
#     the earlier run's completed subscriptions.
#   - A run whose settings (-Obfuscate, -SkipMetrics, -SkipConsumption,
#     -IncludeDisabled, -IncludeNetworkResources) differ from the unfinished run's, or whose recorded
#     settings cannot be read, stops with exit 1 before it signs in, collects
#     anything or writes the resume state (it leaves only its transcript, and
#     releases its run lock), and stops the same way again; the same settings
#     continue it and -Fresh starts over.
#   - The age is checked before the settings: an unfinished run older than
#     -ResumeMaxAgeDays (7 by default), or whose start time cannot be read or is
#     more than a day ahead, is not continued by a run with neither -Resume nor
#     -ResumeFailedOnly, which starts a new run; -Resume continues it with a
#     warning.
#   - A continued run uses the cost window the run recorded at its start, for
#     the up-front check and every subscription; a window that cannot be read
#     is replaced by today's, with a warning, and recorded.
#   - -ResumeFailedOnly with no unfinished run stops with exit 1; -Fresh with
#     -Resume or -ResumeFailedOnly stops with exit 1.
#   - A file from before runs recorded their start time and settings is
#     continued once with a line that says so, and the run records both.
#   - None of it adds a strict-mode error. Resolve-RunStart and the readers are
#     also tested on their own, with present but malformed values.
# Each scenario is followed by the next run or two, with the exit of each.
#
# Every run is Run-AllSubscriptions.ps1 itself, started as its own pwsh process
# from a copy of the tool whose ResourceInventory.ps1 is a stand-in (it logs the
# settings and the cost window each call is given), with stand-in Az modules
# answering from a scenario file, as in ParallelResume.Tests.ps1. An interrupted
# run is ended by killing the wrapper's process tree. On Windows the wrapper
# writes to C:\InventoryReports instead, so the end-to-end tests do not run there.
#
# Run with: Invoke-Pester ./Tests/ResumeByDefault.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'Helpers/MaskedRunText.ps1')
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('ResumeByDefaultTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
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
    foreach ($Item in @('Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Version.json', 'Functions', 'Extension'))
    {
        Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $script:ToolRoot -Recurse -Force
    }
    $script:Wrapper = Join-Path $script:ToolRoot 'Run-AllSubscriptions.ps1'
    # With BlockStateWrite in the scenario, every write of the resume state file
    # fails as it does on a full disk. Every other write goes through unchanged.
    Add-Content -LiteralPath (Join-Path $script:ToolRoot 'Functions/Common.Functions.ps1') -Encoding utf8 -Value @'
Set-Item -LiteralPath function:Write-RealTextFile -Value ${function:Write-RdaTextFile}
function Write-RdaTextFile
{
    param([string]$Path, [AllowEmptyString()][string[]]$Text)
    if ($Path -match '[\\/]\.resume-state-[^\\/]+\.json\.tmp$' -and $Path -notmatch '-stream-' -and (Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).BlockStateWrite) { throw [System.IO.IOException]::new('No space left on device') }
    Write-RealTextFile @PSBoundParameters
}
'@
    $StandInInner = @'
param([string]$TenantID, [string]$SubscriptionID, [switch]$RunAllSubs, [switch]$Obfuscate, [switch]$SkipMetrics, [switch]$SkipConsumption, [switch]$DeviceLogin, [int]$ConcurrencyLimit, [string]$ConsumptionWindowStart, [string]$ConsumptionWindowEnd)
# One file per call (streams run at once, so one shared file could lose a line):
# the subscription, the settings and the cost window it was given.
Set-Content -LiteralPath (Join-Path $HOME ('call-' + [guid]::NewGuid().ToString() + '.log')) -Value ('{0}|Obfuscate={1}|SkipMetrics={2}|SkipConsumption={3}|Window={4}..{5}' -f $SubscriptionID, [bool]$Obfuscate, [bool]$SkipMetrics, [bool]$SkipConsumption, $ConsumptionWindowStart, $ConsumptionWindowEnd)
$Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
if (@($Scenario.FailIds) -contains $SubscriptionID) { throw $(if ($Scenario.FailReason) { [string]$Scenario.FailReason } else { 'stand-in failure for this subscription' }) }
# A run of this subscription that ends without writing its zip.
if (@($Scenario.NoZipIds) -contains $SubscriptionID) { $Global:ZipOutputFile = $null; $Global:Resources = @(1); $Global:ResourceCount = 1; return }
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
# After the report of this subscription is written, the inventory root is made
# read-only, so a later removal or new file there fails. With several ids (one
# per stream) each waits for the others first, and the first one listed does it.
if (@($Scenario.ReadOnlyAfterIds) -contains $SubscriptionID)
{
    Set-Content -LiteralPath (Join-Path $HOME ('ro-' + $SubscriptionID)) -Value $PID
    $Deadline = (Get-Date).AddSeconds(120)
    while (@($Scenario.ReadOnlyAfterIds | Where-Object { -not (Test-Path -LiteralPath (Join-Path $HOME ('ro-' + $_))) }).Count -gt 0 -and (Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 100 }
    if (@($Scenario.ReadOnlyAfterIds)[0] -eq $SubscriptionID) { & chmod 555 $Root }
}
# After the report of this subscription is written, the state file of another
# stream is cut short (or emptied) once that stream has finished, so the
# end-of-run merge finds it unreadable.
if ($Scenario.CutStreamFile -and $Scenario.CutStreamFile.AfterId -eq $SubscriptionID)
{
    $Cut = $Scenario.CutStreamFile
    # The stream summary is named with the run's key: .rda-stream-<run key>-<N>-summary.json.
    $Done = '.rda-stream-*-{0}-summary.json' -f $Cut.Stream
    $Deadline = (Get-Date).AddSeconds(240)
    while (@(Get-ChildItem -LiteralPath $Root -Force -File -Filter $Done -ErrorAction SilentlyContinue).Count -eq 0 -and (Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 100 }
    $Target = Join-Path $Root ('.resume-state-{0}-stream-{1}.json' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$TenantID).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()), $Cut.Stream)
    if ($Cut.Kind -eq 'empty') { [System.IO.File]::WriteAllBytes($Target, [byte[]]@()) }
    else { $Raw = Get-Content -LiteralPath $Target -Raw; Set-Content -LiteralPath $Target -Value $Raw.Substring(0, [int]($Raw.Length / 2)) -NoNewline -Encoding utf8 }
}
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
function Save-AzContext
{
    [CmdletBinding()] param($Path, [switch]$Force)
    # SnapshotFails: the sign-in copy for a stream cannot be written.
    if ((Get-RdaStandInScenario).SnapshotFails) { throw [System.IO.IOException]::new('stand-in: No space left on device') }
    Set-Content -LiteralPath $Path -Value '{}'
}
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
    # A listing that may be incomplete comes back with a warning.
    if ($Scenario.ListWarning) { Write-Warning 'stand-in: a token for the tenant could not be acquired' }
    @($Scenario.Subscriptions | ForEach-Object { [pscustomobject]@{ Id = $_.Id; SubscriptionId = $_.Id; Name = $_.Name; State = $_.State; TenantId = $Scenario.Tenant } })
}
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Payload)
    $Answer = { param([int]$Status, $Body) [pscustomobject]@{ StatusCode = $Status; Content = (ConvertTo-Json -InputObject $Body -Depth 8 -Compress); Headers = @{} } }
    if ($Path -match '^/subscriptions/([^/?]+)/resourcegroups\?')
    {
        if (@((Get-RdaStandInScenario).DeniedIds) -contains $Matches[1]) { return & $Answer 403 @{ error = @{ code = 'AuthorizationFailed'; message = 'stand-in: no role on the subscription' } } }
        return & $Answer 200 @{ value = @() }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/roleAssignments\?')
    {
        $Id = $Matches[1]
        # The role check hangs; the marker file tells the test it started.
        if ((Get-RdaStandInScenario).HangRoleCheck) { Set-Content -LiteralPath (Join-Path $HOME 'hang-role') -Value $PID; Start-Sleep -Seconds 600 }
        # A denied subscription: no role for the caller, as the read-access check reads it.
        if (@((Get-RdaStandInScenario).DeniedIds) -contains $Id) { return & $Answer 200 @{ value = @() } }
        # A subscription whose role check cannot finish holds a role whose definition cannot be read.
        $Role = if (@((Get-RdaStandInScenario).RoleUnknownIds) -contains $Id) { 'stand-in-unreadable' } else { 'stand-in-reader' }
        return & $Answer 200 @{ value = @(@{ properties = @{ scope = "/subscriptions/$Id"; principalId = 'stand-in-caller'; roleDefinitionId = "/subscriptions/$Id/providers/Microsoft.Authorization/roleDefinitions/$Role" } }) }
    }
    if ($Path -match '/providers/Microsoft\.Authorization/roleDefinitions/[^/?]+\?')
    {
        # The role of a subscription whose role check cannot finish: its definition cannot be read.
        if ($Path -like '*/roleDefinitions/stand-in-unreadable?*') { return & $Answer 403 @{ error = @{ code = 'AuthorizationFailed'; message = 'stand-in: the role definition cannot be read' } } }
        return & $Answer 200 @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/permissions\?')
    {
        if (@((Get-RdaStandInScenario).DeniedIds) -contains $Matches[1]) { return & $Answer 200 @{ value = @() } }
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
        # No usage access: the consumption check reads this path, as the billing phase's cmdlet does.
        if ((Get-RdaStandInScenario).ConsumptionDenied) { return & $Answer 403 @{ error = @{ code = 'AuthorizationFailed'; message = 'stand-in: the client does not have authorization to read usage' } } }
        return & $Answer 200 @{ value = @(@{ properties = @{ quantity = 1.5; meterCategory = 'Stand-in'; instanceData = '' } }) }
    }
    return & $Answer 404 @{ error = @{ code = 'NotFound'; message = 'stand-in: no answer for this path' } }
}
# With LockedStreamFile (a stream number) in the scenario, that per-stream state
# file cannot be removed, as one another program holds open on Windows. Every
# other Remove-Item call goes through unchanged.
if ($null -ne (Get-RdaStandInScenario).LockedStreamFile)
{
    $Meta = [System.Management.Automation.CommandMetadata]::new((Get-Command -Name 'Microsoft.PowerShell.Management\Remove-Item' -CommandType Cmdlet))
    $Check = "foreach (`$P in @(`$PSBoundParameters['Path']) + @(`$PSBoundParameters['LiteralPath'])) { if ([string]`$P -like '*.resume-state-*-stream-$((Get-RdaStandInScenario).LockedStreamFile).json') { throw [System.IO.IOException]::new('stand-in: the file is being used by another process') } }"
    $Body = [regex]::new('(?m)^begin\r?\n\{').Replace([System.Management.Automation.ProxyCommand]::Create($Meta), [System.Text.RegularExpressions.MatchEvaluator]{ param($M) $M.Value + "`n" + $Check }, 1)
    Set-Item -Path 'Function:global:Remove-Item' -Value ([scriptblock]::Create($Body))
}
'@
    $Billing = @'
function Get-UsageAggregates
{
    [CmdletBinding()] param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, [switch]$ShowDetails, $ContinuationToken)
    if ((Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).ConsumptionDenied) { throw 'AuthorizationFailed: stand-in: the client does not have authorization to read usage' }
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


    # For the runs that ask for it, a copy of these modules whose Az.Accounts
    # (which the wrapper and each stream import) also defines a global Add-Type
    # in place of the real one: called from Add-ItemsToZipArchive, the step that
    # adds the run summary to the consolidated zip, it removes the zip and fails,
    # as on a full disk, while the scenario says LoseZipOnFold. Every other call
    # goes to the real cmdlet.
    $script:LoseZipModules = Join-Path $script:TestBase 'lose-zip-modules'
    Copy-Item -LiteralPath $script:Modules -Destination $script:LoseZipModules -Recurse -Force
    $LoseZip = @'

function global:Add-Type
{
    [CmdletBinding()]
    param([string[]]$AssemblyName, [string]$TypeDefinition, [string]$Namespace, [string]$Name, [string[]]$MemberDefinition, [string[]]$UsingNamespace, [string[]]$Path, [string[]]$LiteralPath, [string]$Language, [string[]]$ReferencedAssemblies, [switch]$PassThru, [switch]$IgnoreWarnings)
    $Caller = @(Get-PSCallStack)[1]
    if ($Caller.FunctionName -eq 'Add-ItemsToZipArchive' -and (Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).LoseZipOnFold)
    {
        Remove-Item -LiteralPath ([string]$Caller.GetFrameVariables()['ZipPath'].Value) -Force
        throw 'stand-in: No space left on device'
    }
    Microsoft.PowerShell.Utility\Add-Type @PSBoundParameters
}
'@
    Add-Content -LiteralPath (Join-Path $script:LoseZipModules 'Az.Accounts/99.0.0/Az.Accounts.psm1') -Value $LoseZip -Encoding utf8
    $script:LoseZipEnv = @{ PSModulePath = $script:LoseZipModules }

    $script:Subs = @{}
    foreach ($Letter in 'A', 'B', 'C', 'D', 'E', 'F') { $script:Subs[$Letter] = @{ Id = ('sub-' + $Letter.ToLowerInvariant()); Name = ('Sub ' + $Letter) } }
    # The automatic stream count is 2 on a host with 4 logical processors.
    $script:FourCpu = @{ DOTNET_PROCESSOR_COUNT = '4' }
    # The warning of a run without -Resume whose first write of the resume state fails ({0}: the tenant).
    $script:StartWriteWarning = 'WARNING: The resume state file .resume-state-{0}.json could not be written at the start of this run, so it does not hold this run''s id. Unless a later write of it in this run succeeds, a later run may not see what this run completed or failed: when an earlier run''s resume state file is there, it continues that run and does not use this run''s per-stream state files. Once the file can be written, start the next run with -Fresh.'

    # A fresh home (its InventoryReports folder is the run's inventory root) and
    # scenario for each test.
    function script:New-Case
    {
        $script:CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:CaseHome -Force | Out-Null
        $script:Root = Join-Path $script:CaseHome 'InventoryReports'
        $script:Scenario = Join-Path $script:CaseHome 'scenario.json'
        $script:State = Join-Path $script:Root ('.resume-state-{0}.json' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()))
        # Every wrapper run of the test, kept whole for Write-FailedCaseRuns.
        $script:CaseRuns = [System.Collections.Generic.List[object]]::new()
        $script:ErrorMark = $Error.Count
    }

    # After a test that failed (an assertion, or an error the test threw), print
    # the full output of each wrapper run it made, so a failure that does not
    # repeat can still be read. Changes nothing that is asserted.
    function script:Write-FailedCaseRuns
    {
        if ($null -eq $script:CaseRuns -or $script:CaseRuns.Count -eq 0) { return }
        $New = @($Error | Select-Object -First ([math]::Max(0, $Error.Count - $script:ErrorMark)))
        if (@($New | Where-Object { $_.FullyQualifiedErrorId -eq 'PesterAssertionFailed' -or $_.CategoryInfo.Category -eq 'OperationStopped' }).Count -eq 0) { return }
        Write-Host ('--- The wrapper runs of this test ({0}), in order:' -f $script:CaseRuns.Count)
        $N = 0
        foreach ($Run in $script:CaseRuns)
        {
            $N++
            Write-Host ('--- run {0}: {1} | exit {2} | ended by the test: {3}' -f $N, $Run.Arguments, $Run.ExitCode, $Run.Ended)
            foreach ($Line in @($Run.Text)) { Write-Host ('  | ' + $Line) }
            foreach ($Line in @(([string]$Run.Error) -split "`r?`n" | Where-Object { $_ })) { Write-Host ('  ! ' + $Line) }
        }
        Write-Host ('--- per-stream and resume state files now: ' + (@(Get-ChildItem -LiteralPath $script:Root -Force -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '.resume-state*' } | ForEach-Object { $_.Name } | Sort-Object) -join ', '))
    }

    # The scenario: subscriptions by letter, and which of them fail, hang or are disabled.
    function script:Set-Scenario
    {
        param([string[]]$Subs, [string[]]$Fail = @(), [string[]]$Hang = @(), [string[]]$Disabled = @(), [string[]]$NoZip = @(), [string[]]$ReadOnlyAfter = @(), [string]$FailReason, [switch]$BlockStateWrite, [string[]]$Denied = @(), [string[]]$RoleUnknown = @(), [switch]$ConsumptionDenied, [switch]$HangRoleCheck, [switch]$ListWarning, [switch]$LoseZipOnFold, [string]$CutAfter, [int]$CutStream = 1, [string]$CutKind = 'cut short', [switch]$SnapshotFails, [object]$LockedStreamFile = $null)
        $Id = { param($L) $script:Subs[$L].Id }
        [pscustomobject]@{
            Tenant        = $script:Tenant
            Subscriptions = @($Subs | ForEach-Object { [pscustomobject]@{ Id = $script:Subs[$_].Id; Name = $script:Subs[$_].Name; State = $(if ($Disabled -contains $_) { 'Disabled' } else { 'Enabled' }) } })
            FailIds       = @($Fail | ForEach-Object { & $Id $_ })
            HangIds       = @($Hang | ForEach-Object { & $Id $_ })
            NoZipIds      = @($NoZip | ForEach-Object { & $Id $_ })
            ReadOnlyAfterIds = @($ReadOnlyAfter | ForEach-Object { & $Id $_ })
            FailReason    = $FailReason
            BlockStateWrite = [bool]$BlockStateWrite
            SnapshotFails = [bool]$SnapshotFails
            LockedStreamFile = $LockedStreamFile
            DeniedIds     = @($Denied | ForEach-Object { & $Id $_ })
            RoleUnknownIds = @($RoleUnknown | ForEach-Object { & $Id $_ })
            ConsumptionDenied = [bool]$ConsumptionDenied
            HangRoleCheck = [bool]$HangRoleCheck
            ListWarning   = [bool]$ListWarning
            LoseZipOnFold = [bool]$LoseZipOnFold
            CutStreamFile = $(if ($CutAfter) { [pscustomobject]@{ AfterId = (& $Id $CutAfter); Stream = $CutStream; Kind = $CutKind } } else { $null })
        } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:Scenario -Encoding utf8
    }

    # One run of the wrapper as its own process, stdin closed. -Streams 0 leaves
    # -ParallelStreams out, so the run picks the automatic value. -EndWhen is
    # polled while the run is going; once it is true the process tree is killed,
    # as when a session ends. A run that has not ended after $TimeoutSeconds is
    # stopped and the test fails.
    function script:Invoke-Wrapper
    {
        param([string[]]$Arguments = @(), [int]$Streams = 1, [hashtable]$Environment = @{}, [scriptblock]$EndWhen, [int]$TimeoutSeconds = 300, [switch]$StrictMode, [switch]$KeepLock, [string]$Wrapper = $script:Wrapper)
        $All = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Wrapper, '-TenantID', $script:Tenant)
        if ($Streams -gt 0) { $All += @('-ParallelStreams', [string]$Streams) }
        $All += @($Arguments)
        $Label = ((@($All | Select-Object -Skip 7) + @(if ($StrictMode) { '(strict mode)' })) -join ' ')
        # With -StrictMode the wrapper runs under Set-StrictMode -Version Latest,
        # set by the shell that starts it.
        if ($StrictMode) { $All = @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', ("Set-StrictMode -Version Latest; & '{0}' {1}; exit `$LASTEXITCODE" -f $Wrapper, (@($All | Select-Object -Skip 5) -join ' '))) }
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
        foreach ($Key in $Environment.Keys) { $Info.Environment[$Key] = [string]$Environment[$Key] }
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
            $script:CaseRuns.Add([pscustomobject]@{ Arguments = $Label; ExitCode = 'none (stopped after the timeout)'; Ended = $Ended; Text = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n"); Error = [string]$Err.Result })
            throw ('The wrapper run did not end within {0} seconds.' -f $TimeoutSeconds)
        }
        $Proc.WaitForExit()
        # A run ended this way is killed, so it leaves its run lock, which no run
        # takes over: the next run would stop on it and print the command that
        # removes it. Unless the case is about that stop (-KeepLock), that
        # command is run here, as a user would run it.
        if ($Ended -and -not $KeepLock)
        {
            foreach ($Lock in @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter '.run-lock-*.json' -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $Lock.FullName -Force }
        }
        $Text = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n")
        # A masked run prints tokens: read its lines with the names and ids they stand for.
        if ($Arguments -contains '-Obfuscate') { $Text = @(ConvertFrom-RdaMaskedRunText -Text $Text -InventoryRoot $script:Root -HomeFolder $script:CaseHome) }
        $Run = [pscustomobject]@{ ExitCode = $Proc.ExitCode; Text = $Text; Error = [string]$Err.Result }
        $script:CaseRuns.Add([pscustomobject]@{ Arguments = $Label; ExitCode = $Proc.ExitCode; Ended = $Ended; Text = $Text; Error = $Run.Error })
        if ($EndWhen -and -not $Ended) { throw 'The run ended before the point at which the test ends it.' }
        return $Run
    }

    # True once each listed subscription's collection has started to hang.
    function script:Test-Hanging
    {
        param([string[]]$Letters)
        @($Letters | Where-Object { -not (Test-Path -LiteralPath (Join-Path $script:CaseHome ('hang-' + $script:Subs[$_].Id))) }).Count -eq 0
    }

    # The resume state as written, or $null when there is none.
    function script:Read-State
    {
        if (-not (Test-Path -LiteralPath $script:State)) { return $null }
        $Raw = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        return [pscustomobject]@{
            Completed = @($Raw.CompletedSubscriptionIds | Where-Object { $_ } | Sort-Object)
            Failed    = @($Raw.FailedAttempts | Where-Object { $_ } | ForEach-Object { $_.Id } | Sort-Object)
        }
    }

    # The per-stream state files, and every other file whose name starts like one.
    function script:Get-StreamFiles
    {
        if (-not (Test-Path -LiteralPath $script:Root)) { return @() }
        @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter ('.resume-state-{0}-stream-*.json' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())))
    }
    function script:Get-StreamLikeFiles
    {
        if (-not (Test-Path -LiteralPath $script:Root)) { return @() }
        @(Get-ChildItem -LiteralPath $script:Root -Force -File | Where-Object { $_.Name -like ('.resume-state-{0}-stream-*' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())) })
    }
    # The ids the per-stream state files record as completed, and as failed.
    function script:Get-StreamCompletedIds
    {
        @(script:Get-StreamFiles | ForEach-Object { $Raw = Get-Content -LiteralPath $_.FullName -Raw; if ($Raw) { @(($Raw | ConvertFrom-Json).Completed) } } | Where-Object { $_ } | Sort-Object -Unique)
    }
    function script:Get-StreamFailedIds
    {
        @(script:Get-StreamFiles | ForEach-Object { $Raw = Get-Content -LiteralPath $_.FullName -Raw; if ($Raw) { @(($Raw | ConvertFrom-Json).FailedAttempts | Where-Object { $_ } | ForEach-Object { $_.Id }) } } | Where-Object { $_ } | Sort-Object -Unique)
    }

    # The ids of the subscriptions a run collected, sorted.
    function script:Get-Collected
    {
        param($Run)
        @($Run.Text | ForEach-Object { if ($_ -match '^(?:\[stream-\d+\] processing \(\d+ of \d+\): |Processing subscription: ).+ \((sub-[a-z]+)\)$') { $Matches[1] } } | Sort-Object)
    }
    function script:Get-RecoveryLines { param($Run) @($Run.Text | Where-Object { $_ -like 'Recovered per-stream state*' }) }
    # The stream count the run printed ('Parallelism: -ParallelStreams <n> ...').
    function script:Get-StreamCount { param($Run) foreach ($Line in $Run.Text) { if ($Line -match '^Parallelism: -ParallelStreams (\d+) ') { return [int]$Matches[1] } }; return 0 }
    function script:Get-RemoveWarningLines { param($Run) @($Run.Text | Where-Object { $_ -like 'WARNING: Could not remove the *' -or $_ -like '  The resume state file * is kept, so the next -Resume*' -or $_ -like '  The next run reads it again*' -or $_ -like 'WARNING: The resume state file * could not be written or read back*' }) }
    # The ERROR lines of a run, a stream's included.
    function script:Get-ErrorLines { param($Run) @($Run.Text | Where-Object { $_ -match '^(\[stream-\d+\] )?ERROR' }) }
    # The resume state file as written, or $null.
    function script:Read-StateFile { if (Test-Path -LiteralPath $script:State) { Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json } }
    function script:Get-StreamWarningLines { param($Run) @($Run.Text | Where-Object { $_ -like 'WARNING: The per-stream state file*' }) }
    function script:Test-CleanLine { param($Run) @($Run.Text | Where-Object { $_ -eq 'Resume state cleared (clean run).' }).Count -eq 1 }
    function script:Get-Ids { param([string[]]$Letters) @($Letters | ForEach-Object { $script:Subs[$_].Id } | Sort-Object) }
    # The ids the resume state lists as completed, or none when there is no state.
    function script:Get-StateCompleted { $S = script:Read-State; if ($null -eq $S) { return @() } @($S.Completed | Sort-Object -Unique) }

    # Every entry of every zip under the inventory root, the zips inside them
    # included: { Zip; Name; Text }.
    function script:Get-ZipEntries
    {
        $Found = [System.Collections.Generic.List[object]]::new()
        $ReadArchive = {
            param([System.IO.Compression.ZipArchive]$Archive, [string]$Label)
            foreach ($Entry in @($Archive.Entries))
            {
                $Buffer = [System.IO.MemoryStream]::new()
                $Stream = $Entry.Open()
                try { $Stream.CopyTo($Buffer) } finally { $Stream.Dispose() }
                $Found.Add([pscustomobject]@{ Zip = $Label; Name = $Entry.FullName; Text = [System.Text.Encoding]::UTF8.GetString($Buffer.ToArray()) })
                if ($Entry.FullName -like '*.zip')
                {
                    $Buffer.Position = 0
                    $Inner = [System.IO.Compression.ZipArchive]::new($Buffer, [System.IO.Compression.ZipArchiveMode]::Read)
                    try { & $ReadArchive $Inner ($Label + '!' + $Entry.FullName) } finally { $Inner.Dispose() }
                }
            }
        }
        foreach ($Zip in @(Get-ChildItem -LiteralPath $script:Root -Recurse -Force -File -Filter '*.zip'))
        {
            $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip.FullName)
            try { & $ReadArchive $Archive $Zip.Name } finally { $Archive.Dispose() }
        }
        return $Found.ToArray()
    }

    # The subscription ids of the per-subscription reports inside the newest
    # consolidated zip, sorted.
    function script:Get-NewestBundleReportIds
    {
        $Newest = @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter 'AllSubscriptions_*.zip' | Sort-Object LastWriteTimeUtc | Select-Object -Last 1)
        if ($Newest.Count -eq 0) { return @() }
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Newest[0].FullName)
        try { @($Archive.Entries | Where-Object { $_.FullName -like 'ResourcesReport_*.zip' } | ForEach-Object { $_.FullName -replace '^.*\d(sub-[a-z]+)\.zip$', '$1' } | Sort-Object) }
        finally { $Archive.Dispose() }
    }

    # Interrupted 3-stream run over A to F: streams 0, 1 and 2 hold A and D, B
    # and E, C and F; A, B and C complete, then D, E and F hang and the run is
    # ended. -Fail makes the listed ones of A, B and C fail instead.
    function script:New-InterruptedStreamState
    {
        param([hashtable]$Streams, [hashtable]$Names = @{})
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        foreach ($Stream in $Streams.Keys)
        {
            $Completed = @()
            $Reports = @()
            foreach ($Letter in @($Streams[$Stream]))
            {
                $Id = $script:Subs[$Letter].Id
                $Stamp = '20260101000000000' + $Id
                $Folder = Join-Path $script:Root ('ResourcesReport' + $Stamp)
                New-Item -ItemType Directory -Path $Folder -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $Folder ('Inventory_ResourcesReport_{0}.json' -f $Stamp)) -Value ('{"VirtualMachines":[{"Name":"vm","Subscription":"' + $Id + '"}]}') -Encoding utf8
                Set-Content -LiteralPath (Join-Path $Folder ('ResourcesReport_{0}.html' -f $Stamp)) -Value '<html></html>' -Encoding utf8
                $Zip = Join-Path $Folder ('ResourcesReport_{0}.zip' -f $Stamp)
                Compress-Archive -Path (Join-Path $Folder '*') -DestinationPath $Zip -Force
                (Get-Item -LiteralPath $Folder).LastWriteTime = (Get-Date).AddHours(-1)
                Get-ChildItem -LiteralPath $Folder -File | ForEach-Object { $_.LastWriteTime = (Get-Date).AddHours(-1) }
                $Completed += $Id
                $Reports += [pscustomobject]@{ Id = $Id; Name = $script:Subs[$Letter].Name; Zip = [System.IO.Path]::GetRelativePath($script:Root, $Zip); Obfuscated = $false }
            }
            $Name = if ($Names.ContainsKey($Stream)) { $Names[$Stream] } else { '.resume-state-{0}-stream-{1}.json' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()), $Stream }
            [pscustomobject]@{ Tenant = $script:Tenant; StreamId = [string]$Stream; Completed = @($Completed); FailedAttempts = @(); Reports = @($Reports) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $script:Root $Name) -Encoding utf8
        }
    }

    # Interrupted 3-stream run over A to F: streams 0, 1 and 2 hold A and D, B
    # and E, C and F; A, B and C complete, then D, E and F hang and the run is
    # ended. -Fail makes the listed ones of A, B and C fail instead.
    function script:Invoke-InterruptedThreeStreamRun
    {
        param([string[]]$Fail = @())
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D', 'E', 'F' -Fail $Fail -Hang 'D', 'E', 'F'
        $Expected = @('A', 'B', 'C' | Where-Object { $Fail -notcontains $_ } | ForEach-Object { $script:Subs[$_].Id }) -join ','
        $null = script:Invoke-Wrapper -Streams 3 -EndWhen { (script:Test-Hanging 'D', 'E', 'F') -and ((script:Get-StreamCompletedIds) -join ',') -eq $Expected }
        @(script:Get-StreamFiles).Count | Should -Be 3
    }

    # --- Resume by default ---------------------------------------------------
    # The calls the stand-in ResourceInventory.ps1 logged ('<id>|Obfuscate=..|
    # SkipMetrics=..|SkipConsumption=..|Window=<start>..<end>'), and the usage
    # paths the up-front consumption check read, since the last Clear-Calls.
    function script:Get-Calls { @(Get-ChildItem -LiteralPath $script:CaseHome -File -Filter 'call-*.log' | ForEach-Object { Get-Content -LiteralPath $_.FullName }) }
    function script:Get-UsagePaths { @(Get-ChildItem -LiteralPath $script:CaseHome -File -Filter 'usage-*.log' | ForEach-Object { Get-Content -LiteralPath $_.FullName }) }
    function script:Clear-Calls { Get-ChildItem -LiteralPath $script:CaseHome -File | Where-Object { $_.Name -like 'call-*.log' -or $_.Name -like 'usage-*.log' } | Remove-Item -Force }

    # Set (or, with a $null value, remove) keys of the resume state file. A run
    # record key (start time, settings, cost window) is set the same way in the
    # per-stream state files of the same run that carry a record, as the run
    # would have written them, unless -MainOnly.
    function script:Set-StateKeys
    {
        param([hashtable]$Keys, [switch]$MainOnly)
        $Raw = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        $Apply = {
            param($Obj, [string[]]$Only)
            foreach ($Key in $Keys.Keys)
            {
                if ($Only -and $Only -notcontains $Key) { continue }
                if ($null -eq $Keys[$Key]) { $Obj.PSObject.Properties.Remove($Key) }
                else { $Obj | Add-Member -NotePropertyName $Key -NotePropertyValue $Keys[$Key] -Force }
            }
        }
        & $Apply $Raw $null
        $Raw | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:State -Encoding utf8
        if ($MainOnly) { return }
        $RecordKeys = @('RunStartedAt', 'RunSettings', 'ConsumptionWindowStart', 'ConsumptionWindowEnd')
        foreach ($File in @(script:Get-StreamFiles))
        {
            $Obj = Get-Content -LiteralPath $File.FullName -Raw | ConvertFrom-Json
            if ([string]$Obj.RunId -ne [string]$Raw.RunId -or $null -eq $Obj.PSObject.Properties['RunSettings']) { continue }
            & $Apply $Obj $RecordKeys
            $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $File.FullName -Encoding utf8
        }
    }

    # The start time the resume state file records, as the start line shows it.
    function script:Get-StateStartText
    {
        $Raw = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        $When = $Raw.PSObject.Properties['RunStartedAt']
        # A version that records no start time: a text no start line holds, so
        # the test goes on to the run and fails on what the run does.
        if ($null -eq $When) { return '(no start time recorded)' }
        $When = $When.Value
        if ($When -isnot [datetime]) { $When = [datetime]::Parse([string]$When, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
        return ($When.ToUniversalTime().ToString('d MMM yyyy HH:mm', [cultureinfo]::InvariantCulture) + ' UTC')
    }

    # The lines a test reads to tell how a run started.
    function script:Get-StartLines
    {
        param($Run)
        @($Run.Text | Where-Object { $_ -like 'Starting a new run*' -or $_ -like 'Continuing the *' -or $_ -like 'The unfinished run*' -or $_ -like 'WARNING: The unfinished run*' -or $_ -like 'WARNING: The start time*' -or $_ -like 'The start time of the unfinished run*' -or $_ -like 'The resume state file was written by an earlier version*' })
    }

    # Today's cost window as '<start>..<end>' (Get-ConsumptionWindow's rule, UTC).
    function script:Get-ConsumptionWindowText
    {
        $Now = [datetime]::UtcNow
        return ('{0}..{1}' -f $Now.AddDays(-31).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture), $Now.AddDays(-1).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture))
    }

    $script:DefaultSettingsText = 'none of -Obfuscate, -SkipMetrics, -SkipConsumption, -IncludeDisabled, -IncludeNetworkResources'

    # An interrupted run over A to D. One stream: A and B complete, then C
    # hangs. Two streams (A and C, B and D): A and B complete, then C and D hang.
    function script:Invoke-InterruptedRun
    {
        param([int]$Streams = 1, [string[]]$Arguments = @(), [switch]$KeepLock)
        $script:HangLetters = if ($Streams -gt 1) { @('C', 'D') } else { @('C') }
        $script:InterruptStreams = $Streams
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang $script:HangLetters
        $EndWhen = {
            $Done = if ($script:InterruptStreams -gt 1) { script:Get-StreamCompletedIds } else { script:Get-StateCompleted }
            (script:Test-Hanging $script:HangLetters) -and ((@($Done) -join ',') -eq 'sub-a,sub-b')
        }
        $null = script:Invoke-Wrapper -Arguments $Arguments -Streams $Streams -EndWhen $EndWhen -KeepLock:$KeepLock
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path $script:TestBase)) { Remove-Item -Path $script:TestBase -Recurse -Force }
}

Describe 'A run without -Resume continues the unfinished run' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'skips what it completed and says so; after a clean end the next run starts a new run (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        script:Invoke-InterruptedRun -Streams $Streams
        $Started = script:Get-StateStartText

        $R1 = script:Invoke-Wrapper -Streams $Streams
        $R1.ExitCode | Should -Be 0
        script:Get-StartLines $R1 | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
        script:Get-Collected $R1 | Should -Be (script:Get-Ids 'C', 'D')
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Test-CleanLine $R1 | Should -BeTrue
        script:Read-State | Should -BeNullOrEmpty

        # The next two runs: nothing is unfinished, so each starts a new run.
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams $Streams
            $R.ExitCode | Should -Be 0
            script:Get-StartLines $R | Should -Be @('Starting a new run.')
            script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
            script:Read-State | Should -BeNullOrEmpty
        }
    }

    It 'with -Fresh starts a new run that collects everything again, and the next run starts a new run (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        script:Invoke-InterruptedRun -Streams $Streams
        $Started = script:Get-StateStartText
        $EarlierReports = @(Get-ChildItem -LiteralPath $script:Root -Recurse -Force | Where-Object { $_.FullName -like '*ResourcesReport*' } | ForEach-Object { $_.FullName })

        $R1 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams $Streams
        $R1.ExitCode | Should -Be 0
        script:Get-StartLines $R1 | Should -Be @(('Starting a new run (-Fresh). The unfinished run started {0} is not continued: this run collects every subscription again.' -f $Started))
        script:Get-Collected $R1 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $R1.Text | Should -Not -Contain 'Skipping (already completed): Sub A (sub-a)'
        script:Read-State | Should -BeNullOrEmpty
        foreach ($Path in $EarlierReports) { Test-Path -LiteralPath $Path | Should -BeTrue -Because ('-Fresh does not delete or move {0}' -f $Path) }

        $R2 = script:Invoke-Wrapper -Streams $Streams
        $R2.ExitCode | Should -Be 0
        script:Get-StartLines $R2 | Should -Be @('Starting a new run.')
    }

    It 'a new run that is interrupted in turn drops the earlier run''s completed list, so the run that continues it collects what it did not' {
        # Run 1 completes A and B; -Fresh then completes A and is interrupted at B.
        script:Invoke-InterruptedRun -Streams 1
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'B'
        $null = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1 -EndWhen { (script:Test-Hanging 'B') -and ((script:Get-StateCompleted) -join ',') -eq 'sub-a' }
        script:Get-StateCompleted | Should -Be @('sub-a')
        $FreshStarted = script:Get-StateStartText
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'

        $R = script:Invoke-Wrapper -Streams 1
        $R.ExitCode | Should -Be 0
        script:Get-StartLines $R | Should -Be @(('Continuing the run started {0} (1 of 4 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $FreshStarted, $script:DefaultSettingsText)) -Because 'only the -Fresh run''s completion counts'
        script:Get-Collected $R | Should -Be (script:Get-Ids 'B', 'C', 'D')
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
    }
}

Describe 'A run whose settings differ from the unfinished run''s stops before it collects' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'names the setting, does not sign in, collect or write the resume state, leaves only its transcript and releases its lock, and stops the same way again; the same settings continue (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        script:Invoke-InterruptedRun -Streams $Streams -Arguments '-Obfuscate'
        $Started = script:Get-StateStartText
        $Before = Get-Content -LiteralPath $script:State -Raw
        # Every file but a run lock, with its content: the killed run's lock was removed with the command its stop prints, and each run here releases its own.
        $Snapshot = { @(Get-ChildItem -LiteralPath $script:Root -Force -Recurse -File | Where-Object { $_.Name -notlike '.run-lock-*' } | ForEach-Object { '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } | Sort-Object) }
        $FilesBefore = & $Snapshot
        script:Clear-Calls

        $Expected = @(
            ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the unfinished run started {0} used other settings than this run, and one consolidated zip must not mix them.' -f $Started)
            '  -Obfuscate: on in the unfinished run, off in this run.'
            '  Next: run the same command with the unfinished run''s settings (-Obfuscate) to continue it, or pass -Fresh to start a new run that collects every subscription again.'
        )
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams $Streams
            $R.ExitCode | Should -Be 1
            @($R.Text | Where-Object { $_ -like 'ERROR: This run stops here*' -or $_ -like '  -Obfuscate: *' -or $_ -like '  Next: run the same command with*' }) | Should -Be $Expected
            @($R.Text | Where-Object { $_ -like '  To share a plain report masked*' }) | Should -BeNullOrEmpty -Because 'the unfinished run was masked already'
            script:Get-Calls | Should -BeNullOrEmpty
            script:Get-UsagePaths | Should -BeNullOrEmpty -Because 'the stop comes before the up-front checks'
            Get-Content -LiteralPath $script:State -Raw | Should -Be $Before
            # What the stop leaves out: no sign-in, no collection, no resume-state
            # write. What it writes, as every run does: its transcript, and the
            # run lock, released at the stop.
            @($R.Text | Where-Object { $_ -like 'Existing session detected*' -or $_ -like 'Subscriptions visible:*' }) | Should -BeNullOrEmpty
            $FilesNow = & $Snapshot
            @($FilesBefore | Where-Object { $FilesNow -notcontains $_ }) | Should -BeNullOrEmpty -Because 'no file is changed or removed'
            $Added = @($FilesNow | Where-Object { $FilesBefore -notcontains $_ })
            $Added.Count | Should -Be 1
            $Added[0] | Should -BeLike '*RunAllSubscriptions_transcript_*'
            $FilesBefore = $FilesNow
            @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter '.run-lock-*') | Should -BeNullOrEmpty
        }

        # With -Obfuscate it continues: every subscription collected masked.
        $R3 = script:Invoke-Wrapper -Arguments '-Obfuscate' -Streams $Streams
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: -Obfuscate. Pass -Fresh to start over.' -f $Started))
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|Obfuscate=True|*' }) | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Read-State | Should -BeNullOrEmpty

        $R4 = script:Invoke-Wrapper -Streams $Streams
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @('Starting a new run.')
    }

    It 'after an unfinished plain run, a run with -Obfuscate stops and names the offline mask of the plain report' {
        script:Invoke-InterruptedRun -Streams 1
        $Started = script:Get-StateStartText
        script:Clear-Calls
        $R = script:Invoke-Wrapper -Arguments '-Obfuscate' -Streams 1
        $R.ExitCode | Should -Be 1
        @($R.Text | Where-Object { $_ -like 'ERROR: This run stops here*' -or $_ -like '  -Obfuscate: *' -or $_ -like '  To share a plain report masked*' }) | Should -Be @(
            ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the unfinished run started {0} used other settings than this run, and one consolidated zip must not mix them.' -f $Started)
            '  -Obfuscate: off in the unfinished run, on in this run.'
            '  To share a plain report masked without collecting again, mask it offline: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip of the plain run, once it has finished> (docs/offline-obfuscate.md).'
        )
        script:Get-Calls | Should -BeNullOrEmpty
    }

    # A run that continues may turn the metrics off with -SkipMetrics: the
    # subscriptions collected earlier keep their metrics, the rest have none, and
    # the end of the run, RunSummary.log and MainSummary.html name the ones
    # without. The record keeps the start settings and when the metrics went
    # off, so a later run must keep -SkipMetrics: one without it stops.
    It 'a run that continues may turn the metrics off with -SkipMetrics, never on again, and the run lists the subscriptions without metrics (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        # Run 1 collects metrics: A and B complete, then the run is ended.
        script:Invoke-InterruptedRun -Streams $Streams
        $Started = script:Get-StateStartText
        # Run 2 adds -SkipMetrics: it collects C, then D hangs and the run is ended.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'D'
        script:Clear-Calls
        $script:OffStreams = $Streams
        $R2 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams $Streams -EndWhen {
            $Done = if ($script:OffStreams -gt 1) { @(script:Get-StreamCompletedIds) } else { @(script:Get-StateCompleted) }
            (script:Test-Hanging 'D') -and ($Done -contains 'sub-c')
        }
        $R2.Text | Should -Contain ('Metrics off: the unfinished run started {0} collected metrics, and this run continues it with -SkipMetrics, so the subscriptions it collects have none; those collected earlier in the run keep theirs. The end of this run, its RunSummary.log and its MainSummary.html list the subscriptions without metrics. To go on after this run, run the same command without -Fresh or -ResumeFailedOnly, with -Resume, and keep -SkipMetrics (the commands this run prints carry it); for metrics on every subscription, run the same command without -Resume or -SkipMetrics, with -Fresh, to start a new run that collects every subscription again.' -f $Started)
        script:Get-StartLines $R2 | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: -SkipMetrics. Pass -Fresh to start over.' -f $Started))
        @(script:Get-Calls | Where-Object { $_ -notlike '*|SkipMetrics=True|*' }) | Should -BeNullOrEmpty
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $Raw = script:Read-StateFile
        $Raw.RunSettings.SkipMetrics | Should -BeFalse -Because 'the record keeps the settings the run started with'
        $Raw.PSObject.Properties['MetricsOffSince'] | Should -Not -BeNullOrEmpty
        $OffAt = $Raw.MetricsOffSince
        if ($OffAt -isnot [datetime]) { $OffAt = [datetime]::Parse([string]$OffAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
        $Off = $OffAt.ToUniversalTime().ToString('d MMM yyyy HH:mm', [cultureinfo]::InvariantCulture) + ' UTC'

        # Run 3 without -SkipMetrics: turning the metrics on again stops the run, and the state is kept as it was.
        $Before = Get-Content -LiteralPath $script:State -Raw
        script:Clear-Calls
        $R3 = script:Invoke-Wrapper -Streams $Streams
        $R3.ExitCode | Should -Be 1
        @($R3.Text | Where-Object { $_ -like 'ERROR: This run stops here*' -or $_ -like '  -SkipMetrics: *' -or $_ -like '  Next: run the same command with*' }) | Should -Be @(
            ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the unfinished run started {0} used other settings than this run, and one consolidated zip must not mix them.' -f $Started)
            ('  -SkipMetrics: on in the unfinished run since {0}, when a run that continued it turned the metrics off; off in this run. A run that continues it cannot turn them on again.' -f $Off)
            '  Next: run the same command with the unfinished run''s settings (-SkipMetrics) to continue it, or pass -Fresh to start a new run that collects every subscription again.'
        )
        script:Get-Calls | Should -BeNullOrEmpty
        Get-Content -LiteralPath $script:State -Raw | Should -Be $Before

        # Run 4 with -SkipMetrics: continues, collects D without metrics, and lists C and D.
        $R4 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams $Streams
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @(('Continuing the run started {0} (3 of 4 subscriptions done). Settings: -SkipMetrics. Pass -Fresh to start over.' -f $Started))
        @($R4.Text | Where-Object { $_ -like 'Metrics off:*' }) | Should -BeNullOrEmpty -Because 'this run changes no setting'
        script:Get-Collected $R4 | Should -Be (script:Get-Ids 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|SkipMetrics=True|*' }) | Should -BeNullOrEmpty
        $At = [array]::IndexOf([string[]]$R4.Text, ('Metrics Turned Off:      2 subscription(s) - -SkipMetrics turned the metrics off part way through this run ({0}), so their reports have no metrics; the subscriptions collected earlier in the run keep theirs' -f $Off))
        $At | Should -BeGreaterThan -1
        @($R4.Text[($At + 1)..($At + 2)]) | Should -Be @('  - Sub C (sub-c)', '  - Sub D (sub-d)')
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $Bundle = @(script:Get-ZipEntries | Where-Object { $_.Zip -like 'AllSubscriptions_*' -and $_.Zip -notlike '*!*' })
        $Log = @(@($Bundle | Where-Object { $_.Name -eq 'RunSummary.log' })[0].Text -split "`r?`n")
        $Log | Should -Contain '  Metrics turned off subs       : 2'
        $Head = [array]::IndexOf([string[]]$Log, 'Metrics turned off subscriptions (detail; -SkipMetrics part way through the run, so their reports have no metrics; the others keep theirs):')
        $Head | Should -BeGreaterThan -1
        @($Log[($Head + 1)..($Head + 2)]) | Should -Be @('  - Sub C (sub-c)', '  - Sub D (sub-d)')
        $Main = @($Bundle | Where-Object { $_.Name -eq 'MainSummary.html' })[0].Text
        $Main | Should -BeLike '*<b>Metrics turned off: 2 subscription(s).</b> -SkipMetrics turned the metrics off part way through the run, so the reports of these subscriptions have no metrics; the others keep theirs: Sub C, Sub D</div>*'
        script:Read-State | Should -BeNullOrEmpty

        # Run 5: nothing is unfinished, so a run without -SkipMetrics starts a new run with metrics.
        $R5 = script:Invoke-Wrapper -Streams $Streams
        $R5.ExitCode | Should -Be 0
        script:Get-StartLines $R5 | Should -Be @('Starting a new run.')
        @($R5.Text | Where-Object { $_ -like 'Metrics Turned Off:*' }) | Should -BeNullOrEmpty
    }

    It 'a run that starts with -SkipMetrics names no subscription without metrics' {
        script:Invoke-InterruptedRun -Streams 1 -Arguments '-SkipMetrics'
        $R = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams 1
        $R.ExitCode | Should -Be 0
        @($R.Text | Where-Object { $_ -like 'Metrics off:*' -or $_ -like 'Metrics Turned Off:*' }) | Should -BeNullOrEmpty
        $Log = @(script:Get-ZipEntries | Where-Object { $_.Zip -like 'AllSubscriptions_*' -and $_.Zip -notlike '*!*' -and $_.Name -eq 'RunSummary.log' })[0].Text
        $Log | Should -Not -BeLike '*Metrics turned off*'
    }

    It 'with -Fresh starts a new unmasked run whose zip holds only its own reports, and the next run starts a new run' {
        script:Invoke-InterruptedRun -Streams 1 -Arguments '-Obfuscate'
        script:Clear-Calls
        $R1 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R1.ExitCode | Should -Be 0
        script:Get-Collected $R1 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|Obfuscate=False|*' }) | Should -BeNullOrEmpty
        @($R1.Text | Where-Object { $_ -like 'Skipping (already completed)*' }) | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-StartLines $R2 | Should -Be @('Starting a new run.')
    }

    It 'stops for settings it cannot read (<Case>), and -Fresh starts a new run' -ForEach @(
        @{ Case = 'not an object'; Value = 'yes'; Problem = 'they are not a JSON object' }
        @{ Case = 'a value that is text'; Value = [pscustomobject]@{ Obfuscate = 'true'; SkipMetrics = $false; SkipConsumption = $false; IncludeDisabled = $false }; Problem = 'Obfuscate is not true or false' }
        @{ Case = 'a setting left out'; Value = [pscustomobject]@{ Obfuscate = $false; SkipMetrics = $false; SkipConsumption = $false }; Problem = 'IncludeDisabled is not recorded' }
    ) {
        script:Invoke-InterruptedRun -Streams 1
        script:Set-StateKeys @{ RunSettings = $Value }
        $Before = Get-Content -LiteralPath $script:State -Raw
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the resume state file records the settings of the unfinished run, but they cannot be read ({0}), so this run cannot check that it collects the same way.' -f $Problem)
            Get-Content -LiteralPath $script:State -Raw | Should -Be $Before
        }
        $R3 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
    }
}

Describe 'The age of the unfinished run' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It '<Days> days old, <Label>: <Outcome>' -ForEach @(
        @{ Days = 6; Label = 'no switch'; Arguments = @(); Outcome = 'continues' }
        @{ Days = 8; Label = 'no switch'; Arguments = @(); Outcome = 'starts a new run' }
        @{ Days = 8; Label = '-Resume'; Arguments = @('-Resume'); Outcome = 'continues with a warning' }
        @{ Days = 8; Label = '-ResumeMaxAgeDays 10'; Arguments = @('-ResumeMaxAgeDays', '10'); Outcome = 'continues' }
        @{ Days = 8; Label = 'no switch and -Obfuscate'; Arguments = @('-Obfuscate'); Outcome = 'starts a new run' }
    ) {
        script:Invoke-InterruptedRun -Streams 1
        script:Set-StateKeys @{ RunStartedAt = ([datetime]::UtcNow.AddDays(-$Days).ToString('o', [cultureinfo]::InvariantCulture)) }
        $Started = script:Get-StateStartText
        $EarlierReports = @(Get-ChildItem -LiteralPath $script:Root -Recurse -Force | Where-Object { $_.FullName -like '*ResourcesReport*' } | ForEach-Object { $_.FullName })
        $EarlierReports.Count | Should -BeGreaterThan 5 -Because 'the interrupted run wrote the folders and zips of A and B'
        $R = script:Invoke-Wrapper -Arguments $Arguments -Streams 1
        $R.ExitCode | Should -Be 0
        $Continue = 'Continuing the run started {0} (2 of 4 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText
        switch ($Outcome)
        {
            'continues'
            {
                script:Get-StartLines $R | Should -Be @($Continue)
                script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
            }
            'starts a new run'
            {
                script:Get-StartLines $R | Should -Be @(('The unfinished run started {0}, more than 7 days ago; starting a new run. The new run replaces it when it begins to collect. To continue the unfinished run instead, stop this run before that and run the same command with -Resume and that run''s settings.' -f $Started))
                script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
                # The earlier run's report folders and zips stay on disk.
                foreach ($Path in $EarlierReports) { Test-Path -LiteralPath $Path | Should -BeTrue -Because ('the new run does not delete or move {0}' -f $Path) }
            }
            'continues with a warning'
            {
                script:Get-StartLines $R | Should -Be @(
                    ('WARNING: The unfinished run started {0}, more than 7 days ago. This run continues it because -Resume was passed; the metrics of the subscriptions it starts cover a later period than those collected earlier in that run.' -f $Started)
                    $Continue
                )
                script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
            }
        }
        script:Read-State | Should -BeNullOrEmpty
        $Next = script:Invoke-Wrapper -Streams 1
        $Next.ExitCode | Should -Be 0
        script:Get-StartLines $Next | Should -Be @('Starting a new run.')
    }

    It 'a start time that is <Case> is treated as past the limit: a run without -Resume starts a new run, -Resume continues with a warning' -ForEach @(
        @{ Case = 'not a date'; Value = 'yesterday'; Problem = 'The start time of the unfinished run cannot be read from the resume state file (it is not a date), so its age is not known' }
        @{ Case = 'a number'; Value = 12; Problem = 'The start time of the unfinished run cannot be read from the resume state file (it is not a date), so its age is not known' }
        @{ Case = 'missing'; Value = $null; Problem = 'The start time of the unfinished run cannot be read from the resume state file (it is not recorded), so its age is not known' }
    ) {
        foreach ($Given in '-Resume', 'none')
        {
            script:New-Case
            script:Invoke-InterruptedRun -Streams 1
            script:Set-StateKeys @{ RunStartedAt = $Value }
            $Arguments = if ($Given -eq 'none') { @() } else { @($Given) }
            $R = script:Invoke-Wrapper -Arguments $Arguments -Streams 1
            $R.ExitCode | Should -Be 0
            if ($Given -eq 'none')
            {
                script:Get-StartLines $R | Should -Be @(('{0}; starting a new run. The new run replaces it when it begins to collect. To continue the unfinished run instead, stop this run before that and run the same command with -Resume and that run''s settings.' -f $Problem))
                script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
            }
            else
            {
                script:Get-StartLines $R | Should -Be @(
                    ('WARNING: {0}. This run continues it because -Resume was passed; the metrics of the subscriptions it starts cover a later period than those collected earlier in that run.' -f $Problem)
                    ('Continuing the unfinished run (its start time cannot be read; 2 of 4 subscriptions done). Settings: {0}. Pass -Fresh to start over.' -f $script:DefaultSettingsText)
                )
                script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
            }
            script:Read-State | Should -BeNullOrEmpty
        }
    }
}

Describe 'A run that starts over for the age of the unfinished run leaves that run''s state as it is until it begins to collect' -Skip:$IsWindows {
    BeforeAll {
        # A copy of the tool without the stream worker: a run with two streams
        # stops with exit 1 after every check, right before it collects.
        $script:NoWorkerRoot = Join-Path $script:TestBase 'tool-no-worker'
        Copy-Item -LiteralPath $script:ToolRoot -Destination $script:NoWorkerRoot -Recurse -Force
        Remove-Item -LiteralPath (Join-Path $script:NoWorkerRoot 'Run-AllSubscriptions.Stream.ps1') -Force
        $script:NoWorker = Join-Path $script:NoWorkerRoot 'Run-AllSubscriptions.ps1'

        # Every resume state file, main and per stream, by name and content.
        function script:Get-StatePrint
        {
            @(Get-ChildItem -LiteralPath $script:Root -Force -File | Where-Object { $_.Name -like '.resume-state*' } | Sort-Object Name | ForEach-Object { '{0} {1}' -f $_.Name, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash })
        }
        # An interrupted run over A to D (A and B done) that started $Days ago.
        function script:Invoke-OldRun
        {
            param([int]$Streams = 1, [double]$Days = 8)
            script:Invoke-InterruptedRun -Streams $Streams
            script:Set-StateKeys @{ RunStartedAt = ([datetime]::UtcNow.AddDays(-$Days).ToString('o', [cultureinfo]::InvariantCulture)) }
        }
        function script:Get-OverLine { param([string]$Started, [int]$Days = 7) 'The unfinished run started {0}, more than {1} days ago; starting a new run. The new run replaces it when it begins to collect. To continue the unfinished run instead, stop this run before that and run the same command with -Resume and that run''s settings.' -f $Started, $Days }
        function script:New-RetryEntry { param([string]$Letter, [int]$Attempts) [pscustomobject]@{ Id = $script:Subs[$Letter].Id; Name = $script:Subs[$Letter].Name; Attempts = $Attempts; LastFailedAt = '2026-01-01T00:00:00.0000000Z'; Reason = 'an earlier failure' } }
        # The retry list of the resume state file as '<id>=<failed runs>', sorted.
        function script:Get-RetryCounts { @((script:Read-StateFile).FailedAttempts | Where-Object { $_ } | ForEach-Object { '{0}={1}' -f $_.Id, $_.Attempts } | Sort-Object) }
        # The lines that say the state was saved, cleared or not saved.
        function script:Get-SavedLines { param($Run) @($Run.Text | Where-Object { $_ -match 'Resume state cleared|clean run|\bsaved\b|could not be written|persist' }) }
        # -Resume goes on with the unfinished run and completes it; the run after it is a new run.
        function script:Assert-OldRunGoesOn
        {
            script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
            $Go = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1
            $Go.ExitCode | Should -Be 0
            @($Go.Text | Where-Object { $_ -like 'Continuing the *2 of 4 subscriptions done*' }).Count | Should -Be 1
            script:Get-Collected $Go | Should -Be (script:Get-Ids 'C', 'D')
            script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
            script:Read-State | Should -BeNullOrEmpty
            $After = script:Invoke-Wrapper -Streams 1
            $After.ExitCode | Should -Be 0
            script:Get-StartLines $After | Should -Be @('Starting a new run.')
        }
    }
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'stopped by the usage check, <Case>: every state file keeps its bytes, no line says the state was saved, and -Resume goes on with the unfinished run' -ForEach @(
        @{ Case = 'with a resume state file and two per-stream files'; Main = $true; Files = 3 }
        @{ Case = 'with two per-stream files only'; Main = $false; Files = 2 }
    ) {
        script:Invoke-OldRun -Streams 2
        $Started = script:Get-StateStartText
        if (-not $Main) { Remove-Item -LiteralPath $script:State -Force }
        $Before = script:Get-StatePrint
        $Before.Count | Should -Be $Files
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -ConsumptionDenied
        $R = script:Invoke-Wrapper -Streams 2
        $R.ExitCode | Should -Be 1
        $R.Text | Should -Contain (script:Get-OverLine $Started)
        script:Get-Collected $R | Should -BeNullOrEmpty
        script:Get-StatePrint | Should -Be $Before
        script:Get-SavedLines $R | Should -BeNullOrEmpty
        @($R.Text | Where-Object { $_ -like '*written by another run*' }) | Should -BeNullOrEmpty
        script:Assert-OldRunGoesOn
    }

    It 'stopped right before it collects, <Case>: every state file keeps its bytes, and -Resume goes on with the unfinished run' -ForEach @(
        @{ Case = 'after it drops a retry entry of a subscription that is gone'; Streams = 1; Gone = $true; Scenario = @{} }
        @{ Case = 'after it drops a not readable subscription that is gone'; Streams = 1; GoneNotReadable = $true; Scenario = @{} }
        @{ Case = 'after its role check gives no clear answer for one'; Streams = 1; Scenario = @{ RoleUnknown = @('D') } }
        @{ Case = 'after its role check finds one not readable'; Streams = 1; Scenario = @{ Denied = @('D') } }
        @{ Case = 'after all of these, with per-stream files too'; Streams = 2; Gone = $true; GoneNotReadable = $true; Scenario = @{ RoleUnknown = @('D'); Denied = @('A') } }
    ) {
        script:Invoke-OldRun -Streams $Streams
        $Keys = @{}
        if ($Gone) { $Keys['FailedAttempts'] = @(@((script:Read-StateFile).FailedAttempts | Where-Object { $_ }) + (script:New-RetryEntry 'F' 1)) }
        if ($GoneNotReadable) { $Keys['NotReadableSubscriptionIds'] = @('sub-e') }
        if ($Keys.Count -gt 0) { script:Set-StateKeys $Keys -MainOnly }
        $Before = script:Get-StatePrint
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' @Scenario
        $R = script:Invoke-Wrapper -Streams 2 -Wrapper $script:NoWorker
        $R.ExitCode | Should -Be 1
        @($R.Text | Where-Object { $_ -like 'ERROR: parallel worker script not found at *' }).Count | Should -Be 1
        script:Get-StatePrint | Should -Be $Before
        script:Get-SavedLines $R | Should -BeNullOrEmpty
        script:Assert-OldRunGoesOn
    }

    It 'killed in its role check: every state file keeps its bytes, and -Resume goes on with the unfinished run' {
        script:Invoke-OldRun -Streams 2
        $Before = script:Get-StatePrint
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -HangRoleCheck
        $null = script:Invoke-Wrapper -Streams 2 -EndWhen { Test-Path -LiteralPath (Join-Path $script:CaseHome 'hang-role') }
        script:Get-StatePrint | Should -Be $Before
        script:Assert-OldRunGoesOn
    }

    It 'a check-only run (-PreflightOnly) leaves every state file as it was, and says how a run would start' {
        script:Invoke-OldRun -Streams 2
        $Started = script:Get-StateStartText
        $Before = script:Get-StatePrint
        $R = script:Invoke-Wrapper -Arguments '-PreflightOnly' -Streams 2
        $R.ExitCode | Should -Be 0
        $R.Text | Should -Contain ('  A run would say: ' + (script:Get-OverLine $Started))
        script:Get-StatePrint | Should -Be $Before
        script:Assert-OldRunGoesOn
    }

    It 'names an entry its role check takes off the retry list once, and leaves the file as it was' {
        script:Invoke-OldRun -Streams 1
        $Before = script:Get-StatePrint
        script:Get-RetryCounts | Should -Be @('sub-c=1')
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Denied 'C'
        $R = script:Invoke-Wrapper -Streams 2 -Wrapper $script:NoWorker
        $R.ExitCode | Should -Be 1
        @($R.Text | Where-Object { $_ -like 'Taken off the retry list: Sub C (sub-c): the signed-in identity has no read role on it*' }).Count | Should -Be 1
        script:Get-StatePrint | Should -Be $Before
        script:Assert-OldRunGoesOn
    }

    It 'going on, it writes its own state in one step, removes the per-stream files, and takes the retry entries with the higher count, also one only a per-stream file holds' {
        script:Invoke-OldRun -Streams 2
        $OldId = [string](script:Read-StateFile).RunId
        # C only in its stream's file, with 2 failed runs; D with 2 in the resume state file and 1 in its stream's file.
        script:Set-StateKeys @{ FailedAttempts = @(script:New-RetryEntry 'D' 2) } -MainOnly
        foreach ($File in @(script:Get-StreamFiles))
        {
            $Obj = Get-Content -LiteralPath $File.FullName -Raw | ConvertFrom-Json
            foreach ($Entry in @($Obj.FailedAttempts | Where-Object { $_.Id -eq 'sub-c' })) { $Entry.Attempts = 2 }
            $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $File.FullName -Encoding utf8
        }
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'A'
        $R = script:Invoke-Wrapper -Streams 1 -EndWhen { script:Test-Hanging 'A' }
        script:Get-StreamFiles | Should -BeNullOrEmpty
        $New = script:Read-StateFile
        [string]$New.RunId | Should -Not -Be $OldId
        ([datetime]::UtcNow - ([datetime]$New.RunStartedAt).ToUniversalTime()).TotalHours | Should -BeLessThan 1
        @($New.CompletedSubscriptionIds | Where-Object { $_ }) | Should -BeNullOrEmpty
        script:Get-RetryCounts | Should -Be @('sub-a=1', 'sub-c=2', 'sub-d=2')
        @($R.Text | Where-Object { $_ -like '*was moved aside to*' -or $_ -like '*written by another run*' }) | Should -BeNullOrEmpty
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $Next = script:Invoke-Wrapper -Streams 1
        $Next.ExitCode | Should -Be 0
        script:Get-Collected $Next | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Read-State | Should -BeNullOrEmpty
    }

    It 'ended after its state is written and before the per-stream files are gone, the next run goes on with it and moves those files aside' {
        script:Invoke-OldRun -Streams 2
        $Old = @(script:Get-StreamFiles | ForEach-Object { @{ Path = $_.FullName; Text = (Get-Content -LiteralPath $_.FullName -Raw) } })
        $Old.Count | Should -Be 2
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'A'
        $null = script:Invoke-Wrapper -Streams 1 -EndWhen { script:Test-Hanging 'A' }
        foreach ($File in $Old) { Set-Content -LiteralPath $File.Path -Value $File.Text -NoNewline -Encoding utf8 }
        script:Get-RetryCounts | Should -Be @('sub-a=1', 'sub-c=1', 'sub-d=1')
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $Next = script:Invoke-Wrapper -Streams 1
        $Next.ExitCode | Should -Be 0
        @($Next.Text | Where-Object { $_ -like 'Continuing the run started *0 of 4 subscriptions done*' }).Count | Should -Be 1
        @($Next.Text | Where-Object { $_ -like '*was moved aside to *' }).Count | Should -Be 2
        script:Get-Collected $Next | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Get-StreamFiles | Should -BeNullOrEmpty
        script:Read-State | Should -BeNullOrEmpty
    }

    It 'whose state cannot be written stops with exit 1 and leaves the unfinished run whole: its per-stream files hold <Case>' -ForEach @(
        @{ Case = 'retry entries'; Retry = $true }
        @{ Case = 'completed subscriptions only'; Retry = $false }
    ) {
        script:Invoke-OldRun -Streams 2
        if (-not $Retry)
        {
            foreach ($File in @(script:Get-StreamFiles))
            {
                $Obj = Get-Content -LiteralPath $File.FullName -Raw | ConvertFrom-Json
                $Obj.FailedAttempts = @()
                $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $File.FullName -Encoding utf8
            }
        }
        $Before = script:Get-StatePrint
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -BlockStateWrite
        $R = script:Invoke-Wrapper -Streams 2
        $R.ExitCode | Should -Be 1
        $R.Text | Should -Contain ('ERROR: The resume state file {0} could not be written with the retry entries of the per-stream files of an earlier run, so they are kept. Free disk space or fix the folder, then run again. Nothing was collected (exit 1).' -f $script:State)
        script:Get-Collected $R | Should -BeNullOrEmpty
        script:Get-StatePrint | Should -Be $Before
        script:Assert-OldRunGoesOn
    }

    It 'that cannot take its place stops with exit 1 and leaves the unfinished run whole: <Case>' -ForEach @(
        @{ Case = 'a per-stream file of that run is locked'; Main = $true; Files = 3; Scenario = @{ LockedStreamFile = 1 }; Line = 'ERROR: Could not remove the per-stream resume state file * of an earlier run: *being used by another process*' }
        @{ Case = 'a per-stream file of that run is locked, and it has no resume state file'; Main = $false; Files = 2; Scenario = @{ LockedStreamFile = 1 }; Line = 'ERROR: Could not remove the per-stream resume state file * of an earlier run: *being used by another process*' }
        @{ Case = 'the first sign-in copy for the streams cannot be written'; Main = $true; Files = 3; Scenario = @{ SnapshotFails = $true }; Line = 'ERROR: could not snapshot Az context for stream workers: *No space left on device*' }
    ) {
        script:Invoke-OldRun -Streams 2
        if (-not $Main) { Remove-Item -LiteralPath $script:State -Force }
        $Before = script:Get-StatePrint
        $Before.Count | Should -Be $Files
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' @Scenario
        # Twice: a second try of the same command finds the unfinished run again.
        foreach ($Try in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams 2
            $R.ExitCode | Should -Be 1 -Because ("try {0}: {1}" -f $Try, ($R.Text -join ' | '))
            @($R.Text | Where-Object { $_ -like $Line }).Count | Should -Be 1 -Because ($R.Text -join ' | ')
            script:Get-Collected $R | Should -BeNullOrEmpty
            script:Get-StatePrint | Should -Be $Before
            @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter '.rda-stream-azcontext-*').Count | Should -Be 0
        }
        script:Assert-OldRunGoesOn
    }

    It 'with a per-stream file that is not the right shape prints no warning about it, removes it and ends clean' {
        script:Invoke-OldRun -Streams 2
        $File = @(script:Get-StreamFiles | Sort-Object Name)[1]
        $Obj = Get-Content -LiteralPath $File.FullName -Raw | ConvertFrom-Json
        $Obj.Completed = 'sub-b'
        $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $File.FullName -Encoding utf8
        $R = script:Invoke-Wrapper -Streams 2
        $R.ExitCode | Should -Be 0
        script:Get-StreamWarningLines $R | Should -BeNullOrEmpty
        script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Get-StreamLikeFiles | Should -BeNullOrEmpty
        script:Read-State | Should -BeNullOrEmpty
    }

    It 'the same for an unfinished run <Case>: a stop before it collects leaves the state as it was, and -Resume goes on' -ForEach @(
        @{ Case = 'past an age limit set by hand (-ResumeMaxAgeDays 3)'; Days = 4; Arguments = @('-ResumeMaxAgeDays', '3'); Line = 'The unfinished run started {0}, more than 3 days ago' }
        @{ Case = 'whose start time is in the future'; Days = -3; Arguments = @(); Line = 'The resume state file records a start time in the future for the unfinished run ({0}), so its age is not known' }
        @{ Case = 'whose start time cannot be read'; Days = 0; Text = 'yesterday'; Arguments = @(); Line = 'The start time of the unfinished run cannot be read from the resume state file (it is not a date), so its age is not known' }
    ) {
        script:Invoke-OldRun -Streams 2 -Days $Days
        $Started = script:Get-StateStartText
        if ($Text) { script:Set-StateKeys @{ RunStartedAt = $Text } }
        $Before = script:Get-StatePrint
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -ConsumptionDenied
        $R = script:Invoke-Wrapper -Arguments $Arguments -Streams 2
        $R.ExitCode | Should -Be 1
        $R.Text | Should -Contain (($Line -f $Started) + '; starting a new run. The new run replaces it when it begins to collect. To continue the unfinished run instead, stop this run before that and run the same command with -Resume and that run''s settings.')
        script:Get-StatePrint | Should -Be $Before
        script:Assert-OldRunGoesOn
    }

    Context 'It collects nothing: <Case>' -ForEach @(
        @{ Case = 'no subscription is enabled'; Scenario = @{ Disabled = @('A', 'B', 'C', 'D') }; Code = 0; KeptLines = 1 }
        @{ Case = 'the role check leaves out every subscription'; Scenario = @{ RoleUnknown = @('A', 'B', 'C', 'D') }; Code = 1; KeptLines = 0 }
    ) {
        BeforeEach {
            $script:KeptLine = 'This run has no subscription to collect, so it ends here and writes nothing into the resume state: the unfinished run is kept as it was. Once one of its subscriptions is enabled again, the same command with -Resume and that run''s settings continues it.'
            script:Invoke-OldRun -Streams 2
            script:Set-StateKeys @{ FailedAttempts = @(script:New-RetryEntry 'C' 2) } -MainOnly
            $script:OverLine = script:Get-OverLine (script:Get-StateStartText)
            $script:Before = script:Get-StatePrint
            script:Set-Scenario -Subs 'A', 'B', 'C', 'D' @Scenario
        }

        It 'a line that names -Resume speaks of the unfinished run, the state is not cleared and no line calls the run clean' {
            $R = script:Invoke-Wrapper -Streams 2
            $R.ExitCode | Should -Be $Code
            @($R.Text | Where-Object { $_ -match '-Resume\b' }) | Should -Be @($script:OverLine; if ($KeptLines -eq 1) { $script:KeptLine })
            script:Get-SavedLines $R | Should -BeNullOrEmpty
            script:Get-StatePrint | Should -Be $script:Before
            script:Assert-OldRunGoesOn
        }

        It 'no line promises a retry list for a later run, and the file keeps the entries and counts of the unfinished run' {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be $Code
            @($R.Text | Where-Object { $_ -match 'Pending Retries|Retry Limit Reached|on the retry list|-ResumeFailedOnly to' }) | Should -BeNullOrEmpty
            script:Get-RetryCounts | Should -Be @('sub-c=2')
        }

        It 'the next run starts over and says so again, counts no failed run, and the run after it collects every subscription' {
            foreach ($N in 1, 2)
            {
                $R = script:Invoke-Wrapper -Streams $N
                $R.ExitCode | Should -Be $Code
                script:Get-StartLines $R | Should -Be @($script:OverLine)
                script:Get-StatePrint | Should -Be $script:Before
            }
            script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 0
            script:Get-StartLines $R | Should -Be @($script:OverLine)
            script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
            script:Read-State | Should -BeNullOrEmpty
            script:Get-StreamFiles | Should -BeNullOrEmpty
        }
    }

    It 'with no subscription enabled and a retry entry a listing with warnings does not show, it ends with exit 2 and keeps the state' {
        script:Invoke-OldRun -Streams 1
        script:Set-StateKeys @{ FailedAttempts = @(script:New-RetryEntry 'F' 1) } -MainOnly
        $Before = script:Get-StatePrint
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Disabled 'A', 'B', 'C', 'D' -ListWarning
        $R = script:Invoke-Wrapper -Streams 1
        $R.ExitCode | Should -Be 2
        $R.Text | Should -Contain 'Exit code 2: 1 subscription(s) on the retry list are not in this run''s subscription listing (see Kept on the retry list above).'
        script:Get-StatePrint | Should -Be $Before
    }
}

Describe 'The cost window of a continued run' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'is the one the run recorded at its start, for the up-front check and every subscription (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        script:Invoke-InterruptedRun -Streams $Streams
        $Raw = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        $Today = script:Get-ConsumptionWindowText
        "$($Raw.ConsumptionWindowStart)..$($Raw.ConsumptionWindowEnd)" | Should -Be $Today -Because 'a new run records its window at its start'
        # As if the run had started three days ago, and is continued now.
        script:Set-StateKeys @{ RunStartedAt = [datetime]::UtcNow.AddDays(-3).ToString('o', [cultureinfo]::InvariantCulture); ConsumptionWindowStart = '2026-01-01'; ConsumptionWindowEnd = '2026-01-31' }
        script:Clear-Calls
        $R = script:Invoke-Wrapper -Streams $Streams
        $R.ExitCode | Should -Be 0
        $R.Text | Should -Contain 'Cost window: 2026-01-01 to 2026-01-31, recorded when the run started.'
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-Calls | ForEach-Object { ($_ -split '\|')[-1] } | Sort-Object -Unique) | Should -Be @('Window=2026-01-01..2026-01-31')
        @(script:Get-Calls).Count | Should -Be 2
        @(script:Get-UsagePaths).Count | Should -BeGreaterThan 0
        @(script:Get-UsagePaths | Where-Object { $_ -notmatch 'reportedStartTime=2026-01-01' -or $_ -notmatch 'reportedEndTime=2026-01-31' }) | Should -BeNullOrEmpty
    }

    It 'that is <Case> is replaced by today''s, with a warning, and recorded for the runs after it' -ForEach @(
        @{ Case = 'not a date'; Start = '2026-13-01'; End = '2026-01-31'; Problem = 'it is not two yyyy-MM-dd dates, the start not after the end' }
        @{ Case = 'the wrong way round'; Start = '2026-02-01'; End = '2026-01-01'; Problem = 'it is not two yyyy-MM-dd dates, the start not after the end' }
        @{ Case = 'missing'; Start = $null; End = $null; Problem = 'it is not recorded' }
    ) {
        script:Invoke-InterruptedRun -Streams 1
        script:Set-StateKeys @{ ConsumptionWindowStart = $Start; ConsumptionWindowEnd = $End }
        script:Clear-Calls
        # Stop the continued run once C is collected, so the next run reads what it recorded.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'D'
        $Today = script:Get-ConsumptionWindowText
        $R = script:Invoke-Wrapper -Streams 1 -EndWhen { (script:Test-Hanging 'D') -and ((script:Get-StateCompleted) -join ',') -eq 'sub-a,sub-b,sub-c' }
        $R.Text | Should -Contain ('WARNING: The resume state file holds no cost window this run can use ({0}), so this run uses today''s: {1}. Subscriptions collected earlier in the run may cover other days.' -f $Problem, ($Today -replace '\.\.', ' to '))
        $Raw = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        "$($Raw.ConsumptionWindowStart)..$($Raw.ConsumptionWindowEnd)" | Should -Be $Today
        $Raw.RunSettings.Obfuscate | Should -BeFalse
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        $R2.Text | Should -Contain ('Cost window: {0}, recorded when the run started.' -f ($Today -replace '\.\.', ' to '))
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'D')
    }
}

Describe '-ResumeFailedOnly with no unfinished run, and -Fresh with -Resume' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It '-ResumeFailedOnly stops with exit 1 and starts nothing, twice; then a run without it starts a new run' {
        script:Set-Scenario -Subs 'A', 'B'
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain 'ResumeFailedOnly: stopped (exit 1): there is no unfinished run to retry. No resume state file for this tenant is in the inventory folder, so there is no retry list. It did not sign in, collect anything or write the resume state.'
            $R.Text | Should -Contain '  Next: run the same command without -ResumeFailedOnly. It starts a new run that collects every subscription.'
            $R.Text | Should -Not -Contain 'ResumeFailedOnly: no failed subscriptions in resume state. Nothing to retry.'
            script:Get-Collected $R | Should -BeNullOrEmpty
            Test-Path -LiteralPath $script:State | Should -BeFalse
            @($R.Text | Where-Object { $_ -like 'Existing session detected*' -or $_ -like 'Subscriptions visible:*' }) | Should -BeNullOrEmpty -Because 'the stop comes before sign-in'
        }
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }

    It '-ResumeFailedOnly with a resume state file that is <Case> stops with exit 1 and says the file cannot be read' -ForEach @(@{ Case = 'empty'; Content = '' }, @{ Case = 'not JSON'; Content = '{ cut' }) {
        script:Set-Scenario -Subs 'A', 'B'
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        Set-Content -LiteralPath $script:State -Value $Content -NoNewline
        $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        $R.ExitCode | Should -Be 1
        $R.Text | Should -Contain 'ResumeFailedOnly: stopped (exit 1): there is no unfinished run to retry. The resume state file for this tenant cannot be read (it is empty, not JSON, or for another tenant), so there is no retry list. It did not sign in, collect anything or write the resume state.'
        script:Get-Collected $R | Should -BeNullOrEmpty
    }

    It '-Fresh with <Other> stops with exit 1 before it signs in, collects anything or writes the resume state' -ForEach @(@{ Other = '-Resume' }, @{ Other = '-ResumeFailedOnly' }) {
        script:Invoke-InterruptedRun -Streams 1
        $Before = Get-Content -LiteralPath $script:State -Raw
        $R = script:Invoke-Wrapper -Arguments '-Fresh', $Other -Streams 1
        $R.ExitCode | Should -Be 1
        $R.Text | Should -Contain ('ERROR: -Fresh starts a new run and {0} continues the unfinished one, so they cannot be used together. This run stops here (exit 1), before it signs in, collects anything or writes the resume state.' -f $Other)
        script:Get-Collected $R | Should -BeNullOrEmpty
        Get-Content -LiteralPath $script:State -Raw | Should -Be $Before
    }

    It '-ResumeFailedOnly continues the unfinished run, with its start line, and retries only its retry list' {
        script:Set-Scenario -Subs 'A', 'B', 'C' -Fail 'B' -Hang 'C'
        $null = script:Invoke-Wrapper -Streams 1 -EndWhen { (script:Test-Hanging 'C') -and (script:Read-State).Failed -contains 'sub-b' }
        $Started = script:Get-StateStartText
        script:Set-Scenario -Subs 'A', 'B', 'C'
        $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        script:Get-StartLines $R | Should -Be @(('Continuing the run started {0} (1 of 3 subscriptions done). Settings: {1}. To start over, run the same command without -ResumeFailedOnly or -Resume, with -Fresh.' -f $Started, $script:DefaultSettingsText))
        # Sub C is on the retry list too: its failed-run count was written before
        # its collection, and the run ended in it.
        script:Get-Collected $R | Should -Be (script:Get-Ids 'B', 'C')
    }
}

Describe 'A resume state file written before runs recorded their start time and settings' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'is continued with a line that says neither can be checked, and the run records both for the runs after it' {
        script:Invoke-InterruptedRun -Streams 1
        script:Set-StateKeys @{ RunStartedAt = $null; RunSettings = $null; ConsumptionWindowStart = $null; ConsumptionWindowEnd = $null }
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'D'
        $R1 = script:Invoke-Wrapper -Streams 1 -EndWhen { (script:Test-Hanging 'D') -and ((script:Get-StateCompleted) -join ',') -eq 'sub-a,sub-b,sub-c' }
        script:Get-StartLines $R1 | Should -Be @(
            'The resume state file was written by an earlier version, which did not record when its run started, with which settings or which cost window, so this run cannot check them. It continues that run, as -Resume does, uses its own cost window, and records its own start time, settings and cost window in the file once it starts collecting.'
            ('Continuing the unfinished run (its start time is not recorded; 2 of 4 subscriptions done). Settings: {0}. Pass -Fresh to start over.' -f $script:DefaultSettingsText)
        )
        script:Get-Collected $R1 | Should -Be (script:Get-Ids 'C', 'D')
        $Raw = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        $Raw.RunSettings.Obfuscate | Should -BeFalse
        $Raw.PSObject.Properties['RunStartedAt'] | Should -Not -BeNullOrEmpty
        # The next run checks them: other settings stop it.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $R2 = script:Invoke-Wrapper -Arguments '-Obfuscate' -Streams 1
        $R2.ExitCode | Should -Be 1
        $R2.Text | Should -Contain '  -Obfuscate: off in the unfinished run, on in this run.'
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'D')
    }
}

Describe 'Resume by default under strict mode' -Skip:$IsWindows {
    BeforeAll {
        # The strict-mode errors that older code on these paths prints (the role
        # check, the consumption check, the end-of-run summary): each is the file
        # and the start of the source line the error quotes. Any other error,
        # whatever variable it names, fails the test.
        $script:KnownStrictErrors = @(
            'Common.Functions.ps1|if ($RoleRecord.Failed)'
            'Common.Functions.ps1|if ($CheckResult.Failed)'
            'Run-AllSubscriptions.ps1|if ($ConsumptionRecords -gt 0 -or $ConsumptionFailures.Count -gt 0)'
            'Run-AllSubscriptions.ps1|if ($ConsumptionFailures.Count -gt 0)'
            'Run-AllSubscriptions.ps1|if ($MetricsFailures.Count -gt 0)'
            'Run-AllSubscriptions.ps1|if ($CollectorFailuresList.Count -gt 0)'
            'Run-AllSubscriptions.ps1|if ($ConsumptionAuthSkipped.Count -gt 0)'
            'Run-AllSubscriptions.ps1|if ($MetricsAuthSkipped.Count -gt 0)'
            # Reached by the one-subscription, two-stream and empty-retry-list runs below.
            'Run-AllSubscriptions.ps1|if ($FailedAttempts.Count -eq 0)'
            'Run-AllSubscriptions.ps1|if ($ScopeForProbe.Count -gt 0)'
            'Run-AllSubscriptions.ps1|if (-not $SkipConsumption -and $ConsumptionCheckScope.Count -gt 0)'
            'Run-AllSubscriptions.ps1|elseif (($FailedAttempts.Count - $RetryLimited.Count) -gt 0)'
        )
        # Every strict-mode error a run printed on stderr, as '<file>|<source line>',
        # and every collection error it printed on stdout.
        function script:Get-StrictErrors
        {
            param($Run)
            $Found = [System.Collections.Generic.List[string]]::new()
            $File = $null
            foreach ($Line in @(([string]$Run.Error) -split "`r?`n"))
            {
                $Plain = $Line -replace "`e\[[0-9;]*m", ''
                if ($Plain -match '^\S+Exception: (.+):(\d+)\s*$' -or $Plain -match '^\S+: (/.+\.ps1):(\d+)\s*$') { $File = Split-Path -Path $Matches[1] -Leaf; continue }
                if ($null -ne $File -and $Plain -match '^\s*\d+ \|\s(.*)$')
                {
                    $Found.Add(('{0}|{1}' -f $File, $Matches[1].Trim().TrimEnd([char]0x2026).TrimEnd()))
                    $File = $null
                }
            }
            foreach ($Line in @($Run.Text | Where-Object { $_ -match '^(\[stream-\d+\] )?ERROR processing subscription ' }))
            {
                # The exit code read after each subscription, older code.
                if ($Line -notmatch "The variable '\`$LASTEXITCODE' cannot be retrieved because it has not been set\.$") { $Found.Add('stdout|' + $Line) }
            }
            return $Found.ToArray()
        }
        function script:Get-UnknownStrictErrors
        {
            param($Run)
            @(script:Get-StrictErrors $Run | Where-Object { $E = $_; @($script:KnownStrictErrors | Where-Object { $E -eq $_ -or $E.StartsWith($_) -or $_.StartsWith($E) }).Count -eq 0 })
        }
    }
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'the paths this change adds print no strict-mode error outside the known older-code list: a stop for settings, a continued run, -Fresh, -ResumeFailedOnly with nothing owed, and a continued wrongly shaped state file' {
        script:Invoke-InterruptedRun -Streams 1
        $Started = script:Get-StateStartText
        $Stop = script:Invoke-Wrapper -Arguments '-Obfuscate' -Streams 1 -StrictMode
        $Stop.ExitCode | Should -Be 1
        # Older code on these paths still prints strict-mode errors (above), so
        # the exit codes of the runs that pass it are not asserted here.
        $Continue = script:Invoke-Wrapper -Streams 1 -StrictMode
        script:Get-StartLines $Continue | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
        # The continued run ends clean and removes the state, so an interrupted
        # run comes first: -Fresh is then given an unfinished run to start over.
        script:Invoke-InterruptedRun -Streams 1
        $New = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1 -StrictMode
        @(script:Get-StartLines $New)[0] | Should -BeLike 'Starting a new run (-Fresh).*'
        $NoRun = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1 -StrictMode
        # A state file that is not the right shape, continued.
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        Set-Content -LiteralPath $script:State -Value ('{"TenantID": "' + $script:Tenant + '", "CompletedSubscriptionIds": "sub-x", "FailedAttempts": []}') -Encoding utf8
        $Shape = script:Invoke-Wrapper -Streams 1 -StrictMode
        @($Shape.Text | Where-Object { $_ -like 'WARNING: The resume state file*is not the right shape*' }).Count | Should -Be 1
        # A continued run with two streams; a run over one subscription; and
        # -ResumeFailedOnly over a kept state with an empty retry list.
        script:New-Case
        script:Invoke-InterruptedRun -Streams 2
        $Two = script:Invoke-Wrapper -Streams 2 -StrictMode
        script:New-Case
        script:Set-Scenario -Subs 'A'
        $One = script:Invoke-Wrapper -Streams 2 -StrictMode
        script:New-Case
        script:Invoke-InterruptedRun -Streams 1
        $EmptyList = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1 -StrictMode
        foreach ($R in $Stop, $Continue, $New, $NoRun, $Shape, $Two, $One, $EmptyList)
        {
            script:Get-UnknownStrictErrors $R | Should -BeNullOrEmpty
        }
    }

    It 'the check finds an error on a line it does not know' {
        $Fake = [pscustomobject]@{ Text = @('ERROR processing subscription Sub A: The property ''Removed'' cannot be found on this object.'); Error = "PropertyNotFoundException: /x/tool/Run-AllSubscriptions.ps1:1020`nLine |`n1020 |      foreach (`$Entry in `$NoRole.Removed)`n     |                         ~~~~~~~~`n" }
        @(script:Get-UnknownStrictErrors $Fake).Count | Should -Be 2
        $Known = [pscustomobject]@{ Text = @(); Error = "PropertyNotFoundException: /x/tool/Functions/Common.Functions.ps1:942`nLine |`n 942 |          if (`$RoleRecord.Failed)`n     |              ~~~~~`n" }
        script:Get-UnknownStrictErrors $Known | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-RunStart and its readers' {
    BeforeAll {
        . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        $script:Now = [datetime]::new(2026, 10, 30, 12, 0, 0, [System.DateTimeKind]::Utc)
        $script:Default = Get-RunDataSettings
        function script:New-Info
        {
            param($StartedAt = $script:Now.AddDays(-1), $Settings = $script:Default, [switch]$Legacy, [switch]$Missing, $SettingsProblem, $MetricsOffSince)
            $Values = [ordered]@{}
            if ($null -ne $MetricsOffSince) { $Values['MetricsOffSince'] = $MetricsOffSince }
            [pscustomobject]@{ Exists = -not $Missing; Legacy = [bool]$Legacy; StartedAt = $StartedAt; StartedAtProblem = $(if ($null -eq $StartedAt) { 'it is not a date' }); Settings = $Settings; SettingsProblem = $SettingsProblem; Window = $null; WindowProblem = 'it is not recorded'; Values = $Values }
        }
        # When a run turned the metrics off, as the record holds it (New-ResumeRunRecord).
        $script:OffSince = $script:Now.AddHours(-3).ToString('o', [cultureinfo]::InvariantCulture)
    }

    It '<Label> -> <Mode>' -ForEach @(
        @{ Label = 'no file, no switch'; Info = { script:New-Info -Missing }; Switches = @{}; Mode = 'New'; Reason = 'none' }
        @{ Label = 'only per-stream files, no switch'; Info = { $I = script:New-Info -Missing -Legacy; $I | Add-Member -NotePropertyName StreamOnly -NotePropertyValue $true -Force; $I }; Switches = @{}; Mode = 'Continue'; Reason = 'stream-only' }
        @{ Label = 'only per-stream files, -ResumeFailedOnly'; Info = { $I = script:New-Info -Missing -Legacy; $I | Add-Member -NotePropertyName StreamOnly -NotePropertyValue $true -Force; $I }; Switches = @{ ResumeFailedOnly = $true }; Mode = 'Continue'; Reason = 'stream-only' }
        @{ Label = 'only per-stream files, -Fresh'; Info = { $I = script:New-Info -Missing -Legacy; $I | Add-Member -NotePropertyName StreamOnly -NotePropertyValue $true -Force; $I }; Switches = @{ Fresh = $true }; Mode = 'New'; Reason = 'none' }
        @{ Label = 'no file, -Resume'; Info = { script:New-Info -Missing }; Switches = @{ Resume = $true }; Mode = 'New'; Reason = 'none' }
        @{ Label = 'no file, -ResumeFailedOnly'; Info = { script:New-Info -Missing }; Switches = @{ ResumeFailedOnly = $true }; Mode = 'Stop'; Reason = 'nothing-to-retry' }
        @{ Label = 'a run, no switch'; Info = { script:New-Info }; Switches = @{}; Mode = 'Continue'; Reason = 'continue' }
        @{ Label = 'a run, -Fresh'; Info = { script:New-Info }; Switches = @{ Fresh = $true }; Mode = 'New'; Reason = 'fresh' }
        @{ Label = 'a run, -Fresh -Resume'; Info = { script:New-Info }; Switches = @{ Fresh = $true; Resume = $true }; Mode = 'Stop'; Reason = 'fresh-with-resume' }
        @{ Label = 'no file, -Fresh -ResumeFailedOnly'; Info = { script:New-Info -Missing }; Switches = @{ Fresh = $true; ResumeFailedOnly = $true }; Mode = 'Stop'; Reason = 'fresh-with-resume' }
        @{ Label = 'exactly 7 days old'; Info = { script:New-Info -StartedAt $script:Now.AddDays(-7) }; Switches = @{}; Mode = 'Continue'; Reason = 'continue' }
        @{ Label = '7 days and a minute old'; Info = { script:New-Info -StartedAt $script:Now.AddDays(-7).AddMinutes(-1) }; Switches = @{}; Mode = 'New'; Reason = 'too-old' }
        @{ Label = 'two days in the future'; Info = { script:New-Info -StartedAt $script:Now.AddDays(2) }; Switches = @{}; Mode = 'New'; Reason = 'too-old' }
        @{ Label = 'an hour in the future'; Info = { script:New-Info -StartedAt $script:Now.AddHours(1) }; Switches = @{}; Mode = 'Continue'; Reason = 'continue' }
        @{ Label = 'old, -ResumeFailedOnly'; Info = { script:New-Info -StartedAt $script:Now.AddDays(-9) }; Switches = @{ ResumeFailedOnly = $true }; Mode = 'Continue'; Reason = 'old-explicit' }
        @{ Label = 'old, -Resume, other settings'; Info = { script:New-Info -StartedAt $script:Now.AddDays(-9) }; Switches = @{ Resume = $true; Obfuscate = $true }; Mode = 'Stop'; Reason = 'settings-differ' }
        @{ Label = 'old, no switch, other settings'; Info = { script:New-Info -StartedAt $script:Now.AddDays(-9) }; Switches = @{ Obfuscate = $true }; Mode = 'New'; Reason = 'too-old' }
        @{ Label = 'other settings, -ResumeFailedOnly'; Info = { script:New-Info }; Switches = @{ ResumeFailedOnly = $true; Obfuscate = $true }; Mode = 'Stop'; Reason = 'settings-differ' }
        @{ Label = 'unreadable settings'; Info = { script:New-Info -Settings $null -SettingsProblem 'they are not a JSON object' }; Switches = @{}; Mode = 'Stop'; Reason = 'settings-unreadable' }
        @{ Label = 'a file that is not the right shape, other settings'; Info = { $I = script:New-Info -Settings $null -SettingsProblem 'they are not recorded'; $I | Add-Member -NotePropertyName ShapeProblem -NotePropertyValue 'FailedAttempts is not a list' -Force; $I }; Switches = @{ Obfuscate = $true }; Mode = 'Continue'; Reason = 'wrong-shape' }
        @{ Label = 'an earlier version''s file, other settings'; Info = { script:New-Info -Legacy -StartedAt $null -Settings $null -SettingsProblem 'they are not recorded' }; Switches = @{ Obfuscate = $true }; Mode = 'Continue'; Reason = 'legacy' }
        # -SkipMetrics alone may turn the metrics off on a run that continues; nothing turns them on again.
        @{ Label = 'metrics off, no switch'; Info = { script:New-Info }; Switches = @{ SkipMetrics = $true }; Mode = 'Continue'; Reason = 'continue'; Off = $true }
        @{ Label = 'metrics off, -Resume'; Info = { script:New-Info }; Switches = @{ Resume = $true; SkipMetrics = $true }; Mode = 'Continue'; Reason = 'continue'; Off = $true }
        @{ Label = 'metrics off, -ResumeFailedOnly'; Info = { script:New-Info }; Switches = @{ ResumeFailedOnly = $true; SkipMetrics = $true }; Mode = 'Continue'; Reason = 'continue'; Off = $true }
        @{ Label = 'metrics off, old, -Resume'; Info = { script:New-Info -StartedAt $script:Now.AddDays(-9) }; Switches = @{ Resume = $true; SkipMetrics = $true }; Mode = 'Continue'; Reason = 'old-explicit'; Off = $true }
        @{ Label = 'metrics off, old, no switch'; Info = { script:New-Info -StartedAt $script:Now.AddDays(-9) }; Switches = @{ SkipMetrics = $true }; Mode = 'New'; Reason = 'too-old' }
        @{ Label = 'metrics off with another setting'; Info = { script:New-Info }; Switches = @{ SkipMetrics = $true; IncludeDisabled = $true }; Mode = 'Stop'; Reason = 'settings-differ' }
        @{ Label = 'metrics off, -Fresh'; Info = { script:New-Info }; Switches = @{ Fresh = $true; SkipMetrics = $true }; Mode = 'New'; Reason = 'fresh' }
        @{ Label = 'metrics turned off earlier, kept off'; Info = { script:New-Info -MetricsOffSince $script:OffSince }; Switches = @{ SkipMetrics = $true }; Mode = 'Continue'; Reason = 'continue' }
        @{ Label = 'metrics turned off earlier, on again'; Info = { script:New-Info -MetricsOffSince $script:OffSince }; Switches = @{}; Mode = 'Stop'; Reason = 'settings-differ' }
        @{ Label = 'metrics turned off earlier, on again, -ResumeFailedOnly'; Info = { script:New-Info -MetricsOffSince $script:OffSince }; Switches = @{ ResumeFailedOnly = $true }; Mode = 'Stop'; Reason = 'settings-differ' }
        @{ Label = 'metrics turned off at a time that cannot be read, on again'; Info = { script:New-Info -MetricsOffSince 'soon' }; Switches = @{}; Mode = 'Stop'; Reason = 'settings-differ' }
        @{ Label = 'a run that started with -SkipMetrics, metrics on'; Info = { script:New-Info -Settings (Get-RunDataSettings -SkipMetrics $true) }; Switches = @{}; Mode = 'Stop'; Reason = 'settings-differ' }
    ) {
        $Settings = Get-RunDataSettings -Obfuscate ([bool]$Switches.Obfuscate) -SkipMetrics ([bool]$Switches.SkipMetrics) -IncludeDisabled ([bool]$Switches.IncludeDisabled)
        $D = Resolve-RunStart -Info (& $Info) -Resume ([bool]$Switches.Resume) -ResumeFailedOnly ([bool]$Switches.ResumeFailedOnly) -Fresh ([bool]$Switches.Fresh) -Settings $Settings -Now $script:Now
        $D.Mode | Should -Be $Mode
        $D.Reason | Should -Be $Reason
        $D.ExitCode | Should -Be $(if ($Mode -eq 'Stop') { 1 } else { 0 })
        $D.MetricsOff | Should -Be ([bool]$Off)
    }

    It 'turns the metrics off on a run that continues: <Case>' -ForEach @(
        @{ Case = 'a recent run'; Days = -1; Switches = @{}; Age = $null }
        @{ Case = 'a run past the age limit, -Resume'; Days = -9; Switches = @{ Resume = $true }; Age = 'WARNING: The unfinished run started {0}, more than 7 days ago. This run continues it because -Resume was passed.' }
        @{ Case = '-ResumeFailedOnly'; Days = -1; Switches = @{ ResumeFailedOnly = $true }; Age = $null }
    ) {
        $StartedAt = $script:Now.AddDays($Days)
        $Started = Format-RunStartTime -Time $StartedAt
        $D = Resolve-RunStart -Info (script:New-Info -StartedAt $StartedAt) -Resume ([bool]$Switches.Resume) -ResumeFailedOnly ([bool]$Switches.ResumeFailedOnly) -Settings (Get-RunDataSettings -SkipMetrics $true) -Now $script:Now
        # The way to metrics on every subscription drops -SkipMetrics, and -Resume or -ResumeFailedOnly, which -Fresh does not take.
        $MetricsFreshHow = if ($Switches.ResumeFailedOnly) { 'run the same command without -ResumeFailedOnly, -Resume or -SkipMetrics, with -Fresh,' } else { 'run the same command without -Resume or -SkipMetrics, with -Fresh,' }
        $Expected = @(('Metrics off: the unfinished run started {0} collected metrics, and this run continues it with -SkipMetrics, so the subscriptions it collects have none; those collected earlier in the run keep theirs. The end of this run, its RunSummary.log and its MainSummary.html list the subscriptions without metrics. To go on after this run, run the same command without -Fresh or -ResumeFailedOnly, with -Resume, and keep -SkipMetrics (the commands this run prints carry it); for metrics on every subscription, {1} to start a new run that collects every subscription again.' -f $Started, $MetricsFreshHow))
        if ($Age) { $Expected += ($Age -f $Started) }
        @($D.Lines | ForEach-Object Text) | Should -Be $Expected
        @($D.Lines | ForEach-Object Colour | Sort-Object -Unique) | Should -Be @('Yellow')
        @($D.Differences) | Should -BeNullOrEmpty
        $D.MetricsOff | Should -BeTrue
        # That way starts a new run that collects metrics.
        $Way = Resolve-RunStart -Info (script:New-Info -StartedAt $StartedAt) -Fresh $true -Settings (Get-RunDataSettings) -Now $script:Now
        $Way.Mode | Should -Be 'New'
        $Way.Reason | Should -Be 'fresh'
        $Way.MetricsOff | Should -BeFalse
    }

    It 'stops a run that turns the metrics on again after a run turned them off, and names when; the way on carries -SkipMetrics' {
        $D = Resolve-RunStart -Info (script:New-Info -MetricsOffSince $script:OffSince) -Settings $script:Default -Now $script:Now
        $D.Mode | Should -Be 'Stop'
        $Started = Format-RunStartTime -Time $script:Now.AddDays(-1)
        $Off = Format-RunStartTime -Time $script:Now.AddHours(-3)
        @($D.Lines | ForEach-Object Text) | Should -Be @(
            ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the unfinished run started {0} used other settings than this run, and one consolidated zip must not mix them.' -f $Started)
            ('  -SkipMetrics: on in the unfinished run since {0}, when a run that continued it turned the metrics off; off in this run. A run that continues it cannot turn them on again.' -f $Off)
            '  Next: run the same command with the unfinished run''s settings (-SkipMetrics) to continue it, or pass -Fresh to start a new run that collects every subscription again.'
        )
        @($D.Differences | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.Stored, $_.Given }) | Should -Be @('SkipMetrics|True|False')
        # With another change too, each is named; the record's own -SkipMetrics start value does not show.
        $Two = Resolve-RunStart -Info (script:New-Info -MetricsOffSince $script:OffSince) -Settings (Get-RunDataSettings -Obfuscate $true) -Now $script:Now
        @($Two.Lines | ForEach-Object Text | Where-Object { $_ -like '  -*' }) | Should -Be @(
            '  -Obfuscate: off in the unfinished run, on in this run.'
            ('  -SkipMetrics: on in the unfinished run since {0}, when a run that continued it turned the metrics off; off in this run. A run that continues it cannot turn them on again.' -f $Off)
        )
        $Two.MetricsOff | Should -BeFalse
    }

    It 'New-ResumeRunRecord records when a run turned the metrics off, keeps it on every later run, and a new run has none' {
        $Window = Get-ConsumptionWindow -Now $script:Now
        $Stored = [pscustomobject]@{ Values = [ordered]@{ RunStartedAt = $script:Now.AddDays(-1).ToString('o', [cultureinfo]::InvariantCulture); RunSettings = [pscustomobject]$script:Default; ConsumptionWindowStart = 'x'; ConsumptionWindowEnd = 'y' } }
        $Off = Resolve-RunStart -Info (script:New-Info) -Settings (Get-RunDataSettings -SkipMetrics $true) -Now $script:Now
        $R1 = New-ResumeRunRecord -Start $Off -StoredRun $Stored -StoredRunId 'run-1' -StartedAt $script:Now -Settings (Get-RunDataSettings -SkipMetrics $true) -Window $Window
        $R1.Info['MetricsOffSince'] | Should -Be $script:Now.ToString('o', [cultureinfo]::InvariantCulture)
        $R1.Info['RunSettings'].SkipMetrics | Should -BeFalse -Because 'the settings stay as the run started'
        (Get-RunMetricsOff -Values $R1.Info).Text | Should -Be (Format-RunStartTime -Time $script:Now)
        # The next run continues with -SkipMetrics: the time is the first run's.
        $Stored2 = [pscustomobject]@{ Values = $R1.Info }
        $Keep = Resolve-RunStart -Info (script:New-Info -MetricsOffSince $R1.Info['MetricsOffSince']) -Settings (Get-RunDataSettings -SkipMetrics $true) -Now $script:Now.AddHours(1)
        $Keep.MetricsOff | Should -BeFalse
        $R2 = New-ResumeRunRecord -Start $Keep -StoredRun $Stored2 -StoredRunId 'run-1' -StartedAt $script:Now.AddHours(1) -Settings (Get-RunDataSettings -SkipMetrics $true) -Window $Window
        $R2.Info['MetricsOffSince'] | Should -Be $R1.Info['MetricsOffSince']
        # A run that keeps the metrics, and a new run: no key.
        $Same = Resolve-RunStart -Info (script:New-Info) -Settings $script:Default -Now $script:Now
        (New-ResumeRunRecord -Start $Same -StoredRun $Stored -StoredRunId 'run-1' -StartedAt $script:Now -Settings $script:Default -Window $Window).Info.Contains('MetricsOffSince') | Should -BeFalse
        $New = Resolve-RunStart -Info (script:New-Info) -Fresh $true -Settings (Get-RunDataSettings -SkipMetrics $true) -Now $script:Now
        (New-ResumeRunRecord -Start $New -StoredRun $Stored -StoredRunId 'run-1' -StartedAt $script:Now -Settings (Get-RunDataSettings -SkipMetrics $true) -Window $Window).Info.Contains('MetricsOffSince') | Should -BeFalse
        @(Get-ResumeRunInfoKeys) | Should -Contain 'MetricsOffSince' -Because 'every save of the state keeps the key'
    }

    It 'Get-RunMetricsOff reads <Case>' -ForEach @(
        @{ Case = 'no key'; Values = [ordered]@{}; Text = $null }
        @{ Case = 'an empty value'; Values = [ordered]@{ MetricsOffSince = '' }; Text = $null }
        @{ Case = 'a null value'; Values = [ordered]@{ MetricsOffSince = $null }; Text = $null }
        @{ Case = 'a UTC time'; Values = [ordered]@{ MetricsOffSince = '2026-10-30T09:00:00.0000000Z' }; Text = '30 Oct 2026 09:00 UTC' }
        @{ Case = 'a date ConvertFrom-Json made'; Values = [ordered]@{ MetricsOffSince = [datetime]::new(2026, 10, 30, 9, 0, 0, [System.DateTimeKind]::Utc) }; Text = '30 Oct 2026 09:00 UTC' }
        @{ Case = 'a text that is not a date'; Values = [ordered]@{ MetricsOffSince = 'soon' }; Text = 'a time that cannot be read' }
    ) {
        $Off = Get-RunMetricsOff -Values $Values
        if ($null -eq $Text) { $Off | Should -BeNullOrEmpty }
        else { $Off.Text | Should -Be $Text }
    }

    It 'New-CompletedReportRecord marks a report collected with -SkipMetrics, and Get-MetricsOffSubscriptions names the reports without metrics' {
        $Root = Join-Path $TestDrive 'inv'
        $Zip = Join-Path $Root 'ResourcesReport_1/ResourcesReport_1.zip'
        New-Item -ItemType Directory -Path (Split-Path $Zip) -Force | Out-Null
        Set-Content -LiteralPath $Zip -Value 'x'
        $With = New-CompletedReportRecord -InventoryRoot $Root -Id 'sub-a' -Name 'Sub A' -ZipPath $Zip -Obfuscated $false
        @($With.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'Zip', 'Obfuscated') -Because 'a report with metrics keeps the shape earlier runs wrote'
        $Without = New-CompletedReportRecord -InventoryRoot $Root -Id 'sub-c' -Name 'Sub C' -ZipPath $Zip -Obfuscated $false -NoMetrics $true
        $Without.NoMetrics | Should -BeTrue
        $Records = @($With, $Without, [pscustomobject]@{ Id = 'sub-e'; Name = 'Sub E'; Zip = 'x'; Obfuscated = $false; NoMetrics = 'yes' })
        $Carried = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }, [pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C' }, [pscustomobject]@{ Id = 'sub-e'; Name = 'Sub E' })
        $Collected = @([pscustomobject]@{ Id = 'sub-d'; Name = 'Sub D' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' })
        # This run collected with -SkipMetrics: its own subscriptions and the carried report collected so.
        @(Get-MetricsOffSubscriptions -Collected $Collected -Carried $Carried -Reports $Records -SkipMetrics $true | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id }) | Should -Be @('Sub B (sub-b)', 'Sub C (sub-c)', 'Sub D (sub-d)')
        # A run that collects metrics names only carried reports without them.
        @(Get-MetricsOffSubscriptions -Collected $Collected -Carried $Carried -Reports $Records -SkipMetrics $false | ForEach-Object { $_.Id }) | Should -Be @('sub-c')
        @(Get-MetricsOffSubscriptions -Collected @() -Carried @() -Reports @() -SkipMetrics $true) | Should -BeNullOrEmpty
    }

    It 'names every differing setting with the stored and the given value' {
        $Stored = Get-RunDataSettings -Obfuscate $true -IncludeDisabled $true
        $D = Resolve-RunStart -Info (script:New-Info -Settings $Stored) -Settings (Get-RunDataSettings -SkipConsumption $true) -Now $script:Now
        @($D.Lines | ForEach-Object Text | Where-Object { $_ -like '  -*' }) | Should -Be @(
            '  -Obfuscate: on in the unfinished run, off in this run.'
            '  -SkipConsumption: off in the unfinished run, on in this run.'
            '  -IncludeDisabled: on in the unfinished run, off in this run.'
        )
        @($D.Lines | ForEach-Object Text)[-1] | Should -Be '  Next: run the same command with the unfinished run''s settings (-Obfuscate -IncludeDisabled) to continue it, or pass -Fresh to start a new run that collects every subscription again.'
    }

    It 'ConvertFrom-ResumeRunStartTime reads <Case>' -ForEach @(
        @{ Case = 'a UTC date'; Value = [datetime]::new(2026, 10, 1, 8, 30, 0, [System.DateTimeKind]::Utc); Expected = '2026-10-01T08:30:00Z' }
        @{ Case = 'a text with an offset'; Value = '2026-10-01T10:30:00+02:00'; Expected = '2026-10-01T08:30:00Z' }
        @{ Case = 'a text with no offset, as UTC'; Value = '2026-10-01T08:30:00'; Expected = '2026-10-01T08:30:00Z' }
        @{ Case = 'a text that is not a date'; Value = 'soon'; Expected = $null }
        @{ Case = 'a number'; Value = 5; Expected = $null }
        @{ Case = 'nothing'; Value = $null; Expected = $null }
    ) {
        $When = ConvertFrom-ResumeRunStartTime -Value $Value
        if ($null -eq $Expected) { $When | Should -BeNullOrEmpty }
        else { $When.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture) | Should -Be $Expected; $When.Kind | Should -Be 'Utc' }
    }

    It 'Read-ResumeRunInfo reads a file with every key, and tells an earlier version''s file and a malformed window apart' {
        $Dir = Join-Path $script:TestBase ('unit-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $File = Join-Path $Dir 'state.json'
        $Tenant = '12345678-1234-1234-1234-123456789012'
        $Info = New-ResumeRunInfo -StartedAt $script:Now -Settings (Get-RunDataSettings -Obfuscate $true) -Window (Get-ConsumptionWindow -Now $script:Now)
        ([pscustomobject](@{ TenantID = $Tenant; CompletedSubscriptionIds = @() } + $Info)) | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $File
        $R = Read-ResumeRunInfo -Path $File -Tenant $Tenant
        $R.Exists | Should -BeTrue
        $R.Legacy | Should -BeFalse
        $R.StartedAt | Should -Be $script:Now
        $R.Settings.Obfuscate | Should -BeTrue
        Format-ConsumptionWindow -Window $R.Window | Should -Be '2026-09-29 to 2026-10-29'
        (Read-ResumeRunInfo -Path $File -Tenant 'another-tenant').Exists | Should -BeFalse

        @{ TenantID = $Tenant; CompletedSubscriptionIds = @() } | ConvertTo-Json | Set-Content -LiteralPath $File
        $R = Read-ResumeRunInfo -Path $File -Tenant $Tenant
        $R.Legacy | Should -BeTrue
        $R.WindowProblem | Should -Be 'it is not recorded'

        ([pscustomobject](@{ TenantID = $Tenant; CompletedSubscriptionIds = @(); ConsumptionWindowStart = 20260101; ConsumptionWindowEnd = '2026-01-31' } + @{ RunStartedAt = $Info.RunStartedAt; RunSettings = $Info.RunSettings })) | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $File
        $R = Read-ResumeRunInfo -Path $File -Tenant $Tenant
        $R.Window | Should -BeNullOrEmpty
        $R.WindowProblem | Should -Be 'it is not two yyyy-MM-dd dates, the start not after the end'

        Set-Content -LiteralPath $File -Value '{ not json'
        (Read-ResumeRunInfo -Path $File -Tenant $Tenant).Exists | Should -BeFalse
    }

    It 'Write-StreamState writes through a temporary file: a write cut short leaves the earlier per-stream file whole' {
        $Dir = Join-Path $script:TestBase ('unit-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $File = Join-Path $Dir '.resume-state-e3b98a4da31a-stream-0.json'
        $TenantID = 't'; $StreamId = '0'; $RunId = 'run-1'
        $StreamRunRecord = [pscustomobject]@{ RunStartedAt = '2026-10-30T12:00:00.0000000Z'; RunSettings = [pscustomobject]@{ Obfuscate = $false; SkipMetrics = $true; SkipConsumption = $false; IncludeDisabled = $false }; ConsumptionWindowStart = '2026-09-29'; ConsumptionWindowEnd = '2026-10-29' }
        Write-StreamState -Path $File -Completed @('sub-a') -FailedAttempts @() -Reports @()
        $Earlier = [System.IO.File]::ReadAllBytes($File)
        $Written = Get-Content -LiteralPath $File -Raw | ConvertFrom-Json
        # Write-StreamState reads these four by name from its caller, as from
        # the stream worker's script scope.
        $Written.Tenant | Should -Be $TenantID
        $Written.StreamId | Should -Be $StreamId
        $Written.RunId | Should -Be $RunId
        [regex]::IsMatch([System.IO.File]::ReadAllText($File), ('"RunStartedAt":\s*"' + [regex]::Escape($StreamRunRecord.RunStartedAt) + '"'), [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) | Should -BeTrue
        $Written.RunSettings.SkipMetrics | Should -BeTrue
        $Written.ConsumptionWindowEnd | Should -Be '2026-10-29'
        # The write of the temporary file puts '{' where it writes and then
        # fails, as on a full disk. Only that call is replaced (a Pester mock,
        # for this test only).
        Mock Write-RdaTextFile -ParameterFilter { ([string]$Path).EndsWith('.json.tmp', [System.StringComparison]::OrdinalIgnoreCase) } -MockWith { [System.IO.File]::WriteAllText([string]$Path, '{'); throw [System.IO.IOException]::new('No space left on device') }
        Write-StreamState -Path $File -Completed @('sub-a', 'sub-b') -FailedAttempts @() -Reports @() 6>$null
        Should -Invoke Write-RdaTextFile -Times 1 -Exactly -ParameterFilter { ([string]$Path).EndsWith('.json.tmp', [System.StringComparison]::OrdinalIgnoreCase) }
        [System.IO.File]::ReadAllBytes($File) | Should -Be $Earlier
        Test-Path -LiteralPath "$File.tmp" | Should -BeFalse
        # A later write of another file writes it.
        $After = Join-Path $Dir 'after.txt'
        Write-RdaTextFile -Path $After -Text 'written'
        [System.IO.File]::ReadAllText($After).TrimEnd() | Should -Be 'written'
    }

    It 'every save of the resume state keeps the start time, settings and cost window the file holds' {
        $Dir = Join-Path $script:TestBase ('unit-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $File = Join-Path $Dir 'state.json'
        $Tenant = '12345678-1234-1234-1234-123456789012'
        Set-ResumeStateRunId -Path $File -Tenant $Tenant -RunId 'run-1' -RunInfo (New-ResumeRunInfo -StartedAt $script:Now -Settings (Get-RunDataSettings -SkipMetrics $true) -Window (Get-ConsumptionWindow -Now $script:Now)) -NewRun
        Save-CompletedSubscriptionIds -Path $File -Tenant $Tenant -Ids @('sub-a') -RunId 'run-1'
        Update-ResumeStateRetryList -Path $File -Tenant $Tenant -Ids @('sub-a') -FailedAttempts @()
        $R = Read-ResumeRunInfo -Path $File -Tenant $Tenant
        $R.StartedAt | Should -Be $script:Now
        $R.Settings.SkipMetrics | Should -BeTrue
        Format-ConsumptionWindow -Window $R.Window | Should -Be '2026-09-29 to 2026-10-29'
        # A new run's start-of-run write empties the completed list and its reports.
        Set-ResumeStateRunId -Path $File -Tenant $Tenant -RunId 'run-2' -NewRun
        (Get-Content -LiteralPath $File -Raw | ConvertFrom-Json).CompletedSubscriptionIds | Should -BeNullOrEmpty
    }

    It 'Get-RunStreamStateFiles lists the files of the run it is given and the files that cannot be read, and leaves out a readable file of another run or with a run id that is not text' {
        $Dir = Join-Path $script:TestBase ('runfiles-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Tenant = 'tenant-run-files'
        $Key = Get-TenantFileKey -Tenant $Tenant
        $Put = { param($N, $Text) Set-Content -LiteralPath (Join-Path $Dir ('.resume-state-{0}-stream-{1}.json' -f $Key, $N)) -Value $Text -Encoding utf8 }
        & $Put 0 '{"Tenant":"t","StreamId":"0","RunId":"run-a","Completed":[],"FailedAttempts":[],"Reports":[]}'
        & $Put 1 '{"Tenant":"t","StreamId":"1","RunId":"run-b","Completed":[],"FailedAttempts":[],"Reports":[]}'
        & $Put 2 '{ cut'
        & $Put 3 '{"Tenant":"t","StreamId":"3","RunId":5,"Completed":[],"FailedAttempts":[],"Reports":[]}'
        & $Put 4 '{"Tenant":"t","StreamId":"4","Completed":[],"FailedAttempts":[],"Reports":[]}'
        & $Put 5 '{"Tenant":"t","StreamId":"5","RunId":"run-b"}'
        $Of = { param($Run) @(Get-RunStreamStateFiles -InventoryRoot $Dir -Tenant $Tenant -RunId $Run | ForEach-Object { $_.Name } | Sort-Object) }
        & $Of 'run-a' | Should -Be @(0, 2, 5 | ForEach-Object { '.resume-state-{0}-stream-{1}.json' -f $Key, $_ }) -Because 'file 2 is cut short and file 5 has no Completed list: neither can be read'
        & $Of 'run-b' | Should -Be @(1, 2, 5 | ForEach-Object { '.resume-state-{0}-stream-{1}.json' -f $Key, $_ })
        & $Of '' | Should -Be @(2, 4, 5 | ForEach-Object { '.resume-state-{0}-stream-{1}.json' -f $Key, $_ })
    }

    It 'a completed record is taken out of the files of this run only: a file of another run that lists the same subscription stays as it is' {
        $Dir = Join-Path $script:TestBase ('clearfiles-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Tenant = 'tenant-clear-files'
        $Key = Get-TenantFileKey -Tenant $Tenant
        $Text = { param($Run) '{{"Tenant":"t","StreamId":"0","RunId":"{0}","Completed":["sub-a","sub-b"],"FailedAttempts":[],"Reports":[]}}' -f $Run }
        $Own = Join-Path $Dir ('.resume-state-{0}-stream-0.json' -f $Key)
        $Other = Join-Path $Dir ('.resume-state-{0}-stream-1.json' -f $Key)
        Set-Content -LiteralPath $Own -Value (& $Text 'run-a') -Encoding utf8
        Set-Content -LiteralPath $Other -Value (& $Text 'run-b') -Encoding utf8
        $OtherBefore = (Get-FileHash -LiteralPath $Other -Algorithm SHA256).Hash
        $Stuck = @(Clear-StreamStateCompletions -Files @(Get-RunStreamStateFiles -InventoryRoot $Dir -Tenant $Tenant -RunId 'run-a') -Ids @('sub-a'))
        $Stuck.Count | Should -Be 0
        @((Get-Content -LiteralPath $Own -Raw | ConvertFrom-Json).Completed) | Should -Be @('sub-b')
        (Get-FileHash -LiteralPath $Other -Algorithm SHA256).Hash | Should -Be $OtherBefore
    }

    It 'the wrapper''s text calls Get-StreamResumeStateFiles at three places only (the fold and the two loops of a new run), and Get-RunStreamStateFiles with the run''s id at three' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        [regex]::Matches($Wrapper, 'Get-StreamResumeStateFiles -InventoryRoot').Count | Should -Be 3 -Because 'the fold at the start of a run that continues, and the two loops of a new run''s start'
        [regex]::Matches($Wrapper, 'Get-RunStreamStateFiles -InventoryRoot \$InventoryRoot -Tenant \$ResumeScope -RunId \$RunId').Count | Should -Be 3 -Because 'the end-of-run merge and the two places that take completed records out of the files'
    }

    It 'Move-OtherRunStreamStateFiles names each file with the UTC time it is given and moves them in the order of their names, the same on a machine set to <Culture>' -ForEach @(
        @{ Culture = 'en-US' }
        @{ Culture = 'th-TH' }
        @{ Culture = 'ar-SA' }
        @{ Culture = 'da-DK' }
    ) {
        $Dir = Join-Path $script:TestBase ('moveaside-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Names = '.resume-state-abc-stream-summary-ab.json', '.resume-state-abc-stream-summary-aab.json', '.resume-state-abc-stream-0.json', '.resume-state-abc-stream-summary-B.json'
        foreach ($Name in $Names) { [System.IO.File]::WriteAllText((Join-Path $Dir $Name), '{}') }
        $Files = @($Names | ForEach-Object { [System.IO.FileInfo]::new((Join-Path $Dir $_)) })
        $Saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $Moves = @(Move-OtherRunStreamStateFiles -Files $Files -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)))
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $Saved }
        # By character code: the digit, then the capital, then the small letters.
        $Want = '.resume-state-abc-stream-0.json', '.resume-state-abc-stream-summary-B.json', '.resume-state-abc-stream-summary-aab.json', '.resume-state-abc-stream-summary-ab.json'
        @($Moves | ForEach-Object { [string]$_.Name }) | Should -Be $Want
        @($Moves | ForEach-Object { [string]$_.MovedTo }) | Should -Be @($Want | ForEach-Object { $_ + '.other-run-20261217-150405' })
        @($Moves | Where-Object { $_.NotMoved }) | Should -BeNullOrEmpty
        foreach ($Move in $Moves) { [System.IO.File]::Exists((Join-Path $Dir $Move.MovedTo)) | Should -BeTrue }
    }

    It 'Move-OtherRunStreamStateFiles takes the next free name when a name is taken: -2, then -3' {
        $Dir = Join-Path $script:TestBase ('movetwice-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Name = '.resume-state-abc-stream-0.json'
        $Now = [datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)
        $Got = @(foreach ($N in 1, 2, 3)
            {
                [System.IO.File]::WriteAllText((Join-Path $Dir $Name), ('{{"n":{0}}}' -f $N))
                Move-OtherRunStreamStateFiles -Files @([System.IO.FileInfo]::new((Join-Path $Dir $Name))) -Now $Now
            })
        @($Got | ForEach-Object { [string]$_.MovedTo }) | Should -Be @(($Name + '.other-run-20261217-150405'), ($Name + '.other-run-20261217-150405-2'), ($Name + '.other-run-20261217-150405-3'))
        @($Got | Where-Object { $_.NotMoved }) | Should -BeNullOrEmpty
        [System.IO.File]::ReadAllText((Join-Path $Dir ($Name + '.other-run-20261217-150405-3'))) | Should -Be '{"n":3}'
    }

    It 'Move-OtherRunStreamStateFiles takes the name <Want> when <Case>' -ForEach @(
        @{ Case = 'the name and -2 to -99 are taken'; Taken = 'files'; Want = '-100' }
        @{ Case = 'a folder has the name'; Taken = 'folder'; Want = '-2' }
    ) {
        $Dir = Join-Path $script:TestBase ('movenames-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Name = '.resume-state-abc-stream-0.json'
        [System.IO.File]::WriteAllText((Join-Path $Dir $Name), '{"n":1}')
        $Base = $Name + '.other-run-20261217-150405'
        if ($Taken -eq 'folder') { New-Item -ItemType Directory -Path (Join-Path $Dir $Base) | Out-Null }
        else
        {
            [System.IO.File]::WriteAllText((Join-Path $Dir $Base), 'taken')
            foreach ($N in 2..99) { [System.IO.File]::WriteAllText((Join-Path $Dir ('{0}-{1}' -f $Base, $N)), 'taken') }
        }
        $Moves = @(Move-OtherRunStreamStateFiles -Files @([System.IO.FileInfo]::new((Join-Path $Dir $Name))) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)))
        $Moves.Count | Should -Be 1
        $Moves[0].NotMoved | Should -BeFalse
        [string]$Moves[0].MovedTo | Should -Be ($Base + $Want)
        [System.IO.File]::ReadAllText((Join-Path $Dir ($Base + $Want))) | Should -Be '{"n":1}'
        [System.IO.File]::Exists((Join-Path $Dir $Name)) | Should -BeFalse
        if ($Taken -eq 'folder') { @(Get-ChildItem -LiteralPath (Join-Path $Dir $Base) -Force) | Should -BeNullOrEmpty -Because 'nothing is put into the folder' }
    }

    It 'Move-OtherRunStreamStateFiles gives a file back as not moved when every name up to -100 is taken, under the error preference the wrapper runs with' {
        $Dir = Join-Path $script:TestBase ('movefull-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Name = '.resume-state-abc-stream-0.json'
        [System.IO.File]::WriteAllText((Join-Path $Dir $Name), '{}')
        $Base = $Name + '.other-run-20261217-150405'
        [System.IO.File]::WriteAllText((Join-Path $Dir $Base), 'taken')
        foreach ($N in 2..100) { [System.IO.File]::WriteAllText((Join-Path $Dir ('{0}-{1}' -f $Base, $N)), 'taken') }
        $Saved = $ErrorActionPreference
        try
        {
            $ErrorActionPreference = 'Continue'
            $Moves = @(Move-OtherRunStreamStateFiles -Files @([System.IO.FileInfo]::new((Join-Path $Dir $Name))) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)) 2>$null)
        }
        finally { $ErrorActionPreference = $Saved }
        $Moves.Count | Should -Be 1
        $Moves[0].NotMoved | Should -BeTrue
        [string]$Moves[0].Reason | Should -Be ('every name from {0} to {0}-100 is taken' -f $Base)
        [System.IO.File]::ReadAllText((Join-Path $Dir $Name)) | Should -Be '{}' -Because 'the file stays under its name'
    }

    It 'Move-OtherRunStreamStateFiles gives a file it could not move back as not moved, with the reason: <Case>' -ForEach @(
        @{ Case = 'the rename fails without throwing'; Kind = 'renamefails' }
        @{ Case = 'the folder of the file cannot be read from it'; Kind = 'nofolder' }
    ) {
        $Dir = Join-Path $script:TestBase ('movefail-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Good = Join-Path $Dir '.resume-state-abc-stream-9.json'
        [System.IO.File]::WriteAllText($Good, '{}')
        $BadPath = Join-Path $Dir '.resume-state-abc-stream-1.json'
        [System.IO.File]::WriteAllText($BadPath, '{}')
        if ($Kind -eq 'renamefails')
        {
            $Bad = [System.IO.FileInfo]::new($BadPath)
            Mock Rename-Item { Write-Error 'stand-in: the file is held open' } -ParameterFilter { [string]$LiteralPath -like '*-stream-1.json' }
        }
        else { $Bad = [pscustomobject]@{ Name = '.resume-state-abc-stream-1.json'; FullName = $BadPath; DirectoryName = $null } }
        # Under the error preference the wrapper runs with (it sets none: Continue),
        # so a rename that fails without throwing must still come back as not moved.
        $Saved = $ErrorActionPreference
        try
        {
            $ErrorActionPreference = 'Continue'
            $Moves = @(Move-OtherRunStreamStateFiles -Files @([System.IO.FileInfo]::new($Good), $Bad) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)) 2>$null)
        }
        finally { $ErrorActionPreference = $Saved }
        $Moves.Count | Should -Be 2 -Because 'each file given comes back as one row'
        [string]$Moves[0].Name | Should -Be '.resume-state-abc-stream-1.json'
        $Moves[0].NotMoved | Should -BeTrue
        [string]$Moves[0].Reason | Should -Not -BeNullOrEmpty
        if ($Kind -eq 'renamefails') { [string]$Moves[0].Reason | Should -Be 'stand-in: the file is held open' }
        $Moves[0].MovedTo | Should -BeNullOrEmpty
        [System.IO.File]::Exists($BadPath) | Should -BeTrue -Because 'a file that is named as not moved is still under its name'
        # The other file is moved all the same.
        $Moves[1].NotMoved | Should -BeFalse
        [System.IO.File]::Exists((Join-Path $Dir '.resume-state-abc-stream-9.json.other-run-20261217-150405')) | Should -BeTrue
    }

    It 'Move-OtherRunStreamStateFiles gives no row for a file that is gone when it is renamed, under the error preference the wrapper runs with, and moves the others' {
        $Dir = Join-Path $script:TestBase ('movegone-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Good = Join-Path $Dir '.resume-state-abc-stream-9.json'
        [System.IO.File]::WriteAllText($Good, '{}')
        $Gone = [System.IO.FileInfo]::new((Join-Path $Dir '.resume-state-abc-stream-1.json'))
        $Saved = $ErrorActionPreference
        try
        {
            $ErrorActionPreference = 'Continue'
            $Moves = @(Move-OtherRunStreamStateFiles -Files @([System.IO.FileInfo]::new($Good), $Gone) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)) 2>$null)
            $OnlyGone = @(Move-OtherRunStreamStateFiles -Files @($Gone) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)) 2>$null)
        }
        finally { $ErrorActionPreference = $Saved }
        $Moves.Count | Should -Be 1 -Because 'a file that is not there is no file to move'
        [string]$Moves[0].Name | Should -Be '.resume-state-abc-stream-9.json'
        $Moves[0].NotMoved | Should -BeFalse
        [System.IO.File]::Exists((Join-Path $Dir '.resume-state-abc-stream-9.json.other-run-20261217-150405')) | Should -BeTrue
        $OnlyGone | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $Dir -Force | ForEach-Object { $_.Name }) | Should -Be @('.resume-state-abc-stream-9.json.other-run-20261217-150405')
    }

    It 'Move-OtherRunStreamStateFiles gives no row for a file whose folder is gone when it is renamed, and moves the others' {
        $Dir = Join-Path $script:TestBase ('movegonedir-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Good = Join-Path $Dir '.resume-state-abc-stream-9.json'
        [System.IO.File]::WriteAllText($Good, '{}')
        # The folder of this file is not there, so the file system answers
        # "folder not found" for it, not "file not found".
        $GoneDir = Join-Path $Dir 'taken-away'
        $Gone = [System.IO.FileInfo]::new((Join-Path $GoneDir '.resume-state-abc-stream-1.json'))
        $Saved = $ErrorActionPreference
        try
        {
            $ErrorActionPreference = 'Continue'
            $Moves = @(Move-OtherRunStreamStateFiles -Files @([System.IO.FileInfo]::new($Good), $Gone) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)) 2>$null)
            $OnlyGone = @(Move-OtherRunStreamStateFiles -Files @($Gone) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)) 2>$null)
        }
        finally { $ErrorActionPreference = $Saved }
        Test-Path -LiteralPath $GoneDir | Should -BeFalse -Because 'the case is a folder that is not there'
        $Moves.Count | Should -Be 1 -Because 'a file whose folder is not there is no file to move'
        [string]$Moves[0].Name | Should -Be '.resume-state-abc-stream-9.json'
        $Moves[0].NotMoved | Should -BeFalse
        $OnlyGone | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $Dir -Force | ForEach-Object { $_.Name }) | Should -Be @('.resume-state-abc-stream-9.json.other-run-20261217-150405')
    }

    It 'Move-OtherRunStreamStateFiles does not take a file for gone when its folder cannot be searched: the file comes back as not moved, with that reason' -Skip:($IsWindows -or [Environment]::UserName -eq 'root') {
        $Dir = Join-Path $script:TestBase ('movenoaccess-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Path = Join-Path $Dir '.resume-state-abc-stream-1.json'
        [System.IO.File]::WriteAllText($Path, '{}')
        $File = [System.IO.FileInfo]::new($Path)
        $Saved = $ErrorActionPreference
        [System.IO.File]::SetUnixFileMode($Dir, [System.IO.UnixFileMode]::None)
        try
        {
            $ErrorActionPreference = 'Continue'
            $Moves = @(Move-OtherRunStreamStateFiles -Files @($File) -Now ([datetime]::new(2026, 12, 17, 15, 4, 5, [System.DateTimeKind]::Utc)) 2>$null)
        }
        finally
        {
            $ErrorActionPreference = $Saved
            [System.IO.File]::SetUnixFileMode($Dir, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
        $Moves.Count | Should -Be 1 -Because 'the file is there; it only cannot be looked at'
        [string]$Moves[0].Name | Should -Be '.resume-state-abc-stream-1.json'
        $Moves[0].NotMoved | Should -BeTrue
        $Moves[0].MovedTo | Should -BeNullOrEmpty
        [string]$Moves[0].Reason | Should -BeLike '*denied*' -Because 'the reason is what the rename said'
        @(Get-ChildItem -LiteralPath $Dir -Force | ForEach-Object { $_.Name }) | Should -Be @('.resume-state-abc-stream-1.json')
    }

    It 'Write-OtherRunStreamMoveLines prints the lead line and one line for each file that was moved, and none for a file that was not' {
        $Moves = @(
            [pscustomobject]@{ Name = 'file-1.json'; MovedTo = $null; Reason = 'it is held open'; NotMoved = $true }
            [pscustomobject]@{ Name = 'file-9.json'; MovedTo = 'file-9.json.other-run-20261217-150405'; Reason = $null; NotMoved = $false }
        )
        $Lines = @(Write-OtherRunStreamMoveLines -Moves $Moves 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Be @(
            'Per-stream state files of another run were in this folder. This run does not use them: not their completed subscriptions, not their reports and not their retry counts.'
            '  file-9.json was moved aside to file-9.json.other-run-20261217-150405, kept for inspection; no run reads it again.'
        )
        @(Write-OtherRunStreamMoveLines -Moves @($Moves[0]) 6>&1 | ForEach-Object { [string]$_ }) | Should -Be @($Lines[0]) -Because 'the lead line is printed also when no file could be moved'
        @(Write-OtherRunStreamMoveLines -Moves @() 6>&1) | Should -BeNullOrEmpty -Because 'with no file of another run there is nothing to say'
    }

    It 'the name of a file that is moved aside holds the UTC time on a machine whose clock is set to another time zone' {
        try { $null = [System.TimeZoneInfo]::FindSystemTimeZoneById('Pacific/Auckland') }
        catch { Set-ItResult -Skipped -Because 'this system has no time zone Pacific/Auckland'; return }
        $Dir = Join-Path $script:TestBase ('movezone-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $Dir '.resume-state-abc-stream-0.json'), '{}')
        $Script = Join-Path $Dir 'move.ps1'
        Set-Content -LiteralPath $Script -Encoding utf8 -Value @'
param([string]$RepoRoot, [string]$Dir)
$ErrorActionPreference = 'Stop'
. (Join-Path $RepoRoot 'Functions/Common.Functions.ps1')
. (Join-Path $RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
$Before = [datetime]::UtcNow
$Move = @(Move-OtherRunStreamStateFiles -Files @([System.IO.FileInfo]::new((Join-Path $Dir '.resume-state-abc-stream-0.json'))))[0]
[pscustomobject]@{ Zone = [System.TimeZoneInfo]::Local.Id; OffsetHours = [System.TimeZoneInfo]::Local.GetUtcOffset($Before).TotalHours; MovedTo = [string]$Move.MovedTo; Before = $Before.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture); After = [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture) } | ConvertTo-Json -Compress
'@
        $OldZone = $env:TZ
        try
        {
            $env:TZ = 'Pacific/Auckland'
            $Out = & $script:Pwsh -NoLogo -NoProfile -NonInteractive -File $Script -RepoRoot $script:RepoRoot -Dir $Dir
            $Code = $LASTEXITCODE
        }
        finally { if ($null -eq $OldZone) { Remove-Item -Path Env:TZ -ErrorAction SilentlyContinue } else { $env:TZ = $OldZone } }
        $Code | Should -Be 0 -Because (@($Out) -join ' ')
        $Got = @($Out)[-1] | ConvertFrom-Json
        # Windows has one time zone for the whole computer and does not read TZ: there the child runs in the computer's own.
        if (-not $IsWindows) { [math]::Abs([double]$Got.OffsetHours) | Should -BeGreaterThan 11 -Because 'the child ran with a clock far from UTC' }
        $Stamp = ([string]$Got.MovedTo) -replace '^.*\.other-run-', ''
        $Stamp | Should -Match '^\d{8}-\d{6}$'
        ([string]::CompareOrdinal($Stamp, [string]$Got.Before) -ge 0 -and [string]::CompareOrdinal($Stamp, [string]$Got.After) -le 0) | Should -BeTrue -Because ('the name holds {0}; UTC was {1} to {2}' -f $Stamp, $Got.Before, $Got.After)
        if ($IsWindows -and [double]$Got.OffsetHours -eq 0) { Set-ItResult -Skipped -Because 'local time on this computer is UTC now, so the two cannot be told apart, and Windows gives no process a time zone of its own' }
    }

    It 'Test-StreamStateRunId: <Case>' -ForEach @(
        @{ Case = 'a file with the run''s id is the run''s own'; File = '{"StreamId":"0","RunId":"run-x","Completed":[]}'; RunId = 'run-x'; Own = $true }
        @{ Case = 'a file with another run id is another run''s'; File = '{"StreamId":"0","RunId":"run-y","Completed":[]}'; RunId = 'run-x'; Own = $false }
        @{ Case = 'a file with no run id belongs to a resume state with no run id'; File = '{"StreamId":"0","Completed":[]}'; RunId = ''; Own = $true }
        @{ Case = 'a file with a run id does not belong to a resume state with no run id'; File = '{"StreamId":"0","RunId":"run-y","Completed":[]}'; RunId = ''; Own = $false }
        @{ Case = 'a file with no run id beside a run that has one is another run''s'; File = '{"StreamId":"0","Completed":[]}'; RunId = 'run-x'; Own = $false }
        @{ Case = 'the file for rows only the stream summaries hold, with no RunId key and named after the run, is the run''s own'; File = '{"StreamId":"summary-run-x","Completed":[]}'; RunId = 'run-x'; Own = $true }
        @{ Case = 'that file named after another run is another run''s'; File = '{"StreamId":"summary-run-y","Completed":[]}'; RunId = 'run-x'; Own = $false }
        @{ Case = 'that file named after the run in other letter case is another run''s'; File = '{"StreamId":"summary-RUN-X","Completed":[]}'; RunId = 'run-x'; Own = $false }
        @{ Case = 'that file with a RunId key that is null is another run''s'; File = '{"StreamId":"summary-run-x","RunId":null,"Completed":[]}'; RunId = 'run-x'; Own = $false }
        @{ Case = 'that file with another run id in its RunId key is another run''s'; File = '{"StreamId":"summary-run-x","RunId":"run-y","Completed":[]}'; RunId = 'run-x'; Own = $false }
        @{ Case = 'a file whose StreamId only starts like the run''s summary name is another run''s'; File = '{"StreamId":"summary-run-x-2","Completed":[]}'; RunId = 'run-x'; Own = $false }
        @{ Case = 'a file with a run id that is a number belongs to no run'; File = '{"StreamId":"0","RunId":5,"Completed":[]}'; RunId = '5'; Own = $false }
    ) {
        Test-StreamStateRunId -State ($File | ConvertFrom-Json) -RunId $RunId | Should -Be $Own
    }

    It 'Save-StreamSummaryOnlyState writes the run id and the run''s record, and a start that finds no state file reads the file and a stream''s file of the run as one record' {
        $Dir = Join-Path $script:TestBase ('summaryonly-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Tenant = 'tenant-summary-only'
        $Started = [datetime]::UtcNow.AddMinutes(-5)
        $Info = New-ResumeRunInfo -StartedAt $Started -Settings (Get-RunDataSettings) -Window (ConvertFrom-ConsumptionWindowArgument -Start '2026-10-01' -End '2026-10-31')
        $Record = [pscustomobject]@{ RunId = 'run-summary'; Info = $Info; NewRun = $true }
        # A stream's own file for the same run, written as a stream writes it.
        Set-Variable -Name TenantID -Value $Tenant
        Set-Variable -Name StreamId -Value '0'
        Set-Variable -Name RunId -Value 'run-summary'
        Set-Variable -Name StreamRunRecord -Value (ConvertTo-Json -InputObject $Info -Depth 4 -Compress | ConvertFrom-Json)
        Write-StreamState -Path (Join-Path $Dir ('.resume-state-{0}-stream-0.json' -f (Get-TenantFileKey -Tenant $Tenant))) -Completed @('sub-a') -FailedAttempts @() -Reports @()
        $Path = Save-StreamSummaryOnlyState -InventoryRoot $Dir -Tenant $Tenant -RunId 'run-summary' -RunRecord $Record -CompletedIds @('sub-b') -FailedAttempts @()
        $Path | Should -Not -BeNullOrEmpty
        $Obj = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        $Obj.RunId | Should -Be 'run-summary'
        $Obj.PSObject.Properties['RunStartedAt'] | Should -Not -BeNullOrEmpty
        $Obj.PSObject.Properties['RunSettings'] | Should -Not -BeNullOrEmpty
        $Obj.PSObject.Properties['ConsumptionWindowStart'] | Should -Not -BeNullOrEmpty
        Test-StreamStateRunId -State (Read-StreamResumeStateFile -Path $Path) -RunId 'run-summary' | Should -BeTrue
        $Read = Read-StreamRunInfo -InventoryRoot $Dir -Tenant $Tenant -MainExists $false
        @($Read.Conflict).Count | Should -Be 0 -Because 'both files give one record, compared as text'
        $Read.HasRecord | Should -BeTrue
        $Read.RunId | Should -Be 'run-summary'
        @($Read.Files).Count | Should -Be 2
    }

    It 'Save-StreamSummaryOnlyState names the reason when its write fails without throwing, under the error preference the wrapper runs with, and leaves no file' {
        $Dir = Join-Path $script:TestBase ('summaryfail-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Mock Write-RdaTextFile { throw 'stand-in: no space left on the disk' } -ParameterFilter { [string]$Path -like '*-stream-summary-*.tmp' }
        $Saved = $ErrorActionPreference
        try
        {
            $ErrorActionPreference = 'Continue'
            $Out = @(Save-StreamSummaryOnlyState -InventoryRoot $Dir -Tenant 'tenant-summary-fail' -RunId 'run-f' -CompletedIds @('sub-a') -FailedAttempts @() 6>&1 2>$null)
        }
        finally { $ErrorActionPreference = $Saved }
        @($Out | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] -and $null -ne $_ }) | Should -BeNullOrEmpty -Because 'no path comes back'
        @($Out | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_ } | Where-Object { $_ -like 'WARNING: Failed to write the stream resume state file *: stand-in: no space left on the disk' }).Count | Should -Be 1
        @(Get-ChildItem -LiteralPath $Dir -Force -File) | Should -BeNullOrEmpty
    }

    It 'the file for rows that only the stream summaries hold and a stream''s file give a later start one record: <Case>, time zone <Zone>' -ForEach @(
        @{ Case = 'the record of a new run'; Kind = 'new'; Zone = 'UTC' }
        @{ Case = 'the record of a new run'; Kind = 'new'; Zone = 'Pacific/Auckland' }
        @{ Case = 'the stored record of a run that continues, with four settings'; Kind = 'stored'; Zone = 'UTC' }
        @{ Case = 'the stored record of a run that continues, with four settings'; Kind = 'stored'; Zone = 'Pacific/Auckland' }
    ) {
        try { $null = [System.TimeZoneInfo]::FindSystemTimeZoneById($Zone) }
        catch { Set-ItResult -Skipped -Because ('this system has no time zone {0}' -f $Zone); return }
        $Dir = Join-Path $script:TestBase ('summaryzone-' + [guid]::NewGuid().ToString().Substring(0, 6))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        # Run in a process of its own, so the time zone is that process's. The
        # record is the one New-ResumeRunRecord makes, as the run holds it; the
        # stream's file gets it after its trip through JSON, as a stream is given it.
        $Script = Join-Path $Dir 'two-files.ps1'
        Set-Content -LiteralPath $Script -Encoding utf8 -Value @'
param([string]$RepoRoot, [string]$Dir, [string]$Kind)
$ErrorActionPreference = 'Stop'
. (Join-Path $RepoRoot 'Functions/Common.Functions.ps1')
. (Join-Path $RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
$Tenant = 'tenant-summary-only'
$StatePath = Get-ResumeStatePath -InventoryRoot $Dir -Tenant $Tenant
$Settings = Get-RunDataSettings
if ($Kind -eq 'stored')
{
    $Started = [datetime]::UtcNow.AddHours(-2).ToString('o', [cultureinfo]::InvariantCulture)
    Set-Content -LiteralPath $StatePath -Encoding utf8 -Value ('{{"TenantID":"{0}","RunId":"run-stored","RunStartedAt":"{1}","RunSettings":{{"Obfuscate":false,"SkipMetrics":false,"SkipConsumption":false,"IncludeDisabled":false}},"ConsumptionWindowStart":"2026-10-01","ConsumptionWindowEnd":"2026-10-31","CompletedSubscriptionIds":[],"FailedAttempts":[]}}' -f $Tenant, $Started)
    $Stored = Read-ResumeRunInfo -Path $StatePath -Tenant $Tenant
    $Record = New-ResumeRunRecord -Start ([pscustomobject]@{ Mode = 'Continue'; Reason = 'continue' }) -StoredRun $Stored -StoredRunId 'run-stored' -StartedAt (Get-Date) -Settings $Settings -Window $Stored.Window
    Remove-Item -LiteralPath $StatePath -Force
}
else
{
    $Stored = Read-ResumeRunInfo -Path $StatePath -Tenant $Tenant
    $Record = New-ResumeRunRecord -Start ([pscustomobject]@{ Mode = 'New'; Reason = 'none' }) -StoredRun $Stored -StoredRunId '' -StartedAt (Get-Date) -Settings $Settings -Window (ConvertFrom-ConsumptionWindowArgument -Start '2026-10-01' -End '2026-10-31')
}
$TenantID = $Tenant; $StreamId = '0'; $RunId = [string]$Record.RunId
$StreamRunRecord = ConvertTo-Json -InputObject $Record.Info -Depth 4 -Compress | ConvertFrom-Json
Write-StreamState -Path (Get-ResumeStatePath -InventoryRoot $Dir -Tenant $Tenant -Stream '0') -Completed @('sub-a') -FailedAttempts @() -Reports @()
$Path = Save-StreamSummaryOnlyState -InventoryRoot $Dir -Tenant $Tenant -RunId $RunId -RunRecord $Record -CompletedIds @('sub-b') -FailedAttempts @()
$Read = Read-StreamRunInfo -InventoryRoot $Dir -Tenant $Tenant -MainExists $false
$View = Get-RunStartView -InventoryRoot $Dir -ResumeStateFile $StatePath -Key $Tenant -Resume $true -ResumeFailedOnly $false -Fresh $false -Settings $Settings
$Own = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
[pscustomobject]@{
    Zone         = [System.TimeZoneInfo]::Local.Id
    RunId        = [string]$Read.RunId
    OwnRunId     = [string]$Own.RunId
    HasRecord    = [bool]$Read.HasRecord
    Conflict     = @($Read.Conflict).Count
    Files        = @($Read.Files).Count
    Mode         = [string]$View.RunStart.Mode
    SettingsKeys = (@($Own.RunSettings.PSObject.Properties.Name) -join ',')
} | ConvertTo-Json -Compress
'@
        $OldZone = $env:TZ
        try
        {
            $env:TZ = $Zone
            $Out = & $script:Pwsh -NoLogo -NoProfile -NonInteractive -File $Script -RepoRoot $script:RepoRoot -Dir $Dir -Kind $Kind
            $Code = $LASTEXITCODE
        }
        finally { if ($null -eq $OldZone) { Remove-Item -Path Env:TZ -ErrorAction SilentlyContinue } else { $env:TZ = $OldZone } }
        $Code | Should -Be 0 -Because (@($Out) -join ' ')
        $Got = @($Out)[-1] | ConvertFrom-Json
        if (-not $IsWindows) { $Got.Zone | Should -Be $Zone }
        $Got.Conflict | Should -Be 0 -Because 'both files give one record, compared as text'
        $Got.HasRecord | Should -BeTrue
        $Got.Files | Should -Be 2
        $Got.RunId | Should -Be $Got.OwnRunId
        $Got.Mode | Should -Be 'Continue' -Because 'a -Resume continues that run and stops for no conflict of records'
        if ($Kind -eq 'stored')
        {
            $Got.RunId | Should -Be 'run-stored'
            $Got.SettingsKeys | Should -Be 'Obfuscate,SkipMetrics,SkipConsumption,IncludeDisabled' -Because 'the record is the stored one as read back'
        }
    }

    It 'the wrapper''s text passes the run''s id and record at both calls that write the file for rows that only the stream summaries hold' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        [regex]::Matches($Wrapper, '= Save-StreamSummaryOnlyState ').Count | Should -Be 2
        [regex]::Matches($Wrapper, '= Save-StreamSummaryOnlyState -InventoryRoot \$InventoryRoot -Tenant \$ResumeScope -RunId \$RunId -RunRecord \$RunRecord -CompletedIds ').Count | Should -Be 2 -Because 'the record every write of the resume state carries, not one made at the call'
    }
}

Describe 'What the README and the run say to do when a run without -Resume continues the unfinished run' {
    BeforeAll {
        # Names of its own: the file's end-to-end tests read $script:Wrapper and $script:Now.
        . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        $script:AdviceReadme = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md'))
        $From = [array]::IndexOf($script:AdviceReadme, '#### Resuming an interrupted run')
        $To = $From + 1
        while ($To -lt $script:AdviceReadme.Count -and -not $script:AdviceReadme[$To].StartsWith('#')) { $To++ }
        $script:AdviceSection = ($script:AdviceReadme[$From..($To - 1)] -join "`n")
        # The rows of the wrapper's exit code table only (the direct run has a table of its own).
        $From = [array]::IndexOf($script:AdviceReadme, '### Exit Codes (Run-AllSubscriptions.ps1)')
        $To = [array]::IndexOf($script:AdviceReadme, '### Exit Codes (ResourceInventory.ps1, direct run)')
        if ($From -lt 0 -or $To -le $From) { throw 'expected the two exit code tables in the README' }
        $script:AdviceExitRows = @($script:AdviceReadme[$From..$To] | Where-Object { $_.StartsWith('| `1` |') -or $_.StartsWith('| `2` |') })
        $script:AdviceWrapperText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $script:AdviceNow = [datetime]::new(2026, 10, 30, 12, 0, 0, [System.DateTimeKind]::Utc)
        # The comment lines right above the one line of the functions file that is $Code, joined.
        $script:AdviceCommentAbove = {
            param([string]$Code)
            $Lines = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1'))
            $At = [array]::IndexOf($Lines, $Code)
            $At | Should -BeGreaterThan 0
            $From = $At
            while ($From -gt 0 -and $Lines[$From - 1].StartsWith('#')) { $From-- }
            (@($Lines[$From..($At - 1)] | ForEach-Object { $_ -replace '^#\s?', '' }) -join ' ')
        }
    }

    It 'a run with neither -Resume nor -ResumeFailedOnly continues an unfinished run within -ResumeMaxAgeDays' {
        $Info = [pscustomobject]@{ Exists = $true; Legacy = $false; StartedAt = $script:AdviceNow.AddDays(-1); StartedAtProblem = $null; Settings = (Get-RunDataSettings); SettingsProblem = $null; Window = $null; WindowProblem = 'it is not recorded'; Values = [ordered]@{} }
        (Resolve-RunStart -Info $Info -Settings (Get-RunDataSettings) -Now $script:AdviceNow).Mode | Should -Be 'Continue'
    }

    It 'the README names -Resume -RetryLimitReached or -Fresh for a subscription past the retry limit, as the run does, and no run without a switch' {
        $script:AdviceSection | Should -Not -Match 'start a run without `-Resume` or `-ResumeFailedOnly`'
        $script:AdviceSection | Should -Not -Match 'until a run without either collects it'
        $script:AdviceSection | Should -Not -Match 'is not retried by `-Resume` or `-ResumeFailedOnly`\.'
        $script:AdviceSection.Contains('To try it again, run the same command without `-Fresh` or `-ResumeFailedOnly`, with `-Resume` and `-RetryLimitReached`, which keeps what the unfinished run completed, or start a new run with `-Fresh`') | Should -BeTrue
        $script:AdviceSection.Contains('is not retried by a run that continues the unfinished run (with or without `-Resume`) or by `-ResumeFailedOnly`, unless the run has `-RetryLimitReached`') | Should -BeTrue
        $script:AdviceSection.Contains('until a run with `-Resume -RetryLimitReached`, or a new run (`-Fresh`') | Should -BeTrue
        $script:AdviceSection.Contains('then says, once the check passes for it, to run the same command without `-Fresh` or `-ResumeFailedOnly`, with `-Resume` and `-RetryLimitReached` (or to start a new run with `-Fresh`).') | Should -BeTrue
        $script:AdviceSection | Should -Not -Match 'skips as not readable \(under `-AllowPartialAccess`\)'
        # The run's own words for it.
        $NotRetried = @($script:AdviceWrapperText -split "`n" | Where-Object { $_.Contains('Write-Host ("Not retried: {0} ({1}) failed {2} runs in a row') })
        $NotRetried.Count | Should -Be 1
        $NotRetried[0] | Should -Match ([regex]::Escape('run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached'))
        $NotRetried[0] | Should -Match ([regex]::Escape('or start a new run with -Fresh'))
    }

    It 'the README says a run continues the unfinished run with or without -Resume, not that -Resume is opt-in' {
        $script:AdviceSection | Should -Not -Match 'is opt-in'
        $script:AdviceSection.Contains('A run continues the unfinished run whether or not it has `-Resume` (see above)') | Should -BeTrue
        $script:AdviceSection | Should -Not -Match 'for a later `-Resume` to skip on'
    }

    It 'the README says a run that completes deletes the state file, as a run that skipped subscriptions as not readable does, though it is not called clean' {
        $script:AdviceSection.Contains('A run is unfinished while its state file (below) exists: a run that completes deletes it.') | Should -BeTrue
        $script:AdviceSection | Should -Not -Match 'a clean run deletes it'
    }

    It 'the README names -Resume and the days of -ResumeMaxAgeDays wherever it says how to continue a run, as the Ctrl+C line does' {
        $Readme = $script:AdviceReadme -join "`n"
        # The days the README names are the wrapper's default.
        $script:AdviceWrapperText | Should -Match ([regex]::Escape('[int]$ResumeMaxAgeDays = 7,'))
        $Said = [ordered]@{
            # The first lines on carrying on, at the top of the README.
            'run the same command without `-Fresh` or `-ResumeFailedOnly`, with `-Resume`: it continues the unfinished run at any age, skipping the subscriptions that already finished, and says so on its first lines. The same command without `-Resume` continues it too, but only until the unfinished run started more than 7 days ago (by default; `-ResumeMaxAgeDays`); after that it starts a new run, which collects every subscription again. To start over instead, run it with `-Fresh` in place of `-Resume`.' = 1
            # A -SubscriptionID run and a -Service run.
            'to continue it, run the same command without `-Fresh` or `-ResumeFailedOnly`, with `-Resume` (without `-Resume`, the same command continues it only until it started more than 7 days ago (by default; `-ResumeMaxAgeDays`), and then starts a new run).' = 2
            # The section on resuming, with its command. The days count from the first start of the unfinished run
            # (a run that continues it keeps that start), and -ResumeFailedOnly continues it at any age.
            ('Running the same command without `-Fresh` or `-ResumeFailedOnly`, with `-Resume`, continues the run at any age:' + "`n`n" + '```powershell' + "`n" + './Run-AllSubscriptions.ps1 -TenantID "12345678-1234-1234-1234-123456789012" -Resume' + "`n" + '```' + "`n`n" + 'A run with none of `-Resume`, `-ResumeFailedOnly` or `-Fresh` continues the run only within 7 days (by default; `-ResumeMaxAgeDays`) of when it first started; after that it starts a new run, which collects every subscription again.') = 1
            'Every run continues the unfinished run if there is one, as `-Resume` does, until that run started more than `-ResumeMaxAgeDays` days ago (7 by default; see below); `-Resume` is still accepted and continues it at any age.' = 1
            # The exit code 130 row.
            'and says to run the same command without `-Fresh` or `-ResumeFailedOnly`, with `-Resume`, which continues the run at any age; without `-Resume` the same command continues it only until it started more than `-ResumeMaxAgeDays` days ago (7 by default), and then starts a new run, which collects every subscription again.' = 1
        }
        foreach ($Text in $Said.Keys) { [regex]::Matches($Readme, [regex]::Escape($Text)).Count | Should -Be $Said[$Text] -Because $Text }
        foreach ($Stale in 'run the same command again: it continues', '`-Resume` is not needed for this', 'to continue it, run the same command again', 'Running the same command again continues the run', 'exactly as `-Resume` does', 'the same command again (without `-Fresh`), or with `-Resume`, continues', 'more than 7 days ago (`-ResumeMaxAgeDays`)', 'more than 7 days ago, `-ResumeMaxAgeDays`,', 'Without `-Resume`, the same command continues the run only until')
        {
            $Readme.Contains($Stale) | Should -BeFalse -Because $Stale
        }
    }

    It 'the README says to start a new run with -Fresh after a failed save of the resume state, as the banner does' {
        $Row = @($script:AdviceExitRows | Where-Object { $_.StartsWith('| `2` |') })
        $Row.Count | Should -Be 1
        $Row[0].Contains('(see the "FAILED (resume state not saved)" banner: once the cause is fixed, start a new run with `-Fresh`, which collects every subscription; when the file holds an earlier save of the run that lists as completed only subscriptions the run completed, with their reports, none of them past the retry limit, and no per-stream state file is on disk, as after a failed save in a sequential run, the banner says to run the same command with `-Resume`, which continues the run at any age, instead)') | Should -BeTrue
        @($script:AdviceExitRows | Where-Object { $_ -match 'run again without `-Resume` (or|and) `-ResumeFailedOnly`' }) | Should -BeNullOrEmpty
        $Banner = [regex]::Match($script:AdviceWrapperText, '(?s)FAILED \(resume state not saved\) =+" -ForegroundColor Red\r?\n(.*?)=====')
        $Banner.Success | Should -BeTrue
        $Banner.Groups[1].Value | Should -Match ([regex]::Escape('if ($ContinueUnsafe)'))
        $Banner.Groups[1].Value | Should -Match ([regex]::Escape('then start a new run: {0}. It collects every subscription." -f $FreshCommand)'))
        $Banner.Groups[1].Value | Should -Match ([regex]::Escape('which continues this run at any age: {0}" -f (Get-WrapperRunCommand -TenantID $TenantID -Mode ''-Resume'' -Settings $RetryCommandSettings))'))
        $script:AdviceWrapperText | Should -Match ([regex]::Escape("`$FreshCommand = Get-WrapperRunCommand -TenantID `$TenantID -Mode '-Fresh' -Settings `$RetryCommandSettings"))
    }

    It 'the run and the README name only -Fresh for the subscriptions held only in kept stream summaries' {
        $Out = @(& { Write-StreamSummaryUnsaved -Unsaved @([pscustomobject]@{ Name = 'Sub C'; Id = 'sub-c'; Outcome = 'failed' }) -Then 'so run again' } 6>&1 | ForEach-Object { [string]$_ })
        $Out[-1] | Should -BeExactly '  -ResumeFailedOnly does not retry them, and a run that continues this one, with or without -Resume, can skip one that a resume state file still lists as completed and carry its earlier report, so run again with -Fresh: a new run collects every subscription, these too. Then remove the kept stream summaries.'
        $Row = @($script:AdviceExitRows | Where-Object { $_.StartsWith('| `1` |') })
        $Row.Count | Should -Be 1
        $Row[0].Contains('so once the file can be opened, run again with `-Fresh`, as the stop says: a new run collects every subscription, these too, while a run that continues this one, with or without `-Resume`, can skip one that a resume state file still lists as completed and carry its earlier report') | Should -BeTrue
        $Row[0] | Should -Not -Match 'a plain run runs every subscription'
        $Row[0] | Should -Not -Match 'run again without `-ResumeFailedOnly`'
        # The comments above the two functions that name the way on say the same.
        $Said = & $script:AdviceCommentAbove 'function Write-StreamSummaryUnsaved'
        $Said | Should -Not -Match 'a plain run' -Because $Said
        $Said | Should -Not -Match 'one that\s+continues this run collects' -Because $Said
        $Said.Contains('so the way is a new run with -Fresh, which collects every one') | Should -BeTrue -Because $Said
        $Said = & $script:AdviceCommentAbove 'function Stop-StreamResumeStateUnopened'
        $Said | Should -Not -Match 'a plain run' -Because $Said
        $Said.Contains('the way to run them again is a new run with -Fresh, which collects every subscription') | Should -BeTrue -Because $Said
        # The stop's last line, when it names such subscriptions, says -Fresh too.
        $Functions = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1') -Raw
        $Functions | Should -Match ([regex]::Escape("`$Again = if (`$Unsaved.Count -gt 0) { 'then run again with -Fresh (see above)' } else { 'then run again' }"))
        # At the end of the run, the Subscriptions Failed and the Pending Retries
        # lines name the -Fresh command when those records are in no file.
        @([regex]::Matches($script:AdviceWrapperText, 'if \(\$ContinueUnsafe\)\s*(\{\s*)?Write-Host \("Start a new run to retry them: \{0\}\. It collects every subscription')).Count | Should -Be 2
        $script:AdviceWrapperText | Should -Match ([regex]::Escape('$StreamRecordsUnsaved = $false'))
    }

    It 'the README says a run that continues, with or without -Resume, checks only the subscriptions still to do, and a new run checks every one, as the wrapper does' {
        $Para = @($script:AdviceReadme | Where-Object { $_ -like '*only the subscriptions that still need processing are checked*' })
        $Para.Count | Should -Be 1
        $Para[0] | Should -Not -Match 'On `-Resume`, only the subscriptions'
        $Para[0] | Should -Not -Match 'A run without `-Resume` stops whenever none of the subscriptions it checks is readable'
        $Para[0] | Should -Not -Match 'the next `-Resume` starts fresh'
        $Para[0].Contains('On a run that continues the unfinished run (with or without `-Resume`), only the subscriptions that still need processing are checked.') | Should -BeTrue
        $Para[0].Contains('A new run (there is no unfinished run, `-Fresh` is passed, or, with neither `-Resume` nor `-ResumeFailedOnly`, the unfinished run started more than `-ResumeMaxAgeDays` days ago or its recorded start time cannot be read or is more than a day ahead) checks every subscription in scope and stops whenever none of them is readable.') | Should -BeTrue
        # As the run does: the check leaves out the completed subscriptions when
        # $Resume is set, which it is for every run that continues.
        $script:AdviceWrapperText | Should -Match ([regex]::Escape("`$ScopeForProbe = if (`$Resume) { @(`$Subscriptions | Where-Object { -not (`$CompletedIds -contains `$_.Id) }) } else { @(`$Subscriptions) }"))
        $script:AdviceWrapperText | Should -Match ([regex]::Escape("`$Resume = (`$RunStart.Mode -eq 'Continue' -and (`$Resume -or -not `$ResumeFailedOnly))"))
    }

    It 'the README and the comments define a new run as Resolve-RunStart does, not by the switches the run was given' {
        # Resolve-RunStart: a run that is past the age limit, or whose start time cannot be read or is more than a day ahead,
        # starts a new run only with neither -Resume nor -ResumeFailedOnly.
        $Info = { param($StartedAt) [pscustomobject]@{ Exists = $true; Legacy = $false; StartedAt = $StartedAt; StartedAtProblem = $(if ($null -eq $StartedAt) { 'it is not a date' }); Settings = (Get-RunDataSettings); SettingsProblem = $null; Window = $null; WindowProblem = 'it is not recorded'; Values = [ordered]@{} } }
        foreach ($When in @($script:AdviceNow.AddDays(-9), $script:AdviceNow.AddDays(2), $null))
        {
            (Resolve-RunStart -Info (& $Info $When) -Settings (Get-RunDataSettings) -Now $script:AdviceNow).Mode | Should -Be 'New'
            (Resolve-RunStart -Info (& $Info $When) -ResumeFailedOnly $true -Settings (Get-RunDataSettings) -Now $script:AdviceNow).Mode | Should -Be 'Continue'
            (Resolve-RunStart -Info (& $Info $When) -Resume $true -Settings (Get-RunDataSettings) -Now $script:AdviceNow).Mode | Should -Be 'Continue'
        }
        $Def = 'there is no unfinished run, `-Fresh` is passed, or, with neither `-Resume` nor `-ResumeFailedOnly`, the unfinished run started more than `-ResumeMaxAgeDays` days ago or its recorded start time cannot be read or is more than a day ahead'
        @($script:AdviceReadme | Where-Object { $_.Contains($Def) }).Count | Should -Be 3 -Because 'the access check, the start of the resume section and its new-run paragraph give the same definition'
        ($script:AdviceReadme -join "`n") | Should -Not -Match 'is older than `-ResumeMaxAgeDays` and `-Resume` is not passed'
        ($script:AdviceReadme -join "`n") | Should -Not -Match 'or a run without `-Resume` once the unfinished run is older than'
        # The other places the README says when a run starts a new run: by the mode, every cause named.
        foreach ($Stale in 'or, for a run without `-Resume` or `-ResumeFailedOnly`, when the unfinished run started more than', 'or one whose recorded start time cannot be read, and starts a new run', 'a run without `-Resume` past `-ResumeMaxAgeDays` starts a new run', 'still continued by a run without `-Resume` or `-ResumeFailedOnly`; an older one makes the run start a new run')
        {
            ($script:AdviceReadme -join "`n").Contains($Stale) | Should -BeFalse -Because $Stale
        }
        foreach ($Said in 'a run with neither `-Resume` nor `-ResumeFailedOnly` does not continue a run past the limit, or one whose recorded start time cannot be read or is more than a day ahead, and starts a new run', 'a run with neither `-Resume` nor `-ResumeFailedOnly` starts a new run instead when that time is past `-ResumeMaxAgeDays`, cannot be read or is more than a day ahead', 'a run with neither `-Resume` nor `-ResumeFailedOnly` starts a new run instead when the unfinished run is past `-ResumeMaxAgeDays` or its start time cannot be read or is more than a day ahead', 'an older one, or one whose recorded start time cannot be read or is more than a day ahead, makes such a run start a new run')
        {
            ($script:AdviceReadme -join "`n").Contains($Said) | Should -BeTrue -Because $Said
        }
        # The comments, read as text with the comment marks taken out.
        $Said = {
            param([string]$File)
            $Tokens = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $File), [ref]$Tokens, [ref]$null)
            ((@($Tokens | Where-Object { $_.Kind -eq 'Comment' } | ForEach-Object { $_.Text -replace '^#\s?', '' })) -join ' ') -replace '\s+', ' '
        }
        $Functions = & $Said 'Functions/RunAllSubscriptions.Functions.ps1'
        $Wrapper = & $Said 'Run-AllSubscriptions.ps1'
        foreach ($Stale in 'A run without -Resume or -ResumeFailedOnly writes a new id', 'at the start of a run without -Resume or -ResumeFailedOnly', 'for a run without -Resume or -ResumeFailedOnly, right before it starts collecting', 'one-stream run without -Resume or -ResumeFailedOnly leaves them', 'or when the unfinished run is older than -ResumeMaxAgeDays (a run without -Resume or -ResumeFailedOnly only)', 'a new run (-Fresh, or one past -ResumeMaxAgeDays) still does')
        {
            $Functions.Contains($Stale) | Should -BeFalse -Because $Stale
        }
        foreach ($Stale in 'A run without -Resume or -ResumeFailedOnly starts a new one', 'so the next run should start without -Resume', 'the startup fold and the end-of-run merge use only the per-stream files that carry it', 'A run without -Resume or -ResumeFailedOnly collects every subscription and writes its own state', 'A run without -Resume or -ResumeFailedOnly: first the shape', 'a run without -Resume can slice a completed sub', 'or (without -Resume or -ResumeFailedOnly) when that run is older than -ResumeMaxAgeDays', 'run without -Resume or -ResumeFailedOnly; an older one makes it start a new run', 'unless it is older than -ResumeMaxAgeDays. Cannot be combined')
        {
            $Wrapper.Contains($Stale) | Should -BeFalse -Because $Stale
        }
        $Functions.Contains('with neither -Resume nor -ResumeFailedOnly, when the unfinished run started more than -ResumeMaxAgeDays days ago or its recorded start time cannot be read or is more than a day ahead') | Should -BeTrue
        $Wrapper.Contains('with neither -Resume nor -ResumeFailedOnly, when that run started more than -ResumeMaxAgeDays days ago or its recorded start time cannot be read or is more than a day ahead') | Should -BeTrue
        # The test files that say what their runs are: by the mode the run is in, not by a switch left out.
        $TestComments = @{
            'Tests/StreamStateFold.Tests.ps1' = @('-Resume and -ResumeFailedOnly fold their records', 'A run without either switch collects every subscription and writes its own state', 'later -Resume would fold the same old records in again')
            'Tests/ResumeByDefault.Tests.ps1' = @('is not continued by a run without -Resume, which starts a new run', 'A run without either switch removes the per-stream files')
            'Tests/RetryLimit.Tests.ps1'      = @('A run without -Resume still collects it.', 'A run without -Resume reads and writes the same retry list', 'The run the advice names, without -Resume', 'a run without it is a new run')
        }
        foreach ($File in $TestComments.Keys)
        {
            $Text = & $Said $File
            foreach ($Stale in $TestComments[$File]) { $Text.Contains($Stale) | Should -BeFalse -Because ('{0}: {1}' -f $File, $Stale) }
        }
        (& $Said 'Tests/StreamStateFold.Tests.ps1').Contains('A new run (Resolve-RunStart chooses New: $Resume and $ResumeFailedOnly both off)') | Should -BeTrue
        (& $Said 'Tests/RetryLimit.Tests.ps1').Contains('-Resume here is a run that continues the unfinished run, and -ResumeFailedOnly continues it too, retrying only its failures; a new run has both off') | Should -BeTrue
        # The one-day threshold: a start time ahead by a day or less is not a future time (Resolve-RunStart), in every comment that says so.
        foreach ($File in 'Functions/RunAllSubscriptions.Functions.ps1', 'Run-AllSubscriptions.ps1', 'Tests/ResumeByDefault.Tests.ps1', 'Tests/RetryLimit.Tests.ps1')
        {
            (& $Said $File) | Should -Not -Match 'cannot be read or is ahead|be read or is ahead|or is ahead\)' -Because $File
        }
        $Functions.Contains('A new run (Resolve-RunStart chose New) writes a new id at its start; a run that continues the unfinished run, with or without -Resume, and -ResumeFailedOnly keep this one.') | Should -BeTrue
        $Wrapper.Contains('The startup fold and the end-of-run merge use only the per-stream files that carry this run''s id (Test-StreamStateRunId); a file of another run is moved aside where the run begins to collect (Move-OtherRunStreamStateFilesOrStop).') | Should -BeTrue
        # As the code does: the startup fold lists every per-stream file of the key.
        $script:AdviceWrapperText | Should -Match ([regex]::Escape('$StrandedStreamFiles = @(Get-StreamResumeStateFiles -InventoryRoot $InventoryRoot -Tenant $ResumeScope)'))
    }

    It 'the README guide line, the unreadable-subscription line and the per-stream line say what Resolve-RunStart does, in the present tense' {
        $Readme = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw) -replace '\s+', ' '
        # The guide: a run without -Resume starts a new run for an aged, unreadable or more-than-a-day-ahead start time.
        $Readme.Contains('it continues the unfinished run at any age, while the same command without it starts a new run when the unfinished run started more than `-ResumeMaxAgeDays` days ago or its recorded start time cannot be read or is more than a day ahead)') | Should -BeTrue
        $Readme | Should -Not -Match 'without it does so only before'
        # The line on subscriptions that cannot be read: a run without -Resume continues the run only when Resolve-RunStart says so.
        $Readme.Contains('a run without `-Resume` that continues the unfinished run (see above) checks the same subscriptions') | Should -BeTrue
        $Readme | Should -Not -Match 'a run without `-Resume` checks the same subscriptions'
        # The per-stream line states what it does, not what it did.
        $Readme.Contains('Every per-stream state file carries the run''s record') | Should -BeTrue
        $Readme | Should -Not -Match '\bnow carr(y|ies)\b'
    }

    It 'names its tests for what they run and check' {
        # The It names of the files whose tests speak of a run that continues, a plain run or a new run.
        $Names = foreach ($File in 'ExitCodeCarryOver', 'ReaderAccessCheck', 'ResumeByDefault', 'RetryCommandSettings', 'RetryLimit')
        {
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot ('Tests/{0}.Tests.ps1' -f $File)), [ref]$null, [ref]$null)
            foreach ($Call in @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -eq 'It' }, $true)))
            {
                $Name = @($Call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.StringConstantType -ne 'BareWord' })[0]
                if ($null -ne $Name) { [pscustomobject]@{ File = $File; Name = $Name.Value; Body = [string]@($Call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] })[0] } }
            }
        }
        @($Names).Count | Should -BeGreaterThan 100
        foreach ($N in $Names)
        {
            $N.Name | Should -Not -Match 'says a plain run runs it|; a plain run runs it|none is readable without -Resume|of a <Case>|^a run without -Resume still collects it|^is dropped by the next run without -Resume|^a run without -Resume that collects the subscription past the limit' -Because ('{0}: {1}' -f $N.File, $N.Name)
            # A name that says a comment says something has a body that reads the comment.
            if ($N.Name -match '\bcomments?\b') { $N.Body | Should -Match 'Comment|StartsWith\(''#''\)|\^\\s\*#' -Because ('{0}: {1}' -f $N.File, $N.Name) }
        }
    }
}

Describe 'The next runs after each case, with the exit of every run' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'a subscription past the retry limit: every run that continues ends with exit 2 and names -Fresh; -Fresh collects it' {
        script:Set-Scenario -Subs 'A', 'B' -Fail 'B'
        $Exits = @()
        # Runs 1 to 3: B fails each time (the third makes it past the limit).
        foreach ($N in 1, 2, 3) { $Exits += (script:Invoke-Wrapper -Streams 1).ExitCode }
        $Exits | Should -Be @(2, 2, 2)
        $Started = script:Get-StateStartText
        # Runs 4 and 5 continue the same run, skip B and end with exit 2.
        foreach ($N in 4, 5)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 2
            script:Get-StartLines $R | Should -Be @(('Continuing the run started {0} (1 of 2 subscriptions done, 1 past the retry limit). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
            script:Get-Collected $R | Should -BeNullOrEmpty
            $R.Text | Should -Contain 'Not retried: Sub B (sub-b) failed 3 runs in a row; last reason: stand-in failure for this subscription. A run that continues this one, with or without -Resume, does not collect it without -RetryLimitReached; to try it again, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed), or start a new run with -Fresh (it collects everything this run covers again).'
            $R.Text | Should -Contain '  To try them again, keeping what the unfinished run completed and its reports (anything not done yet is collected too), continue this run with -Resume -RetryLimitReached (or start a new run with -Fresh, which collects everything this run covers again), for example:'
            $R.Text | Should -Contain ('    ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached' -f $script:Tenant)
            Test-Path -LiteralPath $script:State | Should -BeTrue
        }
        # Run 6: -Fresh with B fixed collects both and ends clean; run 7 starts a new run.
        script:Set-Scenario -Subs 'A', 'B'
        $R6 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R6.ExitCode | Should -Be 0
        script:Get-Collected $R6 | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
        $R7 = script:Invoke-Wrapper -Streams 1
        $R7.ExitCode | Should -Be 0
        script:Get-StartLines $R7 | Should -Be @('Starting a new run.')
    }

    It 'a subscription the signed-in identity cannot read: each run is a new run that skips it and ends with exit 0, with no state kept' {
        script:Set-Scenario -Subs 'A', 'B' -Denied 'B'
        foreach ($N in 1, 2, 3)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 0
            script:Get-StartLines $R | Should -Be @('Starting a new run.')
            script:Get-Collected $R | Should -Be (script:Get-Ids 'A')
            $R.Text | Should -Contain '  To include them, fix the access as the start of the run says, then re-run.'
            script:Read-State | Should -BeNullOrEmpty
        }
    }

    It 'a run lock left by a killed run stops the next run with exit 1 and the remove command; after it the run continues, and the next run starts a new run' {
        script:Invoke-InterruptedRun -Streams 1 -KeepLock
        @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter '.run-lock-*').Count | Should -Be 1
        $Started = script:Get-StateStartText
        $Before = Get-Content -LiteralPath $script:State -Raw
        $R0 = script:Invoke-Wrapper -Streams 1
        $R0.ExitCode | Should -Be 1
        @($R0.Text | Where-Object { $_ -like 'ERROR: Another run for tenant * holds the lock on this inventory folder*' }).Count | Should -Be 1
        @($R0.Text | Where-Object { $_ -like '  That run is no longer running*' }).Count | Should -Be 1
        script:Get-Collected $R0 | Should -BeNullOrEmpty
        script:Get-StartLines $R0 | Should -BeNullOrEmpty -Because 'the lock is taken before the resume state is read'
        Get-Content -LiteralPath $script:State -Raw | Should -Be $Before
        $Remove = @($R0.Text | Where-Object { $_ -match '^    Remove-Item -LiteralPath ' })
        $Remove.Count | Should -Be 1
        & ([scriptblock]::Create($Remove[0].Trim()))
        $R1 = script:Invoke-Wrapper -Streams 1
        $R1.ExitCode | Should -Be 0
        script:Get-StartLines $R1 | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-StartLines $R2 | Should -Be @('Starting a new run.')
    }

    It 'two runs at once: the second is refused by the run lock with exit 1 and changes nothing; once the first has ended the next run continues' {
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Hang 'C'
        $script:Second = $null
        $script:SecondState = $null
        $EndWhen = {
            if (-not ((script:Test-Hanging 'C') -and ((script:Get-StateCompleted) -join ',') -eq 'sub-a,sub-b')) { return $false }
            $script:SecondState = Get-Content -LiteralPath $script:State -Raw
            $script:Second = script:Invoke-Wrapper -Streams 1
            return $true
        }
        $null = script:Invoke-Wrapper -Streams 1 -EndWhen $EndWhen
        $script:Second.ExitCode | Should -Be 1
        script:Get-Collected $script:Second | Should -BeNullOrEmpty
        script:Get-StartLines $script:Second | Should -BeNullOrEmpty -Because 'the lock is taken before the resume state is read'
        Get-Content -LiteralPath $script:State -Raw | Should -Be $script:SecondState
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'C', 'D')
        $R4 = script:Invoke-Wrapper -Streams 1
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @('Starting a new run.')
    }
}

Describe 'The next runs after more cases, with the exit of every run' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'a role check that could not finish: runs 1 to 3 keep the state, runs 1 and 2 end with exit 2 and the role check reason and run 3, which reaches the retry limit, with exit 2, then each continued run skips it with exit 2 and names -Fresh' {
        script:Set-Scenario -Subs 'A', 'B' -RoleUnknown 'B'
        $Started = $null
        foreach ($N in 1, 2, 3)
        {
            $R = script:Invoke-Wrapper -Streams 1
            if ($N -lt 3)
            {
                $R.ExitCode | Should -Be 2 -Because 'the subscription the role check could not finish is on the retry list and not collected'
                @($R.Text | Where-Object { $_ -cmatch '^Exit code' }) | Should -Be @('Exit code 2: 1 subscription(s) were not collected because their role check gave no clear answer (see Pending Retries above).')
            }
            else
            {
                $R.ExitCode | Should -Be 2 -Because 'the run in which its role check fails a third time reaches the retry limit'
                @($R.Text | Where-Object { $_ -cmatch '^Exit code' }) | Should -Be @('Exit code 2: a subscription past the retry limit was not collected (see Retry Limit Reached).')
            }
            if ($N -eq 1) { script:Get-Collected $R | Should -Be (script:Get-Ids 'A'); $Started = script:Get-StateStartText }
            else
            {
                script:Get-StartLines $R | Should -Be @(('Continuing the run started {0} (1 of 2 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
                script:Get-Collected $R | Should -BeNullOrEmpty
            }
            @($R.Text | Where-Object { $_ -like 'Pending Retries:*' -or $_ -like 'Retry Limit Reached:*' }).Count | Should -BeGreaterThan 0
            if ($N -lt 3) { $R.Text | Should -Contain 'Until their role check passes, every later run that continues this run checks them again. A run without -Resume continues it until it started more than 7 days ago (-ResumeMaxAgeDays), then starts a new run, which keeps them on the retry list; once one has failed 3 runs in a row it is no longer retried without -RetryLimitReached.' }
            @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq 'sub-b' } | ForEach-Object { [int]$_.Attempts }) | Should -Be @($N)
        }
        foreach ($N in 4, 5)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 2
            @($R.Text | Where-Object { $_ -cmatch '^Exit code' }) | Should -Be @('Exit code 2: a subscription past the retry limit was not collected (see Retry Limit Reached).')
            script:Get-StartLines $R | Should -Be @(('Continuing the run started {0} (1 of 2 subscriptions done, 1 past the retry limit). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
            @($R.Text | Where-Object { $_ -like 'Not retried: Sub B (sub-b) failed 3 runs in a row;*run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached*or start a new run with -Fresh*' }).Count | Should -Be 1
            $R.Text | Should -Contain ('    ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached' -f $script:Tenant)
        }
        # The role check can finish again: -Fresh collects both and ends clean; the next run is a new run.
        script:Set-Scenario -Subs 'A', 'B'
        $R6 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R6.ExitCode | Should -Be 0
        script:Get-Collected $R6 | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
        $R7 = script:Invoke-Wrapper -Streams 1
        $R7.ExitCode | Should -Be 0
        script:Get-StartLines $R7 | Should -Be @('Starting a new run.')
    }

    It '-Fresh while a subscription past the retry limit still fails: -Fresh collects it and ends with exit 2, and the next two runs skip it with exit 2 and name -Fresh' {
        script:Set-Scenario -Subs 'A', 'B' -Fail 'B'
        $Exits = @(foreach ($N in 1, 2, 3) { (script:Invoke-Wrapper -Streams 1).ExitCode })
        $Exits | Should -Be @(2, 2, 2)
        $R4 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R4.ExitCode | Should -Be 2
        script:Get-Collected $R4 | Should -Be (script:Get-Ids 'A', 'B')
        $Started = script:Get-StateStartText
        @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq 'sub-b' } | ForEach-Object { [int]$_.Attempts }) | Should -Be @(4) -Because '-Fresh keeps the retry list and its counts'
        $R4.Text | Should -Contain '  To try them again, keeping what the unfinished run completed and its reports (anything not done yet is collected too), continue this run with -Resume -RetryLimitReached (or start a new run with -Fresh, which collects everything this run covers again), for example:'
        foreach ($N in 5, 6)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 2
            script:Get-StartLines $R | Should -Be @(('Continuing the run started {0} (1 of 2 subscriptions done, 1 past the retry limit). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
            script:Get-Collected $R | Should -BeNullOrEmpty
            @($R.Text | Where-Object { $_ -like 'Not retried: Sub B (sub-b) failed 4 runs in a row;*-RetryLimitReached*start a new run with -Fresh*' }).Count | Should -Be 1
        }
    }

    It 'a subscription on the retry list that loses its read role is taken off it: the run clears the state and ends with exit 0, and the next two runs are new runs with exit 0' {
        script:Set-Scenario -Subs 'A', 'B' -Fail 'B'
        $R1 = script:Invoke-Wrapper -Streams 1
        $R1.ExitCode | Should -Be 2
        (script:Read-State).Failed | Should -Be (script:Get-Ids 'B')
        script:Set-Scenario -Subs 'A', 'B' -Denied 'B'
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        $R2.Text | Should -Contain 'Taken off the retry list: Sub B (sub-b): the signed-in identity has no read role on it, so no run can retry it. It is listed with the subscriptions skipped as not readable; once the role is granted, the next run collects it.'
        @($R2.Text | Where-Object { $_ -like 'Subscriptions skipped (not readable by the signed-in identity): 1*' }).Count | Should -Be 1
        @($R2.Text | Where-Object { $_ -like 'Pending Retries:*' }) | Should -BeNullOrEmpty
        # The state is cleared, but the run is not called clean: the end of the run counts Sub B.
        @($R2.Text | Where-Object { $_ -ceq 'Resume state cleared (completed; 1 subscription(s) skipped as not readable).' }).Count | Should -Be 1
        @($R2.Text | Where-Object { $_ -ceq 'Exit code 0: completed; 1 subscription(s) skipped as not readable (listed above).' }).Count | Should -Be 1
        script:Test-CleanLine $R2 | Should -BeFalse
        script:Read-State | Should -BeNullOrEmpty
        foreach ($N in 3, 4)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 0
            script:Get-StartLines $R | Should -Be @('Starting a new run.')
            script:Get-Collected $R | Should -Be (script:Get-Ids 'A')
            script:Read-State | Should -BeNullOrEmpty
        }
        # The role is granted again: the next run collects it.
        script:Set-Scenario -Subs 'A', 'B'
        $R5 = script:Invoke-Wrapper -Streams 1
        $R5.ExitCode | Should -Be 0
        script:Get-Collected $R5 | Should -Be (script:Get-Ids 'A', 'B')
    }

    It 'the state kept because the consolidated zip was lost: -ResumeFailedOnly ends with exit 2 twice and changes nothing; a run without it builds the zip and ends clean' {
        script:Set-Scenario -Subs 'A', 'B' -LoseZipOnFold
        $R1 = script:Invoke-Wrapper -Streams 1 -Environment $script:LoseZipEnv
        $R1.ExitCode | Should -Be 2
        (script:Read-State).Completed | Should -Be (script:Get-Ids 'A', 'B')
        $Before = Get-Content -LiteralPath $script:State -Raw
        script:Set-Scenario -Subs 'A', 'B'
        foreach ($N in 2, 3)
        {
            $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
            $R.ExitCode | Should -Be 2 -Because 'the state is kept, so the consolidated zip is owed'
            $R.Text | Should -Contain 'ResumeFailedOnly: no failed subscriptions in resume state. Nothing to retry.'
            $R.Text | Should -Contain ('Not finished: the run has not ended clean (the resume state file {0} is kept), so its consolidated zip is owed. This mode retries only the retry list and does not build one.' -f $script:State)
            $R.Text | Should -Contain '  Next: run the same command without -ResumeFailedOnly. It collects no completed subscription again, puts their reports into a new consolidated zip and clears the state once it ends clean.'
            script:Get-Collected $R | Should -BeNullOrEmpty
            Get-Content -LiteralPath $script:State -Raw | Should -Be $Before
        }
        $R4 = script:Invoke-Wrapper -Streams 1
        $R4.ExitCode | Should -Be 0
        script:Get-Collected $R4 | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
        # Nothing is owed now: -ResumeFailedOnly has no run to retry.
        $R5 = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        $R5.ExitCode | Should -Be 1
    }

    It 'a new run stopped by the access check records its start time and settings with the retry list it writes, so the next run continues it and does not read it as an earlier version''s' {
        # Every subscription's role check cannot finish, so the access check stops the run.
        script:Set-Scenario -Subs 'A', 'B' -RoleUnknown 'A', 'B'
        $R1 = script:Invoke-Wrapper -Streams 1
        $R1.ExitCode | Should -Be 1
        $Raw = script:Read-StateFile
        $Raw.RunSettings.Obfuscate | Should -BeFalse
        $Raw.PSObject.Properties['RunStartedAt'] | Should -Not -BeNullOrEmpty
        $Started = script:Get-StateStartText
        script:Set-Scenario -Subs 'A', 'B'
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-StartLines $R2 | Should -Be @(('Continuing the run started {0} (0 of 2 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'A', 'B')
        $R3 = script:Invoke-Wrapper -Streams 1
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }
}

Describe 'The run record in every per-stream state file' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'each stream writes the run''s start time, settings and cost window with its run id' {
        script:Invoke-InterruptedRun -Streams 2 -Arguments '-SkipMetrics'
        $Main = script:Read-StateFile
        $Files = @(script:Get-StreamFiles)
        $Files.Count | Should -Be 2
        foreach ($File in $Files)
        {
            $Obj = Get-Content -LiteralPath $File.FullName -Raw | ConvertFrom-Json
            [string]$Obj.RunId | Should -Be ([string]$Main.RunId)
            $Obj.RunSettings.SkipMetrics | Should -BeTrue
            $Obj.RunSettings.Obfuscate | Should -BeFalse
            ([datetime]$Obj.RunStartedAt).ToUniversalTime() | Should -Be ([datetime]$Main.RunStartedAt).ToUniversalTime()
            "$($Obj.ConsumptionWindowStart)..$($Obj.ConsumptionWindowEnd)" | Should -Be "$($Main.ConsumptionWindowStart)..$($Main.ConsumptionWindowEnd)"
        }
    }

    It 'the resume state file <Case>: a run with other settings stops on the per-stream record (exit 1, twice) and leaves the files; the same settings continue (exit 0); then a new run (exit 0)' -ForEach @(
        @{ Case = 'is not the right shape'; Damage = 'shape' }
        @{ Case = 'is missing'; Damage = 'missing' }
    ) {
        script:Invoke-InterruptedRun -Streams 2 -Arguments '-SkipMetrics'
        $Started = script:Get-StateStartText
        if ($Damage -eq 'shape') { script:Set-StateKeys @{ CompletedSubscriptionIds = 'sub-x' } } else { Remove-Item -LiteralPath $script:State -Force }
        $Snapshot = { @(Get-ChildItem -LiteralPath $script:Root -Force -Recurse -File | Where-Object { $_.Name -notlike '.run-lock-*' -and $_.Name -notlike 'RunAllSubscriptions_transcript_*' } | ForEach-Object { '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } | Sort-Object) }
        $Before = & $Snapshot
        $Names = @(script:Get-StreamFiles | ForEach-Object { $_.Name } | Sort-Object)
        $Why = if ($Damage -eq 'shape') { 'is not the right shape (it is moved aside below)' } else { 'is not in the inventory folder' }
        script:Clear-Calls
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain ('The resume state file {0}, so this run checks the start time, settings and cost window that the per-stream state files of the unfinished run record ({1}).' -f $Why, ($Names -join ', '))
            $R.Text | Should -Contain '  -SkipMetrics: on in the unfinished run, off in this run.'
            script:Get-Calls | Should -BeNullOrEmpty
            & $Snapshot | Should -Be $Before -Because 'the stop leaves every file as it was'
        }
        $R3 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: -SkipMetrics. Pass -Fresh to start over.' -f $Started))
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|SkipMetrics=True|*' }) | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Read-State | Should -BeNullOrEmpty
        @(script:Get-StreamFiles) | Should -BeNullOrEmpty
        $R4 = script:Invoke-Wrapper -Streams 1
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @('Starting a new run.')
    }

    It 'per-stream files of one run that disagree, all started past the age limit: -Resume stops (exit 1); a run without -Resume starts a new run and says why (exit 0), the old per-stream files are removed as stale; then a new run (exit 0)' {
        # No resume state file; two stream files of one run that started 9 days ago, -Obfuscate differing.
        script:Invoke-InterruptedRun -Streams 2
        Remove-Item -LiteralPath $script:State -Force
        $Old = [datetime]::UtcNow.AddDays(-9)
        $Files = @(script:Get-StreamFiles | Sort-Object Name)
        foreach ($N in 0, 1)
        {
            $Obj = Get-Content -LiteralPath $Files[$N].FullName -Raw | ConvertFrom-Json
            $Obj.RunStartedAt = $Old.ToString('o', [cultureinfo]::InvariantCulture)
            if ($N -eq 1) { $Obj.RunSettings.Obfuscate = $true }
            $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Files[$N].FullName -Encoding utf8
        }
        $Started = $Old.ToString('d MMM yyyy HH:mm', [cultureinfo]::InvariantCulture) + ' UTC'
        $Names = @($Files | ForEach-Object { $_.Name })
        # Run 1, -Resume asks to continue it: the conflict stops it.
        $R1 = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1
        $R1.ExitCode | Should -Be 1
        $R1.Text | Should -Contain ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the per-stream state files of the unfinished run record different start times, settings or cost windows ({0}), so this run cannot check that it collects the same way.' -f ($Names -join ', '))
        @($R1.Text | Where-Object { $_ -like '*This run continues it*' }) | Should -BeNullOrEmpty
        # Run 2, without -Resume: the age comes first, so a new run, and it says why.
        script:Clear-Calls
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        $R2.Text | Should -Contain ('The unfinished run started {0}, more than 7 days ago; starting a new run. The new run replaces it when it begins to collect. To continue the unfinished run instead, stop this run before that and run the same command with -Resume and that run''s settings.' -f $Started)
        @($R2.Text | Where-Object { $_ -like 'ERROR: This run stops here*' -or $_ -like 'Recovered per-stream state*' }) | Should -BeNullOrEmpty
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|Obfuscate=False|*' }) | Should -BeNullOrEmpty
        # A new run (Resolve-RunStart chose New: the unfinished run is past
        # -ResumeMaxAgeDays) removes the per-stream files of an earlier run as stale at its
        # start, after it merges their retry entries; it does not name them as
        # another run's.
        @($R2.Text | Where-Object { $_ -like '* was moved aside to *' -or $_ -like '*written by another run*' }) | Should -BeNullOrEmpty
        script:Read-State | Should -BeNullOrEmpty
        @(script:Get-StreamFiles) | Should -BeNullOrEmpty
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }

    It 'a usable resume state file within the age limit whose per-stream files of the same run record other settings stops the run before it folds them (exit 1, twice; continued with -ParallelStreams <Streams>); -Fresh starts a new run (exit 0); then a new run (exit 0)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        # A two-stream -SkipMetrics run interrupted after A and B; then only the
        # resume state file's record is changed to SkipMetrics off.
        script:Invoke-InterruptedRun -Streams 2 -Arguments '-SkipMetrics'
        $Settings = (script:Read-StateFile).RunSettings
        $Settings.SkipMetrics = $false
        script:Set-StateKeys @{ RunSettings = $Settings } -MainOnly
        $Names = @(script:Get-StreamFiles | ForEach-Object { $_.Name } | Sort-Object)
        $Names.Count | Should -Be 2
        $Snapshot = { @(Get-ChildItem -LiteralPath $script:Root -Force -Recurse -File | Where-Object { $_.Name -notlike '.run-lock-*' -and $_.Name -notlike 'RunAllSubscriptions_transcript_*' } | ForEach-Object { '{0}|{1}' -f $_.FullName, (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } | Sort-Object) }
        $Before = & $Snapshot
        script:Clear-Calls
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams $Streams
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the resume state file and the per-stream state files of the unfinished run no longer record the same start time, settings and cost window ({0}). Only a file that was changed or damaged after the run wrote it can cause this, so this run cannot check that it collects the same way.' -f ($Names -join ', '))
            foreach ($Name in $Names) { $R.Text | Should -Contain ('  {0}: -SkipMetrics is on there, off in the resume state file.' -f $Name) }
            $R.Text | Should -Contain '  Next: pass -Fresh to start a new run that collects every subscription again.'
            @($R.Text | Where-Object { $_ -like 'Continuing *' -or $_ -like 'Recovered per-stream state*' -or $_ -like 'Existing session detected*' }) | Should -BeNullOrEmpty
            script:Get-Calls | Should -BeNullOrEmpty
            & $Snapshot | Should -Be $Before -Because 'the stop leaves every file as it was'
        }
        # -Fresh: a new run that collects all four, unmasked metrics included, and ends clean.
        $R3 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams $Streams
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|SkipMetrics=False|*' }) | Should -BeNullOrEmpty
        script:Read-State | Should -BeNullOrEmpty
        @(script:Get-StreamFiles) | Should -BeNullOrEmpty
        $R4 = script:Invoke-Wrapper -Streams $Streams
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @('Starting a new run.')
    }

    It 'the same files past the age limit: a run without -Resume starts a new run and says why (exit 0), the old per-stream files are removed as stale; then a new run (exit 0)' {
        script:Invoke-InterruptedRun -Streams 2 -Arguments '-SkipMetrics'
        $Settings = (script:Read-StateFile).RunSettings
        $Settings.SkipMetrics = $false
        script:Set-StateKeys @{ RunSettings = $Settings; RunStartedAt = [datetime]::UtcNow.AddDays(-8).ToString('o', [cultureinfo]::InvariantCulture) } -MainOnly
        $Started = script:Get-StateStartText
        $Names = @(script:Get-StreamFiles | ForEach-Object { $_.Name } | Sort-Object)
        $Names.Count | Should -Be 2
        script:Clear-Calls
        $R1 = script:Invoke-Wrapper -Streams 1
        $R1.ExitCode | Should -Be 0
        script:Get-StartLines $R1 | Should -Be @(('The unfinished run started {0}, more than 7 days ago; starting a new run. The new run replaces it when it begins to collect. To continue the unfinished run instead, stop this run before that and run the same command with -Resume and that run''s settings.' -f $Started))
        @($R1.Text | Where-Object { $_ -like 'ERROR: This run stops here*' -or $_ -like 'Recovered per-stream state*' }) | Should -BeNullOrEmpty
        script:Get-Collected $R1 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|SkipMetrics=False|*' }) | Should -BeNullOrEmpty
        # Removed as stale at the start of the run, without naming them as
        # another run's (see the test above).
        @($R1.Text | Where-Object { $_ -like '* was moved aside to *' -or $_ -like '*written by another run*' }) | Should -BeNullOrEmpty
        script:Read-State | Should -BeNullOrEmpty
        @(script:Get-StreamFiles) | Should -BeNullOrEmpty
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-StartLines $R2 | Should -Be @('Starting a new run.')
    }

    It 'per-stream files that record the same run as the resume state file are folded in as before' {
        script:Invoke-InterruptedRun -Streams 2 -Arguments '-SkipMetrics'
        $Started = script:Get-StateStartText
        $R = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams 1
        $R.ExitCode | Should -Be 0
        @($R.Text | Where-Object { $_ -like 'ERROR: This run stops here*' }) | Should -BeNullOrEmpty
        script:Get-StartLines $R | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: -SkipMetrics. Pass -Fresh to start over.' -f $Started))
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
    }

    It 'per-stream files of one run from before and after its metrics were turned off are one run: without -SkipMetrics it stops (exit 1), with it it continues (exit 0); then a new run (exit 0)' {
        # No resume state file. One stream file is of the run as it started, the other of a
        # run that continued it with -SkipMetrics.
        script:Invoke-InterruptedRun -Streams 2
        $Started = script:Get-StateStartText
        Remove-Item -LiteralPath $script:State -Force
        $Files = @(script:Get-StreamFiles | Sort-Object Name)
        $Obj = Get-Content -LiteralPath $Files[1].FullName -Raw | ConvertFrom-Json
        $Obj | Add-Member -NotePropertyName MetricsOffSince -NotePropertyValue ([datetime]::UtcNow.AddMinutes(-1).ToString('o', [cultureinfo]::InvariantCulture))
        $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Files[1].FullName -Encoding utf8
        script:Clear-Calls
        $R1 = script:Invoke-Wrapper -Streams 1
        $R1.ExitCode | Should -Be 1 -Because ($R1.Text -join ' | ')
        @($R1.Text | Where-Object { $_ -like '  -SkipMetrics: on in the unfinished run since *, when a run that continued it turned the metrics off; off in this run.*' }).Count | Should -Be 1 -Because ($R1.Text -join ' | ')
        script:Get-Calls | Should -BeNullOrEmpty
        $R2 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams 1
        $R2.ExitCode | Should -Be 0 -Because ($R2.Text -join ' | ')
        script:Get-StartLines $R2 | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: -SkipMetrics. Pass -Fresh to start over.' -f $Started))
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|SkipMetrics=True|*' }) | Should -BeNullOrEmpty
        @($R2.Text | Where-Object { $_ -like 'Metrics Turned Off:      2 subscription(s) - *' }).Count | Should -Be 1 -Because ($R2.Text -join ' | ')
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }

    It 'per-stream files of one run within the age limit that record different settings stop the run (exit 1, twice, naming them); -Fresh starts a new run (exit 0); then a new run (exit 0)' {
        script:Invoke-InterruptedRun -Streams 2
        Remove-Item -LiteralPath $script:State -Force
        $Files = @(script:Get-StreamFiles | Sort-Object Name)
        $Obj = Get-Content -LiteralPath $Files[1].FullName -Raw | ConvertFrom-Json
        $Obj.RunSettings.Obfuscate = $true
        $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Files[1].FullName -Encoding utf8
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain ('ERROR: This run stops here (exit 1), before it signs in, collects anything or writes the resume state: the per-stream state files of the unfinished run record different start times, settings or cost windows ({0}, {1}), so this run cannot check that it collects the same way.' -f $Files[0].Name, $Files[1].Name)
            $R.Text | Should -Contain '  Next: pass -Fresh to start a new run that collects every subscription again.'
            script:Get-Collected $R | Should -BeNullOrEmpty
        }
        $R3 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $R4 = script:Invoke-Wrapper -Streams 1
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @('Starting a new run.')
    }
}

Describe 'One run record in every write, and advice that runs as stated' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It '-Fresh whose first write of the resume state fails leaves the earlier run''s state whole, says so, and the next runs act on that state' {
        script:Invoke-InterruptedRun -Streams 1 -Arguments '-Obfuscate'
        $Before = Get-Content -LiteralPath $script:State -Raw
        # An empty folder where the write puts its temporary file: the first write fails and removes it.
        New-Item -ItemType Directory -Path ($script:State + '.tmp') -Force | Out-Null
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -RoleUnknown 'A', 'B', 'C', 'D'
        $R2 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R2.ExitCode | Should -Be 1
        @($R2.Text | Where-Object { $_ -like ('WARNING: Failed to persist resume state to *{0}*' -f (Split-Path -Path $script:State -Leaf)) }).Count | Should -Be 1
        Get-Content -LiteralPath $script:State -Raw | Should -Be $Before -Because 'no write pairs the -Fresh run''s retry list with the earlier run''s record'
        Test-Path -LiteralPath ($script:State + '.tmp') | Should -BeFalse
        # Run 3, plain: the earlier run is still the unfinished one, so its settings apply.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 1
        $R3.Text | Should -Contain '  -Obfuscate: on in the unfinished run, off in this run.'
        # Run 4, -Fresh as that stop advises: a new run that ends clean; run 5: a new run.
        $R4 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R4.ExitCode | Should -Be 0
        script:Get-Collected $R4 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Read-State | Should -BeNullOrEmpty
        $R5 = script:Invoke-Wrapper -Streams 1
        $R5.ExitCode | Should -Be 0
        script:Get-StartLines $R5 | Should -Be @('Starting a new run.')
    }

    It 'a continued state file that is not the right shape, stopped by the access check, writes its retry list with this run''s start time and settings; the next two runs check them' {
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        Set-Content -LiteralPath $script:State -Value ('{"TenantID": "' + $script:Tenant + '", "CompletedSubscriptionIds": "sub-x", "FailedAttempts": []}') -Encoding utf8
        script:Set-Scenario -Subs 'A', 'B' -RoleUnknown 'A', 'B'
        $R1 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams 1
        $R1.ExitCode | Should -Be 1
        $Raw = script:Read-StateFile
        $Raw.RunSettings.SkipMetrics | Should -BeTrue
        $Raw.PSObject.Properties['RunStartedAt'] | Should -Not -BeNullOrEmpty
        "$($Raw.ConsumptionWindowStart)..$($Raw.ConsumptionWindowEnd)" | Should -Be (script:Get-ConsumptionWindowText)
        @($Raw.FailedAttempts | ForEach-Object { $_.Id } | Sort-Object) | Should -Be (script:Get-Ids 'A', 'B')
        $Started = script:Get-StateStartText
        script:Set-Scenario -Subs 'A', 'B'
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 1
        $R2.Text | Should -Contain '  -SkipMetrics: on in the unfinished run, off in this run.'
        @($R2.Text | Where-Object { $_ -like 'The resume state file was written by an earlier version*' }) | Should -BeNullOrEmpty
        $R3 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @(('Continuing the run started {0} (0 of 2 subscriptions done). Settings: -SkipMetrics. Pass -Fresh to start over.' -f $Started))
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
    }

    It '-Fresh that writes its state and is then refused by the consumption check names -Fresh -SkipConsumption and -Fresh -IncludeDisabled; each advised command runs as stated' {
        script:Invoke-InterruptedRun -Streams 1 -Arguments '-Obfuscate'
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D', 'E' -Disabled 'E' -RoleUnknown 'B' -ConsumptionDenied
        $R2 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R2.ExitCode | Should -Be 1
        (script:Read-StateFile).RunSettings.Obfuscate | Should -BeFalse -Because 'the -Fresh run wrote its own record with the retry list'
        $R2.Text | Should -Contain ('  3. Or start a new run with -Fresh -SkipConsumption to inventory without consumption data: the resume state file .resume-state-{0}.json is kept, and a run that continues it keeps its settings.' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()))
        $R2.Text | Should -Contain 'Excluded 1 non-Enabled subscription(s) [Disabled: 1]. To inventory them anyway, start a new run with -Fresh -IncludeDisabled.'
        @($R2.Text | Where-Object { $_ -like '*re-run with -SkipConsumption*' -or $_ -like '*Use -IncludeDisabled*' }) | Should -BeNullOrEmpty
        # Run 3, the advised -Fresh -SkipConsumption (role checks pass now): a new run, exit 0, clean.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D', 'E' -Disabled 'E' -ConsumptionDenied
        $R3 = script:Invoke-Wrapper -Arguments '-Fresh', '-SkipConsumption' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Read-State | Should -BeNullOrEmpty
        # Run 4, the advised -Fresh -IncludeDisabled (with -SkipConsumption, as consumption is still refused): collects E too.
        $R4 = script:Invoke-Wrapper -Arguments '-Fresh', '-IncludeDisabled', '-SkipConsumption' -Streams 1
        $R4.ExitCode | Should -Be 0
        script:Get-Collected $R4 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D', 'E')
    }

    It 'a new run that ends with its state kept names -Fresh -IncludeDisabled in its summary; that command collects the disabled subscription and the next run is a new run' {
        script:Set-Scenario -Subs 'A', 'B', 'C' -Disabled 'B' -Fail 'C'
        $R1 = script:Invoke-Wrapper -Streams 1
        $R1.ExitCode | Should -Be 2
        Test-Path -LiteralPath $script:State | Should -BeTrue
        $R1.Text | Should -Contain 'Subscriptions Excluded:  1 (non-Enabled; start a new run with -Fresh -IncludeDisabled to inventory them)'
        script:Set-Scenario -Subs 'A', 'B', 'C' -Disabled 'B'
        $R2 = script:Invoke-Wrapper -Arguments '-Fresh', '-IncludeDisabled' -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'A', 'B', 'C')
        script:Read-State | Should -BeNullOrEmpty
        $R3 = script:Invoke-Wrapper -Arguments '-IncludeDisabled' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }

    It 'an explicit <Switch> of a run past the age limit with -SkipMetrics <Stored> in the unfinished run and <Given> in this run<Also> stops without claiming to continue; the matching settings continue, then a new run' -ForEach @(
        @{ Switch = '-Resume'; Stored = 'on'; Given = 'off'; Also = ''; First = @('-SkipMetrics'); Mismatch = @('-Resume'); Match = @('-Resume', '-SkipMetrics'); Next = @('-SkipMetrics'); Metrics = $false }
        # -SkipMetrics alone turns the metrics off (a run that continues may do that), so this run changes -IncludeDisabled too.
        @{ Switch = '-Resume'; Stored = 'off'; Given = 'on'; Also = ', and -IncludeDisabled too,'; First = @(); Mismatch = @('-Resume', '-SkipMetrics', '-IncludeDisabled'); Match = @('-Resume'); Next = @(); Metrics = $true }
        @{ Switch = '-ResumeFailedOnly'; Stored = 'on'; Given = 'off'; Also = ''; First = @('-SkipMetrics'); Mismatch = @('-ResumeFailedOnly'); Match = $null; Next = $null; Metrics = $false }
    ) {
        script:Invoke-InterruptedRun -Streams 1 -Arguments $First
        script:Set-StateKeys @{ RunStartedAt = [datetime]::UtcNow.AddDays(-9).ToString('o', [cultureinfo]::InvariantCulture) }
        $Started = script:Get-StateStartText
        $Before = Get-Content -LiteralPath $script:State -Raw
        $R1 = script:Invoke-Wrapper -Arguments $Mismatch -Streams 1
        $R1.ExitCode | Should -Be 1
        $R1.Text | Should -Contain ('  -SkipMetrics: {0} in the unfinished run, {1} in this run.' -f $Stored, $Given)
        @($R1.Text | Where-Object { $_ -like '*This run continues it*' -or $_ -like '*metrics of the subscriptions*' -or $_ -like 'Continuing *' }) | Should -BeNullOrEmpty
        Get-Content -LiteralPath $script:State -Raw | Should -Be $Before
        if ($null -eq $Match) { return }
        $R2 = script:Invoke-Wrapper -Arguments $Match -Streams 1
        $R2.ExitCode | Should -Be 0
        $Tail = if ($Metrics) { '; the metrics of the subscriptions it starts cover a later period than those collected earlier in that run.' } else { '.' }
        $R2.Text | Should -Contain ('WARNING: The unfinished run started {0}, more than 7 days ago. This run continues it because {1} was passed{2}' -f $Started, $Switch, $Tail)
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'C', 'D')
        $R3 = script:Invoke-Wrapper -Arguments $Next -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }

    It 'a role check that could not finish: past the age limit a run without -Resume starts a new run that keeps it on the retry list, as the line says' {
        script:Set-Scenario -Subs 'A', 'B' -RoleUnknown 'B'
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 2 -Because 'the subscription its role check could not finish is on the retry list and not collected'
            @($R.Text | Where-Object { $_ -like 'Until their role check passes, every later run that continues this run checks them again. A run without -Resume continues it until it started more than 7 days ago*' }).Count | Should -Be 1
        }
        $OldId = [string](script:Read-StateFile).RunId
        script:Set-StateKeys @{ RunStartedAt = [datetime]::UtcNow.AddDays(-8).ToString('o', [cultureinfo]::InvariantCulture) }
        $R3 = script:Invoke-Wrapper -Streams 1
        # Its role check could not finish a third run in a row: the retry limit
        # is reached in this run, which ends with exit 2.
        $R3.ExitCode | Should -Be 2
        @(script:Get-StartLines $R3)[0] | Should -BeLike 'The unfinished run started *, more than 7 days ago; starting a new run.*'
        [string](script:Read-StateFile).RunId | Should -Not -Be $OldId
        @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq 'sub-b' } | ForEach-Object { [int]$_.Attempts }) | Should -Be @(3)
    }

    It '-ResumeFailedOnly with the zip owed and a report-record list that lacks the completed subscriptions names -Fresh (exit 2); -Fresh collects them, and the next run is a new run' {
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $Window = (script:Get-ConsumptionWindowText) -split '\.\.'
        [pscustomobject]@{
            TenantID = $script:Tenant; RunId = 'run-earlier'; CompletedSubscriptionIds = @('sub-a', 'sub-b'); CompletedReports = @(); FailedAttempts = @()
            RunStartedAt = [datetime]::UtcNow.AddHours(-1).ToString('o', [cultureinfo]::InvariantCulture)
            RunSettings = [pscustomobject]@{ Obfuscate = $false; SkipMetrics = $false; SkipConsumption = $false; IncludeDisabled = $false }
            ConsumptionWindowStart = $Window[0]; ConsumptionWindowEnd = $Window[1]
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:State -Encoding utf8
        script:Set-Scenario -Subs 'A', 'B'
        $R1 = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        $R1.ExitCode | Should -Be 2
        $R1.Text | Should -Contain '  Next: run the same command without -ResumeFailedOnly or -Resume, with -Fresh. The resume state records no report for 2 completed subscription(s), so a run that continues this one stops with exit 2 before the consolidated zip and puts them back on the retry list, and the run after it collects only them; a new run collects every subscription again.'
        $R2 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }

    It '-ResumeFailedOnly with only a per-stream file that is not the right shape moves it aside, retries nothing and ends with exit 2; then no run to retry (exit 1); then a new run' {
        script:Set-Scenario -Subs 'A', 'B'
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $StreamName = '.resume-state-{0}-stream-0.json' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant())
        Set-Content -LiteralPath (Join-Path $script:Root $StreamName) -Value '{"Completed": 5, "FailedAttempts": "x"}' -Encoding utf8
        # The startup fold reads the file as one that cannot be read and
        # moves it aside; the retry list is then empty, and with a per-stream
        # file it could not read the run is not a clean exit 0.
        $R1 = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        $R1.ExitCode | Should -Be 2
        @($R1.Text | Where-Object { $_ -like ('WARNING: The per-stream state file {0} from an interrupted parallel run could not be read, so its records are not used: the subscriptions it lists are not counted as completed and a later -Resume collects them (-ResumeFailedOnly retries only the retry list). It was moved aside to {0}.unreadable-*.' -f $StreamName) }).Count | Should -Be 1
        $R1.Text | Should -Contain 'ResumeFailedOnly: no failed subscriptions in resume state. Nothing to retry.'
        @($R1.Text | Where-Object { $_ -like ('Resume state *, but not a clean run: the per-stream state file {0} could not be read and was moved aside to {0}.unreadable-*; its records were not used.' -f $StreamName) }).Count | Should -Be 1
        $R1.Text | Should -Not -Contain 'Resume state cleared (clean run).'
        script:Get-Calls | Should -BeNullOrEmpty
        $R2 = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        $R2.ExitCode | Should -Be 1
        @($R2.Text | Where-Object { $_ -like 'ResumeFailedOnly: stopped (exit 1): there is no unfinished run to retry.*' }).Count | Should -Be 1
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
    }
}

Describe 'Resume by default: the state each run records, and the advice it prints' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'a continued state file that is not the right shape records this run''s start time and settings, so the next run checks them (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        Set-Content -LiteralPath $script:State -Value ('{"TenantID": "' + $script:Tenant + '", "CompletedSubscriptionIds": "sub-x", "FailedAttempts": []}') -Encoding utf8
        # Run 1, -SkipMetrics: the file is moved aside; A and B complete, then the run is ended.
        script:Invoke-InterruptedRun -Streams $Streams -Arguments '-SkipMetrics'
        $Raw = script:Read-StateFile
        $Raw.RunSettings.SkipMetrics | Should -BeTrue
        $Raw.PSObject.Properties['RunStartedAt'] | Should -Not -BeNullOrEmpty
        "$($Raw.ConsumptionWindowStart)..$($Raw.ConsumptionWindowEnd)" | Should -Be (script:Get-ConsumptionWindowText)
        $Started = script:Get-StateStartText
        # Run 2, without -SkipMetrics: stops (exit 1), and does not read the file as an earlier version's.
        $R2 = script:Invoke-Wrapper -Streams $Streams
        $R2.ExitCode | Should -Be 1
        $R2.Text | Should -Contain '  -SkipMetrics: on in the unfinished run, off in this run.'
        @($R2.Text | Where-Object { $_ -like 'The resume state file was written by an earlier version*' }) | Should -BeNullOrEmpty
        # Run 3, -SkipMetrics: continues, collects C and D the same way; run 4: a new run.
        script:Clear-Calls
        $R3 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams $Streams
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @(('Continuing the run started {0} (2 of 4 subscriptions done). Settings: -SkipMetrics. Pass -Fresh to start over.' -f $Started))
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-Calls | Where-Object { $_ -notlike '*|SkipMetrics=True|*' }) | Should -BeNullOrEmpty
        script:Read-State | Should -BeNullOrEmpty
        $R4 = script:Invoke-Wrapper -Streams $Streams
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @('Starting a new run.')
    }

    It '-Fresh stopped by the role check writes its retry list with its own run id, start time and settings; the next two runs continue it (-ParallelStreams <Streams>)' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        script:Invoke-InterruptedRun -Streams $Streams -Arguments '-Obfuscate'
        $OldId = [string](script:Read-StateFile).RunId
        # Run 2, -Fresh without -Obfuscate: every role check cannot finish, so the run stops (exit 1) after it writes the retry list.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -RoleUnknown 'A', 'B', 'C', 'D'
        $R2 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams $Streams
        $R2.ExitCode | Should -Be 1
        $Raw = script:Read-StateFile
        [string]$Raw.RunId | Should -Not -Be $OldId
        $Raw.RunSettings.Obfuscate | Should -BeFalse
        @($Raw.CompletedSubscriptionIds | Where-Object { $_ }) | Should -BeNullOrEmpty
        @($Raw.FailedAttempts | ForEach-Object { $_.Id } | Sort-Object) | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $Started = script:Get-StateStartText
        # Runs 3 and 4, the role checks pass: run 3 continues the -Fresh run and collects all four; run 4 is a new run.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D'
        $R3 = script:Invoke-Wrapper -Streams $Streams
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @(('Continuing the run started {0} (0 of 4 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Read-State | Should -BeNullOrEmpty
        $R4 = script:Invoke-Wrapper -Streams $Streams
        $R4.ExitCode | Should -Be 0
        script:Get-StartLines $R4 | Should -Be @('Starting a new run.')
    }

    It '-ResumeFailedOnly with no resume state file and only a per-stream file that cannot be parsed has no run to retry: exit 1, twice; then a new run' {
        script:Set-Scenario -Subs 'A', 'B'
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:Root ('.resume-state-{0}-stream-0.json' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()))) -Value '{ cut' -NoNewline
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain 'ResumeFailedOnly: stopped (exit 1): there is no unfinished run to retry. No resume state file for this tenant is in the inventory folder, so there is no retry list. It did not sign in, collect anything or write the resume state.'
            @($R.Text | Where-Object { $_ -like 'Continuing *' -or $_ -like '*Nothing to retry*' }) | Should -BeNullOrEmpty
            Test-Path -LiteralPath $script:State | Should -BeFalse
        }
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @('Starting a new run.')
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B')
    }

    It 'a continued run refused by the consumption check says to start a new run with -Fresh -SkipConsumption, and names -Fresh -IncludeDisabled for a disabled subscription; exit 1, twice; then that command ends clean' {
        script:Invoke-InterruptedRun -Streams 1
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D', 'E' -Disabled 'E' -ConsumptionDenied
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain ('  3. Or start a new run with -Fresh -SkipConsumption to inventory without consumption data: the resume state file .resume-state-{0}.json is kept, and a run that continues it keeps its settings.' -f ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()))
            $R.Text | Should -Not -Contain '  3. Or re-run with -SkipConsumption to inventory without consumption data.'
            $R.Text | Should -Contain 'Excluded 1 non-Enabled subscription(s) [Disabled: 1]. To inventory them anyway, start a new run with -Fresh -IncludeDisabled.'
        }
        $R3 = script:Invoke-Wrapper -Arguments '-Fresh', '-SkipConsumption' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        script:Read-State | Should -BeNullOrEmpty
    }

    It '-ResumeFailedOnly with other settings says to start over without -ResumeFailedOnly, with -Fresh; exit 1, twice; then -Fresh ends clean' {
        script:Invoke-InterruptedRun -Streams 1 -Arguments '-Obfuscate'
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
            $R.ExitCode | Should -Be 1
            $R.Text | Should -Contain '  Next: run the same command with the unfinished run''s settings (-Obfuscate) to continue it, or run the same command without -ResumeFailedOnly or -Resume, with -Fresh, to start a new run that collects every subscription again.'
        }
        $R3 = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
    }

    It 'the consolidated zip owed by a run past the age limit: -ResumeFailedOnly says to run with -Resume (exit 2, twice); -Resume builds the zip and ends clean' {
        script:Set-Scenario -Subs 'A', 'B' -LoseZipOnFold
        $R1 = script:Invoke-Wrapper -Streams 1 -Environment $script:LoseZipEnv
        $R1.ExitCode | Should -Be 2
        script:Set-StateKeys @{ RunStartedAt = [datetime]::UtcNow.AddDays(-8).ToString('o', [cultureinfo]::InvariantCulture) }
        script:Set-Scenario -Subs 'A', 'B'
        foreach ($N in 2, 3)
        {
            $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
            $R.ExitCode | Should -Be 2
            $R.Text | Should -Contain '  Next: run the same command without -ResumeFailedOnly, with -Resume (the unfinished run is past -ResumeMaxAgeDays, or its start time cannot be read or is more than a day ahead, so a run without either switch would start a new run). It collects no completed subscription again, puts their reports into a new consolidated zip and clears the state once it ends clean.'
        }
        $R4 = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1
        $R4.ExitCode | Should -Be 0
        script:Get-Collected $R4 | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
        $R5 = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        $R5.ExitCode | Should -Be 1
    }

    It 'a state file from an earlier version with every subscription completed and no report records: -ResumeFailedOnly says a run without it collects them again (exit 2, twice); that run does, and ends clean' {
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        Set-Content -LiteralPath $script:State -Value ('{"TenantID": "' + $script:Tenant + '", "CompletedSubscriptionIds": ["sub-a", "sub-b"], "FailedAttempts": []}') -Encoding utf8
        script:Set-Scenario -Subs 'A', 'B'
        foreach ($N in 1, 2)
        {
            $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
            $R.ExitCode | Should -Be 2
            $R.Text | Should -Contain '  Next: run the same command without -ResumeFailedOnly. It collects again the 2 subscription(s) whose report the resume state does not record (it was written by an earlier version), puts every report into a new consolidated zip and clears the state once it ends clean.'
        }
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
        $R4 = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        $R4.ExitCode | Should -Be 1
    }

    It 'an explicit -Resume of a run past the age limit with -SkipMetrics does not speak of metrics; the next run is a new run' {
        script:Invoke-InterruptedRun -Streams 1 -Arguments '-SkipMetrics'
        script:Set-StateKeys @{ RunStartedAt = [datetime]::UtcNow.AddDays(-9).ToString('o', [cultureinfo]::InvariantCulture) }
        $Started = script:Get-StateStartText
        $R1 = script:Invoke-Wrapper -Arguments '-Resume', '-SkipMetrics' -Streams 1
        $R1.ExitCode | Should -Be 0
        $R1.Text | Should -Contain ('WARNING: The unfinished run started {0}, more than 7 days ago. This run continues it because -Resume was passed.' -f $Started)
        @($R1.Text | Where-Object { $_ -like '*metrics of the subscriptions*' }) | Should -BeNullOrEmpty
        script:Get-Collected $R1 | Should -Be (script:Get-Ids 'C', 'D')
        $R2 = script:Invoke-Wrapper -Arguments '-SkipMetrics' -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-StartLines $R2 | Should -Be @('Starting a new run.')
    }
}

Describe 'A retry-list subscription that is not enabled' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'is taken off the retry list by <Run2>, which ends clean with exit 0; the next two runs are new runs with exit 0, and -Fresh -IncludeDisabled collects it' -ForEach @(@{ Run2 = 'a run without a switch'; Arguments = @() }, @{ Run2 = '-Fresh'; Arguments = @('-Fresh') }) {
        # Run 1: B fails (exit 2, on the retry list). Then B is disabled.
        script:Set-Scenario -Subs 'A', 'B' -Fail 'B'
        (script:Invoke-Wrapper -Streams 1).ExitCode | Should -Be 2
        script:Set-Scenario -Subs 'A', 'B' -Disabled 'B'
        $R2 = script:Invoke-Wrapper -Arguments $Arguments -Streams 1
        $R2.ExitCode | Should -Be 0
        $R2.Text | Should -Contain 'Taken off the retry list: Sub B (sub-b) is Disabled, and this run leaves out subscriptions that are not enabled (no -IncludeDisabled), so no run with these settings can retry it. To collect it, start a new run with -Fresh -IncludeDisabled.'
        @($R2.Text | Where-Object { $_ -like 'Pending Retries:*' }) | Should -BeNullOrEmpty
        script:Test-CleanLine $R2 | Should -BeTrue
        script:Read-State | Should -BeNullOrEmpty
        foreach ($N in 3, 4)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 0
            script:Get-StartLines $R | Should -Be @('Starting a new run.')
            script:Get-Collected $R | Should -Be (script:Get-Ids 'A')
            script:Read-State | Should -BeNullOrEmpty
        }
        $R5 = script:Invoke-Wrapper -Arguments '-Fresh', '-IncludeDisabled' -Streams 1
        $R5.ExitCode | Should -Be 0
        script:Get-Collected $R5 | Should -Be (script:Get-Ids 'A', 'B')
    }

    It 'a continued run that takes it off keeps the state for the subscriptions still owed, and the next run continues' {
        script:Set-Scenario -Subs 'A', 'B', 'C' -Fail 'B' -Hang 'C'
        $null = script:Invoke-Wrapper -Streams 1 -EndWhen { (script:Test-Hanging 'C') -and (script:Read-State).Failed -contains 'sub-b' }
        $Started = script:Get-StateStartText
        script:Set-Scenario -Subs 'A', 'B', 'C' -Disabled 'B' -Fail 'C'
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 2
        @($R2.Text | Where-Object { $_ -like 'Taken off the retry list: Sub B (sub-b) is Disabled*' }).Count | Should -Be 1
        (script:Read-State).Failed | Should -Be (script:Get-Ids 'C')
        script:Set-Scenario -Subs 'A', 'B', 'C' -Disabled 'B'
        $R3 = script:Invoke-Wrapper -Streams 1
        $R3.ExitCode | Should -Be 0
        script:Get-StartLines $R3 | Should -Be @(('Continuing the run started {0} (1 of 2 subscriptions done). Settings: {1}. Pass -Fresh to start over.' -f $Started, $script:DefaultSettingsText))
        script:Get-Collected $R3 | Should -Be (script:Get-Ids 'C')
        script:Read-State | Should -BeNullOrEmpty
    }
}

# A subscription past the retry limit is collected again, without collecting the
# completed ones again, by the command the summary prints: the same command with
# -Resume -RetryLimitReached. That run carries the completed reports, so its
# consolidated zip holds every subscription. Traced over the next runs: the
# state clears on success; on another failure the count goes on and a run
# without the switch leaves it out again, so nothing loops by itself.
Describe 'Collecting the subscriptions past the retry limit with -RetryLimitReached' -Skip:$IsWindows {
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'the printed command collects only them, its zip holds every subscription, it ends clean and the next run is a new run (-ParallelStreams <Streams><Extra>)' -ForEach @(@{ Streams = 1; Extra = '' }, @{ Streams = 2; Extra = ' -Obfuscate' }) {
        $Settings = @(if ($Extra) { $Extra.Trim() })
        script:Set-Scenario -Subs 'A', 'B', 'C' -Fail 'B'
        $Exits = @(foreach ($N in 1, 2, 3) { (script:Invoke-Wrapper -Arguments $Settings -Streams $Streams).ExitCode })
        $Exits | Should -Be @(2, 2, 2)
        $R4 = script:Invoke-Wrapper -Arguments $Settings -Streams $Streams
        $R4.ExitCode | Should -Be 2
        script:Get-Collected $R4 | Should -BeNullOrEmpty
        @($R4.Text | Where-Object { $_ -like 'Not retried: Sub B (sub-b) failed 3 runs in a row;*run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed)*' }).Count | Should -Be 1
        $R4.Text | Should -Contain '  To try them again, keeping what the unfinished run completed and its reports (anything not done yet is collected too), continue this run with -Resume -RetryLimitReached (or start a new run with -Fresh, which collects everything this run covers again), for example:'
        $Printed = './Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached{1}' -f $script:Tenant, $Extra
        $R4.Text | Should -Contain ('    ' + $Printed)

        # The cause is gone. Run the printed command as written.
        script:Set-Scenario -Subs 'A', 'B', 'C'
        $Args5 = @(($Printed -split ' ') | Select-Object -Skip 3)
        $R5 = script:Invoke-Wrapper -Arguments $Args5 -Streams $Streams
        $R5.ExitCode | Should -Be 0
        script:Get-Collected $R5 | Should -Be (script:Get-Ids 'B') -Because 'the completed A and C are kept, only the one past the limit is collected'
        @($R5.Text | Where-Object { $_ -like 'Past the retry limit, in this run''s scope (-RetryLimitReached): Sub B (sub-b) failed 3 runs in a row;*' }).Count | Should -Be 1
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C') -Because 'the consolidated zip carries the completed reports and adds the new one'
        script:Read-State | Should -BeNullOrEmpty -Because 'a clean run clears the state'
        $R6 = script:Invoke-Wrapper -Arguments $Settings -Streams $Streams
        $R6.ExitCode | Should -Be 0
        script:Get-StartLines $R6 | Should -Be @('Starting a new run.')
    }

    It 'when it fails again the count goes on, a run without the switch skips it again, and the switch tries it once more; nothing loops by itself' {
        script:Set-Scenario -Subs 'A', 'B' -Fail 'B'
        $null = foreach ($N in 1, 2, 3) { script:Invoke-Wrapper -Streams 1 }
        $Count = { @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq 'sub-b' } | ForEach-Object { [int]$_.Attempts }) }
        & $Count | Should -Be @(3)
        $R4 = script:Invoke-Wrapper -Arguments '-Resume', '-RetryLimitReached' -Streams 1
        $R4.ExitCode | Should -Be 2
        script:Get-Collected $R4 | Should -Be (script:Get-Ids 'B')
        & $Count | Should -Be @(4) -Because 'a failed run counts one more'
        $R4.Text | Should -Contain ('    ./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached' -f $script:Tenant)
        foreach ($N in 5, 6)
        {
            $R = script:Invoke-Wrapper -Streams 1
            $R.ExitCode | Should -Be 2
            script:Get-Collected $R | Should -BeNullOrEmpty -Because 'the switch lifts the limit for its own run only'
            & $Count | Should -Be @(4) -Because 'a skipped run neither counts nor forgets'
        }
        $R7 = script:Invoke-Wrapper -Arguments '-RetryLimitReached' -Streams 1
        script:Get-Collected $R7 | Should -Be (script:Get-Ids 'B')
        & $Count | Should -Be @(5)
        $R7.ExitCode | Should -Be 2
    }

    It 'with -ResumeFailedOnly it retries the ones past the limit too, and the zip is still owed by a run that continues' {
        script:Set-Scenario -Subs 'A', 'B' -Fail 'B'
        $null = foreach ($N in 1, 2, 3) { script:Invoke-Wrapper -Streams 1 }
        script:Set-Scenario -Subs 'A', 'B'
        $R4 = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly', '-RetryLimitReached' -Streams 1
        script:Get-Collected $R4 | Should -Be (script:Get-Ids 'B')
        $R4.ExitCode | Should -Be 2 -Because 'its zip holds only B, so the consolidated zip with A is owed'
        # Nothing failed, but the zip is owed: its RunSummary.log has the guide.
        $Bundle = @(Get-ChildItem -LiteralPath $script:Root -Force -File -Filter 'AllSubscriptions_*.zip' | Sort-Object LastWriteTimeUtc | Select-Object -Last 1)[0].Name
        $Log = @(script:Get-ZipEntries | Where-Object { $_.Zip -eq $Bundle -and $_.Name -eq 'RunSummary.log' })[0].Text
        $Log | Should -Match ([regex]::Escape('Which flag to use (this run is not complete):'))
        $Log | Should -Match ([regex]::Escape('./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Resume (it continues the unfinished run at any age'))
        $R5 = script:Invoke-Wrapper -Streams 1
        $R5.ExitCode | Should -Be 0
        script:Get-Collected $R5 | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B')
        script:Read-State | Should -BeNullOrEmpty
    }

    It 'on a run that starts a new run it says it changes nothing and the run collects every subscription' {
        script:Set-Scenario -Subs 'A', 'B'
        $R = script:Invoke-Wrapper -Arguments '-RetryLimitReached' -Streams 1
        $R.ExitCode | Should -Be 0
        $R.Text | Should -Contain '-RetryLimitReached: this run starts a new run, which collects every subscription, so the switch changes nothing.'
        script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B')
    }
}

Describe 'A run that continues takes nothing from another run''s per-stream files' -Skip:$IsWindows {
    BeforeAll {
        function script:Get-StreamKey { [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(([string]$script:Tenant).Trim().ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant() }
        # A per-stream state file that another run wrote: the run id, the run's
        # record (30 days old) and the lists of a stream's file, with a report zip
        # for each completed subscription (letters). Returns its path.
        function script:New-OtherRunFile
        {
            param([int]$Stream, [string[]]$Completed = @(), [string[]]$Failed = @(), [int]$Attempts = 2, [string]$RunId = 'run-other')
            $Name = '.resume-state-{0}-stream-{1}.json' -f (script:Get-StreamKey), $Stream
            script:New-InterruptedStreamState -Streams @{ $Stream = @($Completed) } -Names @{ $Stream = $Name }
            $Path = Join-Path $script:Root $Name
            $Obj = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
            $Started = [datetime]::UtcNow.AddDays(-30)
            $Obj | Add-Member -NotePropertyName RunId -NotePropertyValue $RunId -Force
            $Obj | Add-Member -NotePropertyName RunStartedAt -NotePropertyValue $Started.ToString('o', [cultureinfo]::InvariantCulture) -Force
            $Obj | Add-Member -NotePropertyName RunSettings -NotePropertyValue ([pscustomobject]@{ Obfuscate = $false; SkipMetrics = $false; SkipConsumption = $false; IncludeDisabled = $false; IncludeNetworkResources = $false }) -Force
            $Obj | Add-Member -NotePropertyName ConsumptionWindowStart -NotePropertyValue $Started.AddDays(-31).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture) -Force
            $Obj | Add-Member -NotePropertyName ConsumptionWindowEnd -NotePropertyValue $Started.AddDays(-1).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture) -Force
            $Obj | Add-Member -NotePropertyName FailedAttempts -NotePropertyValue @($Failed | ForEach-Object { [pscustomobject]@{ Id = $script:Subs[$_].Id; Name = $script:Subs[$_].Name; LastFailedAt = (Get-Date).ToString('o'); Reason = 'another run failed it'; Attempts = $Attempts } }) -Force
            $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding utf8
            return $Path
        }
        # A copy of the tool. -RefuseRenameOf: the rename of a file whose path is
        # like the pattern is refused. -GoneBeforeMove: a file of another run whose
        # name is like the pattern is taken out right before the run moves such
        # files aside (it was there when the run made its list). -DropFileOnCollect: while the subscription
        # $env:RDA_TEST_DROP_FOR is collected, the file $env:RDA_TEST_DROP_SRC is
        # copied to $env:RDA_TEST_DROP_DST (a file that comes while a run goes).
        function script:New-ToolCopy
        {
            param([string]$RefuseRenameOf, [string]$GoneBeforeMove, [switch]$DropFileOnCollect)
            $Tool = Join-Path $script:TestBase ('tool-copy-' + [guid]::NewGuid().ToString().Substring(0, 6))
            Copy-Item -LiteralPath $script:ToolRoot -Destination $Tool -Recurse -Force
            if ($RefuseRenameOf)
            {
                Add-Content -LiteralPath (Join-Path $Tool 'Functions/RunAllSubscriptions.Functions.ps1') -Encoding utf8 -Value (@'

function Rename-Item
{
    [CmdletBinding()] param([string]$LiteralPath, [string]$NewName)
    if ($LiteralPath -like 'PATTERN') { throw 'stand-in: the rename is refused' }
    Microsoft.PowerShell.Management\Rename-Item -LiteralPath $LiteralPath -NewName $NewName
}
'@).Replace('PATTERN', $RefuseRenameOf)
            }
            if ($GoneBeforeMove)
            {
                Add-Content -LiteralPath (Join-Path $Tool 'Functions/RunAllSubscriptions.Functions.ps1') -Encoding utf8 -Value (@'

$script:TestMoveOrStop = ${function:Move-OtherRunStreamStateFilesOrStop}
function Move-OtherRunStreamStateFilesOrStop
{
    param([object]$Files)
    foreach ($One in @($Files | Where-Object { $null -ne $_ -and $_.Name -like 'PATTERN' })) { Microsoft.PowerShell.Management\Remove-Item -LiteralPath $One.FullName -Force }
    & $script:TestMoveOrStop -Files $Files
}
'@).Replace('PATTERN', $GoneBeforeMove)
            }
            if ($DropFileOnCollect)
            {
                $Collector = Join-Path $Tool 'ResourceInventory.ps1'
                $Text = Get-Content -LiteralPath $Collector -Raw
                if (-not $Text.StartsWith('param(')) { throw 'expected the stand-in collector to start with its parameter line' }
                $Hook = "if (`$env:RDA_TEST_DROP_FOR -eq `$SubscriptionID) { Copy-Item -LiteralPath `$env:RDA_TEST_DROP_SRC -Destination `$env:RDA_TEST_DROP_DST -Force }`n"
                Set-Content -LiteralPath $Collector -Value ($Text.Insert($Text.IndexOf("`n") + 1, $Hook)) -Encoding utf8 -NoNewline
            }
            return $Tool
        }
        # The files a run moved aside: <name>.other-run-<time>.
        function script:Get-OtherRunAside { @(Get-ChildItem -LiteralPath $script:Root -Force -File | Where-Object { $_.Name -like '*-stream-*.other-run-*' } | Sort-Object Name) }
        function script:Get-Hash { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }
        $script:AsideLead = 'Per-stream state files of another run were in this folder. This run does not use them: not their completed subscriptions, not their reports and not their retry counts.'
    }
    BeforeEach { script:New-Case }
    AfterEach { script:Write-FailedCaseRuns }

    It 'with <Switch> it keeps no completed subscription, report or failure of the file, moves the file aside whole, and the next run is a new run' -ForEach @(@{ Switch = '-Resume' }, @{ Switch = 'no switch' }) {
        # Run X: A and B complete, C hangs. Another run's file lists D as
        # completed (with its report) and A as failed twice.
        script:Invoke-InterruptedRun -Streams 1
        $Other = script:New-OtherRunFile -Stream 7 -Completed 'D' -Failed 'A'
        $Name = Split-Path -Path $Other -Leaf
        $Hash = script:Get-Hash $Other
        $R = script:Invoke-Wrapper -Arguments @(if ($Switch -eq '-Resume') { '-Resume' }) -Streams 1
        $R.ExitCode | Should -Be 0
        # A stays completed; D is collected by this run, under its own cost window.
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
        script:Test-CleanLine $R | Should -BeTrue
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        @(script:Get-ZipEntries | Where-Object { $_.Zip -like 'AllSubscriptions_*' -and $_.Name -like '*20260101000000000sub-d*' }) | Should -BeNullOrEmpty -Because 'the other run''s report of D is not carried into this run''s consolidated zip'
        @($R.Text | Where-Object { $_ -like 'Recovered per-stream state*' }) | Should -BeNullOrEmpty
        $Aside = @(script:Get-OtherRunAside)
        $Aside.Count | Should -Be 1
        $Aside[0].Name | Should -BeLike ($Name + '.other-run-*')
        script:Get-Hash $Aside[0].FullName | Should -Be $Hash
        Test-Path -LiteralPath $Other | Should -BeFalse
        $R.Text | Should -Contain $script:AsideLead
        $R.Text | Should -Contain ('  {0} was moved aside to {1}, kept for inspection; no run reads it again.' -f $Name, $Aside[0].Name)
        @($R.Text | Where-Object { $_ -like '*written by another run*' }) | Should -BeNullOrEmpty
        # The next run: nothing is unfinished, no run reads the moved file, and it stays.
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-StartLines $R2 | Should -Be @('Starting a new run.')
        script:Get-Hash $Aside[0].FullName | Should -Be $Hash
    }

    It 'the file for rows only the stream summaries hold that an earlier version wrote for this run (no RunId key, named after the run) is the run''s own: <Case>' -ForEach @(
        @{ Case = 'a failed row only it holds is retried by -ResumeFailedOnly'; Kind = 'failed' }
        @{ Case = 'a completed row only it holds is kept by -Resume'; Kind = 'done' }
    ) {
        # Run X: A and B complete, C hangs. Beside its state the file for rows
        # only the stream summaries hold, as an earlier version wrote it.
        script:Invoke-InterruptedRun -Streams 1
        $RunId = [string](script:Read-StateFile).RunId
        $RunId | Should -Not -BeNullOrEmpty
        $Name = '.resume-state-{0}-stream-summary-{1}.json' -f (script:Get-StreamKey), $RunId
        $Path = Join-Path $script:Root $Name
        if ($Kind -eq 'failed')
        {
            [ordered]@{ Tenant = $script:Tenant; StreamId = ('summary-{0}' -f $RunId); Completed = @(); FailedAttempts = @([pscustomobject]@{ Id = $script:Subs['D'].Id; Name = $script:Subs['D'].Name; LastFailedAt = (Get-Date).ToString('o'); Reason = 'a row only the stream summary held'; Attempts = 1 }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Path -Encoding utf8
            $P = script:Invoke-Wrapper -Arguments '-PreflightOnly', '-Resume' -Streams 1
            @($P.Text | Where-Object { $_ -like '*another run wrote it*' }) | Should -BeNullOrEmpty
            $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
            script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
        }
        else
        {
            script:New-InterruptedStreamState -Streams @{ 99 = @('D') } -Names @{ 99 = $Name }
            $Obj = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
            $Obj.StreamId = ('summary-{0}' -f $RunId)
            $Obj.PSObject.Properties['RunId'] | Should -BeNullOrEmpty
            $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding utf8
            $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1
            script:Get-Collected $R | Should -Be (script:Get-Ids 'C')
            script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        }
        @($R.Text | Where-Object { $_ -eq $script:AsideLead -or $_ -like '* was moved aside to *' }) | Should -BeNullOrEmpty
        @(script:Get-OtherRunAside) | Should -BeNullOrEmpty
    }

    It 'the files of another run are moved aside on a machine with no language data (DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1), in the order of their names' {
        script:Invoke-InterruptedRun -Streams 1
        $Other = @(script:New-OtherRunFile -Stream 8 -Completed 'D'; script:New-OtherRunFile -Stream 7 -Failed 'A')
        $Names = @($Other | ForEach-Object { Split-Path -Path $_ -Leaf } | Sort-Object)
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1 -Environment @{ DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1' }
        $R.ExitCode | Should -Be 0
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
        $R.Text | Should -Contain $script:AsideLead
        $Aside = @(script:Get-OtherRunAside)
        $Aside.Count | Should -Be 2
        $MoveLines = @($R.Text | Where-Object { $_ -like '* was moved aside to *' })
        $MoveLines.Count | Should -Be 2
        $MoveLines[0] | Should -BeLike ('  {0} was moved aside to *' -f $Names[0])
        $MoveLines[1] | Should -BeLike ('  {0} was moved aside to *' -f $Names[1])
        foreach ($Path in $Other) { Test-Path -LiteralPath $Path | Should -BeFalse }
        # Not held here: the end of every run on such a machine prints an error
        # of another step (its sort of the subscriptions kept for the network
        # stop asks for en-US), which is not the move's.
    }

    It 'with -ResumeFailedOnly it retries only its own retry list and takes no completed subscription of the file' {
        script:Invoke-InterruptedRun -Streams 1
        $Other = script:New-OtherRunFile -Stream 7 -Completed 'D' -Failed 'A'
        $Hash = script:Get-Hash $Other
        $R = script:Invoke-Wrapper -Arguments '-ResumeFailedOnly' -Streams 1
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C')
        script:Get-StateCompleted | Should -Be (script:Get-Ids 'A', 'B', 'C') -Because 'C is retried and completes; D is the other run''s, and A stays completed'
        @(script:Get-OtherRunAside).Count | Should -Be 1
        script:Get-Hash (script:Get-OtherRunAside)[0].FullName | Should -Be $Hash
        @(script:Get-StreamFiles) | Should -BeNullOrEmpty
    }

    It 'a retry entry of the file adds no failed run: C fails once in this run and counts the runs of its own state only' {
        script:Invoke-InterruptedRun -Streams 1
        $Own = @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq $script:Subs['C'].Id })
        $Own.Count | Should -Be 1
        $Before = [int]$Own[0].Attempts
        $null = script:New-OtherRunFile -Stream 7 -Failed 'C' -Attempts 5
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Fail 'C'
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
        $After = @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq $script:Subs['C'].Id })
        [int]$After[0].Attempts | Should -Be ($Before + 1) -Because 'one more run for this run''s own collection of C'
    }

    It 'a new run (-Fresh) still takes the retry entry of every per-stream file, another run''s too, the higher count, and removes the file' {
        script:Invoke-InterruptedRun -Streams 1
        $Own = @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq $script:Subs['C'].Id })
        $Own.Count | Should -Be 1
        [int]$Own[0].Attempts | Should -BeLessThan 5
        $Other = script:New-OtherRunFile -Stream 7 -Failed 'C' -Attempts 5
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Fail 'C'
        $R = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        script:Get-Collected $R | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $After = @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq $script:Subs['C'].Id })
        $After.Count | Should -Be 1
        [int]$After[0].Attempts | Should -Be 6 -Because 'the other run''s count of 5 is the higher one, and this run failed C once more'
        Test-Path -LiteralPath $Other | Should -BeFalse -Because 'a new run removes the per-stream files of earlier runs as stale'
        @(script:Get-OtherRunAside) | Should -BeNullOrEmpty -Because 'only a run that continues moves a file aside'
    }

    It 'a parallel run that continues finds no file of another run at its streams'' paths: all three are moved aside whole and none of their completed subscriptions reaches the state' {
        script:Invoke-InterruptedRun -Streams 1
        $Paths = @(
            script:New-OtherRunFile -Stream 0 -Completed 'F'
            script:New-OtherRunFile -Stream 1
            script:New-OtherRunFile -Stream 2
        )
        $Hashes = @($Paths | ForEach-Object { script:Get-Hash $_ })
        # F is not in the tenant, so only the other run's file can hold it; C fails, so the state is kept.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D', 'E' -Fail 'C'
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 2
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D', 'E')
        script:Get-StateCompleted | Should -Not -Contain $script:Subs['F'].Id
        $Aside = @(script:Get-OtherRunAside)
        $Aside.Count | Should -Be 3
        @($Aside | ForEach-Object { script:Get-Hash $_.FullName }) | Should -Be $Hashes
        @($Paths | Where-Object { Test-Path -LiteralPath $_ }).Count | Should -Be 0 -Because 'a stream writes its own file there; the other run''s are only under their new names'
    }

    It 'the files of another run are moved aside before the first subscription is collected or the first stream starts: <Case>' -ForEach @(
        @{ Case = 'one stream'; Streams = 1; Subs = @('A', 'B', 'C', 'D'); Marker = 'Processing subscription: *'; Collected = @('C', 'D') }
        @{ Case = 'two streams asked, one subscription left'; Streams = 2; Subs = @('A', 'B', 'C'); Marker = 'Processing subscription: *'; Collected = @('C') }
        @{ Case = 'two streams'; Streams = 2; Subs = @('A', 'B', 'C', 'D'); Marker = 'All streams launched*'; Collected = @('C', 'D') }
        @{ Case = 'one stream, none left to collect'; Streams = 1; Subs = @('A', 'B', 'C', 'D'); Marker = $null; Collected = @() }
        @{ Case = 'two streams asked, none left to collect'; Streams = 2; Subs = @('A', 'B', 'C', 'D'); Marker = $null; Collected = @() }
    ) {
        script:Invoke-InterruptedRun -Streams 1
        $Other = script:New-OtherRunFile -Stream 7 -Failed 'A'
        $Hash = script:Get-Hash $Other
        if ($Collected.Count -eq 0)
        {
            # None left: a per-stream file of the run itself lists C and D as completed.
            $Own = '.resume-state-{0}-stream-0.json' -f (script:Get-StreamKey)
            script:New-InterruptedStreamState -Streams @{ 0 = @('C', 'D') } -Names @{ 0 = $Own }
            $Obj = Get-Content -LiteralPath (Join-Path $script:Root $Own) -Raw | ConvertFrom-Json
            $Obj | Add-Member -NotePropertyName RunId -NotePropertyValue ([string](script:Read-StateFile).RunId) -Force
            $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $script:Root $Own) -Encoding utf8
        }
        else { script:Set-Scenario -Subs $Subs }
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams $Streams
        $R.ExitCode | Should -Be 0
        if ($Collected.Count -eq 0) { script:Get-Collected $R | Should -BeNullOrEmpty } else { script:Get-Collected $R | Should -Be @(script:Get-Ids $Collected) }
        $Moved = @($R.Text | Where-Object { $_ -like '* was moved aside to *' })
        $Moved.Count | Should -Be 1
        if ($Marker)
        {
            $First = @($R.Text | Where-Object { $_ -like $Marker })[0]
            $First | Should -Not -BeNullOrEmpty
            [array]::IndexOf($R.Text, $Moved[0]) | Should -BeLessThan ([array]::IndexOf($R.Text, $First))
        }
        $Aside = @(script:Get-OtherRunAside)
        $Aside.Count | Should -Be 1
        script:Get-Hash $Aside[0].FullName | Should -Be $Hash
        Test-Path -LiteralPath $Other | Should -BeFalse
    }

    It 'a start that stops after it has listed the subscriptions and before it collects leaves the files of another run under their names and names them: <Case>; a -Fresh after it takes the retry counts a -Fresh takes at once' -ForEach @(
        @{ Case = 'the up-front consumption check stops -Resume'; Stop = 'usage'; Arguments = @('-Resume') }
        @{ Case = 'the up-front consumption check stops -ResumeFailedOnly'; Stop = 'usage'; Arguments = @('-ResumeFailedOnly') }
        @{ Case = 'the role check finds no subscription it can read'; Stop = 'role'; Arguments = @('-Resume') }
    ) {
        # Run X: A and B complete, C hangs (one failed run). Another run's file: C failed 5 times.
        script:Invoke-InterruptedRun -Streams 1
        $Other = script:New-OtherRunFile -Stream 7 -Failed 'C' -Attempts 5
        $Name = Split-Path -Path $Other -Leaf
        $Hash = script:Get-Hash $Other
        if ($Stop -eq 'usage') { script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -ConsumptionDenied }
        else
        {
            # The role check stops a run only when it can read none of the
            # subscriptions it checks and the run keeps none as completed.
            $Kept = script:Read-StateFile
            $Kept | Add-Member -NotePropertyName 'CompletedSubscriptionIds' -NotePropertyValue @() -Force
            $Kept | Add-Member -NotePropertyName 'CompletedReports' -NotePropertyValue @() -Force
            $Kept | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:State -Encoding utf8
            script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Denied 'A', 'B', 'C', 'D'
        }
        $R = script:Invoke-Wrapper -Arguments $Arguments -Streams 1
        $R.ExitCode | Should -Not -Be 0
        script:Get-Collected $R | Should -BeNullOrEmpty
        Test-Path -LiteralPath $Other | Should -BeTrue
        script:Get-Hash $Other | Should -Be $Hash
        @(script:Get-OtherRunAside) | Should -BeNullOrEmpty
        @($R.Text | Where-Object { $_ -like '* was moved aside to *' }) | Should -BeNullOrEmpty
        $R.Text | Should -Contain ('The per-stream state files {0} were written by another run, so this run does not use them; they are left in place.' -f $Name)
        # -Fresh after it: the other run's count of 5 and this run's failure.
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Fail 'C'
        $F = script:Invoke-Wrapper -Arguments '-Fresh' -Streams 1
        script:Get-Collected $F | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
        $Entry = @((script:Read-StateFile).FailedAttempts | Where-Object { $_.Id -eq $script:Subs['C'].Id })
        $Entry.Count | Should -Be 1
        [int]$Entry[0].Attempts | Should -Be 6 -Because 'the other run''s 5 is the higher count, and this run failed C once more'
        Test-Path -LiteralPath $Other | Should -BeFalse -Because 'a new run removes the per-stream files of earlier runs as stale'
    }

    It 'a start that stops before it signs in leaves the files of another run under their names and names none of them: <Case>' -ForEach @(
        @{ Case = '-Fresh with -Resume'; Arguments = @('-Fresh', '-Resume') }
        @{ Case = 'other settings than the unfinished run''s'; Arguments = @('-IncludeDisabled') }
    ) {
        # Run X: A and B complete, C hangs. Another run's file lists D as done and A as failed.
        script:Invoke-InterruptedRun -Streams 1
        $Other = script:New-OtherRunFile -Stream 7 -Completed 'D' -Failed 'A'
        $Name = Split-Path -Path $Other -Leaf
        $Hash = script:Get-Hash $Other
        $R = script:Invoke-Wrapper -Arguments $Arguments -Streams 1
        $R.ExitCode | Should -Be 1
        # The stop comes before the sign-in: no session line, no list of subscriptions, nothing collected.
        @($R.Text | Where-Object { $_ -like 'Existing session detected*' -or $_ -like 'Subscriptions visible:*' }) | Should -BeNullOrEmpty
        script:Get-Collected $R | Should -BeNullOrEmpty
        Test-Path -LiteralPath $Other | Should -BeTrue
        script:Get-Hash $Other | Should -Be $Hash
        @(script:Get-OtherRunAside) | Should -BeNullOrEmpty
        # The run id is read after the list of subscriptions, so this exit names no file of another run.
        @($R.Text | Where-Object { $_.Contains($Name) -or $_ -like '*written by another run*' -or $_ -like '* was moved aside to *' }) | Should -BeNullOrEmpty
        # The README gives the two ends that name the files (an early stop after
        # the list of subscriptions, and the normal end of a run that keeps its
        # resume state) and says that every other end names none. This stop
        # comes before the list.
        $Readme = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw) -replace '\s+', ' '
        $Readme.Contains('Every other end of a run that continues leaves those files as they are, and two of them name the ones that still have their own names: an early stop after the run has listed the subscriptions (the run stops itself, or Ctrl+C stops it while it collects), and the normal end of a run that keeps its resume state. The rest name none; the next start that continues that run moves them aside when it begins to collect, and says so.') | Should -BeTrue
    }

    It 'a file that cannot be moved aside stops the run before the run''s record is written: a resume state file with no run record keeps none' {
        # A resume state file as a version before run records wrote it: no run id,
        # no start time. Every per-stream file with a run id is another run's.
        script:Invoke-InterruptedRun -Streams 1
        $State = script:Read-StateFile
        foreach ($Key in 'RunId', 'RunStartedAt', 'RunSettings', 'ConsumptionWindowStart', 'ConsumptionWindowEnd') { $State.PSObject.Properties.Remove($Key) }
        $State | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:State -Encoding utf8
        $null = script:New-OtherRunFile -Stream 7 -Failed 'A'
        $Tool = script:New-ToolCopy -RefuseRenameOf '*-stream-7.json'
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1 -Wrapper (Join-Path $Tool 'Run-AllSubscriptions.ps1')
        $R.ExitCode | Should -Be 1
        @($R.Text | Where-Object { $_ -like 'ERROR: Could not move the per-stream state file*' }).Count | Should -Be 1
        script:Get-Collected $R | Should -BeNullOrEmpty
        $After = script:Read-StateFile
        foreach ($Key in 'RunId', 'RunStartedAt', 'RunSettings') { $After.PSObject.Properties[$Key] | Should -BeNullOrEmpty -Because ('the stop comes before the run''s record is written ({0})' -f $Key) }
        # Without the refusal the same start moves the file, writes the record and
        # collects (C fails, so the state is kept and can be read).
        script:Set-Scenario -Subs 'A', 'B', 'C', 'D' -Fail 'C'
        $R2 = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-OtherRunAside).Count | Should -Be 1
        (script:Read-StateFile).PSObject.Properties['RunStartedAt'] | Should -Not -BeNullOrEmpty
    }

    It 'a run that ends clean moves aside a file of another run that came while it ran: the same bytes, the two lines, exit code 0' {
        script:Invoke-InterruptedRun -Streams 1
        $Path = script:New-OtherRunFile -Stream 7 -Completed 'D' -Failed 'A'
        $Name = Split-Path -Path $Path -Leaf
        $Hash = script:Get-Hash $Path
        $Source = Join-Path $script:CaseHome 'came-meanwhile.json'
        Move-Item -LiteralPath $Path -Destination $Source
        $Tool = script:New-ToolCopy -DropFileOnCollect
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1 -Wrapper (Join-Path $Tool 'Run-AllSubscriptions.ps1') -Environment @{ RDA_TEST_DROP_FOR = $script:Subs['C'].Id; RDA_TEST_DROP_SRC = $Source; RDA_TEST_DROP_DST = $Path }
        $R.ExitCode | Should -Be 0
        script:Test-CleanLine $R | Should -BeTrue
        script:Get-Collected $R | Should -Be (script:Get-Ids 'C', 'D')
        $R.Text | Should -Contain $script:AsideLead
        $Aside = @(script:Get-OtherRunAside)
        $Aside.Count | Should -Be 1
        $Aside[0].Name | Should -BeLike ($Name + '.other-run-*')
        script:Get-Hash $Aside[0].FullName | Should -Be $Hash
        Test-Path -LiteralPath $Path | Should -BeFalse
        $Line = '  {0} was moved aside to {1}, kept for inspection; no run reads it again.' -f $Name, $Aside[0].Name
        $R.Text | Should -Contain $Line
        [array]::IndexOf($R.Text, $Line) | Should -BeGreaterThan ([array]::IndexOf($R.Text, @($R.Text | Where-Object { $_ -like 'Processing subscription: *' })[-1])) -Because 'the file came while the run went, so the end of the run moves it'
        @($R.Text | Where-Object { $_ -like '*written by another run*' -or $_ -like 'WARNING: Could not move the per-stream state file*' }) | Should -BeNullOrEmpty
        script:Get-NewestBundleReportIds | Should -Be (script:Get-Ids 'A', 'B', 'C', 'D')
    }

    It 'a run that ends clean and cannot move such a file aside warns with the file and the reason and keeps its exit code; the next run takes that file for the unfinished run, as the warning says' {
        script:Invoke-InterruptedRun -Streams 1
        $Path = script:New-OtherRunFile -Stream 7 -Completed 'D'
        $Name = Split-Path -Path $Path -Leaf
        # A run record an hour old, so a later start with no switch continues it.
        $Obj = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        $Obj.RunStartedAt = [datetime]::UtcNow.AddHours(-1).ToString('o', [cultureinfo]::InvariantCulture)
        $Obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding utf8
        $Dates = [regex]::Matches((Get-Content -LiteralPath $Path -Raw), '"ConsumptionWindow(?:Start|End)"\s*:\s*"(\d{4}-\d{2}-\d{2})')
        $Window = '{0} to {1}' -f $Dates[0].Groups[1].Value, $Dates[1].Groups[1].Value
        $Hash = script:Get-Hash $Path
        $Source = Join-Path $script:CaseHome 'came-meanwhile.json'
        Move-Item -LiteralPath $Path -Destination $Source
        $Tool = script:New-ToolCopy -DropFileOnCollect -RefuseRenameOf '*-stream-7.json'
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1 -Wrapper (Join-Path $Tool 'Run-AllSubscriptions.ps1') -Environment @{ RDA_TEST_DROP_FOR = $script:Subs['C'].Id; RDA_TEST_DROP_SRC = $Source; RDA_TEST_DROP_DST = $Path }
        $R.ExitCode | Should -Be 0
        script:Test-CleanLine $R | Should -BeTrue
        $R.Text | Should -Contain ('WARNING: Could not move the per-stream state file {0} of another run aside: stand-in: the rename is refused. It stays in the inventory folder. A later run can take it for an unfinished run, and would then skip the subscriptions that file lists as finished and use that file''s cost dates: move it out of the inventory folder or remove it before the next run.' -f $Name)
        @($R.Text | Where-Object { $_ -like '* was moved aside to *' }) | Should -BeNullOrEmpty
        script:Get-Hash $Path | Should -Be $Hash
        @(script:Get-OtherRunAside) | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeFalse -Because 'the run ended clean'
        # The next run, no switch: it takes the file for the unfinished run and
        # skips D, which only that file lists as completed.
        $R2 = script:Invoke-Wrapper -Streams 1
        $R2.ExitCode | Should -Be 0
        @($R2.Text | Where-Object { $_ -like 'The resume state file is not in the inventory folder, so this run checks the start time, settings and cost window that the per-stream state files of the unfinished run record (*' }).Count | Should -Be 1
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'A', 'B', 'C')
        $R2.Text | Should -Contain ('Cost window: {0}, recorded when the run started.' -f $Window) -Because 'the run it continues is that file''s, with that file''s cost dates'
    }

    It 'a file that cannot be moved aside stops the run where it would begin to collect, with nothing collected (exit 1): <Case>; the other files are moved all the same, and the next run goes on once the file is taken out' -ForEach @(
        @{ Case = 'one stream'; Streams = 1 }
        @{ Case = 'two streams'; Streams = 2 }
    ) {
        script:Invoke-InterruptedRun -Streams 1
        $First = script:New-OtherRunFile -Stream 7 -Completed 'D'
        $Second = script:New-OtherRunFile -Stream 8
        $FirstHash = script:Get-Hash $First
        $Before = script:Read-StateFile
        $ReportsBefore = @(Get-ChildItem -LiteralPath $script:Root -Recurse -Force -File | Where-Object { $_.FullName -like '*ResourcesReport*' } | ForEach-Object { $_.FullName } | Sort-Object)
        $Tool = script:New-ToolCopy -RefuseRenameOf '*-stream-7.json'
        script:Clear-Calls
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams $Streams -Wrapper (Join-Path $Tool 'Run-AllSubscriptions.ps1')
        $R.ExitCode | Should -Be 1
        # The stop comes after the sign-in and the up-front checks: the run has
        # listed what it would collect, and has collected none of it.
        @($R.Text | Where-Object { $_ -like 'Subscriptions to process: *' }).Count | Should -Be 1
        @($R.Text | Where-Object { $_ -like 'Consumption data confirmed: *' }).Count | Should -Be 1 -Because 'the up-front checks have run'
        script:Get-Collected $R | Should -BeNullOrEmpty -Because 'no subscription is collected'
        @($R.Text | Where-Object { $_ -like 'Processing subscription: *' -or $_ -like 'All streams launched*' }) | Should -BeNullOrEmpty -Because 'no collection and no stream starts'
        @(Get-ChildItem -LiteralPath $script:Root -Recurse -Force -File | Where-Object { $_.FullName -like '*ResourcesReport*' } | ForEach-Object { $_.FullName } | Sort-Object) | Should -Be $ReportsBefore -Because 'no report is written'
        @(script:Get-StreamFiles | Where-Object { $_.Name -notlike '*-stream-7.json' }) | Should -BeNullOrEmpty -Because 'no stream wrote a file'
        $After = script:Read-StateFile
        @($After.CompletedSubscriptionIds) | Should -Be @($Before.CompletedSubscriptionIds)
        (ConvertTo-Json -InputObject @($After.CompletedReports) -Depth 6 -Compress) | Should -Be (ConvertTo-Json -InputObject @($Before.CompletedReports) -Depth 6 -Compress)
        [string]$After.RunId | Should -Be ([string]$Before.RunId)
        $R.Text | Should -Contain ('ERROR: Could not move the per-stream state file {0} of another run aside: stand-in: the rename is refused. Move it out of the inventory folder or remove it, then run again. Nothing was collected (exit 1).' -f (Split-Path -Path $First -Leaf))
        @($R.Text | Where-Object { $_ -like 'ERROR: Could not move the per-stream state file*' }).Count | Should -Be 1
        Test-Path -LiteralPath $First | Should -BeTrue
        script:Get-Hash $First | Should -Be $FirstHash
        Test-Path -LiteralPath $Second | Should -BeFalse
        @(script:Get-OtherRunAside).Count | Should -Be 1
        # The exit names the file that is left under its name.
        $R.Text | Should -Contain ('The per-stream state files {0} were written by another run, so this run does not use them; they are left in place.' -f (Split-Path -Path $First -Leaf))
        # The file is taken out, as the ERROR says: the next run goes on.
        Remove-Item -LiteralPath $First -Force
        $R2 = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1
        $R2.ExitCode | Should -Be 0
        script:Get-Collected $R2 | Should -Be (script:Get-Ids 'C', 'D')
        @(script:Get-OtherRunAside).Count | Should -Be 1 -Because 'the file that was taken out is not moved; the other one was moved by the run that stopped'
    }

    It 'two files that cannot be moved aside and one that can: the stop prints the lead line, the line of the file that was moved, one ERROR line for each stuck file in the order of their names, and the line that names the files left; no other line follows' {
        script:Invoke-InterruptedRun -Streams 1
        $Seven = Split-Path -Path (script:New-OtherRunFile -Stream 7 -Completed 'D') -Leaf
        $Eight = Split-Path -Path (script:New-OtherRunFile -Stream 8) -Leaf
        $Nine = Split-Path -Path (script:New-OtherRunFile -Stream 9) -Leaf
        $Tool = script:New-ToolCopy -RefuseRenameOf '*-stream-[79].json'
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams 1 -Wrapper (Join-Path $Tool 'Run-AllSubscriptions.ps1')
        $R.ExitCode | Should -Be 1
        script:Get-Collected $R | Should -BeNullOrEmpty
        $Aside = @(script:Get-OtherRunAside)
        $Aside.Count | Should -Be 1
        $Aside[0].Name | Should -BeLike ($Eight + '.other-run-*')
        $At = [array]::IndexOf($R.Text, $script:AsideLead)
        $At | Should -BeGreaterThan -1
        $Stop = 'ERROR: Could not move the per-stream state file {0} of another run aside: stand-in: the rename is refused. Move it out of the inventory folder or remove it, then run again. Nothing was collected (exit 1).'
        @($R.Text[$At..($R.Text.Count - 1)] | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Should -Be @(
            $script:AsideLead
            ('  {0} was moved aside to {1}, kept for inspection; no run reads it again.' -f $Eight, $Aside[0].Name)
            ($Stop -f $Seven)
            ($Stop -f $Nine)
            ('The per-stream state files {0}, {1} were written by another run, so this run does not use them; they are left in place.' -f $Seven, $Nine)
        )
    }

    It 'a file of another run that is gone when the run begins to collect is no file to move, and the run goes on: <Case>' -ForEach @(
        @{ Case = 'one stream'; Streams = 1; Subs = @('A', 'B', 'C', 'D'); Collected = @('C', 'D') }
        @{ Case = 'two streams'; Streams = 2; Subs = @('A', 'B', 'C', 'D', 'E'); Collected = @('C', 'D', 'E') }
    ) {
        script:Invoke-InterruptedRun -Streams 1
        $Gone = script:New-OtherRunFile -Stream 7 -Failed 'A'
        script:Set-Scenario -Subs $Subs
        $Tool = script:New-ToolCopy -GoneBeforeMove '*-stream-7.json'
        $R = script:Invoke-Wrapper -Arguments '-Resume' -Streams $Streams -Wrapper (Join-Path $Tool 'Run-AllSubscriptions.ps1')
        $R.ExitCode | Should -Be 0
        @(script:Get-Collected $R | Sort-Object) | Should -Be @(script:Get-Ids $Collected | Sort-Object)
        script:Test-CleanLine $R | Should -BeTrue
        Test-Path -LiteralPath $Gone | Should -BeFalse
        @(script:Get-OtherRunAside) | Should -BeNullOrEmpty
        @($R.Text | Where-Object { $_ -like 'ERROR: Could not move the per-stream state file*' -or $_ -like '* was moved aside to *' -or $_ -eq $script:AsideLead -or $_ -like '*written by another run*' }) | Should -BeNullOrEmpty -Because 'there was no file to move, so the run says nothing of one'
    }
}
