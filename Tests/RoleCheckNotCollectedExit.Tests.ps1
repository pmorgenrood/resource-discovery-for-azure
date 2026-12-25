# Requires -Modules Pester
# =============================================================================
# RoleCheckNotCollectedExit.Tests.ps1
#
# The exit code of a run that leaves a subscription on the retry list without
# collecting it, because of one of two causes:
#   - its role check could not finish (the call to list the role assignments
#     answered with an error after its retries), or its two answers disagree
#     (the role assignments show read access, the caller's permissions do not);
#   - the subscription listing came back with warnings and does not show it.
# And a subscription the resume state records only as skipped as not readable
# that the listing does not show: dropped from that record with a line, also
# when the listing came back with warnings.
# Each of these runs ends with exit code 2 and one reason line, and the line
# under Pending Retries names the run that collects the subscription once its
# role check passes; that line is typed to the letter here
# (Tests/Helpers/TypedAdviceLine.ps1). A subscription with no read role stays
# as the README states it: skipped, with no change of the exit code; the end
# of such a run says how many it skipped, and does not call the run clean.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1).
# This file adds four keys to the stand-in Azure of its own tool copy:
# RoleCheckErrorIds (the role assignment call answers 500), PermissionsDeniedIds
# (the caller's permissions hold no action), NoRoleIds (both answers hold none) and
# ListLeaveOutIds (the subscription listing leaves them out and writes a warning).
# With ListLeaveOutIds, ListMoreWarnings (a number) makes the listing write that
# many more warnings, each with its own text.
#
# Run with:
#   Invoke-Pester ./Tests/RoleCheckNotCollectedExit.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('RoleCheckNotCollectedExit_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    # Made-up subscription ids in the form Azure gives them, by letter.
    $script:IdOf = @{}
    $script:LetterOf = @{}
    foreach ($Letter in 'A', 'B', 'C', 'D')
    {
        $L = $Letter.ToLowerInvariant()
        $script:IdOf[$Letter] = ('{0}{0}{0}{0}{0}{0}{0}{0}-0000-4000-8000-00000000000{0}' -f $L)
        $script:LetterOf[$script:IdOf[$Letter]] = $Letter
    }
    . (Join-Path $PSScriptRoot 'Helpers/TypedAdviceLine.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/MaskedRunText.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:RoleLine = 'Exit code 2: {0} subscription(s) were not collected because their role check gave no clear answer (see Pending Retries above).'
    $script:ListLine = 'Exit code 2: {0} subscription(s) on the retry list are not in this run''s subscription listing (see Not Listed above).'
    $script:CleanLine = 'Exit code 0: clean run, no failures of any kind.'
    # The end of a run that skipped {0} subscription(s) as not readable and ends with exit code 0.
    $script:SkippedLine = 'Exit code 0: completed; {0} subscription(s) skipped as not readable (listed above).'
    $script:SkippedCleared = 'Resume state cleared (completed; {0} subscription(s) skipped as not readable).'
    $script:DroppedClean = 'Dropped from the list of subscriptions skipped as not readable: {0} is no longer visible to the signed-in identity, so no run can check it again.'
    $script:DroppedWarned = 'Dropped from the list of subscriptions skipped as not readable: {0} is not in this run''s subscription listing, and Get-AzSubscription returned warnings or errors, so the listing may be incomplete. A later run that lists it treats it as any subscription no run has collected.'
    $script:NotListedGuide = '  Not Listed only: while the subscription listing leaves them out, every run ends with exit code 2 again, so no command is named here; see Not Listed above.'
    # The words of the Not Listed line, the console's and the log's: {0} is the resume state files.
    $script:NotListedWords = 'on the retry list, but not in this run''s subscription listing, so this run could not collect them. If they are gone for good, delete the resume state files {0} in the inventory folder to drop them; that also forgets every completion and other retry entry, so the next run collects every subscription'
    $script:NotListedLog = '  Not Listed : {0} (' + ($script:NotListedWords -f '.resume-state-<key>.json and .resume-state-<key>-stream-*.json').Replace('{', '{{').Replace('}', '}}') + ')'

    # Four keys for the stand-in Azure of this file's tool, laid around the stand-in's own answers in this
    # file's copy of the stand-in module.
    Add-Content -LiteralPath (Join-Path $script:Tool.Modules 'Az.Accounts/99.0.0/Az.Accounts.psm1') -Encoding utf8 -Value @'
$RdaStandInRestMethod = ${function:Invoke-AzRestMethod}
function Invoke-AzRestMethod
{
    [CmdletBinding()] param([string]$Method = 'GET', [string]$Path, [string]$Payload)
    $Scenario = Get-RdaStandInScenario
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/roleAssignments\?')
    {
        if (@($Scenario.RoleCheckErrorIds) -contains $Matches[1])
        {
            return [pscustomobject]@{ StatusCode = 500; Content = '{"error":{"code":"InternalError","message":"stand-in: the role check cannot finish"}}'; Headers = @{} }
        }
        if (@($Scenario.NoRoleIds) -contains $Matches[1])
        {
            return [pscustomobject]@{ StatusCode = 200; Content = '{"value":[]}'; Headers = @{} }
        }
    }
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/permissions\?' -and (@($Scenario.PermissionsDeniedIds) -contains $Matches[1] -or @($Scenario.NoRoleIds) -contains $Matches[1]))
    {
        return [pscustomobject]@{ StatusCode = 200; Content = '{"value":[{"actions":[],"notActions":[]}]}'; Headers = @{} }
    }
    & $RdaStandInRestMethod @PSBoundParameters
}
$RdaStandInSubscriptions = ${function:Get-AzSubscription}
function Get-AzSubscription
{
    [CmdletBinding()] param($TenantId, $SubscriptionId)
    $Left = @((Get-RdaStandInScenario).ListLeaveOutIds | Where-Object { $_ })
    $All = @(& $RdaStandInSubscriptions @PSBoundParameters)
    if ($Left.Count -eq 0) { return $All }
    Write-Warning 'stand-in: the subscription list could not be read in full'
    for ($More = 1; $More -le [int](Get-RdaStandInScenario).ListMoreWarnings; $More++) { Write-Warning ('stand-in: warning {0} of the listing' -f $More) }
    @($All | Where-Object { $Left -notcontains $_.Id })
}
'@

    function script:New-CaseHome
    {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        return $CaseHome
    }

    # A folder where a stream's state file goes: that stream cannot save its state, so it does not collect its
    # subscription, and the run lists that subscription as failed.
    function script:New-StreamStateBlock([string]$CaseHome, [int]$Stream)
    {
        $State = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        $Block = $State -replace '\.json$', ('-stream-{0}.json' -f $Stream)
        New-Item -ItemType Directory -Path $Block -Force | Out-Null
        return $Block
    }

    # One run of the wrapper in $CaseHome. Returns what the run recorded: its exit code and lines, the
    # subscriptions whose report its new consolidated zip holds, the exit code lines of RunSummary.log in that
    # zip, and the resume state file after the run.
    function script:Invoke-Step
    {
        param([string]$CaseHome, [string[]]$Names = @('A', 'B', 'C'), [hashtable]$Scenario = @{}, [int]$Streams = 1, [string[]]$ExtraArguments = @())
        $Root = Join-Path $CaseHome 'InventoryReports'
        $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Body = @{ Tenant = $script:Tenant; Subscriptions = @($Names | ForEach-Object { [pscustomobject]@{ Id = $script:IdOf[$_]; Name = ('Sub ' + $_) } }) }
        foreach ($Key in $Scenario.Keys) { $Body[$Key] = @($Scenario[$Key] | ForEach-Object { $script:IdOf[[string]$_] }) }
        if ($Scenario.ContainsKey('ListMoreWarnings')) { $Body['ListMoreWarnings'] = [int]$Scenario['ListMoreWarnings'] }
        Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
        $OuterBefore = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 240 -ExtraArguments $ExtraArguments
        if (-not $Run.Ended) { throw 'The wrapper run did not end within 240 seconds.' }
        $Text = @($Run.Text | ForEach-Object { [string]$_ })
        # A masked run prints tokens: read its lines with the names and ids they stand for.
        if ($ExtraArguments -contains '-Obfuscate') { $Text = @(ConvertFrom-RdaMaskedRunText -Text $Text -InventoryRoot $Root -HomeFolder $CaseHome) }
        $NewOuter = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | Where-Object { $OuterBefore -notcontains $_.FullName })
        $Reports = @()
        $Log = @()
        foreach ($Outer in $NewOuter)
        {
            $Zip = [System.IO.Compression.ZipFile]::OpenRead($Outer.FullName)
            try
            {
                foreach ($Name in @($Zip.Entries | ForEach-Object { $_.FullName } | Where-Object { $_ -like 'ResourcesReport_*.zip' }))
                {
                    $Id = @($script:LetterOf.Keys | Where-Object { $Name.EndsWith($_ + '.zip', [System.StringComparison]::Ordinal) })[0]
                    $Reports += $(if ($Id) { $script:LetterOf[$Id] } else { $Name })
                }
                $Entry = $Zip.GetEntry('RunSummary.log')
                if ($null -ne $Entry)
                {
                    $Reader = [System.IO.StreamReader]::new($Entry.Open())
                    try { $Log = @($Reader.ReadToEnd().TrimStart([char]0xFEFF) -split "`r?`n") } finally { $Reader.Dispose() }
                }
            }
            finally { $Zip.Dispose() }
        }
        while ($Log.Count -gt 0 -and $Log[-1] -eq '') { $Log = @($Log | Select-Object -SkipLast 1) }
        # The exit code lines of the log: the indented lines under 'Exit code:'.
        $At = [array]::IndexOf([string[]]$Log, 'Exit code:')
        $LogExit = @(if ($At -ge 0) { for ($i = $At + 1; $i -lt $Log.Count -and $Log[$i].StartsWith('  ', [System.StringComparison]::Ordinal); $i++) { $Log[$i].Trim() } })
        $StatePath = Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant
        $State = if (Test-Path -LiteralPath $StatePath -PathType Leaf) { Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } else { $null }
        [pscustomobject]@{
            ExitCode  = $Run.ExitCode
            Text      = $Text
            Why       = ($Text -join "`n") + "`n" + [string]$Run.Error
            ExitLines = @($Text | Where-Object { $_ -cmatch '^Exit code' })
            Reports   = @($Reports | Sort-Object)
            Log       = $Log
            LogExit   = $LogExit
            StateKept = ($null -ne $State)
            RetryList = @(if ($null -ne $State) { @($State.FailedAttempts) | Where-Object { $null -ne $_ } | ForEach-Object { $script:LetterOf[[string]$_.Id] } | Sort-Object })
            NotReadable = @(if ($null -ne $State) { @($State.NotReadableSubscriptionIds) | Where-Object { $_ } | ForEach-Object { $script:LetterOf[[string]$_] } | Sort-Object })
        }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A run that leaves a subscription on the retry list because its role check could not finish' -Skip:$IsWindows {
    It 'ends with exit code 2 and the reason line in two runs in a row, and the retry the end names collects it when the check passes: <Kind>' -ForEach @(
        @{ Kind = 'the check could not finish, sequential'; Streams = 1; Names = @('A', 'B', 'C'); Key = 'RoleCheckErrorIds'; Skipped = 'B'; Others = @('A', 'C') }
        @{ Kind = 'the check could not finish, 2 streams'; Streams = 2; Names = @('A', 'B', 'C', 'D'); Key = 'RoleCheckErrorIds'; Skipped = 'B'; Others = @('A', 'C', 'D') }
        @{ Kind = 'the two answers disagree, sequential'; Streams = 1; Names = @('A', 'B', 'C'); Key = 'PermissionsDeniedIds'; Skipped = 'B'; Others = @('A', 'C') }
        @{ Kind = 'the two answers disagree, 2 streams'; Streams = 2; Names = @('A', 'B', 'C', 'D'); Key = 'PermissionsDeniedIds'; Skipped = 'B'; Others = @('A', 'C', 'D') }
    ) {
        $CaseHome = script:New-CaseHome
        $Cause = @{ $Key = @($Skipped) }
        $Line = $script:RoleLine -f 1
        # Run 1: the skipped subscription goes on the retry list; the others are collected.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -Scenario $Cause
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.ExitLines | Should -Be @($Line) -Because $R1.Why
        $R1.LogExit | Should -Be @($Line) -Because ($R1.Log -join "`n")
        @($R1.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R1.Why
        $R1.Reports | Should -Be $Others -Because $R1.Why
        $R1.RetryList | Should -Be @($Skipped) -Because $R1.Why
        # Run 2, the same command: it continues run 1, skips the subscription again and ends 2 again.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -Scenario $Cause
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @($Line) -Because $R2.Why
        $R2.LogExit | Should -Be @($Line) -Because ($R2.Log -join "`n")
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        $R2.RetryList | Should -Be @($Skipped) -Because $R2.Why

        # The check passes. The run the end names, typed to the letter, collects what is left and ends clean.
        $Way = @($R2.Text | Where-Object { $_ -notlike ' *' -and $_ -like '* to retry them*' })
        $Way.Count | Should -Be 1 -Because $R2.Why
        $Typed = @(Get-RdaTypedAdviceArguments -Line $Way[0] -Arguments @())
        $Typed | Should -Be @('-Resume') -Because $Way[0]
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -ExtraArguments $Typed
        $R3.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $Way[0], $R3.Why)
        $R3.ExitLines | Should -Be @($script:CleanLine) -Because $R3.Why
        $R3.Reports | Should -Be $Names -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'names under Pending Retries a command that, typed to the letter, collects it once the check passes, in a run started with <Mode>' -ForEach @(
        @{ Mode = '-Resume'; Arguments = @('-Resume') }
        @{ Mode = '-ResumeFailedOnly'; Arguments = @('-ResumeFailedOnly') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Arguments = @('-ResumeFailedOnly', '-Resume') }
        @{ Mode = '-Fresh'; Arguments = @('-Fresh') }
    ) {
        # Run 1: a collector reads only part of the rows of Sub A and of Sub B, so both go on the retry
        # list; Sub C completes.
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ CollectorIncompleteIds = @('A', 'B') }
        $R1.RetryList | Should -Be @('A', 'B') -Because $R1.Why
        # Run 2, the run under test: the role check of Sub A cannot finish, so the run skips it.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('A') } -ExtraArguments $Arguments
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Contain ($script:RoleLine -f 1) -Because $R2.Why
        $R2.RetryList | Should -Be @('A') -Because $R2.Why
        $Fix = @($R2.Text | Where-Object { $_ -like '  To retry them: *' })
        $Fix.Count | Should -Be 1 -Because $R2.Why
        $Way = @($R2.Text | Where-Object { $_ -notlike ' *' -and $_ -like '* to retry them*' })
        $Way.Count | Should -Be 1 -Because $R2.Why
        $Typed = @(Get-RdaTypedAdviceArguments -Line $Way[0] -Arguments $Arguments)
        $Typed | Should -Be @('-Resume') -Because $Way[0]
        @(Get-RdaTypedAdviceArguments -Line $Fix[0] -Arguments $Arguments) | Should -Be $Typed -Because 'the fix names the command the advice names'

        # Run 3: the check passes. The typed command collects Sub A and puts every report into one zip.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R3.ExitCode | Should -Be 0 -Because ("typed [{0}] from: {1}`n{2}" -f ($Typed -join ' '), $Way[0], $R3.Why)
        $R3.Reports | Should -Be @('A', 'B', 'C') -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'names no reason that points to Pending Retries when the run ends with a failed subscription instead: Subscriptions Failed takes the place of that list' {
        # Stream 1 holds Sub B and cannot save its state, so Sub B is listed as failed; the role check of Sub C
        # cannot finish, so Sub C is skipped and put on the retry list.
        $CaseHome = script:New-CaseHome
        $Names = @('A', 'B', 'C', 'D')
        $null = script:New-StreamStateBlock -CaseHome $CaseHome -Stream 1
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams 2 -Scenario @{ RoleCheckErrorIds = @('C') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Subscriptions Failed:    1 (Sub B *' }).Count | Should -Be 1 -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'Pending Retries:*' }) | Should -BeNullOrEmpty -Because $R1.Why
        @($R1.ExitLines | Where-Object { $_ -match 'role check' }) | Should -BeNullOrEmpty -Because $R1.Why
        @($R1.LogExit | Where-Object { $_ -match 'role check' }) | Should -BeNullOrEmpty -Because ($R1.Log -join "`n")
    }

    It 'names the same line in the log of a -Obfuscate run, with no name or id of a subscription, and the offline mask reads the plain log of the run' {
        $CaseHome = script:New-CaseHome
        $Cause = @{ RoleCheckErrorIds = @('B') }
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario $Cause -ExtraArguments '-Obfuscate'
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.ExitLines | Should -Be @(($script:RoleLine -f 1)) -Because $R1.Why
        $R1.LogExit | Should -Be @(($script:RoleLine -f 1)) -Because ($R1.Log -join "`n")
        $R1.Log.Count | Should -BeGreaterThan 10 -Because 'the zip of the run holds its RunSummary.log'
        $LogText = $R1.Log -join "`n"
        $LogText | Should -Not -Match 'Sub [A-D]\b' -Because $LogText
        foreach ($Id in $script:IdOf.Values) { $LogText.Contains($Id) | Should -BeFalse -Because $LogText }

        # A plain run: the offline mask reads its log and writes the log of a masked run, with the same line.
        $Plain = script:New-CaseHome
        $P1 = script:Invoke-Step -CaseHome $Plain -Scenario $Cause
        $P1.ExitCode | Should -Be 2 -Because $P1.Why
        $Read = ConvertFrom-RdaRunSummaryText -Lines $P1.Log
        $LogArguments = $Read.Arguments
        $Masked = @(Get-RunSummaryLogContent @LogArguments -Obfuscated)
        $Masked | Should -Contain ('  ' + ($script:RoleLine -f 1)) -Because ($Masked -join "`n")
        $MaskedText = $Masked -join "`n"
        $MaskedText | Should -Not -Match 'Sub [A-D]\b' -Because $MaskedText
        foreach ($Id in $script:IdOf.Values) { $MaskedText.Contains($Id) | Should -BeFalse -Because $MaskedText }
    }

    It 'keeps a subscription with no read role as it is: skipped, exit code 0, no state kept; the end of the run says how many it skipped and does not call the run clean, on the console and in the log of its zip, which the offline mask reads' {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B') }
        $R1.ExitCode | Should -Be 0 -Because $R1.Why
        $R1.ExitLines | Should -Be @(($script:SkippedLine -f 1)) -Because $R1.Why
        $R1.LogExit | Should -Be @(($script:SkippedLine -f 1)) -Because ($R1.Log -join "`n")
        $R1.Text | Should -Contain ($script:SkippedCleared -f 1) -Because $R1.Why
        @($R1.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R1.Why
        # The list the exit code line points to comes before it.
        $ListAt = [array]::IndexOf([string[]]$R1.Text, 'Subscriptions skipped (not readable by the signed-in identity): 1 - they are not in this report:')
        $ListAt | Should -BeGreaterThan 0 -Because $R1.Why
        $R1.Text[$ListAt + 1] | Should -BeLike '  - Sub B (*' -Because $R1.Why
        [array]::IndexOf([string[]]$R1.Text, ($script:SkippedLine -f 1)) | Should -BeGreaterThan $ListAt -Because $R1.Why
        $R1.Reports | Should -Be @('A', 'C') -Because $R1.Why
        $R1.StateKept | Should -BeFalse -Because $R1.Why
        # The offline mask reads the log of this plain run and writes the log of a masked run with the same line.
        $Read = ConvertFrom-RdaRunSummaryText -Lines $R1.Log
        $LogArguments = $Read.Arguments
        $Masked = @(Get-RunSummaryLogContent @LogArguments -Obfuscated)
        $Masked | Should -Contain ('  ' + ($script:SkippedLine -f 1)) -Because ($Masked -join "`n")
        $MaskedText = $Masked -join "`n"
        $MaskedText | Should -Not -Match 'Sub [A-D]\b' -Because $MaskedText
        foreach ($Id in $script:IdOf.Values) { $MaskedText.Contains($Id) | Should -BeFalse -Because $MaskedText }
    }

    It 'names under Pending Retries, with its fix, only the subscriptions that line counts, and one past the retry limit under its own exit line alone' {
        $CaseHome = script:New-CaseHome
        # Runs 1 and 2: the role check of Sub B cannot finish. Run 3: Sub D is new, and its check cannot finish either.
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('B') }
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('B') }
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C', 'D' -Scenario @{ RoleCheckErrorIds = @('B', 'D') }
        # Run 3 is the third in a row for Sub B, the first for Sub D.
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.ExitLines | Should -Be @('Exit code 2: a subscription past the retry limit was not collected (see Retry Limit Reached).', ($script:RoleLine -f 1)) -Because $R3.Why
        $At = [array]::IndexOf([string[]]@($R3.Text | ForEach-Object { if ($_ -like 'Pending Retries:*') { 'Pending Retries:' } else { $_ } }), 'Pending Retries:')
        $At | Should -BeGreaterOrEqual 0 -Because $R3.Why
        $Block = @(for ($i = $At + 1; $i -lt $R3.Text.Count -and $R3.Text[$i].StartsWith(' '); $i++) { $R3.Text[$i] })
        $Block | Should -Contain '  1 of them were skipped by this run''s role check:' -Because $R3.Why
        @($Block | Where-Object { $_ -like ('    - Sub D ({0}) - *' -f $script:IdOf['D']) }).Count | Should -Be 1 -Because $R3.Why
        @($Block | Where-Object { $_ -like '    - Sub B (*' }) | Should -BeNullOrEmpty -Because $R3.Why
    }

    It 'prints the two lines of Pending Retries for a role check only when an entry that block counts was skipped so, and names the command of Retry Limit Reached for one past the limit' {
        $CaseHome = script:New-CaseHome
        # Runs 1 to 3: the role check of Sub C cannot finish, so it fails 3 runs in a row.
        foreach ($N in 1, 2, 3) { $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('C') } }
        # Run 4: Sub C is past the limit and its check still cannot finish; Sub D is new and its collection is incomplete.
        $R4 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C', 'D' -Scenario @{ RoleCheckErrorIds = @('C'); CollectorIncompleteIds = @('D') } -ExtraArguments '-Resume', '-RetryLimitReached'
        @($R4.Text | Where-Object { $_ -like 'Pending Retries:*' }).Count | Should -Be 1 -Because $R4.Why
        @($R4.Text | Where-Object { $_ -like 'Retry Limit Reached:*' }).Count | Should -Be 1 -Because $R4.Why
        @($R4.Text | Where-Object { $_ -eq 'Run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to retry them.' }) | Should -BeNullOrEmpty -Because $R4.Why
        @($R4.Text | Where-Object { $_ -like 'Until their role check passes*' }) | Should -BeNullOrEmpty -Because $R4.Why
        $R4.Text | Should -Contain 'Re-run with -ResumeFailedOnly to retry them.' -Because $R4.Why
        $R4.Text | Should -Contain '  To include them, fix the access as the start of the run says, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume and -RetryLimitReached.' -Because $R4.Why
    }
}

Describe 'A run that keeps a retry-list entry its subscription listing does not show' -Skip:$IsWindows {
    It 'ends with exit code 2 and the reason line while the listing warns, and the run that continues it collects the subscription once the listing shows it: <Kind>' -ForEach @(
        @{ Kind = 'sequential'; Streams = 1; Names = @('A', 'B', 'C') }
        @{ Kind = 'with 2 streams'; Streams = 2; Names = @('A', 'B', 'C', 'D') }
    ) {
        $CaseHome = script:New-CaseHome
        $Last = $Names[-1]
        # Run 1: the network stops the run on the last subscription; its report is kept and it is on the retry list.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -Scenario @{ NetDownAfterZipIds = @($Last); NoGapIds = @($Last) }
        $R1.RetryList | Should -Be @($Last) -Because $R1.Why
        # Runs 2 and 3: the listing warns and leaves it out. The entry stays and each run ends 2.
        $Left = @{ ListLeaveOutIds = @($Last) }
        foreach ($N in 2, 3)
        {
            $R = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -Scenario $Left
            $R.ExitCode | Should -Be 2 -Because ("run {0}`n{1}" -f $N, $R.Why)
            @($R.Text | Where-Object { $_ -like 'Not Listed:*' }).Count | Should -Be 1 -Because $R.Why
            $R.ExitLines | Should -Be @(($script:ListLine -f 1)) -Because $R.Why
            $R.LogExit | Should -Be @(($script:ListLine -f 1)) -Because ($R.Log -join "`n")
            @($R.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R.Why
            $R.RetryList | Should -Be @($Last) -Because $R.Why
        }
        # The listing shows it again: the run that continues the unfinished run collects it and ends clean.
        $R4 = script:Invoke-Step -CaseHome $CaseHome -Names $Names -Streams $Streams -ExtraArguments '-Resume'
        $R4.ExitCode | Should -Be 0 -Because $R4.Why
        $R4.ExitLines | Should -Be @($script:CleanLine) -Because $R4.Why
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }

    It 'ends with exit code 2 with -Obfuscate too, and the log of its zip holds the same line and no name or id of a subscription' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') } -ExtraArguments '-Obfuscate'
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('C') } -ExtraArguments '-Obfuscate'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @(($script:ListLine -f 1)) -Because $R2.Why
        $R2.LogExit | Should -Be @(($script:ListLine -f 1)) -Because ($R2.Log -join "`n")
        $LogText = $R2.Log -join "`n"
        $LogText | Should -Not -Match 'Sub [A-D]\b' -Because $LogText
        foreach ($Id in $script:IdOf.Values) { $LogText.Contains($Id) | Should -BeFalse -Because $LogText }
        # The log holds the Not Listed part the exit line points to, with no name or id under -Obfuscate.
        $R2.Log | Should -Contain ($script:NotListedLog -f 1) -Because $LogText
        $R2.Log | Should -Not -Contain 'Not Listed (detail):' -Because $LogText
        # The listing shows it again: the run that continues the unfinished run collects it and ends clean.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-Resume', '-Obfuscate'
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'writes a log the offline mask reads: the masked log holds the same line and no name or id of a subscription' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('C') }
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $Read = ConvertFrom-RdaRunSummaryText -Lines $R2.Log
        $LogArguments = $Read.Arguments
        $Masked = @(Get-RunSummaryLogContent @LogArguments -Obfuscated)
        $Masked | Should -Contain ('  ' + ($script:ListLine -f 1)) -Because ($Masked -join "`n")
        $Masked | Should -Contain ($script:NotListedLog -f 1) -Because ($Masked -join "`n")
        $Masked | Should -Not -Contain 'Not Listed (detail):' -Because ($Masked -join "`n")
        # A plain log whose Not Listed list is cut off is refused, as for the other lists.
        { ConvertFrom-RdaRunSummaryText -Lines @($R2.Log | Where-Object { $_ -cne 'Not Listed (detail):' -and $_ -notlike '  - Sub C (*' }) } | Should -Throw -ExpectedMessage '*a detail list holds fewer entries than its count*'
        # And the other way round: a Not Listed list with no count line.
        { ConvertFrom-RdaRunSummaryText -Lines @($R2.Log | Where-Object { $_ -cne ($script:NotListedLog -f 1) }) } | Should -Throw -ExpectedMessage '*a detail list has no count line*'
        $MaskedText = $Masked -join "`n"
        $MaskedText | Should -Not -Match 'Sub [A-D]\b' -Because $MaskedText
        foreach ($Id in $script:IdOf.Values) { $MaskedText.Contains($Id) | Should -BeFalse -Because $MaskedText }
    }

    It 'writes in the log of its zip the Not Listed part its exit line points to: the count and the way out in the console''s words, then each name with its id' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('C') }
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $LogText = $R2.Log -join "`n"
        # The console line, and the log's line in the same words with the state files named by their pattern.
        $Files = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        $Key = ([System.IO.Path]::GetFileName($Files) -replace '^\.resume-state-(.+)\.json$', '$1')
        @($R2.Text | Where-Object { $_ -like ('Not Listed:*1 (Sub C ({0})) - {1}.' -f $script:IdOf['C'], ($script:NotListedWords -f ('.resume-state-{0}.json and .resume-state-{0}-stream-*.json' -f $Key))) }).Count | Should -Be 1 -Because $R2.Why
        $Count = [array]::IndexOf([string[]]$R2.Log, ($script:NotListedLog -f 1))
        $Count | Should -BeGreaterOrEqual 0 -Because $LogText
        $Count | Should -BeLessThan ([array]::IndexOf([string[]]$R2.Log, 'Exit code:')) -Because 'the exit line points to it above'
        $LogText.Contains($Key) | Should -BeFalse -Because 'the log does not record the target'
        $Detail = [array]::IndexOf([string[]]$R2.Log, 'Not Listed (detail):')
        $Detail | Should -BeGreaterThan 0 -Because $LogText
        $R2.Log[$Detail + 1] | Should -Be ('  - Sub C ({0})' -f $script:IdOf['C']) -Because $LogText
    }

    It 'names a subscription past the retry limit that the listing leaves out under one exit line, the listing''s' {
        $CaseHome = script:New-CaseHome
        # Runs 1 to 3: the role check of Sub C cannot finish, so it fails 3 runs in a row.
        foreach ($N in 1, 2, 3) { $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('C') } }
        $R4 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('C') }
        $R4.ExitCode | Should -Be 2 -Because $R4.Why
        @($R4.Text | Where-Object { $_ -like 'Not Listed:*' }).Count | Should -Be 1 -Because $R4.Why
        $R4.ExitLines | Should -Be @(($script:ListLine -f 1)) -Because $R4.Why
        $R4.LogExit | Should -Be @(($script:ListLine -f 1)) -Because ($R4.Log -join "`n")
    }

    It 'names no command in the guide of its log while the Not Listed entry is the only open item, and the offline mask reads that log' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('C') }
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $LogText = $R2.Log -join "`n"
        $At = [array]::IndexOf([string[]]$R2.Log, 'Which flag to use (this run is not complete):')
        $At | Should -BeGreaterThan 0 -Because $LogText
        $R2.Log[$At + 1] | Should -Be $script:NotListedGuide -Because $LogText
        $R2.Log[$At + 2] | Should -Be '' -Because $LogText
        $LogText | Should -Not -Match '\./Run-AllSubscriptions\.ps1' -Because $LogText
        $Read = ConvertFrom-RdaRunSummaryText -Lines $R2.Log
        $LogArguments = $Read.Arguments
        $Masked = @(Get-RunSummaryLogContent @LogArguments -Obfuscated)
        $Masked | Should -Contain $script:NotListedGuide -Because ($Masked -join "`n")
        ($Masked -join "`n") | Should -Not -Match '\./Run-AllSubscriptions\.ps1' -Because ($Masked -join "`n")
        # When a run that continues this one is not safe, the guide names the new run, as for any open item.
        $FreshGuide = @(Get-RunSummaryLogContent @LogArguments -FreshOnly)
        @($FreshGuide | Where-Object { $_ -like '  Start over: ./Run-AllSubscriptions.ps1 * -Fresh (collects everything this run covers again: *' }).Count | Should -Be 1 -Because ($FreshGuide -join "`n")
        $FreshGuide | Should -Not -Contain $script:NotListedGuide -Because ($FreshGuide -join "`n")
        # An exit line no run writes is refused.
        $NoSuchLine = '  Exit code 2: 1 subscription(s) skipped earlier as not readable are not in this run''s subscription listing, so this run could not check them (see the start of the run).'
        { ConvertFrom-RdaRunSummaryText -Lines @($R2.Log | ForEach-Object { if ($_ -ceq ('  ' + ($script:ListLine -f 1))) { $NoSuchLine } else { $_ } }) } | Should -Throw -ExpectedMessage '*the exit code section of the run summary is not as the run writes it*'
    }
}

Describe 'A run whose resume state records a subscription skipped as not readable that its listing does not show' -Skip:$IsWindows {
    It 'drops it from that record with a line when the listing is clean: <Kind>' -ForEach @(
        @{ Kind = 'sequential'; Streams = 1 }
        @{ Kind = 'with 2 streams'; Streams = 2 }
    ) {
        $CaseHome = script:New-CaseHome
        # Run 1: Sub B has no read role (skipped); the role check of Sub C cannot finish, so the state is kept.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -Scenario @{ NoRoleIds = @('B'); RoleCheckErrorIds = @('C') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.StateKept | Should -BeTrue -Because $R1.Why
        # Run 2: the listing is clean and no longer shows Sub B.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -Names 'A', 'C'
        $R2.Text | Should -Contain ($script:DroppedClean -f $script:IdOf['B']) -Because $R2.Why
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:CleanLine) -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'drops it with a line that says so when the listing warns and leaves it out: the run ends as it does without it, the next runs do too, and a run that lists it again collects it: <Kind>' -ForEach @(
        @{ Kind = 'sequential'; Streams = 1 }
        @{ Kind = 'with 2 streams'; Streams = 2 }
    ) {
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -Scenario @{ NoRoleIds = @('B'); RoleCheckErrorIds = @('C') }
        $R1.StateKept | Should -BeTrue -Because $R1.Why
        $R1.NotReadable | Should -Be @('B', 'C') -Because $R1.Why
        # Run 2: the listing warns and leaves Sub B out; the check of Sub C passes now.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -Scenario @{ ListLeaveOutIds = @('B') }
        $R2.Text | Should -Contain ($script:DroppedWarned -f $script:IdOf['B']) -Because $R2.Why
        # The warnings of the listing follow the line, once.
        $At = [array]::IndexOf([string[]]$R2.Text, ($script:DroppedWarned -f $script:IdOf['B']))
        $R2.Text[$At + 1] | Should -Be '  - stand-in: the subscription list could not be read in full' -Because $R2.Why
        @($R2.Text | Where-Object { $_ -eq '  - stand-in: the subscription list could not be read in full' }).Count | Should -Be 1 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Kept on the list of subscriptions skipped as not readable*' }) | Should -BeNullOrEmpty -Because $R2.Why
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:CleanLine) -Because $R2.Why
        $R2.LogExit | Should -Be @($script:CleanLine) -Because ($R2.Log -join "`n")
        $R2.StateKept | Should -BeFalse -Because $R2.Why
        # Runs 3 and 4: the listing still warns and leaves it out. Each ends clean and says nothing of it.
        foreach ($Given in @(), @('-Resume'))
        {
            $R = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams -Scenario @{ ListLeaveOutIds = @('B') } -ExtraArguments $Given
            $R.ExitCode | Should -Be 0 -Because $R.Why
            $R.ExitLines | Should -Be @($script:CleanLine) -Because $R.Why
            @($R.Text | Where-Object { $_ -like '*skipped as not readable*' }) | Should -BeNullOrEmpty -Because $R.Why
            $R.StateKept | Should -BeFalse -Because $R.Why
        }
        # Run 5: the listing is whole and Sub B has the role: the run collects it as any subscription.
        $R5 = script:Invoke-Step -CaseHome $CaseHome -Streams $Streams
        $R5.ExitCode | Should -Be 0 -Because $R5.Why
        $R5.Reports | Should -Contain 'B' -Because $R5.Why
        $R5.StateKept | Should -BeFalse -Because $R5.Why
    }

    It 'takes it off the record in the saved state while the state is kept for another subscription, and leaves one that is still on the retry list' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B'); RoleCheckErrorIds = @('C') }
        # Run 2: a clean listing without Sub B; the role check of Sub C still cannot finish.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'C' -Scenario @{ RoleCheckErrorIds = @('C') }
        $R2.Text | Should -Contain ($script:DroppedClean -f $script:IdOf['B']) -Because $R2.Why
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        $R2.RetryList | Should -Be @('C') -Because $R2.Why
        $R2.NotReadable | Should -Be @('C') -Because 'the state on disk holds the record without Sub B'
        # Run 3: the listing warns and leaves Sub C out. Its retry entry is kept, so it stays on the record too.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'C' -Scenario @{ ListLeaveOutIds = @('C') }
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.ExitLines | Should -Be @(($script:ListLine -f 1)) -Because $R3.Why
        @($R3.Text | Where-Object { $_ -like 'Dropped from the list of subscriptions skipped as not readable*' }) | Should -BeNullOrEmpty -Because $R3.Why
        $R3.RetryList | Should -Be @('C') -Because $R3.Why
        $R3.NotReadable | Should -Be @('C') -Because $R3.Why
    }

    It 'drops one that is on the retry list too from both in one run, once a clean listing no longer shows it' {
        $CaseHome = script:New-CaseHome
        # Run 1: the role check of Sub C cannot finish: it is on the retry list and on the record.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('C') }
        $R1.RetryList | Should -Be @('C') -Because $R1.Why
        $R1.NotReadable | Should -Be @('C') -Because $R1.Why
        # Run 2: a clean listing without Sub C.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B'
        @($R2.Text | Where-Object { $_ -like ('Dropped from the retry list: Sub C ({0}) is no longer visible*' -f $script:IdOf['C']) }).Count | Should -Be 1 -Because $R2.Why
        $R2.Text | Should -Contain ($script:DroppedClean -f $script:IdOf['C']) -Because $R2.Why
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
    }

    It 'prints at most five of the listing''s warnings under the line of a warned drop, and then how many more there are' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B'); RoleCheckErrorIds = @('C') }
        # Run 2: the listing leaves Sub B out and writes eight warnings: its own and seven more.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('B'); ListMoreWarnings = 7 }
        $At = [array]::IndexOf([string[]]$R2.Text, ($script:DroppedWarned -f $script:IdOf['B']))
        $At | Should -BeGreaterThan 0 -Because $R2.Why
        @($R2.Text[($At + 1)..($At + 6)]) | Should -Be @(
            '  - stand-in: the subscription list could not be read in full'
            '  - stand-in: warning 1 of the listing'
            '  - stand-in: warning 2 of the listing'
            '  - stand-in: warning 3 of the listing'
            '  - stand-in: warning 4 of the listing'
            '  - ... and 3 more'
        ) -Because $R2.Why
        $R2.Text[$At + 7] | Should -Not -BeLike '  - *' -Because $R2.Why
    }

    It 'prints the listing''s warnings once when the same listing keeps a retry entry and drops a subscription from the record' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B'); RoleCheckErrorIds = @('C') }
        # Run 2: the listing warns and leaves out Sub B (on the record only) and Sub C (on the retry list).
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('B', 'C') }
        $Kept = @(0..($R2.Text.Count - 1) | Where-Object { $R2.Text[$_] -like 'Kept on the retry list: 1 subscription(s) not in the subscription list (Sub C (*' })
        $Kept.Count | Should -Be 1 -Because $R2.Why
        $R2.Text[$Kept[0] + 1] | Should -Be '  - stand-in: the subscription list could not be read in full' -Because $R2.Why
        $At = [array]::IndexOf([string[]]$R2.Text, ($script:DroppedWarned -f $script:IdOf['B']))
        $At | Should -BeGreaterThan $Kept[0] -Because $R2.Why
        $R2.Text[$At + 1] | Should -Not -BeLike '  - *' -Because 'the line of the kept entry printed them'
        @($R2.Text | Where-Object { $_ -eq '  - stand-in: the subscription list could not be read in full' }).Count | Should -Be 1 -Because $R2.Why
    }

    It 'drops it under a warning also while the state is kept for a retry entry, and a -ResumeFailedOnly run that lists it again names it as not collected' {
        $CaseHome = script:New-CaseHome
        # Run 1: the collection of Sub A is not complete (on the retry list); Sub B has no read role (on the record).
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ CollectorIncompleteIds = @('A'); NoRoleIds = @('B') }
        $R1.RetryList | Should -Be @('A') -Because $R1.Why
        $R1.NotReadable | Should -Be @('B') -Because $R1.Why
        # Run 2, -ResumeFailedOnly: the listing warns and leaves Sub B out; Sub A is not complete again.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ CollectorIncompleteIds = @('A'); ListLeaveOutIds = @('B') } -ExtraArguments '-ResumeFailedOnly'
        $R2.Text | Should -Contain ($script:DroppedWarned -f $script:IdOf['B']) -Because $R2.Why
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        $R2.RetryList | Should -Be @('A') -Because $R2.Why
        $R2.NotReadable | Should -BeNullOrEmpty -Because 'the state on disk holds the record without Sub B'
        # Run 3, -ResumeFailedOnly: the listing is whole and Sub B still has no read role. It is on no list and on
        # no record now, so this run does not check it: it names it under Not Collected and ends with exit code 2.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B') } -ExtraArguments '-ResumeFailedOnly'
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.Text | Should -Contain 'Not Collected:           1 (Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R3.Why
    }

    It 'under -Obfuscate writes a log with no name or id of a subscription and the exit code line of a clean run' {
        $Obf = script:New-CaseHome
        $null = script:Invoke-Step -CaseHome $Obf -Scenario @{ NoRoleIds = @('B'); RoleCheckErrorIds = @('C') } -ExtraArguments '-Obfuscate'
        $O2 = script:Invoke-Step -CaseHome $Obf -Scenario @{ ListLeaveOutIds = @('B') } -ExtraArguments '-Obfuscate'
        $O2.ExitCode | Should -Be 0 -Because $O2.Why
        $O2.LogExit | Should -Be @($script:CleanLine) -Because ($O2.Log -join "`n")
        # The console prints the line of the warned drop with the id, as a plain run does, then the warnings.
        $At = [array]::IndexOf([string[]]$O2.Text, ($script:DroppedWarned -f $script:IdOf['B']))
        $At | Should -BeGreaterThan 0 -Because $O2.Why
        $O2.Text[$At + 1] | Should -Be '  - stand-in: the subscription list could not be read in full' -Because $O2.Why
        $LogText = $O2.Log -join "`n"
        $LogText | Should -Not -Match 'Sub [A-D]\b' -Because $LogText
        foreach ($Id in $script:IdOf.Values) { $LogText.Contains($Id) | Should -BeFalse -Because $LogText }
    }
}

Describe 'The way out a -ResumeFailedOnly run names for a retry entry its subscription listing does not show' -Skip:$IsWindows {
    It 'works as the line says it, while the listing still warns: <Kind>' -ForEach @(
        @{ Kind = 'the WARNING of a run whose retry list holds no listed subscription'; First = @{ NetDownAfterZipIds = @('C'); NoGapIds = @('C') }; List = @('C'); Like = 'WARNING: FailedAttempts list contained IDs but none are visible*'; Log = $false }
        @{ Kind = 'the Not Listed line at the end of a run that retried the rest of its list'; First = @{ CollectorIncompleteIds = @('A', 'C') }; List = @('A', 'C'); Like = 'Not Listed:*'; Log = $true }
    ) {
        $Tail = '; that also forgets every completion and other retry entry; then run the same command without -ResumeFailedOnly: it starts a new run that collects every subscription'
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario $First
        $R1.RetryList | Should -Be $List -Because $R1.Why
        # Run 2, -ResumeFailedOnly: the listing warns and leaves Sub C out.
        $Left = @{ ListLeaveOutIds = @('C') }
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario $Left -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.RetryList | Should -Be @('C') -Because $R2.Why
        $Said = @($R2.Text | Where-Object { $_ -like $Like })
        $Said.Count | Should -Be 1 -Because $R2.Why
        $Said[0].EndsWith(($Tail + '.'), [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Said[0]
        if ($Log)
        {
            # The log of its zip says the same, and the offline mask reads that log.
            @($R2.Log | Where-Object { $_ -like '  Not Listed : 1 (*' -and $_.EndsWith(($Tail + ')'), [System.StringComparison]::Ordinal) }).Count | Should -Be 1 -Because ($R2.Log -join "`n")
            { ConvertFrom-RdaRunSummaryText -Lines $R2.Log } | Should -Not -Throw
        }
        # The delete, by the names the line gives.
        $Said[0] -match 'delete the resume state files (?<Names>.+?) in the inventory folder' | Should -BeTrue -Because $Said[0]
        $Root = Join-Path $CaseHome 'InventoryReports'
        foreach ($Pattern in ($Matches['Names'] -split ' and ')) { Get-ChildItem -LiteralPath $Root -Force -File | Where-Object { $_.Name -like $Pattern } | Remove-Item -Force }
        @(Get-ChildItem -LiteralPath $Root -Force -File | Where-Object { $_.Name -like '.resume-state-*' }).Count | Should -Be 0 -Because 'the names it gives are the names of the files'
        # The same command again stops before any work and names the run without the switch.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Scenario $Left -ExtraArguments '-ResumeFailedOnly'
        $R3.ExitCode | Should -Be 1 -Because $R3.Why
        $R3.Text | Should -Contain '  Next: run the same command without -ResumeFailedOnly. It starts a new run that collects every subscription.' -Because $R3.Why
        # That run is a new run: it collects every subscription the listing shows and ends clean.
        $R4 = script:Invoke-Step -CaseHome $CaseHome -Scenario $Left
        $R4.ExitCode | Should -Be 0 -Because $R4.Why
        $R4.ExitLines | Should -Be @($script:CleanLine) -Because $R4.Why
        $R4.Reports | Should -Be @('A', 'B') -Because $R4.Why
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }

    It 'names the next run in the Not Listed line of a run that is no -ResumeFailedOnly run, on the console and in the log of its zip: <Kind>' -ForEach @(
        @{ Kind = 'no switch'; Given = @() }
        @{ Kind = 'the switch given with the value false, which the log reads'; Given = @('-ResumeFailedOnly:$false') }
    ) {
        $Tail = '; that also forgets every completion and other retry entry, so the next run collects every subscription'
        $CaseHome = script:New-CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ CollectorIncompleteIds = @('A', 'C') }
        $R1.RetryList | Should -Be @('A', 'C') -Because $R1.Why
        # Run 2 continues the run: the listing warns and leaves Sub C out, Sub A is collected.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ ListLeaveOutIds = @('C') } -ExtraArguments $Given
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.RetryList | Should -Be @('C') -Because $R2.Why
        $Said = @($R2.Text | Where-Object { $_ -like 'Not Listed:*' })
        $Said.Count | Should -Be 1 -Because $R2.Why
        $Said[0].EndsWith(($Tail + '.'), [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Said[0]
        @($R2.Log | Where-Object { $_ -like '  Not Listed : 1 (*' -and $_.EndsWith(($Tail + ')'), [System.StringComparison]::Ordinal) }).Count | Should -Be 1 -Because ($R2.Log -join "`n")
        @(@($R2.Text) + @($R2.Log) | Where-Object { $_ -like '*then run the same command without -ResumeFailedOnly: it starts a new run*' }) | Should -BeNullOrEmpty -Because 'this run is not a -ResumeFailedOnly run'
    }
}
