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
        @{ Case = 'a subscription whose report a network stop kept incomplete'; Owed = @{ NetworkStopKept = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) } }
    ) {
        & $script:ClearDueBlock $Owed $script:State | Should -BeFalse
    }
}
