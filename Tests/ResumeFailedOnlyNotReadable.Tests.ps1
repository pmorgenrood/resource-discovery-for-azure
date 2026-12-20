# Requires -Modules Pester
# =============================================================================
# ResumeFailedOnlyNotReadable.Tests.ps1
#
# A -ResumeFailedOnly run after a run whose up-front role check skipped a
# subscription with no read role. That subscription is on no retry list, so
# the -ResumeFailedOnly run checks its role again:
#   - readable now: it is not collected by this run (this mode collects only
#     the retry list), so the run names it under Not Collected, keeps the state
#     and ends with exit code 2, and the command it names collects it;
#   - still not readable: it is skipped and named, in a block of its own under
#     the lines of the check and in the list at the end of the run, with
#     no change of the exit code, and the line says to run the same command
#     without -Fresh or -ResumeFailedOnly, with -Resume, once the access is fixed.
# It counts for no verdict of the check: the counts of its lines, the stop with
# exit code 1 and the retry list are of the retry entries only.
# Every command a line names is typed to the letter here
# (Tests/Helpers/TypedAdviceLine.ps1, and the words of the line).
#
# In every case here the subscription listing comes back whole and with no
# warning. A listing that warns and leaves out a subscription the resume state
# knows is not a case of this file, and no test here holds what such a run ends with.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1).
# This file adds three keys to the stand-in of its own tool copy: NoRoleIds
# (both answers of the role check hold no read access), RoleCheckErrorIds (the
# role assignment call answers 500) and FailIds (the collection of the
# subscription fails).
#
# Run with:
#   Invoke-Pester ./Tests/ResumeFailedOnlyNotReadable.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('ResumeFailedOnlyNotReadable_' + [guid]::NewGuid().ToString().Substring(0, 8))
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
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:NotCollectedLine = 'Exit code 2: 1 subscription(s) are not collected yet (see Not Collected above); this mode retries only the retry list.'
    $script:CleanLine = 'Exit code 0: clean run, no failures of any kind.'
    $script:SkipEnd = '  To include them, fix the access as the start of the run says, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume.'
    $script:SkipEndRerun = '  To include them, fix the access as the start of the run says, then re-run.'
    $script:StartRerun = '  Skipping them and continuing with the {0} readable subscription(s). To include them: Grant the identity Reader on these subscriptions, then re-run.'
    $script:StartNoRfo = '  Skipping them and continuing with the {0} readable subscription(s). To include them: Grant the identity Reader on these subscriptions, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume.'
    $script:StopLine = '  No subscription is readable. Stopping before any work. Grant the identity Reader on these subscriptions, then re-run.'
    $script:OtherHead = '  Skipped by an earlier run and still not readable by the signed-in identity, or its role check gave no clear answer (this run does not collect them): {0}'
    $script:OtherFix = '  To include them: Grant the identity Reader on these subscriptions, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume.'

    # Three keys for the stand-in Azure of this file's tool, laid around the stand-in's own answers in this file's
    # copy of the stand-in module, and one for its stand-in collector.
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
    if ($Path -match '^/subscriptions/([^/?]+)/providers/Microsoft\.Authorization/permissions\?' -and @($Scenario.NoRoleIds) -contains $Matches[1])
    {
        return [pscustomobject]@{ StatusCode = 200; Content = '{"value":[{"actions":[],"notActions":[]}]}'; Headers = @{} }
    }
    & $RdaStandInRestMethod @PSBoundParameters
}
'@
    $Inner = Join-Path (Split-Path -Parent $script:Tool.Wrapper) 'ResourceInventory.ps1'
    $Body = Get-Content -LiteralPath $Inner -Raw
    $Mark = '# One bounded call that never answers is given up and left behind in this process,'
    if ($Body.IndexOf($Mark, [System.StringComparison]::Ordinal) -lt 0) { throw 'the stand-in collector has no such mark' }
    $Body = $Body.Replace($Mark, ("if (@(`$Scenario.FailIds) -contains `$SubscriptionID) { throw 'stand-in: the collection failed' }`n" + $Mark))
    Set-Content -LiteralPath $Inner -Value $Body -Encoding utf8

    function script:New-CaseHome
    {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        return $CaseHome
    }

    # One run of the wrapper in $CaseHome. Returns what the run recorded: its exit code and lines, the
    # subscriptions it collected, those whose report its new consolidated zip holds, RunSummary.log of that zip,
    # and the resume state file after the run.
    function script:Invoke-Step
    {
        param([string]$CaseHome, [string[]]$Names = @('A', 'B'), [hashtable]$Scenario = @{}, [string[]]$ExtraArguments = @())
        $Root = Join-Path $CaseHome 'InventoryReports'
        $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
        $Body = @{ Tenant = $script:Tenant; Subscriptions = @($Names | ForEach-Object { [pscustomobject]@{ Id = $script:IdOf[$_]; Name = ('Sub ' + $_) } }) }
        foreach ($Key in $Scenario.Keys) { $Body[$Key] = @($Scenario[$Key] | ForEach-Object { $script:IdOf[[string]$_] }) }
        Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
        $OuterBefore = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        $Called = Join-Path $CaseHome 'called.txt'
        $CalledBefore = @(if (Test-Path -LiteralPath $Called) { Get-Content -LiteralPath $Called | Where-Object { $_ } }).Count
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams 1 -TimeoutSeconds 240 -ExtraArguments $ExtraArguments
        if (-not $Run.Ended) { throw 'The wrapper run did not end within 240 seconds.' }
        $Text = @($Run.Text | ForEach-Object { [string]$_ })
        $Reports = @()
        $Log = @()
        foreach ($Outer in @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | Where-Object { $OuterBefore -notcontains $_.FullName }))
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
        $CalledNow = @(if (Test-Path -LiteralPath $Called) { Get-Content -LiteralPath $Called | Where-Object { $_ } })
        $StatePath = Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant
        $State = if (Test-Path -LiteralPath $StatePath -PathType Leaf) { Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } else { $null }
        [pscustomobject]@{
            ExitCode    = $Run.ExitCode
            Text        = $Text
            Why         = ($Text -join "`n") + "`n" + [string]$Run.Error
            ExitLines   = @($Text | Where-Object { $_ -cmatch '^Exit code' })
            Collected   = @($CalledNow | Select-Object -Skip $CalledBefore | ForEach-Object { $script:LetterOf[[string]$_] } | Sort-Object)
            Reports     = @($Reports | Sort-Object)
            Log         = $Log
            StateKept   = ($null -ne $State)
            NotReadable = @(if ($null -ne $State) { @($State.NotReadableSubscriptionIds) | Where-Object { $_ } | ForEach-Object { $script:LetterOf[[string]$_] } | Sort-Object })
            RetryList   = @(if ($null -ne $State) { @($State.FailedAttempts) | Where-Object { $null -ne $_ } | ForEach-Object { $script:LetterOf[[string]$_.Id] } | Sort-Object })
        }
    }

    # Run 1 of every case: Sub A fails, Sub B has no read role (skipped and recorded as not readable).
    function script:Invoke-FirstRun([string]$CaseHome, [string[]]$ExtraArguments = @())
    {
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ FailIds = @('A'); NoRoleIds = @('B') } -ExtraArguments $ExtraArguments
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.NotReadable | Should -Be @('B') -Because $R1.Why
        return $R1
    }

    # The switches of the command a line names, typed to the letter: "the same command without -X." takes -X out
    # (Tests/Helpers/TypedAdviceLine.ps1 reads the forms with "with").
    function script:Get-Typed([string]$Line, [string[]]$Arguments)
    {
        if ($Line -cmatch 'the same command without (-[A-Za-z]+)\.$') { $Out = $Matches[1]; return , [string[]]@($Arguments | Where-Object { $_ -ne $Out }) }
        return , [string[]]@(Get-RdaTypedAdviceArguments -Line $Line -Arguments $Arguments)
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A -ResumeFailedOnly run after a run that skipped a subscription with no read role' -Skip:$IsWindows {
    It 'checks its role again: readable now, it ends with exit code 2 and names it as not collected, on the console and in the log of its zip, and the command it names, typed to the letter, collects it (<Mode>)' -ForEach @(
        @{ Mode = '-ResumeFailedOnly'; Given = @('-ResumeFailedOnly') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Given = @('-ResumeFailedOnly', '-Resume') }
    ) {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        # Run 2: Sub B has the role now.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Given
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:NotCollectedLine) -Because $R2.Why
        $R2.Text | Should -Contain 'Verifying subscription access up front for 1 subscription(s)...' -Because 'it counts the subscriptions this run collects: the retry entry'
        $R2.Text | Should -Contain '  Access verified: all 1 in-scope subscription(s) are readable.' -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like '  `[Pass`] Sub B *' }).Count | Should -Be 1 -Because 'it checks the subscription skipped earlier too'
        $R2.Text | Should -Contain 'Not Collected:           1 (Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        $R2.Collected | Should -Be @('A') -Because 'this mode collects only the retry list'
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        $R2.NotReadable | Should -BeNullOrEmpty -Because 'the check found it readable'
        @($R2.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R2.Why
        # The log of its zip gives the reason that is true now.
        @($R2.Log | Where-Object { $_ -eq ('    - Sub B ({0}): not collected by this run (for example an interrupted run; the same command without -ResumeFailedOnly, with -Resume, collects it; while it still has no read role it is named and not collected)' -f $script:IdOf['B']) }).Count | Should -Be 1 -Because ($R2.Log -join "`n")
        @($R2.Log | Where-Object { $_ -like '*the next run collects it*' }) | Should -BeNullOrEmpty -Because 'the next -ResumeFailedOnly run does not collect it'
        @($R2.Log | Where-Object { $_ -match 'skipped by the up-front role check' }) | Should -BeNullOrEmpty -Because ($R2.Log -join "`n")
        @($R2.Log | Where-Object { $_.Trim() -eq $script:NotCollectedLine }).Count | Should -Be 1 -Because ($R2.Log -join "`n")
        # The line under Not Collected, typed to the letter.
        $Way = @($R2.Text | Where-Object { $_ -like 'Run the same command without -ResumeFailedOnly, with -Resume, to collect them*' })
        $Way.Count | Should -Be 1 -Because $R2.Why
        $Typed = script:Get-Typed -Line $Way[0] -Arguments $Given
        ($Typed -join ' ') | Should -Be '-Resume'
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.ExitLines | Should -Be @($script:CleanLine) -Because $R3.Why
        $R3.Collected | Should -Be @('B') -Because $R3.Why
        $R3.Reports | Should -Be @('A', 'B') -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'checks its role again: still not readable, it skips it and names it in a block of its own under the check and in the list at the end, exit code 0, the log of its zip names it as skipped, and the -Resume command it names, typed to the letter, collects it once it is readable (<Mode>)' -ForEach @(
        @{ Mode = '-ResumeFailedOnly'; Given = @('-ResumeFailedOnly') }
        @{ Mode = '-ResumeFailedOnly and -Resume'; Given = @('-ResumeFailedOnly', '-Resume') }
    ) {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B') } -ExtraArguments $Given
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:CleanLine) -Because $R2.Why
        # The lines of the check count the retry entry only; Sub B stands in its own block under them.
        $R2.Text | Should -Contain 'Verifying subscription access up front for 1 subscription(s)...' -Because $R2.Why
        $R2.Text | Should -Contain '  Access verified: all 1 in-scope subscription(s) are readable.' -Because $R2.Why
        @($R2.Text | Where-Object { $_ -cmatch 'NOT readable' }) | Should -BeNullOrEmpty -Because 'that line counts only the subscriptions this run collects'
        $At = [array]::IndexOf([string[]]$R2.Text, ($script:OtherHead -f 1))
        $At | Should -BeGreaterThan 0 -Because $R2.Why
        $R2.Text[$At + 1] | Should -Be ('    - Sub B ({0}) - no read access (role assignments not visible to this identity)' -f $script:IdOf['B']) -Because $R2.Why
        $R2.Text[$At + 2] | Should -Be $script:OtherFix -Because $R2.Why
        $R2.Text | Should -Contain ('  - Sub B ({0}) - no read access (role assignments not visible to this identity)' -f $script:IdOf['B']) -Because 'the list at the end of the run names it too'
        $R2.Text | Should -Contain $script:SkipEnd -Because $R2.Why
        @($R2.Text | Where-Object { $_ -match 're-run' }) | Should -BeNullOrEmpty -Because 'the same -ResumeFailedOnly command does not collect it'
        $R2.Collected | Should -Be @('A') -Because $R2.Why
        $R2.StateKept | Should -BeFalse -Because $R2.Why
        @($R2.Log | Where-Object { $_ -eq '    - Sub B: skipped by the up-front role check (not readable)' }).Count | Should -Be 1 -Because ($R2.Log -join "`n")
        # Both lines name one command. Each is typed to the letter; the run of it has the role given.
        foreach ($Line in $script:OtherFix, $script:SkipEnd)
        {
            $Typed = script:Get-Typed -Line $Line -Arguments $Given
            ($Typed -join ' ') | Should -Be '-Resume'
        }
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.ExitLines | Should -Be @($script:CleanLine) -Because $R3.Why
        $R3.Reports | Should -Be @('A', 'B') -Because $R3.Why
        $R3.StateKept | Should -BeFalse -Because $R3.Why
    }

    It 'prints no block of other subscriptions in a run that collects the subscription skipped earlier: the "NOT readable" line counts it (<Mode>)' -ForEach @(
        @{ Mode = 'no switch'; Given = @() }
        @{ Mode = '-Resume'; Given = @('-Resume') }
    ) {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        # Run 2 continues the run: Sub B is one of its own subscriptions and still has no read role.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B') } -ExtraArguments $Given
        $R2.Text | Should -Contain 'Verifying subscription access up front for 2 subscription(s)...' -Because $R2.Why
        $R2.Text | Should -Contain '  1 subscription(s) are NOT readable by the signed-in identity:' -Because $R2.Why
        $R2.Text | Should -Contain ($script:StartRerun -f 1) -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like '  Skipped by an earlier run*' }) | Should -BeNullOrEmpty -Because $R2.Why
        $R2.Text | Should -Contain $script:SkipEndRerun -Because $R2.Why
    }

    It 'ends the start line of a skip of one of its own subscriptions in the -Resume command when a -ResumeFailedOnly run goes on, and in "re-run" when it stops' {
        $script:Out = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Out.Add([string]$Object) }
        $Skip = [pscustomobject]@{ Id = 'sub-x'; Name = 'Xray'; State = 'NoAccess'; Reason = 'no read access' }
        $Pass = [pscustomobject]@{ Id = 'sub-y'; Name = 'Yankee'; State = 'Readable'; Reason = 'Reader at subscription' }
        Write-AccessPreflightReport -Decision (Resolve-AccessPreflight -Probed @($Skip, $Pass)) -ScopeCount 2 -ResumeFailedOnly
        Write-AccessPreflightReport -Decision (Resolve-AccessPreflight -Probed @($Skip)) -ScopeCount 1 -ResumeFailedOnly
        $script:Out | Should -Contain ($script:StartNoRfo -f 1)
        $script:Out | Should -Contain $script:StopLine
    }

    It 'ends the two lines of a skip in "re-run" in a run without -ResumeFailedOnly: <Mode>' -ForEach @(
        @{ Mode = 'no switch'; Given = @() }
        @{ Mode = '-Resume'; Given = @('-Resume') }
        @{ Mode = '-Fresh'; Given = @('-Fresh') }
    ) {
        $CaseHome = script:New-CaseHome
        $R = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C' -Scenario @{ NoRoleIds = @('B') } -ExtraArguments $Given
        $R.ExitCode | Should -Be 0 -Because $R.Why
        $R.Text | Should -Contain ($script:StartRerun -f 2) -Because $R.Why
        $R.Text | Should -Contain $script:SkipEndRerun -Because $R.Why
        @($R.Text | Where-Object { $_ -match 'without -ResumeFailedOnly\.' }) | Should -BeNullOrEmpty -Because $R.Why
    }

    It 'ends the list of skipped subscriptions in the way on its caller names: "re-run" when it names none' {
        $script:Out = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Out.Add([string]$Object) }
        # A variable of the same name where it is called does not decide it.
        $ResumeFailedOnly = $true
        $Decision = [pscustomobject]@{ Inaccessible = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Xray'; Reason = 'no read access' }) }
        Write-SkippedSubscriptionSummary -Decision $Decision
        Write-SkippedSubscriptionSummary -Decision $Decision -ReRun 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume'
        @($script:Out | Where-Object { $_ -like '  To include them*' }) | Should -Be @($script:SkipEndRerun, $script:SkipEnd)
        $ResumeFailedOnly | Should -BeTrue
    }

    It 'ends the list of skipped subscriptions with the new run when a run that continues this one is not safe, whatever way on its caller names' {
        $script:Out = [System.Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:Out.Add([string]$Object) }
        $Decision = [pscustomobject]@{ Inaccessible = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Xray'; Reason = 'no read access' }) }
        Write-SkippedSubscriptionSummary -Decision $Decision -FreshCommand './Run-AllSubscriptions.ps1 -TenantID t -Fresh' -Reason 'a save failed' -ReRun 'run the same command without -Fresh or -ResumeFailedOnly, with -Resume'
        @($script:Out | Where-Object { $_ -like '  To include them*' }) | Should -Be @('  To include them, fix the access as the start of the run says, then start a new run (not the run the start names): ./Run-AllSubscriptions.ps1 -TenantID t -Fresh. It collects every subscription: a save failed.')
    }

    It 'says "re-run" when its own role check stops it: none of its subscriptions is readable' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('A', 'B') } -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 1 -Because $R2.Why
        $R2.Text | Should -Contain '  No subscription is readable. Stopping before any work. Grant the identity Reader on these subscriptions, then re-run.' -Because $R2.Why
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Not Collected:*' }) | Should -BeNullOrEmpty -Because 'Sub B still has no read role'
        $R2.NotReadable | Should -Be @('B') -Because $R2.Why
    }

    It 'checks a subscription that is on the retry list and on the not-readable record once' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        # Run 2 continues the run: the role check of Sub B cannot finish, so Sub B goes on the retry list too.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('B') }
        $R2.RetryList | Should -Be @('B') -Because $R2.Why
        $R2.NotReadable | Should -Be @('B') -Because $R2.Why
        # Run 3: every answer good. Sub B is the one subscription to check and to collect.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R3.Text | Should -Contain 'Verifying subscription access up front for 1 subscription(s)...' -Because $R3.Why
        $R3.Collected | Should -Be @('B') -Because $R3.Why
    }

    It 'does not check a subscription that is on neither list: one new in the listing is named as not collected' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'D' -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Text | Should -Contain 'Verifying subscription access up front for 1 subscription(s)...' -Because 'Sub A on the retry list; Sub B, skipped earlier, is checked but not counted'
        $R2.Text | Should -Contain 'Not Collected:           2 (Sub B, Sub D) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
    }

    It 'under -Obfuscate the log of its zip holds the same exit code line and no name or id of a subscription' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome -ExtraArguments '-Obfuscate'
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly', '-Obfuscate'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:NotCollectedLine) -Because $R2.Why
        $R2.Log.Count | Should -BeGreaterThan 10 -Because 'the zip of the run holds its RunSummary.log'
        $LogText = $R2.Log -join "`n"
        @($R2.Log | Where-Object { $_.Trim() -eq $script:NotCollectedLine }).Count | Should -Be 1 -Because $LogText
        $LogText | Should -Not -Match 'Sub [A-D]\b' -Because $LogText
        foreach ($Id in $script:IdOf.Values) { $LogText.Contains($Id) | Should -BeFalse -Because $LogText }
    }

    It 'stops with exit code 1 when none of its retry entries is readable, also when the subscription skipped earlier is readable now, and names that one with the command that collects it' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        # Run 2: Sub A has no read role now; Sub B has it now.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('A') } -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 1 -Because $R2.Why
        $R2.Text | Should -Contain 'Verifying subscription access up front for 1 subscription(s)...' -Because $R2.Why
        $R2.Text | Should -Contain $script:StopLine -Because $R2.Why
        $R2.Text | Should -Contain 'Not Collected:           1 (Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Nothing left to process*' }) | Should -BeNullOrEmpty -Because $R2.Why
        $R2.Collected | Should -BeNullOrEmpty -Because $R2.Why
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        $R2.NotReadable | Should -BeNullOrEmpty -Because 'the one it names under Not Collected is taken off the record before the stop'
        $R2.Text | Should -Contain ('Taken off the retry list: Sub A ({0}): the signed-in identity has no read role on it, so no run can retry it. Once the role is granted, the same command without -ResumeFailedOnly, with -Resume, collects it.' -f $script:IdOf['A']) -Because 'a run that stops prints no list of skipped subscriptions'
        # The line under Not Collected, typed to the letter, collects Sub B.
        $Way = @($R2.Text | Where-Object { $_ -like 'Run the same command without -ResumeFailedOnly, with -Resume, to collect them*' })
        $Way.Count | Should -Be 1 -Because $R2.Why
        $Typed = script:Get-Typed -Line $Way[0] -Arguments @('-ResumeFailedOnly')
        ($Typed -join ' ') | Should -Be '-Resume'
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('A') } -ExtraArguments $Typed
        $R3.Collected | Should -Be @('B') -Because $R3.Why
    }

    It 'does not put the subscription skipped earlier on the retry list when its role check gives no clear answer, and counts no failed run for it: it names it as not collected, ends with exit code 2, and the command it names, typed to the letter, collects it' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        # Run 2: Sub A is collected; the role check of Sub B cannot finish.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('B') } -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:NotCollectedLine) -Because $R2.Why
        $R2.Collected | Should -Be @('A') -Because $R2.Why
        $R2.RetryList | Should -BeNullOrEmpty -Because 'this run does not collect Sub B, so its check counts no failed run'
        $R2.NotReadable | Should -BeNullOrEmpty -Because 'a check with no clear answer does not say it is not readable'
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        $R2.Text | Should -Contain 'Not Collected:           1 (Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        # The block under the check names it; the list of skipped subscriptions at the end does not, and the log
        # of the zip gives the reason of Not Collected, once. The offline mask reads that log.
        $At = [array]::IndexOf([string[]]$R2.Text, ($script:OtherHead -f 1))
        $At | Should -BeGreaterThan 0 -Because $R2.Why
        $R2.Text[$At + 1] | Should -BeLike ('    - Sub B ({0}) - role check inconclusive after retries*' -f $script:IdOf['B']) -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Subscriptions skipped (not readable*' }) | Should -BeNullOrEmpty -Because 'the check did not find it without a read role'
        $R2.Log | Should -Contain '  1 subscription(s) without a report in this zip:' -Because ($R2.Log -join "`n")
        @($R2.Log | Where-Object { $_ -eq ('    - Sub B ({0}): not collected by this run (for example an interrupted run; the same command without -ResumeFailedOnly, with -Resume, collects it; while it still has no read role it is named and not collected)' -f $script:IdOf['B']) }).Count | Should -Be 1 -Because ($R2.Log -join "`n")
        @($R2.Log | Where-Object { $_ -match 'skipped by the up-front role check' }) | Should -BeNullOrEmpty -Because ($R2.Log -join "`n")
        . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
        { ConvertFrom-RdaRunSummaryText -Lines $R2.Log } | Should -Not -Throw
        @($R2.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like '*Sub B*' -and $_ -like '*runs in a row*' }) | Should -BeNullOrEmpty -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Exit code 2:*role check gave no clear answer*' }) | Should -BeNullOrEmpty -Because $R2.Why
        # Run 3, the same again: the retry list is empty, so it retries nothing and names Sub B again.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ RoleCheckErrorIds = @('B') } -ExtraArguments '-ResumeFailedOnly'
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.RetryList | Should -BeNullOrEmpty -Because $R3.Why
        $R3.Text | Should -Contain 'Not Collected:           1 (Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R3.Why
        $R3.ExitLines | Should -Be @($script:NotCollectedLine) -Because 'the line a run that retried its list ends with'
        # The line under Not Collected, typed to the letter, with the check passing: it collects Sub B.
        $Way = @($R2.Text | Where-Object { $_ -like 'Run the same command without -ResumeFailedOnly, with -Resume, to collect them*' })
        $Way.Count | Should -Be 1 -Because $R2.Why
        $Typed = script:Get-Typed -Line $Way[0] -Arguments @('-ResumeFailedOnly')
        ($Typed -join ' ') | Should -Be '-Resume'
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R4.ExitCode | Should -Be 0 -Because $R4.Why
        $R4.Collected | Should -Be @('B') -Because $R4.Why
        $R4.Reports | Should -Be @('A', 'B') -Because $R4.Why
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }

    It 'stops with exit code 1 when none of its retry entries is readable and the role check of the subscription skipped earlier gives no clear answer: it names that one under Not Collected and takes it off the record, and the same command again names it too' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        # Run 2: Sub A has no read role now; the role check of Sub B cannot finish.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('A'); RoleCheckErrorIds = @('B') } -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 1 -Because $R2.Why
        $R2.Text | Should -Contain $script:StopLine -Because $R2.Why
        $R2.Text | Should -Contain ($script:OtherHead -f 1) -Because $R2.Why
        $R2.Text | Should -Contain 'Not Collected:           1 (Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
        $R2.NotReadable | Should -BeNullOrEmpty -Because 'a check with no clear answer does not say it is not readable'
        $R2.RetryList | Should -BeNullOrEmpty -Because $R2.Why
        $R2.StateKept | Should -BeTrue -Because $R2.Why
        # Run 3, the same command again, every answer good: the retry list is empty, so it names both.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.Text | Should -Contain 'Not Collected:           2 (Sub A, Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R3.Why
        $R3.ExitLines | Should -Be @($script:NotCollectedLine.Replace('Exit code 2: 1 ', 'Exit code 2: 2 ')) -Because $R3.Why
        # The line under Not Collected, typed to the letter, collects both.
        $Way = @($R3.Text | Where-Object { $_ -like 'Run the same command without -ResumeFailedOnly, with -Resume, to collect them*' })
        $Way.Count | Should -Be 1 -Because $R3.Why
        $Typed = script:Get-Typed -Line $Way[0] -Arguments @('-ResumeFailedOnly')
        ($Typed -join ' ') | Should -Be '-Resume'
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Typed
        $R4.ExitCode | Should -Be 0 -Because $R4.Why
        $R4.Collected | Should -Be @('A', 'B') -Because $R4.Why
        $R4.StateKept | Should -BeFalse -Because $R4.Why
    }

    It 'names under Not Collected, and in the log of its zip, a -Resume command whose words hold when the subscription has no read role again: that run skips it and names it' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        # Run 2: Sub B has the role now, so it is named under Not Collected.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $Way = @($R2.Text | Where-Object { $_ -like 'Run the same command without -ResumeFailedOnly, with -Resume, to collect them*' })
        $Way | Should -Be @('Run the same command without -ResumeFailedOnly, with -Resume, to collect them; it skips the subscriptions already completed, and one that is still without a read role is named and not collected.') -Because $R2.Why
        $R2.Log | Should -Contain ('    - Sub B ({0}): not collected by this run (for example an interrupted run; the same command without -ResumeFailedOnly, with -Resume, collects it; while it still has no read role it is named and not collected)' -f $script:IdOf['B']) -Because ($R2.Log -join "`n")
        # The offline mask reads that log.
        . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
        { ConvertFrom-RdaRunSummaryText -Lines $R2.Log } | Should -Not -Throw
        $Typed = script:Get-Typed -Line $Way[0] -Arguments @('-ResumeFailedOnly')
        ($Typed -join ' ') | Should -Be '-Resume'
        # Run 3, the command typed, after the role is taken away again: Sub B is skipped and named.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B') } -ExtraArguments $Typed
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.Collected | Should -BeNullOrEmpty -Because $R3.Why
        $R3.Text | Should -Contain ('  - Sub B ({0}) - no read access (role assignments not visible to this identity)' -f $script:IdOf['B']) -Because $R3.Why
        @($R3.Text | Where-Object { $_ -like 'Subscriptions skipped (not readable*' }).Count | Should -Be 1 -Because $R3.Why
    }

    It 'does not say a retry entry is taken off the list when the save of the retry list fails at a stop: the file still lists it, and the next run, whose save works, says it' {
        $CaseHome = script:New-CaseHome
        # Run 1: Sub A fails, Sub B is collected.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ FailIds = @('A') }
        $R1.RetryList | Should -Be @('A') -Because $R1.Why
        # An empty folder where the write puts its temporary file: the next save fails, and its clean-up takes the
        # folder away, so the save after it works. (A folder with content makes that clean-up prompt, which ends a
        # non-interactive run before the stop's own lines.)
        $StatePath = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        New-Item -ItemType Directory -Path ($StatePath + '.tmp') -Force | Out-Null
        # Run 2: Sub A has no read role now, so the run stops; its one save, which takes Sub A off the list, fails.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('A') } -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 1 -Because $R2.Why
        $R2.Text | Should -Contain $script:StopLine -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'WARNING: Failed to persist resume state to *' }).Count | Should -Be 1 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Taken off the retry list: Sub A *' }) | Should -BeNullOrEmpty -Because 'the file still lists it'
        $R2.RetryList | Should -Be @('A') -Because $R2.Why
        Test-Path -LiteralPath ($StatePath + '.tmp') | Should -BeFalse -Because 'the failed save took the folder away'
        # Run 3, the same command: its save works, and it says so.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('A') } -ExtraArguments '-ResumeFailedOnly'
        $R3.ExitCode | Should -Be 1 -Because $R3.Why
        $R3.Text | Should -Contain ('Taken off the retry list: Sub A ({0}): the signed-in identity has no read role on it, so no run can retry it. Once the role is granted, the same command without -ResumeFailedOnly, with -Resume, collects it.' -f $script:IdOf['A']) -Because $R3.Why
        $R3.RetryList | Should -BeNullOrEmpty -Because $R3.Why
    }

    It 'says a retry entry is taken off the list once the last save of the stop has taken it off, also when the save before it failed' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        $StatePath = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        New-Item -ItemType Directory -Path ($StatePath + '.tmp') -Force | Out-Null
        # Run 2: Sub A has no read role now, so the run stops; Sub B is readable now. The save of the retry list
        # fails; the save of the stop, which names Sub B under Not Collected, works and takes Sub A off too.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('A') } -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 1 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'WARNING: Failed to persist resume state to *' }).Count | Should -Be 1 -Because $R2.Why
        $R2.RetryList | Should -BeNullOrEmpty -Because $R2.Why
        $Line = ('Taken off the retry list: Sub A ({0}): the signed-in identity has no read role on it, so no run can retry it. Once the role is granted, the same command without -ResumeFailedOnly, with -Resume, collects it.' -f $script:IdOf['A'])
        $At = [array]::IndexOf([string[]]$R2.Text, $Line)
        $At | Should -BeGreaterThan 0 -Because $R2.Why
        $R2.Text[$At + 1] | Should -Be 'Not Collected:           1 (Sub B) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R2.Why
    }

    It 'says a retry entry is taken off the list once, in a run that goes on: <Kind>' -ForEach @(
        @{ Kind = 'the save of the role check works'; SaveFails = $false }
        @{ Kind = 'the save of the role check fails and a later save of the run takes the entry off'; SaveFails = $true }
    ) {
        $CaseHome = script:New-CaseHome
        # Run 1: Sub A and Sub C fail, Sub B is collected.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C' -Scenario @{ FailIds = @('A', 'C') }
        $R1.RetryList | Should -Be @('A', 'C') -Because $R1.Why
        # An empty folder where the write puts its temporary file: the next save fails, and its clean-up takes the
        # folder away, so the save after it works.
        $StatePath = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        if ($SaveFails) { New-Item -ItemType Directory -Path ($StatePath + '.tmp') -Force | Out-Null }
        # Run 2: Sub A has no read role now, and the run goes on with Sub C. The save of the record of
        # subscriptions skipped as not readable writes the retry list too.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C' -Scenario @{ NoRoleIds = @('A') }
        $R2.ExitCode | Should -Be 0 -Because $R2.Why
        $R2.Collected | Should -Be @('C') -Because $R2.Why
        $Line = ('Taken off the retry list: Sub A ({0}): the signed-in identity has no read role on it, so no run can retry it. It is listed with the subscriptions skipped as not readable; once the role is granted, the next run collects it.' -f $script:IdOf['A'])
        $Said = @(0..($R2.Text.Count - 1) | Where-Object { $R2.Text[$_] -eq $Line })
        $Said.Count | Should -Be 1 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Taken off the retry list:*' }).Count | Should -Be 1 -Because $R2.Why
        $Warned = @(0..($R2.Text.Count - 1) | Where-Object { $R2.Text[$_] -like 'WARNING: Failed to persist resume state to *' })
        $Warned.Count | Should -Be $(if ($SaveFails) { 1 } else { 0 }) -Because $R2.Why
        if ($SaveFails) { $Said[0] | Should -BeGreaterThan $Warned[0] -Because 'the line follows the save that took the entry off' }
        $At = [array]::IndexOf([string[]]$R2.Text, 'Processing subscriptions: Sub C (2 of 2)')
        $At | Should -BeGreaterThan $Said[0] -Because 'the line stands ahead of the collection'
    }

    It 'says a retry entry is taken off the list once, in a run that goes on, when the entry is on the record of subscriptions skipped as not readable already and the save of the role check fails: <Mode>' -ForEach @(
        @{ Mode = 'no switch'; Given = @(); Exit = 0; Way = 'the next run collects it' }
        @{ Mode = '-ResumeFailedOnly'; Given = @('-ResumeFailedOnly'); Exit = 2; Way = 'the same command without -ResumeFailedOnly, with -Resume, collects it' }
    ) {
        $CaseHome = script:New-CaseHome
        # Run 1: the role check of Sub A cannot finish, so Sub A goes on the retry list and on the record of
        # subscriptions skipped as not readable. Sub C fails, Sub B is collected.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C' -Scenario @{ RoleCheckErrorIds = @('A'); FailIds = @('C') }
        $R1.RetryList | Should -Be @('A', 'C') -Because $R1.Why
        $R1.NotReadable | Should -Be @('A') -Because $R1.Why
        # An empty folder where the write puts its temporary file: the next save fails, and its clean-up takes the
        # folder away, so the save after it works.
        $StatePath = Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant
        New-Item -ItemType Directory -Path ($StatePath + '.tmp') -Force | Out-Null
        # Run 2: Sub A has no read role now, and the run goes on with Sub C. The save of the role check, which
        # takes Sub A off the retry list, fails. The record does not change (Sub A is on it already), and it is
        # saved all the same, since that save writes the retry list too: the line follows it.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C' -Scenario @{ NoRoleIds = @('A') } -ExtraArguments $Given
        $R2.ExitCode | Should -Be $Exit -Because $R2.Why
        $R2.Collected | Should -Be @('C') -Because $R2.Why
        $Line = ('Taken off the retry list: Sub A ({0}): the signed-in identity has no read role on it, so no run can retry it. It is listed with the subscriptions skipped as not readable; once the role is granted, {1}.' -f $script:IdOf['A'], $Way)
        $Said = @(0..($R2.Text.Count - 1) | Where-Object { $R2.Text[$_] -eq $Line })
        $Said.Count | Should -Be 1 -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Taken off the retry list:*' }).Count | Should -Be 1 -Because $R2.Why
        $Warned = @(0..($R2.Text.Count - 1) | Where-Object { $R2.Text[$_] -like 'WARNING: Failed to persist resume state to *' })
        $Warned.Count | Should -Be 1 -Because $R2.Why
        $Said[0] | Should -BeGreaterThan $Warned[0] -Because 'the line follows the save that took the entry off'
        $At = @(0..($R2.Text.Count - 1) | Where-Object { $R2.Text[$_] -like 'Processing subscription: Sub C *' })
        $At.Count | Should -Be 1 -Because $R2.Why
        $At[0] | Should -BeGreaterThan $Said[0] -Because 'the line stands ahead of the collection'
        # The state the run leaves, when it keeps one, no longer lists Sub A for a retry.
        if ($R2.StateKept) { $R2.RetryList | Should -BeNullOrEmpty -Because $R2.Why }
    }

    It 'reads the saved file back before it says a retry entry is taken off the list: <Kind>' -ForEach @(
        @{ Kind = 'the file holds the key of the run and no longer lists it: one line, also when asked twice'; Text = '{"TenantID":"t","FailedAttempts":[]}'; Lines = 1 }
        @{ Kind = 'the file still lists it: no line'; Text = '{"TenantID":"t","FailedAttempts":[{"Id":"sub-x"}]}'; Lines = 0 }
        @{ Kind = 'the file holds another key: no line'; Text = '{"TenantID":"u","FailedAttempts":[]}'; Lines = 0 }
        @{ Kind = 'the file cannot be read: no line'; Text = '{"TenantID":"t","FailedAtt'; Lines = 0 }
        @{ Kind = 'the file is not there: no line'; Text = $null; Lines = 0 }
    ) {
        # The statements of the wrapper that set up and hold the line, run as written with the values they read.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Lifted = @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -and $args[0].Left.Extent.Text -in '$TakenOffNamed', '$SayTakenOff' }, $true))
        $Lifted.Count | Should -BeGreaterOrEqual 1
        $Lifted[-1].Left.Extent.Text | Should -Be '$SayTakenOff'
        $ResumeStateFile = Join-Path (script:New-CaseHome) 'state.json'
        if ($null -ne $Text) { Set-Content -LiteralPath $ResumeStateFile -Value $Text -Encoding utf8 }
        $ResumeScope = 't'
        $ResumeFailedOnly = $false
        $AccessDecision = [pscustomobject]@{ ShouldBlock = $false }
        $NoRole = [pscustomobject]@{ Removed = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Sub X' }) }
        $null = $ResumeStateFile, $ResumeScope, $ResumeFailedOnly, $AccessDecision, $NoRole
        . ([scriptblock]::Create((@($Lifted | ForEach-Object { $_.Extent.Text }) -join "`n")))
        $Said = @(& $SayTakenOff 6>&1) + @(& $SayTakenOff 6>&1)
        $Said.Count | Should -Be $Lines
        if ($Lines -gt 0) { [string]$Said[0] | Should -Be 'Taken off the retry list: Sub X (sub-x): the signed-in identity has no read role on it, so no run can retry it. It is listed with the subscriptions skipped as not readable; once the role is granted, the next run collects it.' }
    }

    It 'says in a -ResumeFailedOnly preview that the run also checks the subscriptions an earlier run skipped as not readable, and not in the preview of another run' {
        $CaseHome = script:New-CaseHome
        $null = script:Invoke-FirstRun $CaseHome
        $Line = '  A -ResumeFailedOnly run also checks each subscription an earlier run skipped as not readable; this check leaves them out.'
        $P1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B') } -ExtraArguments '-ResumeFailedOnly', '-PreflightOnly'
        $P1.ExitCode | Should -Be 0 -Because $P1.Why
        $P1.Text | Should -Contain $Line -Because $P1.Why
        $P1.Text | Should -Contain 'Verifying subscription access up front for 1 subscription(s)...' -Because $P1.Why
        $P2 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ NoRoleIds = @('B') } -ExtraArguments '-PreflightOnly'
        $P2.Text | Should -Not -Contain $Line -Because $P2.Why
    }

    It 'gives in the log, for a subscription a -ResumeFailedOnly run did not reach, the -Resume command, and the new run with -Fresh when a run that continues this one is not safe' {
        $Given = @{ Visible = @([pscustomobject]@{ Id = 'sub-x'; Name = 'Xray'; State = 'Enabled' }); RunIds = @('sub-x') }
        @((Get-RunReportCoverage @Given -ResumeFailedOnly).WithoutReport)[0].Reason | Should -Be 'not collected by this run (for example an interrupted run; the same command without -ResumeFailedOnly, with -Resume, collects it; while it still has no read role it is named and not collected)'
        @((Get-RunReportCoverage @Given -ResumeFailedOnly -FreshOnly).WithoutReport)[0].Reason | Should -Be 'not collected by this run (for example an interrupted run; a new run with -Fresh collects it)'
        @((Get-RunReportCoverage @Given).WithoutReport)[0].Reason | Should -Be 'not collected by this run (for example an interrupted run; the next run collects it)'
    }

    It 'names one command for a subscription at the end of the run: <Mode>' -ForEach @(
        @{ Mode = 'a -ResumeFailedOnly run, one of whose retry entries gave no clear answer'; Given = @('-ResumeFailedOnly'); Scenario = @{ RoleCheckErrorIds = @('A') }; First = $true }
        @{ Mode = 'a run with a subscription whose role check gave no clear answer'; Given = @(); Scenario = @{ RoleCheckErrorIds = @('B') }; First = $false }
    ) {
        $CaseHome = script:New-CaseHome
        # Run 1 of the first mode: Sub A and Sub C fail, Sub B has no read role. Its run 2 collects Sub C, skips
        # Sub A (on the retry list) and names Sub B (readable now) as not collected.
        if ($First) { $null = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C' -Scenario @{ FailIds = @('A', 'C'); NoRoleIds = @('B') } }
        $R = script:Invoke-Step -CaseHome $CaseHome -Names 'A', 'B', 'C' -Scenario $Scenario -ExtraArguments $Given
        $At = [array]::IndexOf([string[]]$R.Text, '================ Summary ================')
        $At | Should -BeGreaterOrEqual 0 -Because $R.Why
        $End = @($R.Text | Select-Object -Skip $At)
        $End | Should -Contain $script:SkipEnd -Because $R.Why
        # Each line of the end that names a command, typed to the letter, gives the same command.
        $Ways = @($End | Where-Object { $_ -match 'the same command without' })
        $Ways.Count | Should -BeGreaterOrEqual 2 -Because $R.Why
        @($Ways | ForEach-Object { (Get-RdaTypedAdviceArguments -Line $_ -Arguments $Given) -join ' ' } | Sort-Object -Unique) | Should -Be @('-Resume') -Because ($Ways -join "`n")
        @($End | Where-Object { $_ -match 're-run' }) | Should -BeNullOrEmpty -Because $R.Why
    }
}
