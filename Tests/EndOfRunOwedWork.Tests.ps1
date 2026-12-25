#Requires -Modules Pester
# =============================================================================
# EndOfRunOwedWork.Tests.ps1
#
# The end of Run-AllSubscriptions.ps1 decides from the work a run leaves owed
# what the guide of its RunSummary.log names. A run whose only open items are
# retry-list entries the subscription listing does not show (Not Listed) gets a
# guide that names no command (-NotListedOnly). A run that also has a
# subscription it did not collect because the sign-in to Azure ran out has a
# way on: the run that continues it, after a new sign-in. Its guide names it.
#
# It also decides whether the run clears its resume state ($ClearStateDue):
# only when nothing is owed. A subscription that failed, one the network let no
# run reach, one the lost sign-in left, and one a network stop kept with an
# incomplete report are each owed to the run that continues this one.
#
# And whether a subscription is left on no retry list ($OnNoRetryList), so that
# the summary does not name -ResumeFailedOnly as a way on: a retry of the list
# would leave it out. One the lost sign-in left not started is such a
# subscription unless the retry list holds it, and the two lines the summary
# prints then name Sign-In Ran Out, where it is listed.
#
# The seam: the wrapper's own statements, read from Run-AllSubscriptions.ps1
# with the PowerShell parser and run here with the variables they read.
#
# Run with:
#   Invoke-Pester ./Tests/EndOfRunOwedWork.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')

    $Tokens = $null
    $ParseErrors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$Tokens, [ref]$ParseErrors)

    # The -NotListedOnly argument of the wrapper's one call of Get-RunSummaryLogContent.
    $Calls = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Get-RunSummaryLogContent' }, $true))
    if ($Calls.Count -ne 1) { throw "Expected one call of Get-RunSummaryLogContent in the wrapper, found $($Calls.Count)." }
    $Switch = @($Calls[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'NotListedOnly' })
    if ($Switch.Count -ne 1 -or $null -eq $Switch[0].Argument) { throw 'Expected the call to give -NotListedOnly:(...) once.' }
    $script:NotListedOnlyBlock = [scriptblock]::Create(
        "param(`$RetryNotListed, `$RetryOwedCount, `$FailedSubscriptions, `$NotAttemptedSubscriptions, `$SignInStopSubscriptions, `$NotCollected, `$ZipOwedIds, `$MissingReportCount)`n" +
        $Switch[0].Argument.Extent.Text)

    # $ClearStateDue, the test of the clear of the resume state at the end of the run.
    $ClearDue = @($Ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('$ClearStateDue = ') })
    if ($ClearDue.Count -ne 1) { throw "Expected one `$ClearStateDue in the wrapper, found $($ClearDue.Count)." }
    $script:ClearDueBlock = [scriptblock]::Create(
        "param([hashtable]`$Owed, `$ResumeStateFile)`n" +
        "`$FailedSubscriptions = @(); `$RetryOwedCount = 0; `$NotCollected = @(); `$ZipOwedIds = @(); `$BundleBuildError = `$null; `$MissingReportCount = 0; `$UnreadableStreamSummaries = @(); `$LeftStreamFiles = @(); `$RunEndUnreadable = `$false; `$NotAttemptedSubscriptions = @(); `$SignInStopSubscriptions = @(); `$NetworkStopKept = @()`n" +
        "foreach (`$Name in @(`$Owed.Keys)) { Set-Variable -Name `$Name -Value `$Owed[`$Name] }`n" +
        $ClearDue[0].Extent.Text + "`n" +
        "& `$ClearStateDue")

    # The statements that work out $OnNoRetryList, in the wrapper's order, run with the lists they read.
    $OffList = @($Ast.EndBlock.Statements | Where-Object { $_.Extent.Text -match '^\$(OnRetryListIds|FailedOffRetryList|NotReachedOffRetryList|SignInStopOffRetryList|NoOutcomeOffRetryList|OnNoRetryList) = ' })
    if (@($OffList | Where-Object { $_.Extent.Text.StartsWith('$OnNoRetryList = ') }).Count -ne 1) { throw 'Expected one $OnNoRetryList in the wrapper.' }
    $script:OnNoRetryListBlock = [scriptblock]::Create(
        "param([hashtable]`$Left)`n" +
        "`$FailedAttempts = @(); `$FailedSubscriptionDetail = @(); `$NotAttemptedSubscriptions = @(); `$SignInStopSubscriptions = @(); `$NoOutcome = @(); `$NotCollected = @()`n" +
        "foreach (`$Name in @(`$Left.Keys)) { Set-Variable -Name `$Name -Value `$Left[`$Name] }`n" +
        (@($OffList | ForEach-Object { $_.Extent.Text }) -join "`n") + "`n" +
        "`$OnNoRetryList")
    # The text of the Write-Host in each branch the summary takes on $OnNoRetryList alone.
    $script:OnNoRetryListLines = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.IfStatementAst] }, $true) |
            ForEach-Object { $_.Clauses } | Where-Object { $_.Item1.Extent.Text -eq '$OnNoRetryList' } | ForEach-Object {
                $Said = $_.Item2.Find({ param($N) $N -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $N.Parent -is [System.Management.Automation.Language.CommandAst] -and $N.Parent.GetCommandName() -eq 'Write-Host' -and $N.Parent.CommandElements[0] -ne $N }, $true)
                if ($null -ne $Said) { $Said.Value }
            })

    $script:NotListed = @([pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' })
    $script:SignInStop = @([pscustomobject]@{ Id = 'sub-c'; Name = 'Sub C'; Reason = 'the sign-in to Azure ran out' })
    $script:NotListedGuide = '  Not Listed only: while the subscription listing leaves them out, every run ends with exit code 2 again, so no command is named here; see Not Listed above.'

    # The guide of RunSummary.log for a run whose retry list holds only the Not Listed entry, as the wrapper
    # writes it with the -NotListedOnly it works out.
    function script:Get-Guide([bool]$NotListedOnly)
    {
        $Lines = @(Get-RunSummaryLogContent -InvocationParameters @{} -Version '3.2.3' -Visible 3 -Eligible 3 -Processed 3 -RetryNotListed $script:NotListed -WorkLeft -NotListedOnly:$NotListedOnly)
        $At = [array]::IndexOf([string[]]$Lines, 'Which flag to use (this run is not complete):')
        if ($At -lt 0) { return @() }
        @($Lines[($At + 1)..($Lines.Count - 1)] | Where-Object { $_.StartsWith('  ', [System.StringComparison]::Ordinal) })
    }
}

Describe 'The guide of a run whose retry list holds only a Not Listed entry' {
    It 'names no command when nothing else is owed' {
        $Only = & $script:NotListedOnlyBlock $script:NotListed 1 @() @() @() @() @() 0
        $Only | Should -BeTrue
        (script:Get-Guide $Only) | Should -Contain $script:NotListedGuide
    }

    It 'names the run that continues it when a subscription was also left not collected because the sign-in ran out' {
        # A subscription the sign-in stop left is on no retry list ($RetryOwedCount counts the Not Listed entry only).
        $Only = & $script:NotListedOnlyBlock $script:NotListed 1 @() @() $script:SignInStop @() @() 0
        $Only | Should -BeFalse
        $Guide = script:Get-Guide $Only
        $Guide | Should -Not -Contain $script:NotListedGuide
        @($Guide | Where-Object { $_ -like '  Run stopped part way, or not everything done: ./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Resume*' }) | Should -HaveCount 1 -Because ($Guide -join "`n")
    }
}

Describe 'The clear of the resume state at the end of the run' {
    BeforeEach {
        $script:State = Join-Path $TestDrive '.resume-state-t.json'
        Set-Content -LiteralPath $script:State -Value '{}'
    }

    It 'clears it when nothing is owed' {
        & $script:ClearDueBlock @{} $script:State | Should -BeTrue
    }

    It 'keeps it for <Case>' -ForEach @(
        @{ Case = 'a subscription that failed'; Owed = @{ FailedSubscriptions = @('Sub A') } }
        @{ Case = 'a subscription the run did not reach because Azure could not be reached'; Owed = @{ NotAttemptedSubscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) } }
        @{ Case = 'a subscription the run did not collect because the sign-in ran out'; Owed = @{ SignInStopSubscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) } }
        @{ Case = 'a subscription with no report and no record of why'; Owed = @{ NoOutcome = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) } }
        @{ Case = 'an exit code that comes from the records alone'; Owed = @{ ExitCodeFromRecords = $true } }
        @{ Case = 'a subscription whose report a network stop kept incomplete'; Owed = @{ NetworkStopKept = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) } }
    ) {
        & $script:ClearDueBlock $Owed $script:State | Should -BeFalse
    }
}

Describe 'A subscription on no retry list at the end of the run' {
    It 'is one the lost sign-in left not started that the retry list does not hold' {
        & $script:OnNoRetryListBlock @{ SignInStopSubscriptions = $script:SignInStop } | Should -BeTrue
    }

    It 'is one with no report and no record of why that the retry list does not hold' {
        & $script:OnNoRetryListBlock @{ NoOutcome = $script:SignInStop } | Should -BeTrue
        & $script:OnNoRetryListBlock @{ NoOutcome = $script:SignInStop; FailedAttempts = @([pscustomobject]@{ Id = 'sub-c' }) } | Should -BeFalse
    }

    It 'is not one the lost sign-in left that the retry list holds' {
        & $script:OnNoRetryListBlock @{ SignInStopSubscriptions = $script:SignInStop; FailedAttempts = @([pscustomobject]@{ Id = 'sub-c' }) } | Should -BeFalse
    }

    It 'is named under Sign-In Ran Out in the two lines the summary prints while one is left' {
        $script:OnNoRetryListLines | Should -HaveCount 2
        foreach ($Line in $script:OnNoRetryListLines) { $Line | Should -BeLike '*under Not Collected or Sign-In Ran Out below*' }
    }
}
