# A subscription that keeps failing is on the retry list (FailedAttempts in the
# resume state), and every -Resume or -ResumeFailedOnly run collected it again,
# however many runs in a row it had failed. After 3 failed runs in a row, a run
# that continues the unfinished run and -ResumeFailedOnly skip it, name it with
# its last reason before the work starts, and the summary and RunSummary.log keep
# it as incomplete. A new run still collects it. The run ends with exit 2, since
# its report is missing.
#
# The tests set the wrapper's $Resume and $ResumeFailedOnly as Resolve-RunStart
# leaves them: -Resume here is a run that continues the unfinished run, and
# -ResumeFailedOnly continues it too, retrying only its failures; a new run has
# both off (the tests that name it say -Resume not in effect).
#
# The wrapper code is lifted from its AST and run as written: the startup reads of
# the resume state, the -Resume and -ResumeFailedOnly blocks, the sequential loop,
# the parallel branch (its streams run the real Run-AllSubscriptions.Stream.ps1 in
# this process one after the other, with the Az context import, Save-AzContext and
# the job commands stood in), the resume-state cleanup, the summary, the
# RunSummary.log content and the exit code. The role check runs as written with
# a stand-in check that could not finish for the ids in $Global:RdaRlUnreadableIds
# and finds every other subscription readable; the consumption data check is a
# stand-in that passes.
# A stand-in ResourceInventory.ps1 writes one
# report folder and zip per call, throws for the ids in $Global:RdaRlFailIds, and
# records a metrics gap for the ids in $Global:RdaRlIncompleteIds and a failed
# billing download for the ids in $Global:RdaRlConsumptionFailIds.
#
# Run with: Invoke-Pester ./Tests/RetryLimit.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/MaskedScreen.Functions.ps1')

    # Stand-ins for the Az.Accounts commands the stream worker calls, which the
    # tests below mock. Without them, Mock resolves the installed module's
    # commands, which imports Az.Accounts, and that import looks up
    # management.azure.com.
    function script:Disable-AzContextAutosave { [CmdletBinding()] param([string]$Scope) }
    function script:Get-AzContextAutosaveSetting { [CmdletBinding()] param([string]$Scope) }
    function script:Import-AzContext { [CmdletBinding()] param([string]$Path) }

    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('RetryLimitTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null

    # The stand-in tool folder: a stand-in ResourceInventory.ps1 next to copies of the
    # real stream worker and functions, so both paths call the stand-in.
    $script:FakeRoot = Join-Path $script:TestBase 'fake-tool'
    New-Item -ItemType Directory -Path (Join-Path $script:FakeRoot 'Functions') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.Stream.ps1') -Destination $script:FakeRoot
    Copy-Item -Path (Join-Path $script:RepoRoot 'Functions/*.ps1') -Destination (Join-Path $script:FakeRoot 'Functions')
    $FakeInner = @'
param([string]$TenantID, [string]$SubscriptionID, [switch]$RunAllSubs, [switch]$Obfuscate, [switch]$SkipMetrics, [switch]$SkipConsumption, [switch]$DeviceLogin, [int]$ConcurrencyLimit)
$Global:RdaRlCalls = @(@($Global:RdaRlCalls | Where-Object { $_ }) + $SubscriptionID)
if (@($Global:RdaRlFailIds) -contains $SubscriptionID) { throw 'stand-in failure for this subscription' }
if (@($Global:RdaRlIncompleteIds) -contains $SubscriptionID)
{
    $Global:MetricsFailedSubs = @(@($Global:MetricsFailedSubs | Where-Object { $null -ne $_ }) + [pscustomobject]@{ Name = $SubscriptionID; Id = $SubscriptionID; Message = 'stand-in metrics gap' })
}
if (@($Global:RdaRlConsumptionFailIds) -contains $SubscriptionID)
{
    $Global:ConsumptionFailedSubs = @(@($Global:ConsumptionFailedSubs | Where-Object { $null -ne $_ }) + [pscustomobject]@{ Name = $SubscriptionID; Id = $SubscriptionID; Message = $(if ($Global:RdaRlConsumptionMessage) { $Global:RdaRlConsumptionMessage } else { "stand-in: access denied (stopped at consumption page 1, after 0 record(s); this subscription's consumption is INCOMPLETE)" }); Complete = $false; PageAtFailure = 1; RecordsCollected = 0 })
}
$Root = $Global:RdaRlRoot
$Stamp = (Get-Date -Format 'yyyyMMddHHmmssfff') + $SubscriptionID
$Folder = Join-Path $Root ('ResourcesReport' + $Stamp)
New-Item -ItemType Directory -Path $Folder -Force | Out-Null
# The ids in $Global:RdaRlMetricsIds run the real metrics phase for the managed
# disks named in $Global:RdaRlDisks (disk-1 unless a test sets it) and a public IP,
# which has no metrics, against the Az.Monitor stand-in written in BeforeAll.
if (@($Global:RdaRlMetricsIds) -contains $SubscriptionID)
{
    $Global:DefaultPath = $Folder + '/'
    $Found = @([pscustomobject]@{ TYPE = 'microsoft.network/publicipaddresses'; Id = "/subscriptions/$SubscriptionID/resourceGroups/rg/providers/Microsoft.Network/publicIPAddresses/pip-1"; subscriptionId = $SubscriptionID; ResourceGroup = 'rg'; Name = 'pip-1'; Location = 'westeurope'; ManagedBy = '' })
    $Found += foreach ($DiskName in @($Global:RdaRlDisks)) { [pscustomobject]@{ TYPE = 'microsoft.compute/disks'; Id = "/subscriptions/$SubscriptionID/resourceGroups/rg/providers/Microsoft.Compute/disks/$DiskName"; subscriptionId = $SubscriptionID; ResourceGroup = 'rg'; Name = $DiskName; Location = 'westeurope'; ManagedBy = "/subscriptions/$SubscriptionID/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm-1" } }
    $null = & (Join-Path $PSScriptRoot 'Extension/Metrics.ps1') -Subscriptions @([pscustomobject]@{ id = $SubscriptionID; Name = $SubscriptionID }) -Resources $Found -Task 'Processing' -ConcurrencyLimit 4 -FilePath (Join-Path $Folder 'Metrics_test_') -Obfuscate $false *>&1
}
$Zip = Join-Path $Folder ('ResourcesReport_{0}.zip' -f $Stamp)
$Html = Join-Path $Folder ('ResourcesReport_{0}.html' -f $Stamp)
Set-Content -LiteralPath $Html -Value '<html></html>' -Encoding utf8
# The ids in $Global:RdaRlNoZipIds end without a report zip, as a direct run
# does after 5 collector failures in a row (exit 0 under -RunAllSubs).
if (@($Global:RdaRlNoZipIds) -notcontains $SubscriptionID) { Compress-Archive -Path $Html -DestinationPath $Zip -Force }
$Global:ZipOutputFile = $Zip
$Global:Resources = @(1)
$Global:ResourceCount = 1
'@
    Set-Content -LiteralPath (Join-Path $script:FakeRoot 'ResourceInventory.ps1') -Value $FakeInner -Encoding utf8
    New-Item -ItemType Directory -Path (Join-Path $script:FakeRoot 'Extension') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Extension/Metrics.ps1') -Destination (Join-Path $script:FakeRoot 'Extension')

    # Get-AzMetric runs in thread jobs, so the stand-in is an Az.Monitor module first
    # on PSModulePath. While $env:RDA_RL_METRICS_THROTTLE is set, every request that
    # names more than one metric fails with TooManyRequests; while
    # $env:RDA_RL_METRICS_NOTFOUND is set, every request is answered with NotFound.
    $script:ModuleRoot = Join-Path $script:TestBase 'modules'
    New-Item -ItemType Directory -Path (Join-Path $script:ModuleRoot 'Az.Monitor') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $script:ModuleRoot 'Az.Monitor/Az.Monitor.psm1') -Encoding utf8 -Value @'
function Get-AzMetric
{
    [CmdletBinding()]
    param([string]$ResourceId, [string[]]$MetricName, [datetime]$StartTime, [datetime]$EndTime, [timespan]$TimeGrain, [string]$AggregationType, $DefaultProfile, [switch]$DetailedOutput)
    $Names = @($MetricName)
    if ($env:RDA_RL_METRICS_NOTFOUND) { throw "Operation returned an invalid status code 'NotFound'" }
    if ($Names.Count -gt 1 -and $env:RDA_RL_METRICS_THROTTLE) { throw "Operation returned an invalid status code 'TooManyRequests'" }
    foreach ($Name in $Names)
    {
        $Points = for ($P = 0; $P -lt 24; $P++) { [pscustomobject]@{ TimeStamp = $StartTime.AddHours($P); Average = [double]$P; Minimum = [double]$P; Maximum = [double]($P + 1); Total = [double]($P * 2); Count = [double]1 } }
        [pscustomobject]@{ Id = $ResourceId + '/providers/Microsoft.Insights/metrics/' + $Name; Name = [pscustomobject]@{ Value = $Name; LocalizedValue = $Name }; Data = $Points }
    }
}
Export-ModuleMember -Function Get-AzMetric
'@
    $script:OriginalModulePath = $env:PSModulePath
    $env:PSModulePath = $script:ModuleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath

    # --- Wrapper code lifted from its AST and run as written ------------------
    $Tokens = $null
    $ParseErrors = $null
    $script:WrapperPath = Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:WrapperPath, [ref]$Tokens, [ref]$ParseErrors)
    $Top = @($Ast.EndBlock.Statements)
    function script:Find-TopIndex
    {
        param([scriptblock]$Match, [int]$After = -1, [string]$What)
        for ($i = $After + 1; $i -lt $Top.Count; $i++) { if (& $Match $Top[$i]) { return $i } }
        throw "Expected $What in Run-AllSubscriptions.ps1."
    }
    function script:Join-Top { param([int]$From, [int]$To) (@($Top[$From..$To] | ForEach-Object { $_.Extent.Text }) -join "`n") }
    # Every lifted piece calls the stand-in tool folder instead of the repository's,
    # and the sequential catch's inventory root ($HOME/InventoryReports, or
    # C:\InventoryReports on Windows) points at the test's home.
    function script:Set-TestPaths
    {
        param([string]$Text)
        (($Text -replace '\$PSScriptRoot', '$FakeScriptRoot') -replace '\$HOME\b', '$Global:RdaRlHome') -replace '"C:\\InventoryReports"', '"$Global:RdaRlHome/InventoryReports"'
    }

    # Startup, as written: from the first read of the resume state to the record of
    # what the up-front access check skipped. This holds the stranded-stream fold,
    # the -Resume block, the -ResumeFailedOnly filter, the access check and the
    # consumption check. Only their probes are stand-ins (see the prologue).
    $SeedAt = script:Find-TopIndex -What 'the startup read of the completed ids' -Match { param($s) $s.Extent.Text -match '^\$CompletedIds = (@\()?Get-CompletedSubscriptionIds ' }
    $RecordAt = script:Find-TopIndex -After $SeedAt -What 'the record of what the access check skipped' -Match { param($s) $s -is [System.Management.Automation.Language.IfStatementAst] -and $s.Clauses[0].Item1.Extent.Text -eq '$ScopeForProbe.Count -gt 0' -and $s.Extent.Text.Contains('-NotReadable $NotReadableIds') }
    # Ahead of it, the wrapper's own read of the run id the resume state holds: a
    # run that continues keeps the id of the run it continues, so the per-stream
    # files that run's streams wrote are its own (Test-StreamStateRunId).
    $RunIdAt = script:Find-TopIndex -What 'the read of the run id the resume state holds' -Match { param($s) $s.Extent.Text -eq '$RunId = [string](Get-ResumeStateRunId -Path $ResumeStateFile -Tenant $ResumeScope)' }
    if ($RunIdAt -ge $SeedAt) { throw 'Expected the read of the run id ahead of the startup read of the completed ids in Run-AllSubscriptions.ps1.' }
    # The wrapper builds the run's record above the startup read and marks it
    # pending; the first of the three ways the run collects counts the failed
    # runs of the role check's entries and writes the record
    # (Start-RunCollection). The stand-in record has the run id read above and no
    # start time, settings or cost window, as a file of an earlier version has,
    # so writing it changes nothing else these tests read.
    $RecordText = "`$RunRecord = [pscustomobject]@{ RunId = [string]`$RunId; Info = [ordered]@{}; NewRun = `$false }; `$RunRecordPending = `$true"
    $StartText = $Top[$RunIdAt].Extent.Text + "`n" + $RecordText + "`n" + (script:Join-Top -From $SeedAt -To $RecordAt)

    # The sequential loop: the body of `if ($ParallelStreams -le 1)`.
    $SeqIf = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.IfStatementAst] -and $args[0].Clauses[0].Item1.Extent.Text -eq '$ParallelStreams -le 1' -and $args[0].Parent -is [System.Management.Automation.Language.NamedBlockAst] }, $true))
    if ($SeqIf.Count -ne 1) { throw "Expected one 'if (`$ParallelStreams -le 1)' in the wrapper, found $($SeqIf.Count)." }
    $SeqText = script:Set-TestPaths -Text $SeqIf[0].Clauses[0].Item2.Extent.Text

    # The parallel path: the else branch of `if ($ParallelStreams -le 1)`, as written,
    # with its one-subscription path. Start-Job runs the job's script block in this
    # process, so the streams run the real worker one after the other; the other job
    # commands and Save-AzContext are stand-ins.
    $ParText = script:Set-TestPaths -Text $SeqIf[0].ElseClause.Extent.Text
    $JobShims = "function Save-AzContext { [CmdletBinding()] param([string]`$Path, [switch]`$Force) }`n" +
    "function Start-Job { [CmdletBinding()] param([string]`$Name, [scriptblock]`$ScriptBlock, [object[]]`$ArgumentList) `$null = & `$ScriptBlock @ArgumentList; [pscustomobject]@{ State = 'Completed'; Id = 0; Name = `$Name } }`n" +
    "function Receive-Job { [CmdletBinding()] param([Parameter(ValueFromPipeline = `$true)]`$InputObject) process { } }`n" +
    "function Stop-Job { [CmdletBinding()] param(`$Job) }`n" +
    "function Remove-Job { [CmdletBinding()] param([Parameter(ValueFromPipeline = `$true)]`$InputObject, [switch]`$Force) process { } }`n"
    # The orchestration's try body up to its aggregation: the streams ran and wrote
    # their state, and the session ended before the parent merged it.
    $Orch = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.TryStatementAst] -and $args[0].Body.Extent.Text -match [regex]::Escape("`$WorkerScript = Join-Path `$PSScriptRoot 'Run-AllSubscriptions.Stream.ps1'") }, $true))
    if ($Orch.Count -ne 1) { throw "Expected one stream-orchestration try block in the wrapper, found $($Orch.Count)." }
    $Body = @($Orch[0].Body.Statements)
    $AggAt = -1
    for ($i = 0; $i -lt $Body.Count; $i++)
    {
        if ($Body[$i] -is [System.Management.Automation.Language.ForEachStatementAst] -and $Body[$i].Condition.Extent.Text -eq '$StreamSummaries' -and $Body[$i].Body.Extent.Text -match 'ResourceCounts') { $AggAt = $i; break }
    }
    if ($AggAt -lt 0) { throw 'Expected the stream-summary aggregation loop in the wrapper.' }
    # The pending list as the parallel path builds it before it slices (lifted below),
    # and the run id the wrapper makes just before the orchestration's try.
    $PendingAt = @($SeqIf[0].ElseClause.Statements | Where-Object { $_ -is [System.Management.Automation.Language.ForEachStatementAst] -and $_.Body.Extent.Text.Contains('$PendingSubscriptions += $Sub') })
    if ($PendingAt.Count -ne 1) { throw 'Expected the pending-subscription list of the parallel path in the wrapper.' }
    $ParLaunchPrelude = "`$PendingSubscriptions = @()`n" + $PendingAt[0].Extent.Text + "`n`$StreamCount = [Math]::Min(`$ParallelStreams, `$PendingSubscriptions.Count); `$AzContextSnapshot = Join-Path `$InventoryRoot 'ctx.json'; `$Jobs = @(); `$StreamSummaries = @()`n"
    $ParLaunchText = script:Set-TestPaths -Text (@($Body[0..($AggAt - 1)] | ForEach-Object { $_.Extent.Text }) -join "`n")

    # The resume-state cleanup: the statements after the main-summary build up to
    # the retry-owed count, then the clean-run clear. The clear comes after the
    # last check of the consolidated zip, so it is lifted on its own, from the
    # statement that starts it.
    $MainSummaryAt = script:Find-TopIndex -What 'the main-summary build' -Match { param($s) $s -is [System.Management.Automation.Language.IfStatementAst] -and $s.Extent.Text -match 'New-RdaAllSubHtmlSummary -RunOutputDirectory' }
    $OwedAt = script:Find-TopIndex -After $MainSummaryAt -What 'the retry-owed count' -Match { param($s) $s.Extent.Text.StartsWith('$RetryOwedCount = ') }
    $ClearStartAt = script:Find-TopIndex -After $OwedAt -What 'the start of the resume-state clear' -Match { param($s) $s.Extent.Text -eq '$CleanRun = $false' }
    $ClearAt = script:Find-TopIndex -After $ClearStartAt -What 'the clean-run resume-state clear' -Match { param($s) $s -is [System.Management.Automation.Language.IfStatementAst] -and $s.Extent.Text.Contains('Resume state cleared (clean run).') }
    # With it, the clean-up of the per-stream files a run that keeps the resume
    # state folded in, or that its streams wrote, when the wrapper has one.
    $FoldedAt = $ClearAt + 1
    if ($FoldedAt -lt $Top.Count -and $Top[$FoldedAt] -is [System.Management.Automation.Language.IfStatementAst] -and $Top[$FoldedAt].Extent.Text.Contains('Invoke-FoldedStreamStateCleanup')) { $ClearAt = $FoldedAt }
    # The clear reads its condition from $ClearStateDue, which the wrapper sets above the clear, with the exit code.
    $ClearDueText = @($Top | Where-Object { $_.Extent.Text.StartsWith('$ClearStateDue = ') } | ForEach-Object { $_.Extent.Text }) -join "`n"
    $CleanupText = (script:Join-Top -From ($MainSummaryAt + 1) -To $OwedAt) + "`n" + $ClearDueText + "`n" + (script:Join-Top -From $ClearStartAt -To $ClearAt)

    # The summary: from the failed-subscriptions block to the execution time.
    $AdviceAt = script:Find-TopIndex -After $OwedAt -What 'the failed-subscriptions summary' -Match { param($s) $s -is [System.Management.Automation.Language.IfStatementAst] -and $s.Clauses[0].Item1.Extent.Text -eq '$FailedSubscriptions.Count -gt 0' -and $s.Extent.Text.Contains('Subscriptions Failed:') }
    $TimeAt = script:Find-TopIndex -After $AdviceAt -What 'the execution-time line' -Match { param($s) $s.Extent.Text.StartsWith('Write-Host ("Execution Time:') }
    $AdviceText = script:Join-Top -From $AdviceAt -To $TimeAt

    # The RunSummary.log content, as the wrapper builds it for the bundle.
    $RunSummaryAst = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -and $args[0].Left.Extent.Text -eq '$RunSummaryLines' }, $true))
    if ($RunSummaryAst.Count -ne 1) { throw "Expected one '`$RunSummaryLines = ...' in the wrapper, found $($RunSummaryAst.Count)." }
    $RunSummaryText = $RunSummaryAst[0].Extent.Text

    # The exit code, as the wrapper computes it at the end.
    # The sign-in and collector flags are worked out above the output check, and
    # the causes of exit 2 ($ExitTwoReasons) just before the code.
    # The statements from the sign-in flag to the collector flag are lifted
    # whole, so one the wrapper puts between them (the sign-in advice) comes along.
    $AuthAt = script:Find-TopIndex -What 'the sign-in flag' -Match { param($s) $s.Extent.Text -eq '$AuthSkipped = $AuthSkippedPhases.Count -gt 0' }
    $CollectorsAt = script:Find-TopIndex -After $AuthAt -What 'the collector flag' -Match { param($s) $s.Extent.Text.StartsWith('$CollectorsFailed = ') }
    $ExitFrom = script:Find-TopIndex -After $TimeAt -What 'the start of the exit-code computation' -Match { param($s) $s.Extent.Text.StartsWith('$SubscriptionsFailed = ') }
    $ExitAt = script:Find-TopIndex -After $ExitFrom -What 'the exit-code computation' -Match { param($s) $s.Extent.Text.StartsWith('$WrapperExitCode = Get-WrapperExitCode') }
    # The retry-list entries the role check skipped are listed above the summary, from the ids on the retry list,
    # and the exit code reads that list. Both statements are found by their text and run as written.
    $RetryIdsAt = script:Find-TopIndex -What 'the ids on the retry list ($PendingIds)' -Match { param($s) $s.Extent.Text.StartsWith('$PendingIds = ') }
    $RolePendingAt = script:Find-TopIndex -After $RetryIdsAt -What 'the list of the retry-list entries the role check skipped ($RoleCheckPending)' -Match { param($s) $s.Extent.Text.StartsWith('$RoleCheckPending = ') }
    $ExitText = (script:Join-Top -From $AuthAt -To $CollectorsAt) + "`n" + $Top[$RetryIdsAt].Extent.Text + "`n" + $Top[$RolePendingAt].Extent.Text + "`n" + (script:Join-Top -From $ExitFrom -To $ExitAt)
    # The FAILED (consumption) lines at the end of the run, where the wrapper has them.
    $ConsumptionBanner = @($Top | Where-Object { $_.Extent.Text.StartsWith('Write-ConsumptionFailedBanner ') })
    $ConsumptionBannerText = if ($ConsumptionBanner.Count -eq 1) { $ConsumptionBanner[0].Extent.Text } else { '' }
    # The FAILED (metrics) lines, where the wrapper has them.
    $MetricsBanner = @($Top | Where-Object { $_.Extent.Text.StartsWith('Write-MetricsIncompleteBanner ') })
    $ConsumptionBannerText += "`n" + $(if ($MetricsBanner.Count -eq 1) { $MetricsBanner[0].Extent.Text } else { '' })

    # Each run starts the way a new wrapper process does: run-wide totals empty.
    # The lifted blocks keep the run's lists in this block's scope, where a real
    # wrapper run keeps them in its script scope, so the run-list reader the
    # per-stream clean-up uses reads the nearest variable of that exact name.
    $Prologue = "function Exit-Wrapper { param([int]`$Code) throw ('Exit-Wrapper ' + `$Code) }`n" +
    "function Get-ResumeStateRunList { param([string]`$Name) `$Found = @(Get-Variable -Name `$Name -ErrorAction SilentlyContinue | Where-Object { `$_.Name -ceq `$Name }); if (`$Found.Count -gt 0) { `$Found[0].Value } }`n" +
    "`$Global:MetricsFailedSubs = @(); `$Global:ConsumptionFailedSubs = @(); `$Global:CollectorFailures = @(); `$Global:ConsumptionRecordCount = 0`n" +
    "`$Obfuscate = [bool]`$ObfuscateRun; `$SkippedCount = 0; `$SkippedSubscriptions = @(); `$SubResourceCounts = @(); `$FailedSubscriptions = @(); `$DiagFile = `$null`n" +
    "`$InventoryPassthrough = @{ ConcurrencyLimit = 6 }; `$WrapperTranscriptStarted = `$false; `$Elapsed = [timespan]::Zero`n" +
    "`$ConcurrencyLimit = 6; `$DeviceLogin = `$false; `$SkipMetrics = `$false; `$SkipConsumption = `$false; `$AllowPartialAccess = [bool]`$Global:RdaRlAllowPartialAccess`n" +
    "function Test-SubscriptionRoleAccessAll { param(`$Subscriptions, [string]`$ResourceGroup, [switch]`$IncludeUsage) @(`$Subscriptions) | ForEach-Object { `$Unknown = @(`$Global:RdaRlUnreadableIds) -contains `$_.Id; [pscustomobject]@{ Id = `$_.Id; Name = `$_.Name; State = `$(if (`$Unknown) { 'Unknown' } else { 'Readable' }); Verdict = `$(if (`$Unknown) { 'Unknown' } else { 'Yes' }); Reason = `$(if (`$Unknown) { 'role check inconclusive (stand-in)' } else { 'Reader (stand-in)' }); UsageVerdict = 'Yes'; UsageText = 'yes (stand-in)'; Assignments = `$null; Permissions = `$null; Seconds = 0 } } }`n" +
    "function Invoke-ConsumptionDataCheck { param(`$Subscriptions, `$Window, `$RoleCheck, [string]`$ResourceGroup) Resolve-ConsumptionDataCheck -Window `$Window -Results @(@(`$Subscriptions) | ForEach-Object { [pscustomobject]@{ Id = `$_.Id; Name = `$_.Name; ResourceCount = 1; Outcome = 'Ok'; Passed = `$true; Detail = `$null; PageCapReached = `$false; PagesRead = 1; Seconds = 0 } }) }`n" +
    "`$AllSubscriptions = @(@(`$Subscriptions) + @(`$Global:RdaRlAlsoVisible | Where-Object { `$_ })); `$Excluded = @(`$Global:RdaRlAlsoVisible | Where-Object { `$_ }); `$RunStartTime = Get-Date; `$BundleVer = 'test'`n" +
    "`$SubWarnings = @(`$Global:RdaRlListWarnings | Where-Object { `$_ }); `$SubErrors = @(`$Global:RdaRlListErrors | Where-Object { `$_ })`n" +
    "`$NoAccessSubs = @(); `$GenuinelyEmptySubs = @(); `$UnknownSubs = @(); `$ConsumptionRecordTotal = 0; `$ConsumptionWindow = Get-ConsumptionWindow`n" +
    "`$AutoTune = [pscustomobject]@{ VCpu = 2; RamGB = 4 }; `$StreamsSrc = 'explicit'; `$ConcurrencySrc = 'auto'; `$AuthSkippedPhases = @(); `$UncarriedSkipped = @()`n" +
    # The lists and the run id the wrapper sets at its start.
    "`$FailedSubscriptionDetail = @(); `$StreamSummaryFailed = @(); `$StreamSummaryCompletedIds = @(); `$UnreadableStreamSummaries = @(); `$RunId = [guid]::NewGuid().ToString('N')`n"
    $Params = "param(`$FakeScriptRoot, `$Subscriptions, `$InventoryRoot, `$ResumeStateFile, `$TenantID, `$Resume, `$ResumeFailedOnly, `$ParallelStreams, `$ObfuscateRun, `$RetryLimitReached)`n`$ResumeScope = `$TenantID`n"
    $Result = "`n[pscustomobject]@{ Kind = 'run-result'; SubResourceCounts = @(`$SubResourceCounts); FailedSubscriptions = @(`$FailedSubscriptions); RunSummary = @(`$RunSummaryLines); WrapperExitCode = `$WrapperExitCode }"
    $Tail = "`n" + $CleanupText + "`n" + $AdviceText + "`n" + $RunSummaryText + "`n" + $ConsumptionBannerText + "`n" + $ExitText + $Result

    $Start = $Params + $Prologue + $StartText + "`n"
    $script:SequentialBlock = [scriptblock]::Create($Start + ". " + $SeqText + $Tail)
    # The same run, with a consolidated zip that could not be built.
    $script:SequentialZipFailBlock = [scriptblock]::Create($Start + ". " + $SeqText + "`n`$BundleBuildError = 'stand-in: the consolidated zip could not be built'" + $Tail)
    $script:ParallelBlock = [scriptblock]::Create($Start + $JobShims + ". " + $ParText + $Tail)
    $script:InterruptedParallelBlock = [scriptblock]::Create($Start + $JobShims + $ParLaunchPrelude + ". {`n" + $ParLaunchText + "`n}" + "`n[pscustomobject]@{ Kind = 'run-result' }")

    # Runs one wrapper run and returns its result, the lines it printed, the exit
    # code of a run that ended through Exit-Wrapper ($null when it ran to the end),
    # and the ids the stand-in was called for.
    function script:Invoke-Run
    {
        param([object[]]$Subs, [switch]$Resume, [switch]$ResumeFailedOnly, [int]$Streams = 1, [switch]$Interrupted, [switch]$Obfuscate, [switch]$ZipFails, [switch]$RetryLimitReached)
        $Block = if ($Interrupted) { $script:InterruptedParallelBlock } elseif ($Streams -gt 1) { $script:ParallelBlock } elseif ($ZipFails) { $script:SequentialZipFailBlock } else { $script:SequentialBlock }
        $Global:RdaRlCalls = @()
        $global:LASTEXITCODE = 0
        $Lines = [System.Collections.Generic.List[string]]::new()
        $Results = [System.Collections.Generic.List[object]]::new()
        $Code = $null
        try
        {
            & $Block $script:FakeRoot @($Subs) $script:Root $script:State 't' ([bool]$Resume) ([bool]$ResumeFailedOnly) $Streams ([bool]$Obfuscate) ([bool]$RetryLimitReached) 6>&1 | ForEach-Object {
                if ($_ -is [System.Management.Automation.InformationRecord]) { $Lines.Add([string]$_.MessageData) }
                elseif ($_ -is [pscustomobject] -and $_.PSObject.Properties['Kind'] -and $_.Kind -eq 'run-result') { $Results.Add($_) }
            }
        }
        catch
        {
            if ($_.Exception.Message -match '^Exit-Wrapper (\d+)$') { $Code = [int]$Matches[1] } else { throw }
        }
        return [pscustomobject]@{ Result = ($Results | Select-Object -Last 1); Text = @($Lines); ExitCode = $Code; Calls = @($Global:RdaRlCalls | Where-Object { $_ }) }
    }

    # The retry-list entry of one subscription, read straight from the state file.
    function script:Get-Entry
    {
        param([string]$Id)
        if (-not (Test-Path -LiteralPath $script:State)) { return $null }
        return @((Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json).FailedAttempts | Where-Object { $null -ne $_ -and $_.Id -eq $Id }) | Select-Object -First 1
    }

    function script:Get-Lines
    {
        param([object]$Run, [string]$Like)
        return @($Run.Text | Where-Object { $_ -like $Like })
    }

    $script:A = [pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }
    $script:B = [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' }
    $script:C = [pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C' }
    $script:X = [pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X' }
    $script:Y = [pscustomobject]@{ Id = 'sub-y'; Name = 'Sub Y' }
    $script:NotRetriedX = 'Not retried: Sub X (sub-x) failed 3 runs in a row; last reason: stand-in failure for this subscription. A run that continues this one, with or without -Resume, does not collect it without -RetryLimitReached; to try it again, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed), or start a new run with -Fresh (it collects everything this run covers again).'

    # A fresh home, inventory root and resume-state path for each test. The root is
    # <home>/InventoryReports, the path the wrapper's sequential catch also uses.
    function script:New-Case
    {
        $Global:RdaRlHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        $script:Root = Join-Path $Global:RdaRlHome 'InventoryReports'
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $Global:RdaRlRoot = $script:Root
        $Global:RdaRlFailIds = @()
        $Global:RdaRlIncompleteIds = @()
        $Global:RdaRlConsumptionFailIds = @()
        $Global:RdaRlConsumptionMessage = ''
        $Global:RdaRlNoZipIds = @()
        $Global:RdaRlMetricsIds = @()
        $Global:RdaRlDisks = @('disk-1')
        $env:RDA_RL_METRICS_THROTTLE = ''
        $env:RDA_RL_METRICS_NOTFOUND = ''
        # Subscriptions Azure lists that are not in the run's set (for example
        # disabled ones without -IncludeDisabled).
        $Global:RdaRlAlsoVisible = @()
        # Warnings and errors the subscription listing came back with.
        $Global:RdaRlListWarnings = @()
        $Global:RdaRlListErrors = @()
        # Subscriptions the access check's stand-in probe finds not readable, and
        # whether the run has -AllowPartialAccess.
        $Global:RdaRlUnreadableIds = @()
        $Global:RdaRlAllowPartialAccess = $false
        $script:State = Join-Path $script:Root '.resume-state-e3b98a4da31a.json'
    }
}

AfterAll {
    if ($null -ne $script:OriginalModulePath) { $env:PSModulePath = $script:OriginalModulePath }
    $env:RDA_RL_METRICS_THROTTLE = ''
    $env:RDA_RL_METRICS_NOTFOUND = ''
    Remove-Variable -Name RdaRlRoot, RdaRlFailIds, RdaRlIncompleteIds, RdaRlConsumptionFailIds, RdaRlConsumptionMessage, RdaRlNoZipIds, RdaRlHome, RdaRlCalls, RdaRlAlsoVisible, RdaRlListWarnings, RdaRlListErrors, RdaRlUnreadableIds, RdaRlAllowPartialAccess, RdaRlMetricsIds, RdaRlDisks, DefaultPath -Scope Global -ErrorAction SilentlyContinue
    if ($script:TestBase -and (Test-Path $script:TestBase)) { Remove-Item -Path $script:TestBase -Recurse -Force }
}

Describe 'Retry limit on the sequential path' {
    BeforeEach { script:New-Case }

    It 'counts each failed run, and the fourth -Resume run does not collect a subscription that failed three runs in a row' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $Attempts = @()
        $XCalls = 0
        $Run = script:Invoke-Run -Subs $Subs
        $XCalls += @($Run.Calls | Where-Object { $_ -eq 'sub-x' }).Count
        $Attempts += [int](script:Get-Entry -Id 'sub-x').Attempts
        foreach ($n in 2..3)
        {
            $Run = script:Invoke-Run -Subs $Subs -Resume
            $XCalls += @($Run.Calls | Where-Object { $_ -eq 'sub-x' }).Count
            $Attempts += [int](script:Get-Entry -Id 'sub-x').Attempts
        }
        $Run4 = script:Invoke-Run -Subs $Subs -Resume
        $XCalls += @($Run4.Calls | Where-Object { $_ -eq 'sub-x' }).Count

        $Attempts | Should -Be @(1, 2, 3)
        $XCalls | Should -Be 3 -Because 'the fourth -Resume run must not collect a subscription that failed three runs in a row'
        @($Run4.Calls | Sort-Object -Unique) | Should -Not -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like 'Not retried:*') | Should -Be @($script:NotRetriedX)
        $Run4.ExitCode | Should -BeNullOrEmpty -Because 'the run goes on with the other subscriptions'
        $Run4.Result.WrapperExitCode | Should -Be 2 -Because 'its report is missing from the consolidated zip'
    }

    It '-ResumeFailedOnly skips it too and still retries a subscription below the limit' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:X, $script:Y)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        # Run 3 collects every subscription; Sub Y fails for the first time.
        $Global:RdaRlFailIds = @('sub-x', 'sub-y')
        $null = script:Invoke-Run -Subs $Subs
        $Run4 = script:Invoke-Run -Subs $Subs -ResumeFailedOnly

        @($Run4.Calls) | Should -Be @('sub-y')
        @(script:Get-Lines -Run $Run4 -Like 'Not retried:*') | Should -Be @($script:NotRetriedX)
        [int](script:Get-Entry -Id 'sub-y').Attempts | Should -Be 2
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3 -Because 'a skipped run is not a failed run'
        $Run4.ExitCode | Should -BeNullOrEmpty
        $Run4.Result.WrapperExitCode | Should -Be 2 -Because 'the report of Sub X, skipped for the retry limit, is missing from the consolidated zip'
    }

    It '-ResumeFailedOnly with only skipped subscriptions left says nothing is left to retry, names them and exits 2' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        $null = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        $Run4 = script:Invoke-Run -Subs $Subs -ResumeFailedOnly

        @($Run4.Calls) | Should -BeNullOrEmpty
        $Run4.ExitCode | Should -Be 2 -Because 'their reports are missing, so the run is not a success'
        @(script:Get-Lines -Run $Run4 -Like 'Not retried:*') | Should -Be @($script:NotRetriedX)
        @(script:Get-Lines -Run $Run4 -Like 'ResumeFailedOnly: nothing left to retry*').Count | Should -Be 1
        @(script:Get-Lines -Run $Run4 -Like 'Not Collected:*').Count | Should -Be 0 -Because 'a subscription past the limit is not one no run reached'
        @(script:Get-Lines -Run $Run4 -Like 'Exit code*') | Should -Be @('Exit code 2: 1 subscription(s) on the retry list are past the retry limit and were not retried (see Not retried above).')
        $Run4.Text[-1] | Should -Be 'Exit code 2: 1 subscription(s) on the retry list are past the retry limit and were not retried (see Not retried above).'
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3 -Because 'this exit leaves the state file as it was'
    }

    It '-ResumeFailedOnly with only skipped subscriptions left and one no run completed names both causes of exit 2, one line each' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        $null = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        # The state as a run leaves it that never reached Sub B: no completion and no report record of it.
        $Saved = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        $Saved.CompletedSubscriptionIds = @($Saved.CompletedSubscriptionIds | Where-Object { $_ -ne 'sub-b' })
        $Saved.CompletedReports = @($Saved.CompletedReports | Where-Object { $null -ne $_ -and [string]$_.Id -ne 'sub-b' })
        $Saved | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:State -Encoding utf8
        $Run4 = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        @($Run4.Calls) | Should -BeNullOrEmpty
        $Run4.ExitCode | Should -Be 2
        @(script:Get-Lines -Run $Run4 -Like 'Not Collected:*').Count | Should -Be 1
        @(script:Get-Lines -Run $Run4 -Like 'Exit code*') | Should -Be @('Exit code 2: 1 subscription(s) on the retry list are past the retry limit and were not retried (see Not retried above).', 'Exit code 2: 1 subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list.')
    }

    It '-ResumeFailedOnly with two skipped subscriptions left and two no run completed counts each kind in its own line of exit 2' {
        $Global:RdaRlFailIds = @('sub-x', 'sub-y')
        $Subs = @($script:A, $script:B, $script:X, $script:Y)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        $null = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        # The state as a run leaves it that reached neither Sub A nor Sub B: no completion and no report record.
        $Saved = Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json
        $Saved.CompletedSubscriptionIds = @()
        $Saved.CompletedReports = @()
        $Saved | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:State -Encoding utf8
        $Run4 = script:Invoke-Run -Subs $Subs -ResumeFailedOnly
        @($Run4.Calls) | Should -BeNullOrEmpty
        $Run4.ExitCode | Should -Be 2
        @(script:Get-Lines -Run $Run4 -Like 'Not Collected:*') | Should -Be @('Not Collected:           2 (Sub A, Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list')
        @(script:Get-Lines -Run $Run4 -Like 'Exit code*') | Should -Be @('Exit code 2: 2 subscription(s) on the retry list are past the retry limit and were not retried (see Not retried above).', 'Exit code 2: 2 subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list.')
    }

    It 'names only the never-reached subscription under Not Collected, not the one past the limit' {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs @($script:A, $script:B, $script:X) -ResumeFailedOnly
        $null = script:Invoke-Run -Subs @($script:A, $script:B, $script:X) -ResumeFailedOnly
        # Sub C is new: no run has reached it.
        $Run4 = script:Invoke-Run -Subs @($script:A, $script:B, $script:C, $script:X) -ResumeFailedOnly

        $Run4.ExitCode | Should -Be 2
        @(script:Get-Lines -Run $Run4 -Like 'Not Collected:*') | Should -Be @('Not Collected:           1 (Sub C) - no run has completed these and -ResumeFailedOnly retries only the retry list')
        Test-Path -LiteralPath $script:State | Should -BeTrue
    }

    It 'a completed run resets the count' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $Global:RdaRlFailIds = @()
        $null = script:Invoke-Run -Subs $Subs -Resume
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $Run = script:Invoke-Run -Subs $Subs -Resume

        @($Run.Calls) | Should -Contain 'sub-x' -Because 'two failed runs since it last completed are below the limit'
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
    }

    It 'keeps the resume state once every other subscription is done, lists the skipped one as incomplete, and the next two -Resume runs skip it too' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        $Run4 = script:Invoke-Run -Subs $Subs -Resume

        # The state holds the count, so clearing it would start the count again
        # and the limit would never end the cycle.
        @(script:Get-Lines -Run $Run4 -Like 'Resume state cleared*') | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeTrue
        @(script:Get-Lines -Run $Run4 -Like 'Retry Limit Reached:*') | Should -Be @('Retry Limit Reached:     1 (Sub X) - incomplete; a run that continues this one (with or without -Resume) and -ResumeFailedOnly do not collect these without -RetryLimitReached')
        @(script:Get-Lines -Run $Run4 -Like '  - Sub X (sub-x):*') | Should -Be @('  - Sub X (sub-x): failed 3 runs in a row; last reason: stand-in failure for this subscription')
        @(script:Get-Lines -Run $Run4 -Like '  To try them again, keeping what the unfinished run completed and its reports*') | Should -HaveCount 1
        @(script:Get-Lines -Run $Run4 -Like '    ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached') | Should -HaveCount 1
        @(script:Get-Lines -Run $Run4 -Like '*ResourceInventory.ps1*') | Should -BeNullOrEmpty -Because 'a direct run does not change the resume state, so it does not end the skip'
        @(script:Get-Lines -Run $Run4 -Like 'Pending Retries:*') | Should -BeNullOrEmpty -Because '-ResumeFailedOnly would not retry it'
        $Run4.Result.WrapperExitCode | Should -Be 2
        foreach ($n in 5..6)
        {
            $Next = script:Invoke-Run -Subs $Subs -Resume
            @($Next.Calls) | Should -Not -Contain 'sub-x'
            $Next.Result.WrapperExitCode | Should -Be 2
            [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3 -Because 'a skipped run neither counts nor forgets'
        }
    }

    It 'RunSummary.log keeps the skipped subscription as incomplete with its count and reason, and an obfuscated run gives the count only' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $Run3 = script:Invoke-Run -Subs $Subs -Resume
        $Clear = @($Run3.Result.RunSummary)
        $Obf = @((script:Invoke-Run -Subs $Subs -Resume -Obfuscate).Result.RunSummary)

        @($Clear | Where-Object { $_ -like '  Retry limit reached*' }) | Should -Be @('  Retry limit reached : 1 (incomplete; a run that continues this one and -ResumeFailedOnly do not collect these without -RetryLimitReached)')
        @($Clear | Where-Object { $_ -like '  - Sub X (sub-x):*' }) | Should -Be @('  - Sub X (sub-x): failed 3 runs in a row; last reason: stand-in failure for this subscription')
        @($Obf | Where-Object { $_ -like '  Retry limit reached*' }) | Should -Be @('  Retry limit reached : 1 (incomplete; a run that continues this one and -ResumeFailedOnly do not collect these without -RetryLimitReached)')
        ($Obf -join "`n") | Should -Not -Match 'sub-x|Sub X|stand-in failure'
    }

    It 'a new run (-Resume not in effect) still collects it and keeps counting' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        $Run4 = script:Invoke-Run -Subs $Subs

        @($Run4.Calls) | Should -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like 'Not retried:*') | Should -BeNullOrEmpty
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 4
        Test-Path -LiteralPath $script:State | Should -BeTrue -Because 'it failed again in this run'
        $Run4.Result.WrapperExitCode | Should -Be 2 -Because 'Sub X failed in this run'
        $Global:RdaRlFailIds = @()
        $Run5 = script:Invoke-Run -Subs $Subs
        @($Run5.Calls) | Should -Contain 'sub-x'
        Test-Path -LiteralPath $script:State | Should -BeFalse -Because 'everything completed'
    }

    It 'treats a missing or unreadable Attempts value as one failed run' {
        Save-CompletedSubscriptionIds -Path $script:State -Tenant 't' -Ids @() -FailedAttempts @(
            [pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = (Get-Date).ToString('o'); Reason = 'r'; Attempts = 'many' },
            [pscustomobject]@{ Id = 'sub-y'; Name = 'Sub Y'; LastFailedAt = (Get-Date).ToString('o'); Reason = 'r' },
            [pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A'; LastFailedAt = (Get-Date).ToString('o'); Reason = 'r'; Attempts = -5 })
        $Global:RdaRlFailIds = @('sub-x', 'sub-y', 'sub-a')
        $Run = script:Invoke-Run -Subs @($script:A, $script:X, $script:Y) -Resume

        @($Run.Calls | Sort-Object) | Should -Be @('sub-a', 'sub-x', 'sub-y')
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 2
        [int](script:Get-Entry -Id 'sub-y').Attempts | Should -Be 2
        [int](script:Get-Entry -Id 'sub-a').Attempts | Should -Be 2
    }
}

Describe 'Following the retry-limit advice' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # The advice printed for a subscription past the limit must end the skip:
    # the run it names collects only that subscription, and once it completes
    # the next -Resume no longer skips it.
    It 'the printed -Resume -RetryLimitReached run collects only it, and the next -Resume no longer skips it (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        @($Run4.Calls) | Should -Not -Contain 'sub-x'
        $Run4.Result.WrapperExitCode | Should -Be 2

        # The advice: the start-up line and the end-of-run command.
        $Advice = @(script:Get-Lines -Run $Run4 -Like 'Not retried: Sub X (sub-x)*')
        $Advice | Should -HaveCount 1
        $Advice[0] | Should -BeLike '*A run that continues this one, with or without -Resume, does not collect it without -RetryLimitReached; to try it again, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed), or start a new run with -Fresh (it collects everything this run covers again).'
        $Command = @(script:Get-Lines -Run $Run4 -Like '    ./Run-AllSubscriptions.ps1 *')
        $Command | Should -HaveCount 1
        $Command[0] | Should -Be '    ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached'
        @($Run4.Result.RunSummary | Where-Object { $_ -like 'Retry limit reached (detail;*' }) | Should -Be @('Retry limit reached (detail; to try them again, see Which flag to use above):')
        # The guide names the -Resume -RetryLimitReached command.
        @($Run4.Result.RunSummary | Where-Object { $_ -like '  Past the retry limit (3 failed runs in a row): ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Resume -RetryLimitReached *' }) | Should -HaveCount 1

        # The cause is gone. Follow the advice: -Resume -RetryLimitReached.
        $Global:RdaRlFailIds = @()
        $Run5 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume -RetryLimitReached
        @($Run5.Calls) | Should -Be @('sub-x') -Because 'the completed Sub A and Sub B are kept'
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty -Because 'a run that completes it takes it off the retry list'
        $Run5.Result.WrapperExitCode | Should -Be 0

        $Run6 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        @(script:Get-Lines -Run $Run6 -Like 'Not retried:*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $Run6 -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
        @($Run6.Calls) | Should -Contain 'sub-x' -Because 'the skip ended with the run that completed it'
        $Run6.Result.WrapperExitCode | Should -Be 0
    }
}

Describe 'Retry limit on the parallel path' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    It 'counts each failed parallel run, and the fourth -Resume run does not collect it' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:C, $script:X)
        $Attempts = @()
        $null = script:Invoke-Run -Subs $Subs -Streams 2
        $Attempts += [int](script:Get-Entry -Id 'sub-x').Attempts
        foreach ($n in 2..3)
        {
            $null = script:Invoke-Run -Subs $Subs -Streams 2 -Resume
            $Attempts += [int](script:Get-Entry -Id 'sub-x').Attempts
        }
        $Run4 = script:Invoke-Run -Subs $Subs -Streams 2 -Resume

        $Attempts | Should -Be @(1, 2, 3) -Because 'each parallel run that fails the subscription is one more failed run'
        @($Run4.Calls) | Should -Not -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like 'Not retried:*') | Should -Be @($script:NotRetriedX)
        $Run4.ExitCode | Should -BeNullOrEmpty
        $Run4.Result.WrapperExitCode | Should -Be 2
    }

    It 'keeps counting across sequential and parallel runs, and -ResumeFailedOnly skips it' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Streams 2 -ResumeFailedOnly
        # A parallel -Resume collects only what no earlier run completed, so the
        # second subscription on the retry list is a new one, Sub Y, that fails
        # in its first run.
        $Subs = @($script:A, $script:B, $script:X, $script:Y)
        $Global:RdaRlFailIds = @('sub-x', 'sub-y')
        $Run3 = script:Invoke-Run -Subs $Subs -Streams 2 -Resume
        @($Run3.Calls | Sort-Object) | Should -Be @('sub-x', 'sub-y') -Because 'the completed Sub A and Sub B are skipped'
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        $Run4 = script:Invoke-Run -Subs $Subs -Streams 2 -ResumeFailedOnly

        @($Run4.Calls) | Should -Be @('sub-y')
        @(script:Get-Lines -Run $Run4 -Like 'Not retried:*') | Should -Be @($script:NotRetriedX)
    }

    It 'a run in which a subscription fails exits 2, not 0 (<Label>)' -ForEach @(@{ Label = 'sequential'; Streams = 1 }, @{ Label = 'parallel'; Streams = 2 }) {
        $Global:RdaRlFailIds = @('sub-x')
        $R = script:Invoke-Run -Subs @($script:A, $script:B, $script:X) -Streams $Streams
        @($R.Result.FailedSubscriptions).Count | Should -BeGreaterThan 0
        $R.Result.WrapperExitCode | Should -Be 2
    }

    It 'a parallel -Resume after a merged run collects only what is left, not the completed subscriptions again' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams 2
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't') | Should -BeNullOrEmpty -Because 'the merge removed the per-stream files'
        $R = script:Invoke-Run -Subs $Subs -Streams 2 -Resume
        @($R.Calls | Sort-Object -Unique) | Should -Be @('sub-x')
        @(script:Get-Lines -Run $R -Like 'Skipping (already completed):*').Count | Should -Be 2
    }

    It 'after an interrupted parallel run, a sequential -Resume removes the per-stream files, so the next -Resume folds nothing old back in' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams 2 -Interrupted
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't').Count | Should -BeGreaterThan 0
        $Global:RdaRlFailIds = @()
        $R = script:Invoke-Run -Subs $Subs -Resume
        @(script:Get-Lines -Run $R -Like 'Recovered per-stream state*').Count | Should -Be 1
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't') | Should -BeNullOrEmpty
        $R.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
        $R2 = script:Invoke-Run -Subs $Subs -Resume
        @(script:Get-Lines -Run $R2 -Like 'Recovered per-stream state*') | Should -BeNullOrEmpty
        @($R2.Calls | Sort-Object -Unique) | Should -Be @('sub-a', 'sub-b', 'sub-x')
    }

    It 'a parallel run whose streams cannot save their state collects nothing and names each sub; the next -Resume collects each once, runs clean and clears the state' {
        $Global:RdaRlFailIds = @()
        $Global:RdaRlBreakStreamSave = $true
        Mock Write-RdaTextFile -ParameterFilter { $Global:RdaRlBreakStreamSave -and [string]$Path -like '*.resume-state-e3b98a4da31a-stream-*.json.tmp' } -MockWith { throw 'stand-in: disk full' }
        $R1 = script:Invoke-Run -Subs @($script:A, $script:B) -Streams 2
        $Global:RdaRlBreakStreamSave = $false
        @($R1.Calls) | Should -BeNullOrEmpty -Because 'no stream could save the write-ahead count, so none collected'
        @($R1.Result.FailedSubscriptions | Where-Object { $_ -like '*could not save its state before collecting it*' }).Count | Should -Be 2
        $R1.Result.WrapperExitCode | Should -Not -Be 0
        @(Get-FailedAttempts -Path $script:State -Tenant 't' | Where-Object { $null -ne $_ }) | Should -BeNullOrEmpty -Because 'nothing was attempted, so nothing is counted'
        $R2 = script:Invoke-Run -Subs @($script:A, $script:B) -Streams 2 -Resume
        @($R2.Calls | Sort-Object) | Should -Be @('sub-a', 'sub-b') -Because 'each is collected, once'
        @($R2.Result.FailedSubscriptions) | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeFalse -Because 'the run is clean, so the clean-run rule clears the state and nothing is left to loop on'
        Remove-Variable -Name RdaRlBreakStreamSave -Scope Global -ErrorAction SilentlyContinue
    }

    It 'stream saves that fail and a parent cut off before the merge never dodge the retry limit (<Case>)' -ForEach @(
        @{ Case = 'every stream save fails: nothing is collected or counted'; AfterFirst = $false }
        @{ Case = 'saves fail after the write-ahead count: the count stands'; AfterFirst = $true }
    ) {
        Save-CompletedSubscriptionIds -Path $script:State -Tenant 't' -Ids @() -FailedAttempts @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = '2026-01-01T00:00:00Z'; Reason = 'earlier'; Attempts = 2 }) -Reports @()
        $Global:RdaRlFailIds = @('sub-x')
        $Global:RdaRlBreakStreamSave = $true
        $Global:RdaRlAfterFirst = $AfterFirst
        # With AfterFirst, a stream's first save (the write-ahead count of its first sub) reaches the disk.
        Mock Write-RdaTextFile -ParameterFilter { $Global:RdaRlBreakStreamSave -and [string]$Path -like '*.resume-state-e3b98a4da31a-stream-*.json.tmp' -and (-not $Global:RdaRlAfterFirst -or (Test-Path -LiteralPath ([string]$Path -replace '\.tmp$', ''))) } -MockWith { throw 'stand-in: disk full' }
        $R1 = script:Invoke-Run -Subs @($script:A, $script:X) -Streams 2 -Resume -Interrupted
        $Global:RdaRlBreakStreamSave = $false
        $Global:RdaRlFailIds = @()
        $R2 = script:Invoke-Run -Subs @($script:A, $script:X) -Streams 2 -Resume
        if ($AfterFirst)
        {
            @($R1.Calls | Sort-Object) | Should -Be @('sub-a', 'sub-x')
            # The next -Resume folds in the cut-off run's write-ahead counts:
            # sub-x is at 3 and not retried; sub-a is not proven done, so it is
            # collected again.
            [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
            @($R2.Calls) | Should -Be @('sub-a')
            @(script:Get-Lines -Run $R2 -Like 'Not retried:*Sub X*').Count | Should -BeGreaterThan 0
        }
        else
        {
            @($R1.Calls) | Should -BeNullOrEmpty -Because 'no stream could save the write-ahead count, so nothing was collected and no failed run happened'
            # The next -Resume collects both; sub-x succeeds now and leaves the list.
            @($R2.Calls | Sort-Object) | Should -Be @('sub-a', 'sub-x')
            script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        }
        Remove-Variable -Name RdaRlBreakStreamSave, RdaRlAfterFirst -Scope Global -ErrorAction SilentlyContinue
    }

    It 'a parallel -Resume with nothing left says so, and does not call it one eligible subscription' {
        $Subs = @($script:A, $script:B)
        $Global:RdaRlFailIds = @()
        $null = script:Invoke-Run -Subs $Subs -Streams 2 -Interrupted
        # The start-up fold takes the completions the cut-off run's streams
        # saved, so the first -Resume collects only sub-x, which fails, so
        # the state is kept for the next -Resume.
        $Global:RdaRlFailIds = @('sub-x')
        $R1 = script:Invoke-Run -Subs @($script:A, $script:B, $script:X) -Streams 2 -Resume
        @($R1.Calls | Sort-Object) | Should -Be @('sub-x')
        $Global:RdaRlFailIds = @()
        $R = script:Invoke-Run -Subs $Subs -Streams 2 -Resume
        @($R.Calls) | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R -Like 'Nothing left to process: every eligible subscription was completed by an earlier run.').Count | Should -Be 1
        @(script:Get-Lines -Run $R -Like 'Only one*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R -Like 'Note: -ParallelStreams * clamped to 0*') | Should -BeNullOrEmpty
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't') | Should -BeNullOrEmpty
    }

    It 'keeps the per-stream files of a parallel run when the resume state does not hold their records afterwards' {
        $Global:RdaRlFailIds = @('sub-x')
        Mock Save-CompletedSubscriptionIds { }
        $R = script:Invoke-Run -Subs @($script:A, $script:B, $script:X) -Streams 2
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't').Count | Should -BeGreaterThan 0
        @(script:Get-Lines -Run $R -Like "WARNING: The resume state file * does not hold every record of this run's per-stream files*").Count | Should -Be 1
    }

    It 'with a per-stream file it cannot read, -ResumeFailedOnly names it and ends with exit 2, not a clean exit 0' {
        $Global:RdaRlFailIds = @()
        $null = script:Invoke-Run -Subs @($script:A, $script:B)
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $Bad = Join-Path $script:Root '.resume-state-e3b98a4da31a-stream-0.json'
        Set-Content -LiteralPath $Bad -Value '{ not json' -NoNewline
        $R = script:Invoke-Run -Subs @($script:A, $script:B) -ResumeFailedOnly
        # The warning of Move-UnreadableStreamStateFile.
        @(script:Get-Lines -Run $R -Like 'WARNING: The per-stream state file .resume-state-e3b98a4da31a-stream-0.json from an interrupted parallel run could not be read*').Count | Should -Be 1
        $R.ExitCode | Should -Be 2
        # Moved aside, kept for the user; the next -ResumeFailedOnly does not see it.
        Test-Path -LiteralPath $Bad | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:Root -Force -Filter '.resume-state-e3b98a4da31a-stream-0.json.unreadable-*').Count | Should -Be 1
        # A moved-aside file is named once, in the run that moved it; the next
        # run ends with exit 0.
        $R3 = script:Invoke-Run -Subs @($script:A, $script:B) -ResumeFailedOnly
        $R3.ExitCode | Should -Be 0
    }

    It 'counts a run whose streams failed it before the session ended once, not twice' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams 2
        # Run 2: the streams fail Sub X again, and the session ends before the merge.
        $null = script:Invoke-Run -Subs $Subs -Streams 2 -Resume -Interrupted
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't').Count | Should -BeGreaterThan 0
        # Run 3 folds the streams' state at startup and fails Sub X a third time.
        $null = script:Invoke-Run -Subs $Subs -Streams 2 -Resume
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        $Run4 = script:Invoke-Run -Subs $Subs -Streams 2 -Resume

        @($Run4.Calls) | Should -Not -Contain 'sub-x'
    }
}

Describe 'Retry limit for a subscription whose metrics stay incomplete' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    It 'is not collected by the fourth -Resume run after three incomplete runs, on either path' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        if (-not (Get-Command -Name Get-IncompleteDataReason -ErrorAction SilentlyContinue))
        {
            Set-ItResult -Skipped -Because 'this version does not keep a subscription with incomplete metrics on the retry list'
            return
        }
        $Global:RdaRlIncompleteIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume

        @($Run4.Calls) | Should -Not -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like 'Not retried: Sub X (sub-x) failed 3 runs in a row; last reason: Metrics incomplete*').Count | Should -Be 1
    }
}

Describe 'Retry limit for a subscription whose billing download fails on every run' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # Each run that collects it ends with FAILED (consumption) and exit 3; the
    # fourth run, past the retry limit, does not collect it, does not list it
    # and is not exited 3 for it: the retry-limit rule gives that run exit 2.
    It 'exits 3 and lists it for three runs, and the fourth run leaves it to the retry limit (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlConsumptionFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $Codes = @()
        $Listed = @()
        $Attempts = @()
        $Commands = [System.Collections.Generic.List[object]]::new()
        foreach ($n in 1..3)
        {
            $Run = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume:($n -gt 1)
            $Codes += $Run.Result.WrapperExitCode
            $At = [array]::IndexOf(@($Run.Text), '================= FAILED (consumption) =================')
            $Listed += $(if ($At -ge 0) { @($Run.Text[($At + 1)..($At + 2)]) -join '|' } else { '' })
            $Attempts += [int](script:Get-Entry -Id 'sub-x').Attempts
            @(script:Get-Lines -Run $Run -Like '*FAILED (consumption)*').Count | Should -Be 1
            $Commands.Add(@(script:Get-Lines -Run $Run -Like '  ./Run-AllSubscriptions.ps1 -TenantID t *'))
        }
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume

        $Codes | Should -Be @(3, 3, 3)
        $Listed | Should -Be @(1..3 | ForEach-Object { 'Consumption (billing) data is missing or incomplete for 1 subscription(s):|  - sub-x (sub-x)' })
        $Attempts | Should -Be @(1, 2, 3)
        # Runs 1 and 2 name the retry; run 3, at the limit, names -Resume -RetryLimitReached instead.
        $Commands[0] | Should -Be @('  ./Run-AllSubscriptions.ps1 -TenantID t -Resume')
        $Commands[1] | Should -Be @('  ./Run-AllSubscriptions.ps1 -TenantID t -Resume')
        @($Commands[2] | Where-Object { $_ -like '*-Resume' }).Count | Should -Be 0
        @($Commands[2] | Where-Object { $_ -eq '  ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached' }).Count | Should -BeGreaterThan 0
        @($Run4.Calls) | Should -Not -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like '*FAILED (consumption)*').Count | Should -Be 0
        @(script:Get-Lines -Run $Run4 -Like 'Not retried: Sub X (sub-x) failed 3 runs in a row; last reason: Consumption incomplete*').Count | Should -Be 1
        $Run4.Result.WrapperExitCode | Should -Be 2 -Because 'the retry-limit rule decides that run, and it is not exited 3 for a subscription it did not collect'
    }

    It 'ends after three runs a subscription whose newest usage is missing in each run, and keeps its reports (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlConsumptionFailIds = @('sub-x')
        $Global:RdaRlConsumptionMessage = 'Azure ended the usage pages early: the newest usage is missing, 2 usage row(s) for 2 resource and meter pair(s), reported on 2026-10-25, the last day of the window; Azure did not confirm it, as it gave no clear answer when asked for that day again (stopped at consumption page 1, after 10 record(s); this subscription''s consumption is INCOMPLETE)'
        $Subs = @($script:A, $script:B, $script:X)
        $Runs = foreach ($n in 1..4) { script:Invoke-Run -Subs $Subs -Streams $Streams -Resume:($n -gt 1) }
        @($Runs.Result.WrapperExitCode) | Should -Be @(3, 3, 3, 2)
        @($Runs | ForEach-Object { @($_.Calls) -contains 'sub-x' }) | Should -Be @($true, $true, $true, $false)
        @(script:Get-Lines -Run $Runs[3] -Like 'Not retried: Sub X (sub-x) failed 3 runs in a row; last reason: Consumption incomplete: Azure ended the usage pages early: the newest usage is missing*').Count | Should -Be 1
        $Zips = @(Get-ChildItem -LiteralPath $script:Root -Recurse -File -Filter 'ResourcesReport_*sub-x.zip')
        $Zips.Count | Should -Be 3 -Because 'each run that collected it wrote a report, and no later run removes one'
        @($Zips | Where-Object { $_.Length -eq 0 }).Count | Should -Be 0
    }

    It 'a run whose billing downloads all succeed exits 0' {
        $Run = script:Invoke-Run -Subs @($script:A, $script:B)
        $Run.Result.WrapperExitCode | Should -Be 0
        @(script:Get-Lines -Run $Run -Like '*FAILED (consumption)*').Count | Should -Be 0
    }
}

Describe 'Retry limit for a subscription whose run writes no report zip' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # Without a retry entry such a subscription kept the state and ended every
    # -Resume with exit 2 forever: the retry limit never counted it.
    It 'counts each run that writes no zip, and the fourth -Resume run does not collect it, on either path' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlNoZipIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $Attempts = @()
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams
        $Attempts += [int](script:Get-Entry -Id 'sub-x').Attempts
        foreach ($n in 2..3)
        {
            $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
            $Attempts += [int](script:Get-Entry -Id 'sub-x').Attempts
        }
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume

        $Attempts | Should -Be @(1, 2, 3) -Because 'each run that writes no zip is one more failed run'
        @($Run4.Calls) | Should -Not -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like 'Not retried: Sub X (sub-x) failed 3 runs in a row; last reason: it left no report zip, so it is collected again*').Count | Should -Be 1
    }
}

Describe 'Resume state after a consolidated zip that could not be built' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    It 'is kept, so the next -Resume skips the completed subscriptions instead of collecting them all again' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $Global:RdaRlFailIds = @()
        # Run 2 collects Sub X; everything is done, but the zip could not be built.
        $R2 = script:Invoke-Run -Subs $Subs -Resume -ZipFails
        @($R2.Calls) | Should -Be @('sub-x')
        Test-Path -LiteralPath $script:State | Should -BeTrue -Because 'the completed records are what lets -Resume build the zip from the reports on disk'
        @(script:Get-Lines -Run $R2 -Like 'Resume state cleared (clean run).') | Should -BeNullOrEmpty
        # Run 3: nothing is collected again, and the state clears.
        $R3 = script:Invoke-Run -Subs $Subs -Resume
        @($R3.Calls) | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R3 -Like 'Resume state cleared (clean run).').Count | Should -Be 1
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }
}

Describe 'A retry-list entry for a subscription that is no longer visible' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # No run could retry or count it, so it used to keep the resume state forever.
    It 'is dropped with a line naming it, and the state clears once everything else is done (<Mode>)' -ForEach @(@{ Mode = '-Resume' }, @{ Mode = '-ResumeFailedOnly' }) {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:B, $script:X)
        $Global:RdaRlFailIds = @()
        # Sub X is gone (deleted or moved to another tenant).
        $R2 = if ($Mode -eq '-Resume') { script:Invoke-Run -Subs @($script:A, $script:B) -Resume } else { script:Invoke-Run -Subs @($script:A, $script:B) -ResumeFailedOnly }
        @(script:Get-Lines -Run $R2 -Like 'Dropped from the retry list:*') | Should -Be @('Dropped from the retry list: Sub X (sub-x) is no longer visible to the signed-in identity, so no run can retry it.')
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        $R3 = script:Invoke-Run -Subs @($script:A, $script:B) -Resume
        @(script:Get-Lines -Run $R3 -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeFalse -Because 'nothing is owed any more'
    }
}

Describe 'A gone subscription''s entry left in a per-stream file of an interrupted run' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    It 'is dropped for good by the next parallel -Resume, not merged back from the stream''s file' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams 2
        # The streams fail Sub X again and the session ends before the merge.
        $null = script:Invoke-Run -Subs $Subs -Streams 2 -Resume -Interrupted
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't').Count | Should -BeGreaterThan 0
        $Global:RdaRlFailIds = @()
        # Sub X is gone now.
        $R = script:Invoke-Run -Subs @($script:A, $script:B) -Streams 2 -Resume
        @(script:Get-Lines -Run $R -Like 'Dropped from the retry list:*').Count | Should -Be 1
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
    }

    It 'is not folded back in after -ResumeFailedOnly drops the last entry and removes the state' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams 2
        $null = script:Invoke-Run -Subs $Subs -Streams 2 -Resume -Interrupted
        $Global:RdaRlFailIds = @()
        $null = script:Invoke-Run -Subs @($script:A, $script:B) -ResumeFailedOnly
        @(Get-StreamResumeStateFiles -InventoryRoot $script:Root -Tenant 't') | Should -BeNullOrEmpty
        $R = script:Invoke-Run -Subs @($script:A, $script:B) -Resume
        @(script:Get-Lines -Run $R -Like 'Recovered per-stream state*') | Should -BeNullOrEmpty
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
    }
}

Describe 'A retry-list entry for a subscription outside the current subscription set' {
    BeforeEach { script:New-Case }

    It '-ResumeFailedOnly whose retry list holds only a disabled subscription takes it off the list, retries nothing and exits 2 while the state is kept' {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:X)
        $Global:RdaRlFailIds = @()
        # Sub X is disabled now: Azure still lists it, but it is not in the run's set,
        # so no run with these settings can retry it.
        $Global:RdaRlAlsoVisible = @($script:X)
        $R = script:Invoke-Run -Subs @($script:A) -ResumeFailedOnly

        $R.ExitCode | Should -Be 2 -Because 'the state is kept, so the run is not a success'
        @(script:Get-Lines -Run $R -Like 'Taken off the retry list: Sub X (sub-x) is *, and this run leaves out subscriptions that are not enabled (no -IncludeDisabled)*').Count | Should -Be 1
        @(script:Get-Lines -Run $R -Like 'WARNING: FailedAttempts list contained IDs but none are visible in the current subscription set*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty -Because 'a disabled subscription is still listed by Azure'
        @($R.Calls) | Should -BeNullOrEmpty
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
    }
}

Describe 'A subscription past the retry limit that is outside the run''s subscription set' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    It 'is taken off the retry list with the command that collects it, and the run ends clean' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        $Global:RdaRlFailIds = @()
        # Sub X is disabled now: Azure still lists it, but it is not in the run's
        # set, so no run with these settings can retry it.
        $Global:RdaRlAlsoVisible = @($script:X)
        $R = script:Invoke-Run -Subs @($script:A, $script:B) -Resume
        @($R.Calls) | Should -Not -Contain 'sub-x'
        $R.ExitCode | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R -Like 'Taken off the retry list: Sub X (sub-x) is *, and this run leaves out subscriptions that are not enabled (no -IncludeDisabled)*').Count | Should -Be 1
        @(script:Get-Lines -Run $R -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        $R.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
        $R2 = script:Invoke-Run -Subs @($script:A, $script:B) -Resume
        @(script:Get-Lines -Run $R2 -Like 'Taken off the retry list:*') | Should -BeNullOrEmpty
        $R2.Result.WrapperExitCode | Should -Be 0
    }
}

Describe '-ResumeFailedOnly that drops the last retry-list entry' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    It 'keeps the state and exits 2 with nothing left to retry, and a -Resume run ends it clean' {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:X)
        $Global:RdaRlFailIds = @()
        # Sub X is gone; Sub A is completed. The state is kept until a run ends
        # clean, so the run's consolidated zip is still owed.
        $R1 = script:Invoke-Run -Subs @($script:A) -ResumeFailedOnly
        @(script:Get-Lines -Run $R1 -Like 'Dropped from the retry list:*').Count | Should -Be 1
        @(script:Get-Lines -Run $R1 -Like 'Resume state cleared*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R1 -Like 'Not finished:*').Count | Should -Be 1
        $R1.ExitCode | Should -Be 2
        # The last line says why the code is 2.
        @(script:Get-Lines -Run $R1 -Like 'Exit code*') | Should -Be @('Exit code 2: the run has not ended clean, so its consolidated zip is owed (see Not finished above); this mode does not build one.')
        $R1.Text[-1] | Should -Be 'Exit code 2: the run has not ended clean, so its consolidated zip is owed (see Not finished above); this mode does not build one.'
        Test-Path -LiteralPath $script:State | Should -BeTrue
        $R2 = script:Invoke-Run -Subs @($script:A) -ResumeFailedOnly
        @(script:Get-Lines -Run $R2 -Like 'ResumeFailedOnly: no failed subscriptions in resume state. Nothing to retry.').Count | Should -Be 1
        @(script:Get-Lines -Run $R2 -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty
        $R2.ExitCode | Should -Be 2
        @(script:Get-Lines -Run $R2 -Like 'Exit code*') | Should -Be @('Exit code 2: the run has not ended clean, so its consolidated zip is owed (see Not finished above); this mode does not build one.')
        Test-Path -LiteralPath $script:State | Should -BeTrue
        # The way out the line names: the same run without -ResumeFailedOnly.
        $R3 = script:Invoke-Run -Subs @($script:A) -Resume
        @($R3.Calls) | Should -Not -Contain 'sub-a'
        $R3.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    It 'keeps the state and exits 2 while a subscription no run has completed remains' {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:X)
        $Global:RdaRlFailIds = @()
        # Sub X is gone; Sub C is new, so no run has reached it.
        $R1 = script:Invoke-Run -Subs @($script:A, $script:C) -ResumeFailedOnly
        @(script:Get-Lines -Run $R1 -Like 'Dropped from the retry list:*').Count | Should -Be 1
        @(script:Get-Lines -Run $R1 -Like 'Resume state cleared*') | Should -BeNullOrEmpty
        $R1.ExitCode | Should -Be 2
        Test-Path -LiteralPath $script:State | Should -BeTrue
    }
}

Describe 'A subscription listing that came back with warnings or errors' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # A subscription missing from such a listing may only be hidden for now, so
    # its failures and count are not forgotten.
    It 'keeps the retry entry of a subscription it left out (<Kind>), and a complete listing drops it' -ForEach @(@{ Kind = 'warnings' }, @{ Kind = 'errors' }) {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:B, $script:X)
        $Global:RdaRlFailIds = @()
        if ($Kind -eq 'warnings') { $Global:RdaRlListWarnings = @('stand-in: unable to acquire a token for part of the tenant') }
        else { $Global:RdaRlListErrors = @('stand-in: a page of the subscription list could not be read') }
        $R2 = script:Invoke-Run -Subs @($script:A, $script:B) -Resume
        @(script:Get-Lines -Run $R2 -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R2 -Like 'Kept on the retry list:*') | Should -Be @('Kept on the retry list: 1 subscription(s) not in the subscription list (Sub X (sub-x)), because Get-AzSubscription returned warnings or errors, so the list may be incomplete:')
        # What the listing said, so the user can see what to fix.
        $Said = if ($Kind -eq 'warnings') { '  - stand-in: unable to acquire a token for part of the tenant' } else { '  - stand-in: a page of the subscription list could not be read' }
        @(script:Get-Lines -Run $R2 -Like '  - stand-in:*') | Should -Be @($Said)
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 1
        Test-Path -LiteralPath $script:State | Should -BeTrue
        $Global:RdaRlListWarnings = @()
        $Global:RdaRlListErrors = @()
        $R3 = script:Invoke-Run -Subs @($script:A, $script:B) -Resume
        @(script:Get-Lines -Run $R3 -Like 'Dropped from the retry list:*').Count | Should -Be 1
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    It 'still takes off an entry the listing shows as not enabled, and keeps one it left out' {
        $Global:RdaRlFailIds = @('sub-x', 'sub-c')
        $null = script:Invoke-Run -Subs @($script:A, $script:X, $script:C)
        $Global:RdaRlFailIds = @()
        $Global:RdaRlListWarnings = @('stand-in: unable to acquire a token for part of the tenant')
        # Sub X is listed but not enabled; Sub C is not listed at all.
        $Global:RdaRlAlsoVisible = @($script:X)
        $R = script:Invoke-Run -Subs @($script:A) -Resume
        @(script:Get-Lines -Run $R -Like 'Taken off the retry list: Sub X (sub-x) is *').Count | Should -Be 1
        @(script:Get-Lines -Run $R -Like 'Kept on the retry list: 1 subscription(s) not in the subscription list (Sub C (sub-c))*').Count | Should -Be 1
        @(script:Get-Lines -Run $R -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        script:Get-Entry -Id 'sub-c' | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeTrue
    }
}

Describe 'An Az notice of a coming breaking change from the subscription listing' {
    BeforeEach { script:New-Case }

    It 'does not keep a gone subscription on the retry list' {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:X)
        $Global:RdaRlFailIds = @()
        $Global:RdaRlListWarnings = @('Upcoming breaking changes in the cmdlet ''Get-AzSubscription'': the output type will change.')
        $R = script:Invoke-Run -Subs @($script:A) -Resume
        @(script:Get-Lines -Run $R -Like 'Dropped from the retry list:*').Count | Should -Be 1
        @(script:Get-Lines -Run $R -Like 'Kept on the retry list:*') | Should -BeNullOrEmpty
    }
}

Describe 'The access check''s result when nothing is left to check' {
    It 'is set to $null before the check, as the end of the run reads it' {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Top = @($Ast.EndBlock.Statements)
        $Init = @(for ($i = 0; $i -lt $Top.Count; $i++) { if ($Top[$i].Extent.Text -eq '$AccessDecision = $null') { $i } })
        $Scope = @(for ($i = 0; $i -lt $Top.Count; $i++) { if ($Top[$i].Extent.Text.StartsWith('$ScopeForProbe = ')) { $i } })
        $Init.Count | Should -Be 1
        $Init[0] | Should -BeLessThan $Scope[0]
    }
}

Describe 'A subscription past the retry limit that is no longer listed' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # A -ResumeFailedOnly run that drops the last gone entry while the state can
    # be neither written nor removed leaves the entry for the next run: exit 2
    # with the way out, not a success that repeats.
    It 'drops the last gone entry while the state can be neither written nor removed: exit 2 and the way out, on this run and the next' {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:B, $script:X)
        $Global:RdaRlFailIds = @()
        Mock Write-RdaTextFile -ParameterFilter { [string]$Path -like '*.resume-state-*.tmp' } -MockWith { throw 'stand-in: disk full' }
        Mock Remove-Item -ParameterFilter { [string]$LiteralPath -eq $script:State } -MockWith { throw 'stand-in: read-only' }
        # Sub X is deleted: a complete listing no longer has it.
        $R1 = script:Invoke-Run -Subs @($script:A, $script:B) -ResumeFailedOnly
        $R1.ExitCode | Should -Be 2
        # The state is kept after the drop (exit 2 while it is), so the error names only the failed write.
        @(script:Get-Lines -Run $R1 -Like 'ERROR: The resume state file * could not be written, so it still lists the entries dropped above*').Count | Should -Be 1
        @(script:Get-Lines -Run $R1 -Like 'Exit code*') | Should -Be @('Exit code 2: the run has not ended clean, so its consolidated zip is owed (see Not finished above); this mode does not build one.', 'Exit code 2: the resume state file could not be written, so it still lists the entries dropped above (see the ERROR above).')
        @((script:Get-Entry -Id 'sub-x')) | Should -Not -BeNullOrEmpty -Because 'the drop did not reach the disk'
        $R2 = script:Invoke-Run -Subs @($script:A, $script:B) -ResumeFailedOnly
        $R2.ExitCode | Should -Be 2 -Because 'the cause is not fixed yet'
    }

    # The same for an entry of the record of subscriptions skipped as not readable.
    It 'drops an entry of the record of subscriptions skipped as not readable while the state cannot be written: exit 2 and the way out' {
        $Global:RdaRlFailIds = @('sub-x')
        $null = script:Invoke-Run -Subs @($script:A, $script:B, $script:X)
        $Global:RdaRlFailIds = @()
        # The state as a run leaves it whose retry list is empty and that skipped Sub Y as not readable.
        $Kept = Get-Content -LiteralPath $script:State -Raw
        $Edited = [regex]::Replace($Kept, '(?s)"FailedAttempts": \[.*?\],(\s*)"NotReadableSubscriptionIds": \[[^\]]*\]', '"FailedAttempts": [],$1"NotReadableSubscriptionIds": ["sub-y"]')
        $Edited | Should -Not -Be $Kept
        Set-Content -LiteralPath $script:State -Value $Edited -Encoding utf8
        Mock Write-RdaTextFile -ParameterFilter { [string]$Path -like '*.resume-state-*.tmp' } -MockWith { throw 'stand-in: disk full' }
        # Sub Y is deleted: a complete listing does not have it.
        $R1 = script:Invoke-Run -Subs @($script:A, $script:B, $script:X) -ResumeFailedOnly
        $R1.ExitCode | Should -Be 2
        @(script:Get-Lines -Run $R1 -Like 'Dropped from the list of subscriptions skipped as not readable: sub-y is no longer visible*').Count | Should -Be 1
        @(script:Get-Lines -Run $R1 -Like 'ERROR: The resume state file * could not be written, so it still lists the entries dropped above*').Count | Should -Be 1
        # Sub X, whose retry entry the edit took away, is named under Not Collected: that line, then the write.
        @(script:Get-Lines -Run $R1 -Like 'Exit code*') | Should -Be @('Exit code 2: 1 subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list.', 'Exit code 2: the resume state file could not be written, so it still lists the entries dropped above (see the ERROR above).')
    }

    # A new run (-Resume not in effect) reads and writes the same retry list, so it
    # drops the entry of a subscription a complete listing does not hold; else that
    # entry would end every such run with exit 2 and advise the same run again.
    It 'is dropped by the next new run (-Resume not in effect), which exits 0, and the run after it starts clean (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        $Global:RdaRlFailIds = @()
        # Sub X is deleted: a complete listing no longer has it.
        $R1 = script:Invoke-Run -Subs @($script:A, $script:B) -Streams $Streams
        @(script:Get-Lines -Run $R1 -Like 'Dropped from the retry list:*') | Should -Be @('Dropped from the retry list: Sub X (sub-x) is no longer visible to the signed-in identity, so no run can retry it.')
        @(script:Get-Lines -Run $R1 -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R1 -Like 'Resume state cleared (clean run).').Count | Should -Be 1
        $R1.ExitCode | Should -BeNullOrEmpty
        $R1.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
        $R2 = script:Invoke-Run -Subs @($script:A, $script:B) -Streams $Streams
        @(script:Get-Lines -Run $R2 -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R2 -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
        @($R2.Calls | Sort-Object -Unique) | Should -Be @('sub-a', 'sub-b')
        $R2.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    It 'is kept while the listing warns, with the warning shown, exit 2 and advice to fix the listing and run again; the run named then drops it' {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        $Global:RdaRlFailIds = @()
        # Sub X is not in the listing, and the listing came back with a warning.
        $Global:RdaRlListWarnings = @('stand-in: unable to acquire a token for part of the tenant')
        $R1 = script:Invoke-Run -Subs @($script:A, $script:B)
        @(script:Get-Lines -Run $R1 -Like 'Kept on the retry list:*') | Should -Be @('Kept on the retry list: 1 subscription(s) not in the subscription list (Sub X (sub-x)), because Get-AzSubscription returned warnings or errors, so the list may be incomplete:')
        @(script:Get-Lines -Run $R1 -Like '  - stand-in:*') | Should -Be @('  - stand-in: unable to acquire a token for part of the tenant')
        @(script:Get-Lines -Run $R1 -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R1 -Like 'Retry Limit Reached:*') | Should -Be @('Retry Limit Reached:     1 (Sub X) - incomplete; a run that continues this one (with or without -Resume) and -ResumeFailedOnly do not collect these without -RetryLimitReached')
        @(script:Get-Lines -Run $R1 -Like '  Sub X is not in the subscription list*') | Should -Be @("  Sub X is not in the subscription list, which came back with warnings or errors (printed at the start of the run). Fix those until 'Get-AzSubscription -TenantId t' lists the tenant without them, then run again: the run drops a subscription that is gone from the retry list, and collects one that is listed again, for example:")
        @(script:Get-Lines -Run $R1 -Like '    ./Run-AllSubscriptions.ps1 *') | Should -Be @('    ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached')
        @(script:Get-Lines -Run $R1 -Like '*start a new run with -Fresh*') | Should -BeNullOrEmpty -Because 'a new run alone would leave it as it is while the listing warns'
        $R1.Result.WrapperExitCode | Should -Be 2 -Because 'its report is missing and its entry is kept'
        Test-Path -LiteralPath $script:State | Should -BeTrue
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        # The listing is complete again; the run the advice names.
        $Global:RdaRlListWarnings = @()
        $R2 = script:Invoke-Run -Subs @($script:A, $script:B) -Resume -RetryLimitReached
        @(script:Get-Lines -Run $R2 -Like 'Dropped from the retry list:*').Count | Should -Be 1
        @(script:Get-Lines -Run $R2 -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
        $R2.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
        $R3 = script:Invoke-Run -Subs @($script:A, $script:B)
        @(script:Get-Lines -Run $R3 -Like 'Dropped from the retry list:*') | Should -BeNullOrEmpty
        $R3.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    It 'the run the advice names collects it once the listing shows it again' {
        Set-Variable -Name RdaRlFailIds -Scope Global -Value @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        Set-Variable -Name RdaRlFailIds -Scope Global -Value @()
        Set-Variable -Name RdaRlListWarnings -Scope Global -Value @('stand-in: unable to acquire a token for part of the tenant')
        $R1 = script:Invoke-Run -Subs @($script:A, $script:B)
        $Named = @(script:Get-Lines -Run $R1 -Like '    ./Run-AllSubscriptions.ps1 *')
        $Named | Should -Be @('    ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached')
        # The listing is complete and shows Sub X again: the named run collects only it.
        Set-Variable -Name RdaRlListWarnings -Scope Global -Value @()
        $R2 = script:Invoke-Run -Subs $Subs -Resume -RetryLimitReached
        @($R2.Calls) | Should -Be @('sub-x')
        $R2.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    It '-ResumeFailedOnly while the listing warns retries nothing, exits 2 and names the run to go on with once the listing is fixed' {
        Set-Variable -Name RdaRlFailIds -Scope Global -Value @('sub-x')
        $Subs = @($script:A, $script:B, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        Set-Variable -Name RdaRlFailIds -Scope Global -Value @()
        Set-Variable -Name RdaRlListWarnings -Scope Global -Value @('stand-in: unable to acquire a token for part of the tenant')
        $R = script:Invoke-Run -Subs @($script:A, $script:B) -ResumeFailedOnly
        $R.ExitCode | Should -Be 2
        @($R.Calls) | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R -Like 'Exit code*') | Should -Be @('Exit code 2: none of the 1 subscription(s) on the retry list is in the current subscription set (see the WARNING above), so nothing was retried and the resume state is kept.')
        $R.Text[-1] | Should -Be 'Exit code 2: none of the 1 subscription(s) on the retry list is in the current subscription set (see the WARNING above), so nothing was retried and the resume state is kept.'
        @(script:Get-Lines -Run $R -Like 'WARNING: FailedAttempts list contained IDs but none are visible*') | Should -Be @("WARNING: FailedAttempts list contained IDs but none are visible in the current subscription set, so nothing is retried. When the subscription list came back with warnings or errors (printed above), fix those until 'Get-AzSubscription -TenantId t' lists the tenant without them, then run: ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached. If they are gone for good, delete the resume state files {0} in the inventory folder to drop them; that also forgets every completion and other retry entry; then run the same command without -ResumeFailedOnly: it starts a new run that collects every subscription." -f (Get-ResumeStateFileNames -Scope 't'))
        # The listing is fixed; the named run collects it.
        Set-Variable -Name RdaRlListWarnings -Scope Global -Value @()
        $R2 = script:Invoke-Run -Subs $Subs -Resume -RetryLimitReached
        @($R2.Calls) | Should -Be @('sub-x')
        $R2.Result.WrapperExitCode | Should -Be 0
    }

    It '-ResumeFailedOnly while the listing warns and leaves out both retry entries counts both in its exit line' {
        Set-Variable -Name RdaRlFailIds -Scope Global -Value @('sub-x', 'sub-y')
        $null = script:Invoke-Run -Subs @($script:A, $script:X, $script:Y)
        Set-Variable -Name RdaRlFailIds -Scope Global -Value @()
        Set-Variable -Name RdaRlListWarnings -Scope Global -Value @('stand-in: unable to acquire a token for part of the tenant')
        $R = script:Invoke-Run -Subs @($script:A) -ResumeFailedOnly
        Set-Variable -Name RdaRlListWarnings -Scope Global -Value @()
        $R.ExitCode | Should -Be 2
        @($R.Calls) | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R -Like 'Exit code*') | Should -Be @('Exit code 2: none of the 2 subscription(s) on the retry list is in the current subscription set (see the WARNING above), so nothing was retried and the resume state is kept.')
    }
}

Describe 'A retry-list entry for a subscription whose stream did not load its Az context snapshot' {
    It 'keeps the count of failed runs (0 for a new entry), is never past the limit for it, and a later failed run counts from it' {
        $When = (Get-Date).AddHours(-1).ToString('o')
        $List = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X'; LastFailedAt = $When; Reason = 'collector error'; Attempts = 2 })
        $List = Add-FailedAttempt -Existing $List -Id 'sub-x' -Name 'Sub X' -Reason 'stream did not start: Az context autosave could not be turned off' -NotCounted
        $List = Add-FailedAttempt -Existing $List -Id 'sub-y' -Name 'Sub Y' -Reason 'stream did not start: Az context import failed' -NotCounted
        $X = @($List | Where-Object { $_.Id -eq 'sub-x' })
        $Y = @($List | Where-Object { $_.Id -eq 'sub-y' })
        $X.Count | Should -Be 1
        $X[0].Attempts | Should -Be 2 -Because 'the count of failed runs is unchanged'
        $X[0].Reason | Should -Be 'stream did not start: Az context autosave could not be turned off'
        $X[0].LastFailedAt | Should -Not -Be $When
        $Y[0].Attempts | Should -Be 0 -Because 'no run has failed it'
        $X[0].NotCounted | Should -BeTrue
        $Y[0].NotCounted | Should -BeTrue
        Get-FailedAttemptCount -Entry $Y[0] | Should -Be 0

        # The same cause on and on never reaches the limit.
        foreach ($Run in 1..5) { $List = Add-FailedAttempt -Existing $List -Id 'sub-y' -Name 'Sub Y' -Reason 'stream did not start: Az context import failed' -NotCounted }
        @(Get-RetryLimitedAttempts -FailedAttempts $List).Count | Should -Be 0
        (@($List | Where-Object { $_.Id -eq 'sub-y' }))[0].Attempts | Should -Be 0

        # A failed run of the subscription itself counts from 0, and the entry
        # is no longer marked as not counted.
        $List = Add-FailedAttempt -Existing $List -Id 'sub-y' -Name 'Sub Y' -Reason 'collector error'
        (@($List | Where-Object { $_.Id -eq 'sub-y' }))[0].Attempts | Should -Be 1
        $null -eq (@($List | Where-Object { $_.Id -eq 'sub-y' }))[0].PSObject.Properties['NotCounted'] | Should -BeTrue
    }
}

Describe 'A stream that did not start on the parallel path' {
    BeforeAll {
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # The stream stopped without reaching any subscription, so no failed run
    # is counted for them, as for a snapshot it did not load; the next run uses
    # one stream, which loads no module of its own.
    It 'keeps the count when the stream could not load Az.Accounts, names that cause, and says which entries were not counted' {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { throw 'stand-in: the module cannot be loaded' }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        $Global:RdaRlFailIds = @()
        $Run = script:Invoke-Run -Subs @($script:A, $script:B) -Streams 2
        foreach ($Id in 'sub-a', 'sub-b')
        {
            $Entry = script:Get-Entry -Id $Id
            [int]$Entry.Attempts | Should -Be 0
            $Entry.Reason | Should -Be 'stream did not start: the Az.Accounts module could not be loaded'
        }
        @(script:Get-Lines -Run $Run -Like 'Not counted toward the retry limit:*') | Should -Be @("Not counted toward the retry limit: 2 (Sub A, Sub B) - the last run for these did not start their stream (it did not load the Az.Accounts module or its Az context snapshot), so that run is not counted as a failed run; each keeps its count. The next run that continues this one collects them with one stream, which needs neither: it collects in the process that signed in.")
        $Run.Result.WrapperExitCode | Should -Be 2

        # The entries are marked, so the next run uses one stream (the wrapper's
        # choice, above the parts run here; Tests/AzContextSnapshot.Tests.ps1
        # runs it), which loads no module of its own and collects both.
        @(script:Get-Entry -Id 'sub-a').NotCounted | Should -BeTrue
        $Next = script:Invoke-Run -Subs @($script:A, $script:B) -Streams 1 -Resume
        @($Next.Calls | Sort-Object -Unique) | Should -Be @('sub-a', 'sub-b')
        $Next.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    It 'keeps the count, names the import cause, and says which entries were not counted, when the stream did not load its snapshot' {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'CurrentUser'; ContextFile = 'AzureRmContext.json'; CacheFile = 'msal.cache' } }
        $Global:RdaRlFailIds = @()
        $Run = script:Invoke-Run -Subs @($script:A, $script:B) -Streams 2
        foreach ($Id in 'sub-a', 'sub-b')
        {
            $Entry = script:Get-Entry -Id $Id
            [int]$Entry.Attempts | Should -Be 0
            $Entry.Reason | Should -Be 'stream did not start: Az context autosave could not be turned off'
        }
        @(script:Get-Lines -Run $Run -Like 'Not counted toward the retry limit:*') | Should -Be @("Not counted toward the retry limit: 2 (Sub A, Sub B) - the last run for these did not start their stream (it did not load the Az.Accounts module or its Az context snapshot), so that run is not counted as a failed run; each keeps its count. The next run that continues this one collects them with one stream, which needs neither: it collects in the process that signed in.")
        $Run.Result.WrapperExitCode | Should -Be 2

        # A run whose stream starts and fails a subscription counts it, and the
        # line no longer names it.
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        $Global:RdaRlFailIds = @('sub-a')
        $Next = script:Invoke-Run -Subs @($script:A, $script:B) -Streams 2 -Resume
        [int](script:Get-Entry -Id 'sub-a').Attempts | Should -Be 1
        @(script:Get-Lines -Run $Next -Like 'Not counted toward the retry limit:*') | Should -BeNullOrEmpty
    }
}

Describe 'A resume state that lists exactly one completed subscription' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # Get-CompletedSubscriptionIds returns one id as a bare string. Joined with
    # the streams' ids, it became one text that matches no id, so the retry entry
    # of a subscription the run completed was never removed.
    It 'a new run (-Resume not in effect) that collects the subscription past the limit takes it off the retry list, and the next -Resume ends 0 (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        @((Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json).CompletedSubscriptionIds) | Should -Be @('sub-a')

        $Global:RdaRlFailIds = @()
        $Run = script:Invoke-Run -Subs $Subs -Streams $Streams
        @($Run.Calls) | Should -Contain 'sub-x'
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty -Because 'the run completed it'
        @(script:Get-Lines -Run $Run -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
        $Run.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse

        $Next = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        @(script:Get-Lines -Run $Next -Like 'Not retried:*') | Should -BeNullOrEmpty
        @($Next.Calls | Sort-Object -Unique) | Should -Be @('sub-a', 'sub-x')
        $Next.Result.WrapperExitCode | Should -Be 0
    }
}

Describe 'A subscription past the retry limit that the access check finds not readable' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    # The access check here could not finish for Sub X. One with no read role is
    # taken off the retry list by the check instead (not this case).
    It 'keeps its entry, exits 2 under -AllowPartialAccess with advice that names the access problem, and the run after access is fixed collects it (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlFailIds = @('sub-x')
        $Subs = @($script:A, $script:X)
        $null = script:Invoke-Run -Subs $Subs
        $null = script:Invoke-Run -Subs $Subs -Resume
        $null = script:Invoke-Run -Subs $Subs -Resume
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        $Global:RdaRlFailIds = @()
        $Global:RdaRlUnreadableIds = @('sub-x')
        $Global:RdaRlAllowPartialAccess = $true

        # A new run (-Resume not in effect), the other way the advice names
        # (-Fresh): the access check skips Sub X.
        $R = script:Invoke-Run -Subs $Subs -Streams $Streams
        @($R.Calls) | Should -Not -Contain 'sub-x'
        @($R.Calls) | Should -Contain 'sub-a'
        $R.ExitCode | Should -BeNullOrEmpty
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 4 -Because 'a subscription the check could not finish counts as a failed run'
        $R.Result.WrapperExitCode | Should -Be 2 -Because 'Sub X stays on the retry list and its report is missing'
        @(script:Get-Lines -Run $R -Like 'Retry Limit Reached:*') | Should -Be @('Retry Limit Reached:     1 (Sub X) - incomplete; a run that continues this one (with or without -Resume) and -ResumeFailedOnly do not collect these without -RetryLimitReached')
        @(script:Get-Lines -Run $R -Like '  Sub X was skipped by the access check*') | Should -Be @('  Sub X was skipped by the access check at the start of this run (the reason and the fix are printed there). Once the check passes for it, run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached (it keeps what the unfinished run completed; or start a new run with -Fresh), for example:')
        @(script:Get-Lines -Run $R -Like '    ./Run-AllSubscriptions.ps1 *') | Should -Be @('    ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached')
        @($R.Text | Where-Object { $_ -match 'IncludeDisabled' }) | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:State | Should -BeTrue

        # Access fixed: another new run collects it and ends clean.
        $Global:RdaRlUnreadableIds = @()
        $R2 = script:Invoke-Run -Subs $Subs -Streams $Streams
        @($R2.Calls) | Should -Contain 'sub-x'
        script:Get-Entry -Id 'sub-x' | Should -BeNullOrEmpty
        $R2.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }
}

Describe 'A subscription below the retry limit that the access check could not finish' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Import-AzContext -MockWith { }
    }
    BeforeEach { script:New-Case }

    It 'is skipped and kept on the retry list, the run ends with exit 2, and the run after the check passes collects it and ends 0 (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Subs = @($script:A, $script:B, $script:X)
        $Global:RdaRlUnreadableIds = @('sub-x')
        $R1 = script:Invoke-Run -Subs $Subs -Streams $Streams
        @($R1.Calls) | Should -Not -Contain 'sub-x'
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 1
        @($R1.Result.FailedSubscriptions) | Should -BeNullOrEmpty
        @(script:Get-Lines -Run $R1 -Like 'Retry Limit Reached:*') | Should -BeNullOrEmpty
        $R1.Result.WrapperExitCode | Should -Be 2 -Because 'Sub X is on the retry list and was not collected'
        Test-Path -LiteralPath $script:State | Should -BeTrue

        # The check passes: the run that continues this one collects Sub X and ends clean.
        $Global:RdaRlUnreadableIds = @()
        $R2 = script:Invoke-Run -Subs $Subs -Resume -Streams $Streams
        @($R2.Calls) | Should -Be @('sub-x')
        $R2.Result.WrapperExitCode | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }
}

Describe 'The Pending Retries line' {
    BeforeEach { script:New-Case }

    It 'counts only the retry-list entries below the limit' {
        $Global:RdaRlFailIds = @('sub-x', 'sub-y')
        $null = script:Invoke-Run -Subs @($script:A, $script:X, $script:Y)
        # Sub Y is left out of a subscription listing that came back with
        # warnings now, so it stays on the retry list with one failed run.
        $Global:RdaRlFailIds = @('sub-x')
        $Global:RdaRlListWarnings = @('stand-in: unable to acquire a token for part of the tenant')
        $null = script:Invoke-Run -Subs @($script:A, $script:X) -Resume
        $null = script:Invoke-Run -Subs @($script:A, $script:X) -Resume
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 3
        [int](script:Get-Entry -Id 'sub-y').Attempts | Should -Be 1

        $Global:RdaRlFailIds = @()
        $R = script:Invoke-Run -Subs @($script:A, $script:X) -Resume
        @($R.Result.FailedSubscriptions) | Should -BeNullOrEmpty
        # Sub Y is not in this run's listing, so -ResumeFailedOnly could not
        # collect it: it is not counted under Pending Retries (the run names it under
        # Not Listed, above the lines this harness runs).
        @(script:Get-Lines -Run $R -Like 'Pending Retries:*') | Should -BeNullOrEmpty
    }
}

Describe 'Get-FailedAttemptCount under Set-StrictMode' {
    It 'counts an entry without Attempts as one failed run' {
        $Count = & {
            Set-StrictMode -Version Latest
            Get-FailedAttemptCount -Entry ([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X' })
        }
        $Count | Should -Be 1
    }
}
Describe 'A subscription of which Azure Monitor finds none of its two resources (404)' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
        function script:Get-AzContext { return $null }
    }
    BeforeEach {
        script:New-Case
        $Global:RdaRlMetricsIds = @('sub-x')
        $Global:RdaRlDisks = @('disk-1', 'disk-2')
        $env:RDA_RL_METRICS_NOTFOUND = '1'
    }

    # Both disks really are deleted: the next run no longer finds them in the
    # subscription, asks for no metric of them, and the entry is cleared.
    It 'exits 3 and keeps it on the retry list, and the next run, which no longer lists the two disks, exits 0 and clears the resume state (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Subs = @($script:A, $script:B, $script:X)
        $Run1 = script:Invoke-Run -Subs $Subs -Streams $Streams

        $Run1.Result.WrapperExitCode | Should -Be 3
        @(script:Get-Lines -Run $Run1 -Like '*FAILED (metrics)*').Count | Should -Be 1
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 1
        [string](script:Get-Entry -Id 'sub-x').Reason | Should -Be 'Metrics incomplete: Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.'

        $Global:RdaRlDisks = @()
        $Run2 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume

        @($Run2.Calls) | Should -Be @('sub-x')
        $Run2.Result.WrapperExitCode | Should -Be 0
        @(script:Get-Lines -Run $Run2 -Like '*FAILED (metrics)*').Count | Should -Be 0
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    # A run that continues collects the subscription whole again, so it counts the
    # same 2 resources each time: nothing is added up over the runs.
    It 'exits 3, 3, 3 while the 404s go on, and the fourth run leaves it to the retry limit (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Subs = @($script:A, $script:B, $script:X)
        $Codes = @()
        foreach ($n in 1..3)
        {
            $Run = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume:($n -gt 1)
            $Codes += $Run.Result.WrapperExitCode
            [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be $n
            [string](script:Get-Entry -Id 'sub-x').Reason | Should -BeLike '*found none of the 2 resources it was asked for*'
        }
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume

        $Codes | Should -Be @(3, 3, 3)
        @($Run4.Calls) | Should -Not -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like 'Not retried: Sub X (sub-x) failed 3 runs in a row; last reason: Metrics incomplete*').Count | Should -Be 1
        $Run4.Result.WrapperExitCode | Should -Be 2
    }
}
Describe 'A subscription whose grouped metric requests still fail after their retries' {
    BeforeAll {
        Mock Import-Module -ParameterFilter { $Name -eq 'Az.Accounts' } -MockWith { }
        Mock Disable-AzContextAutosave -MockWith { }
        Mock Get-AzContextAutosaveSetting -MockWith { [pscustomobject]@{ Mode = 'Process'; ContextFile = 'None'; CacheFile = 'None' } }
        Mock Import-AzContext -MockWith { }
        # The metrics phase reads the current Az context once; none keeps it offline.
        function script:Get-AzContext { return $null }
    }
    BeforeEach { script:New-Case }

    # The real metrics phase runs for Sub X, and every grouped request it makes is
    # throttled on each attempt. The subscription is metrics incomplete: FAILED
    # (metrics), not the sign-in lines, the retry list and exit 3.
    It 'exits 3 and lists it as metrics incomplete, and the next run collects it, exits 0 and clears the resume state (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlMetricsIds = @('sub-x')
        $env:RDA_RL_METRICS_THROTTLE = '1'
        $Subs = @($script:A, $script:B, $script:X)
        $Run1 = script:Invoke-Run -Subs $Subs -Streams $Streams

        $Run1.Result.WrapperExitCode | Should -Be 3
        $At = [array]::IndexOf(@($Run1.Text), '=================== FAILED (metrics) ===================')
        $At | Should -BeGreaterOrEqual 0
        @($Run1.Text[($At + 1)..($At + 2)]) | Should -Be @('Metrics are incomplete for 1 subscription(s): Azure Monitor requests still failed after their retries (throttling):', '  - sub-x (sub-x)')
        @(script:Get-Lines -Run $Run1 -Like '  ./Run-AllSubscriptions.ps1 -TenantID t -Resume') | Should -Be @('  ./Run-AllSubscriptions.ps1 -TenantID t -Resume')
        @(script:Get-Lines -Run $Run1 -Like 'Metrics Auth Failures*').Count | Should -Be 0 -Because 'a throttled subscription is not a sign-in problem'
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 1
        [string](script:Get-Entry -Id 'sub-x').Reason | Should -BeLike 'Metrics incomplete: Azure Monitor requests for 1 resource(s) still failed after their retries*'

        $env:RDA_RL_METRICS_THROTTLE = ''
        $Run2 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume

        @($Run2.Calls) | Should -Contain 'sub-x'
        $Run2.Result.WrapperExitCode | Should -Be 0
        @(script:Get-Lines -Run $Run2 -Like '*FAILED (metrics)*').Count | Should -Be 0
        @(script:Get-Lines -Run $Run2 -Like 'Resume state cleared (clean run).').Count | Should -Be 1
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    # It never stops: exit 3 for three runs, and the fourth run leaves it to the
    # retry limit (Not retried, exit 2), exactly as for a failed billing download.
    It 'exits 3, 3, 3 and the fourth run leaves it to the retry limit (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Global:RdaRlMetricsIds = @('sub-x')
        $env:RDA_RL_METRICS_THROTTLE = '1'
        $Subs = @($script:A, $script:B, $script:X)
        $Codes = @()
        foreach ($n in 1..3)
        {
            $Run = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume:($n -gt 1)
            $Codes += $Run.Result.WrapperExitCode
            @(script:Get-Lines -Run $Run -Like '*FAILED (metrics)*').Count | Should -Be 1
        }
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume

        $Codes | Should -Be @(3, 3, 3)
        @($Run4.Calls) | Should -Not -Contain 'sub-x'
        @(script:Get-Lines -Run $Run4 -Like '*FAILED (metrics)*').Count | Should -Be 0
        @(script:Get-Lines -Run $Run4 -Like 'Not retried: Sub X (sub-x) failed 3 runs in a row; last reason: Metrics incomplete*').Count | Should -Be 1
        $Run4.Result.WrapperExitCode | Should -Be 2
    }

    # The way out the summary prints: the same run with -Resume
    # -RetryLimitReached collects only it, keeps the completed ones and ends
    # clean once its metrics are complete.
    It 'after three incomplete runs the printed -Resume -RetryLimitReached run collects only it and ends clean (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        Set-Variable -Name RdaRlMetricsIds -Scope Global -Value @('sub-x')
        $env:RDA_RL_METRICS_THROTTLE = '1'
        $Subs = @($script:A, $script:B, $script:X)
        foreach ($n in 1..3) { $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume:($n -gt 1) }
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        @(script:Get-Lines -Run $Run4 -Like '    ./Run-AllSubscriptions.ps1 -TenantID t -Resume -RetryLimitReached') | Should -HaveCount 1

        $env:RDA_RL_METRICS_THROTTLE = ''
        $Run5 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume -RetryLimitReached

        @($Run5.Calls) | Should -Be @('sub-x') -Because 'the completed Sub A and Sub B are kept, not collected again'
        @(script:Get-Lines -Run $Run5 -Like 'Past the retry limit, in this run''s scope (-RetryLimitReached): Sub X (sub-x) failed 3 runs in a row; last reason: Metrics incomplete*') | Should -HaveCount 1
        @(script:Get-Lines -Run $Run5 -Like 'Not retried:*') | Should -BeNullOrEmpty
        $Run5.Result.WrapperExitCode | Should -Be 0
        @(script:Get-Lines -Run $Run5 -Like 'Resume state cleared (clean run).') | Should -HaveCount 1
        Test-Path -LiteralPath $script:State | Should -BeFalse
    }

    # When the -RetryLimitReached run leaves it incomplete again, the line under
    # the run does not say a plain -Resume collects it: that run would skip it.
    It 'a -Resume -RetryLimitReached run that leaves it incomplete again names the switch for the next try (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        Set-Variable -Name RdaRlMetricsIds -Scope Global -Value @('sub-x')
        $env:RDA_RL_METRICS_THROTTLE = '1'
        $Subs = @($script:A, $script:B, $script:X)
        foreach ($n in 1..3) { $null = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume:($n -gt 1) }
        $Run4 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume -RetryLimitReached

        @($Run4.Calls) | Should -Be @('sub-x')
        [int](script:Get-Entry -Id 'sub-x').Attempts | Should -Be 4
        $Stay = @(script:Get-Lines -Run $Run4 -Like '*It stays in the retry list*')
        $Stay | Should -Not -BeNullOrEmpty
        $Stay | ForEach-Object { $_ | Should -BeLike "*It stays in the retry list, so the command this run names at its end collects 'Sub X' again (after 3 failed runs in a row, only with -RetryLimitReached)." }
        $Run5 = script:Invoke-Run -Subs $Subs -Streams $Streams -Resume
        @($Run5.Calls) | Should -Not -Contain 'sub-x' -Because 'without the switch it is left out again'
    }
}
