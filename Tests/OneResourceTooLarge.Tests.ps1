# One resource too large for a Resource Graph answer
# Run with: Invoke-Pester ./Tests/OneResourceTooLarge.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Resource Graph answers a page over its size limit with ResponsePayloadTooLarge,
# and the inventory asks for the page again with half the rows, down to one
# row a page. A single resource too large for one answer cannot be read at
# all, so collection of its subscription stops there. In a run over many
# subscriptions that stop must name the subscription and the error code, and
# the run must go on with the next subscription. A direct run stops with
# exit 1: with -SubscriptionID its stop line names that subscription; without
# it one query reads every subscription, so the line says so and names
# Run-AllSubscriptions.ps1, which reads each subscription on its own.
#
# The test copies the scripts to a temp folder and runs them in a child pwsh
# with HOME pointed at a temp folder and offline stand-ins for the Az
# cmdlets, once for each of these runs:
#   - the REAL Run-AllSubscriptions.Stream.ps1 for one stream of two
#     subscriptions, Sub A and Sub B;
#   - the REAL Run-AllSubscriptions.ps1 with -ParallelStreams 1 (its
#     sequential loop) for Sub A and Sub B;
#   - the REAL ResourceInventory.ps1 with -SubscriptionID Sub A, and without
#     -SubscriptionID (Sub A and Sub B in one query).
#   - the wrapper and the stream worker again, with both subscriptions too
#     large and a failures log that cannot be written.
# The stream worker and the wrapper call the REAL ResourceInventory.ps1 for
# each subscription. Sub A holds one resource whose page is too large at every
# page size; Sub B holds a public IP. Metrics and consumption are skipped
# (-SkipMetrics -SkipConsumption): they are not part of this behaviour. Retry
# waits are skipped by a Start-Sleep stand-in. Placeholder ids only; no live
# Azure.
#
# Not run on Windows: without -OutputDirectory the inner script writes to
# C:\InventoryReports there, which a test cannot isolate.

BeforeDiscovery {
    $script:SkipReason = if ($IsWindows) { 'the inner script writes to C:\InventoryReports on Windows, which a test cannot isolate' } else { $null }
}

BeforeAll {
    $env:RDA_AZPS_STANDINS = Join-Path $PSScriptRoot 'Helpers/AzPsStandIns.ps1'
    $script:RepoRoot = Join-Path -Path $PSScriptRoot -ChildPath '..' | Resolve-Path | Select-Object -ExpandProperty Path
    $script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ('OneResourceTooLarge_' + [guid]::NewGuid().ToString('N'))
    $script:Tree = Join-Path $script:WorkDir 'tree'
    New-Item -ItemType Directory -Path $script:Tree -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Run-AllSubscriptions.ps1', 'Run-AllSubscriptions.Stream.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
    {
        Copy-Item -Path (Join-Path $script:RepoRoot $Item) -Destination $script:Tree -Recurse -Force
    }

    $script:SubA = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'
    $script:SubB = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'

    # Run-AllSubscriptions.ps1 checks that Az.Accounts, Az.Compute, Az.Monitor
    # and Az.Billing are installed before it reads any subscription. Empty
    # stand-in modules on the wrapper run's module path answer that check;
    # the cmdlets are the harness's stand-ins, and no Az module is loaded.
    $script:Modules = Join-Path $script:WorkDir 'modules'
    foreach ($Name in @('Az.Accounts', 'Az.Compute', 'Az.Monitor', 'Az.Billing'))
    {
        $Dir = Join-Path $script:Modules (Join-Path $Name '99.0.0')
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psm1')) -Value '' -Encoding utf8
        Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psd1')) -Value ("@{{ ModuleVersion = '99.0.0'; RootModule = '{0}.psm1'; FunctionsToExport = @() }}" -f $Name) -Encoding utf8
    }

    # -Mode: Stream (the stream worker), Wrapper (Run-AllSubscriptions.ps1
    # -ParallelStreams 1), DirectSub (ResourceInventory.ps1 -SubscriptionID
    # Sub A) or DirectAll (ResourceInventory.ps1 without -SubscriptionID).
    # -NoLog: Sub B is too large too, and a failures log cannot be written.
    $script:Harness = Join-Path $script:WorkDir 'run.ps1'
    @'
param([string]$Tree, [string]$Mode, [string]$Modules, [switch]$NoLog)
$Global:HTooLarge = @('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa') + @(if ($NoLog) { 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' })
if ($NoLog)
{
    function global:Out-File
    {
        [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)]$InputObject, [Parameter(Position = 0)][string]$FilePath, [string]$LiteralPath, [switch]$Append, [string]$Encoding, [switch]$Force, [switch]$NoClobber, [switch]$NoNewline, [int]$Width)
        begin
        {
            if ($LiteralPath -like '*failures*') { throw [System.IO.IOException]::new('stand-in: no space left on device') }
            $Items = [System.Collections.Generic.List[object]]::new()
        }
        process { $Items.Add($InputObject) }
        end { $null = $PSBoundParameters.Remove('InputObject'); $Items | Microsoft.PowerShell.Utility\Out-File @PSBoundParameters }
    }
}
$PSStyle.OutputRendering = 'PlainText'
$ErrorActionPreference = 'Continue'
$Global:RdaSessionInitialized = $true
$Global:AzPowerShellLoaded = $true
$Global:PlatformOS = 'PowerShell Unix'
$Tenant = '12345678-1234-1234-1234-123456789012'
$Global:StandInSubs = @(
    [pscustomobject]@{ Id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'; Name = 'Sub A' },
    [pscustomobject]@{ Id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'; Name = 'Sub B' })
$Global:StandInContextSub = $Global:StandInSubs[0].Id
$Global:HPageLog = Join-Path $HOME 'graph-pages.log'

function global:Invoke-StandInGraph
{
    $Joined = $args -join ' '
    $global:LASTEXITCODE = 0
    if ($Joined -like 'account show*') { return ('{{"user":{{"name":"tester"}},"tenantId":"{0}"}}' -f '12345678-1234-1234-1234-123456789012') }
    if ($Joined -like 'account list*') { return (ConvertTo-Json -Compress -InputObject @($Global:StandInSubs | ForEach-Object { @{ id = $_.Id; name = $_.Name; tenantId = '12345678-1234-1234-1234-123456789012'; state = 'Enabled' } })) }
    if ($Joined -like 'graph*')
    {
        # Every subscription the query names, in its order.
        $Subs = @()
        for ($i = 0; $i -lt $args.Count; $i++)
        {
            if ([string]$args[$i] -eq '--subscriptions')
            {
                for ($j = $i + 1; $j -lt $args.Count -and -not ([string]$args[$j]).StartsWith('--'); $j++) { $Subs += [string]$args[$j] }
            }
        }
        if ($Joined -match 'desktopvirtualizationresources') { return '{"data":[{"count_":0}],"count":1}' }
        if ($Joined -match 'where type in~') { return '{"data":[],"count":0}' }
        if ($Joined -match 'summarize count\(\)') { return '{"data":[{"count_":1}],"count":1}' }
        $First = if ($Joined -match '--first (\d+)') { [int]$Matches[1] } else { 1000 }
        Add-Content -LiteralPath $Global:HPageLog -Value ('sub={0} first={1}' -f ($Subs -join ','), $First)
        # Sub A's one resource is too large for an answer at any page size.
        # The stand-in writes its error with Write-Error; -ErrorAction
        # Continue writes it to the error stream whatever the error preference.
        if (@($Subs | Where-Object { $_ -in $Global:HTooLarge }).Count -gt 0)
        {
            $global:LASTEXITCODE = 1
            Write-Error 'ERROR: (ResponsePayloadTooLarge) Response payload size is 17000000, and has exceeded the limit of 16777216.' -ErrorAction Continue
            return
        }
        $Rows = @(foreach ($Sub in $Subs)
            {
                @{ id = "/subscriptions/$Sub/resourceGroups/rg-demo/providers/Microsoft.Network/publicIPAddresses/pip-demo"; name = 'pip-demo'; type = 'microsoft.network/publicipaddresses'; location = 'eastus'; subscriptionId = $Sub; resourceGroup = 'rg-demo'
                    sku = @{ name = 'Standard' }; properties = @{ publicIPAllocationMethod = 'Static'; publicIPAddressVersion = 'IPv4'; provisioningState = 'Succeeded' } }
            })
        return (@{ data = @($Rows); count = $Rows.Count } | ConvertTo-Json -Depth 8 -Compress)
    }
    return $null
}
function global:Get-AzContext { [CmdletBinding()] param() [pscustomobject]@{ Tenant = [pscustomobject]@{ Id = '12345678-1234-1234-1234-123456789012' }; Subscription = [pscustomobject]@{ Id = $Global:StandInContextSub; Name = 'stand-in' }; Account = [pscustomobject]@{ Id = 'tester' } } }
function global:Set-AzContext { [CmdletBinding()] param($Subscription, $Scope, $Context, $Tenant) $Global:StandInContextSub = [string]$Subscription; $null }
function global:Get-AzAccessToken { [CmdletBinding()] param($ResourceUrl, $TenantId) [pscustomobject]@{ Token = ('e30.' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"test-oid"}')).TrimEnd('=') + '.sig') } }
function global:Connect-AzAccount { throw 'no sign-in in this harness' }
function global:Import-AzContext { [CmdletBinding()] param($Path) }
function global:Disable-AzContextAutosave { [CmdletBinding()] param($Scope) }
function global:Get-AzContextAutosaveSetting { [CmdletBinding()] param($Scope) [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
# The up-front role check of the wrapper and of a direct run: Reader on every
# subscription. The per-subscription resource count: one resource each.
function global:Invoke-AzRestMethod
{
    [CmdletBinding()] param($Method, $Path, $Payload, $Uri)
    $Target = if ($Path) { [string]$Path } else { [string]$Uri }
    $Json = { param($Obj) [pscustomobject]@{ StatusCode = 200; Content = ($Obj | ConvertTo-Json -Depth 10 -Compress) } }
    $Sub = if ($Target -match '/subscriptions/([^/?]+)') { $Matches[1] } else { $Global:StandInContextSub }
    if ($Target -match '/resourcegroups\?') { return (& $Json @{ value = @() }) }
    if ($Target -match '/roleAssignments\?') { return (& $Json @{ value = @(@{ properties = @{ roleDefinitionId = "/subscriptions/$Sub/providers/Microsoft.Authorization/roleDefinitions/reader"; scope = "/subscriptions/$Sub"; principalId = 'test-oid'; principalType = 'User' } }) }) }
    if ($Target -match '/roleDefinitions/') { return (& $Json @{ properties = @{ roleName = 'Reader'; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } }) }
    if ($Target -match '/providers/Microsoft\.Authorization/permissions\?') { return (& $Json @{ value = @(@{ actions = @('*/read'); notActions = @() }) }) }
    if ($Target -match 'Microsoft\.ResourceGraph/resources') { return (& $Json @{ data = @(@(($Payload | ConvertFrom-Json).subscriptions) | ForEach-Object { @{ subscriptionId = [string]$_; ResourceCount = 1 } }) }) }
    throw ('no stand-in for {0} {1}' -f $Method, $Target)
}
function global:Get-AzMetric { throw 'no metric calls expected: the harness runs with -SkipMetrics' }
function global:Get-AzUsageAggregate { throw 'no usage calls expected: the harness runs with -SkipConsumption' }
function global:Start-Sleep { param($Seconds, $Milliseconds) }
# The stream worker imports Az.Accounts before it imports the saved context.
function global:Import-Module
{
    # No Az module is loaded for real: the stand-ins above take their place.
    if (@($args | Where-Object { [string]$_ -like 'Az.*' }).Count -gt 0) { return }
    Microsoft.PowerShell.Core\Import-Module @args
}
# The stand-ins exist only in this runspace, so the up-front checks of a run
# over several subscriptions check one subscription at a time.
$Global:PSDefaultParameterValues = @{
    'Test-SubscriptionRoleAccessAll:ThrottleLimit' = 1
    'Invoke-ConsumptionDataCheck:ThrottleLimit'    = 1
}

# Az PowerShell sign-in, subscription list and Resource Graph paging on top of the stand-ins above.
. $env:RDA_AZPS_STANDINS
$Root = Join-Path $HOME 'InventoryReports'
New-Item -ItemType Directory -Path $Root -Force | Out-Null
Set-Location $Tree
$Log = Join-Path $HOME 'console.log'
$Failures = Join-Path $Root 'failures-stream-0.log'
$SummaryPath = Join-Path $Root '.rda-stream-0-summary.json'
$global:LASTEXITCODE = 0
switch ($Mode)
{
    'Stream'
    {
        $WorkerArgs = @{
            TenantID           = $Tenant
            RunId              = 'test-run'
            StreamId           = '0'
            InventoryRoot      = $Root
            ScriptRoot         = $Tree
            AzContextPath      = (Join-Path $Root '.ctx.json')
            StreamSummaryPath  = $SummaryPath
            StreamFailuresPath = $Failures
            SubscriptionIds    = @($Global:StandInSubs | ForEach-Object Id)
            SubscriptionNames  = @($Global:StandInSubs | ForEach-Object Name)
            SkipMetrics        = $true
            SkipConsumption    = $true
            Service            = @('PublicIP')
            ConcurrencyLimit   = 2
        }
        & (Join-Path $Tree 'Run-AllSubscriptions.Stream.ps1') @WorkerArgs *> $Log
    }
    'Wrapper'
    {
        $env:PSModulePath = $Modules + [System.IO.Path]::PathSeparator + $env:PSModulePath
        & (Join-Path $Tree 'Run-AllSubscriptions.ps1') -TenantID $Tenant -SkipMetrics -SkipConsumption -Service PublicIP -ParallelStreams 1 *> $Log
    }
    'DirectSub' { & (Join-Path $Tree 'ResourceInventory.ps1') -TenantID $Tenant -SubscriptionID 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' -SkipMetrics -SkipConsumption -Service PublicIP -OutputDirectory $Root *> $Log }
    'DirectAll' { & (Join-Path $Tree 'ResourceInventory.ps1') -TenantID $Tenant -SkipMetrics -SkipConsumption -Service PublicIP -OutputDirectory $Root *> $Log }
}
$ExitCode = $LASTEXITCODE
# The wrapper's own failures log, and its resume state (not a stream's).
if ($Mode -eq 'Wrapper') { $Failures = @(Get-ChildItem -LiteralPath $Root -File -Filter 'RunAllSubscriptions_failures_*.log' | ForEach-Object FullName) | Select-Object -First 1 }
$State = @(Get-ChildItem -LiteralPath $Root -File -Force -Filter '.resume-state-*.json' | Where-Object { $_.Name -notlike '*-stream-*' }) | Select-Object -First 1
[pscustomobject]@{
    ExitCode = $ExitCode
    Console  = Get-Content -LiteralPath $Log -Raw
    Failures = $(if ($Failures -and (Test-Path -LiteralPath $Failures)) { Get-Content -LiteralPath $Failures -Raw } else { '' })
    Summary  = $(if (Test-Path -LiteralPath $SummaryPath) { Get-Content -LiteralPath $SummaryPath -Raw | ConvertFrom-Json } else { $null })
    State    = $(if ($null -ne $State) { Get-Content -LiteralPath $State.FullName -Raw | ConvertFrom-Json } else { $null })
    Pages    = @(if (Test-Path -LiteralPath $Global:HPageLog) { Get-Content -LiteralPath $Global:HPageLog })
    Zips     = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter 'ResourcesReport_*.zip' | ForEach-Object { $_.Name })
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $HOME 'result.json') -Encoding utf8
'@ | Set-Content -Path $script:Harness -Encoding utf8

    # One run of the harness in its own HOME; its result.
    function script:Invoke-TooLargeRun([string]$Mode, [switch]$NoLog)
    {
        $CaseHome = Join-Path $script:WorkDir ('home-' + $Mode + $NoLog)
        $More = @(if ($NoLog) { '-NoLog' })
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $SavedHome = $env:HOME
        try
        {
            $env:HOME = $CaseHome
            $Console = @(& pwsh -NoProfile -NonInteractive -File $script:Harness -Tree $script:Tree -Mode $Mode -Modules $script:Modules @More 2>&1 | ForEach-Object { [string]$_ }) -join "`n"
        }
        finally
        {
            $env:HOME = $SavedHome
        }
        $ResultFile = Join-Path $CaseHome 'result.json'
        if (-not (Test-Path -LiteralPath $ResultFile)) { throw ("the harness wrote no result for {0}:`n{1}" -f $Mode, $Console) }
        return (Get-Content -LiteralPath $ResultFile -Raw | ConvertFrom-Json)
    }

    if (-not $IsWindows)
    {
        $script:Result = script:Invoke-TooLargeRun 'Stream'
        $script:Seq = script:Invoke-TooLargeRun 'Wrapper'
        $script:DirectSub = script:Invoke-TooLargeRun 'DirectSub'
        $script:DirectAll = script:Invoke-TooLargeRun 'DirectAll'
        $script:SeqNoLog = script:Invoke-TooLargeRun 'Wrapper' -NoLog
        $script:StreamNoLog = script:Invoke-TooLargeRun 'Stream' -NoLog
    }
}

AfterAll {
    if ($script:WorkDir -and (Test-Path -LiteralPath $script:WorkDir))
    {
        Remove-Item -LiteralPath $script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'A failures log that cannot be written' -Skip:([bool]$script:SkipReason) {
    It 'is said once by the <Name>, as a warning with the file and the reason, and every subscription is still tried' -ForEach @(@{ Name = 'sequential loop'; Var = 'SeqNoLog' }, @{ Name = 'stream worker'; Var = 'StreamNoLog' }) {
        $Run = Get-Variable -Scope Script -Name $Var -ValueOnly
        @([regex]::Matches($Run.Console, 'ERROR processing (?:subscription )?Sub [AB]: ')).Count | Should -Be 2 -Because $Run.Console
        $Run.Failures | Should -BeNullOrEmpty
        $Said = @($Run.Console -split "`n" | Where-Object { $_ -match 'could not be written' })
        $Said | Should -HaveCount 1 -Because $Run.Console
        $Said[0] | Should -Match 'WARNING: the log \S+failures\S*\.log could not be written in full \(stand-in: no space left on device\)\. The console names each failure too\. This is said once\.'
    }
}

# Each place where Run-AllSubscriptions.ps1 writes to its failures log, with the code of the script itself: the
# runs above reach only the first one.
Describe 'Each write to the failures log of Run-AllSubscriptions.ps1' {
    BeforeAll {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        # A try block that starts with a pipeline into Out-File for the failures log, whatever the lines pass through.
        $script:LogWrites = @($Ast.FindAll({
                    param($Node)
                    if ($Node -isnot [System.Management.Automation.Language.TryStatementAst]) { return $false }
                    $First = $Node.Body.Statements | Select-Object -First 1
                    if ($First -isnot [System.Management.Automation.Language.PipelineAst]) { return $false }
                    $Last = $First.PipelineElements[-1]
                    $Last -is [System.Management.Automation.Language.CommandAst] -and $Last.GetCommandName() -eq 'Out-File' -and @($Last.CommandElements | Where-Object { $_.Extent.Text -ceq '$DiagFile' }).Count -eq 1
                }, $true) | ForEach-Object { $_.Extent.Text })
        # The functions these writes call.
        foreach ($Name in 'Common', 'MaskedScreen', 'RunAllSubscriptions')
        {
            $File = Join-Path $script:RepoRoot ('Functions/{0}.Functions.ps1' -f $Name)
            if (Test-Path -LiteralPath $File) { . $File }
        }
        # The console lines of one such write that fails, and whether the run has said it after that.
        function Invoke-FailedLogWrite([string]$Text, [bool]$Said)
        {
            Set-Item -Path 'function:local:Out-File' -Value { throw [System.IO.IOException]::new('stand-in: no space left on device') }
            $DiagFile = '/reports/RunAllSubscriptions_failures_x.log'
            $DiagFileWarned = $Said
            $DiagLines = $EmptyDiag = @('a line')
            $S = [pscustomobject]@{ FailuresPath = $PSCommandPath }
            $Lines = @(. ([scriptblock]::Create($Text)) 6>&1 | ForEach-Object { [string]$_ })
            $null = $DiagFile, $DiagLines, $EmptyDiag, $S
            [pscustomobject]@{ Lines = $Lines; Said = $DiagFileWarned }
        }
    }

    It 'is found: the sequential loop, one stream left, the log of a stream, and the subscriptions with no resources' {
        $script:LogWrites | Should -HaveCount 4
        $script:LogWrites[0] | Should -BeLike '*$DiagLines | *'
        $script:LogWrites[1] | Should -BeLike '*$DiagLines | *'
        $script:LogWrites[2] | Should -BeLike '*Get-Content -LiteralPath $S.FailuresPath*'
        $script:LogWrites[3] | Should -BeLike '*$EmptyDiag | *'
    }

    It 'warns with the file and the reason when the write for <Name> fails, and says nothing when the run has said it' -ForEach @(@{ At = 0; Name = 'the sequential loop' }, @{ At = 1; Name = 'one stream left' }, @{ At = 2; Name = 'the log of a stream' }, @{ At = 3; Name = 'the subscriptions with no resources' }) {
        $First = Invoke-FailedLogWrite $script:LogWrites[$At] $false
        $First.Lines | Should -Be @('WARNING: the log /reports/RunAllSubscriptions_failures_x.log could not be written in full (stand-in: no space left on device). The console names each failure too. This is said once.')
        $First.Said | Should -BeTrue
        $Second = Invoke-FailedLogWrite $script:LogWrites[$At] $true
        $Second.Lines | Should -HaveCount 0
        $Second.Said | Should -BeTrue
    }
}

Describe 'A stream of two subscriptions: Sub A holds one resource too large for any page' -Skip:([bool]$script:SkipReason) {
    It 'asks for Sub A''s page with half the rows each time, down to one row, then stops' {
        @($script:Result.Pages | Where-Object { $_ -like ('sub={0} *' -f $script:SubA) }) | Should -Be @(1000, 500, 250, 125, 62, 31, 15, 7, 3, 1 | ForEach-Object { 'sub={0} first={1}' -f $script:SubA, $_ })
    }

    It 'the stop line names Sub A and the error code' {
        $script:Result.Console | Should -Match 'ERROR processing Sub A: Resource Graph query failed: the answer is too large even one row per page \(ResponsePayloadTooLarge\) after 10 attempt\(s\): HTTP 400 BadRequest/ResponsePayloadTooLarge' -Because $script:Result.Console
    }

    It 'the stream failures log names Sub A with its id and the error code' {
        $script:Result.Failures | Should -Match ('==== Failure for subscription: Sub A \({0}\)' -f $script:SubA)
        $script:Result.Failures | Should -Match 'Message:   Resource Graph query failed: the answer is too large even one row per page \(ResponsePayloadTooLarge\)'
    }

    It 'the stream summary lists Sub A as failed with that reason, and Sub B as completed' {
        @($script:Result.Summary.Failed | ForEach-Object Id) | Should -Be @($script:SubA)
        $script:Result.Summary.Failed[0].Reason | Should -Match 'ResponsePayloadTooLarge'
        @($script:Result.Summary.Completed) | Should -Be @($script:SubB)
    }

    It 'goes on with Sub B after Sub A stopped and writes Sub B''s report' {
        $script:Result.Pages[-1] | Should -Be ('sub={0} first=1000' -f $script:SubB)
        @($script:Result.Zips).Count | Should -Be 1 -Because $script:Result.Console
        $script:Result.Console | Should -Match 'complete: 1/2 succeeded, 1 failed'
    }
}

Describe 'The sequential loop of Run-AllSubscriptions.ps1 (-ParallelStreams 1): Sub A holds one resource too large for any page' -Skip:([bool]$script:SkipReason) {
    It 'asks for Sub A''s page with half the rows each time, down to one row, then stops' {
        @($script:Seq.Pages | Where-Object { $_ -like ('sub={0} *' -f $script:SubA) }) | Should -Be @(1000, 500, 250, 125, 62, 31, 15, 7, 3, 1 | ForEach-Object { 'sub={0} first={1}' -f $script:SubA, $_ }) -Because $script:Seq.Console
    }

    It 'the stop line names Sub A and the error code' {
        $script:Seq.Console | Should -Match 'ERROR processing subscription Sub A: Resource Graph query failed: the answer is too large even one row per page \(ResponsePayloadTooLarge\) after 10 attempt\(s\): HTTP 400 BadRequest/ResponsePayloadTooLarge' -Because $script:Seq.Console
    }

    It 'the failures log names Sub A with its id and the error code' {
        $script:Seq.Failures | Should -Match ('==== Failure for subscription: Sub A \({0}\) ====' -f $script:SubA) -Because $script:Seq.Console
        $script:Seq.Failures | Should -Match 'Message:   Resource Graph query failed: the answer is too large even one row per page \(ResponsePayloadTooLarge\)'
    }

    It 'the resume state lists Sub A as failed with that reason, and not Sub B' {
        @($script:Seq.State.FailedAttempts | ForEach-Object Id) | Should -Be @($script:SubA) -Because $script:Seq.Console
        @($script:Seq.State.FailedAttempts)[0].Reason | Should -Match 'ResponsePayloadTooLarge'
    }

    It 'goes on with Sub B after Sub A stopped and writes Sub B''s report' {
        $script:Seq.Pages[-1] | Should -Be ('sub={0} first=1000' -f $script:SubB) -Because $script:Seq.Console
        $script:Seq.Console | Should -Match 'Completed subscription: Sub B'
        @($script:Seq.Zips).Count | Should -Be 1 -Because $script:Seq.Console
    }
}

Describe 'A direct run with -SubscriptionID: Sub A holds one resource too large for any page' -Skip:([bool]$script:SkipReason) {
    It 'stops with exit 1 after the page is asked for down to one row, and writes no report' {
        $script:DirectSub.ExitCode | Should -Be 1 -Because $script:DirectSub.Console
        @($script:DirectSub.Pages | Where-Object { $_ -like ('sub={0} *' -f $script:SubA) }).Count | Should -Be 10
        @($script:DirectSub.Zips).Count | Should -Be 0
    }

    It 'the stop line names Sub A by its id, and the error code' {
        $script:DirectSub.Console | Should -Match ('Resource discovery failed for subscription {0}, so the inventory would be incomplete\. No report was written; fix the cause below and re-run\. Resource Graph query failed: the answer is too large even one row per page \(ResponsePayloadTooLarge\)' -f $script:SubA) -Because $script:DirectSub.Console
    }
}

Describe 'A direct run without -SubscriptionID: one query reads Sub A and Sub B' -Skip:([bool]$script:SkipReason) {
    It 'stops with exit 1 after the page is asked for down to one row, and writes no report' {
        $script:DirectAll.ExitCode | Should -Be 1 -Because $script:DirectAll.Console
        @($script:DirectAll.Pages | Where-Object { $_ -like ('sub={0},{1} *' -f $script:SubA, $script:SubB) }).Count | Should -Be 10
        @($script:DirectAll.Zips).Count | Should -Be 0
    }

    It 'the stop line says one query reads every subscription, names Run-AllSubscriptions.ps1 as the way on, and gives the error code' {
        $script:DirectAll.Console | Should -Match 'Resource discovery failed, so the inventory would be incomplete\. One query reads every subscription of this run, so this stop holds for all of them\. No report was written; fix the cause below and re-run, or run Run-AllSubscriptions\.ps1, which reads each subscription on its own and goes on past one that fails\. Resource Graph query failed: the answer is too large even one row per page \(ResponsePayloadTooLarge\)' -Because $script:DirectAll.Console
    }
}
