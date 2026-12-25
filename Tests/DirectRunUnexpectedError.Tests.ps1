# End of a direct run that met an error no step of it takes
# Run with: Invoke-Pester ./Tests/DirectRunUnexpectedError.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# ResourceInventory.ps1 runs with the error preference 'silentlycontinue'. A
# command that is not there, or a throw that nothing catches, then skips its own
# line with no word and the run goes on, so a run without its billing rows, or
# with no resources at all, would end with exit 0. A direct run must not: it
# prints and logs the error, and its last lines, its exit code and the files on
# disk say the same thing.
#   - In the consumption phase the report is kept, each subscription the phase
#     did not come to the end of is named as incomplete, and the run exits 3.
#   - Anywhere before the report zip is written there is no zip, and it exits 2.
#   - After the zip is written it exits 2, or 3 (5) when the lines on missing
#     data are printed already.
# Under -RunAllSubs the error goes on to the caller (Run-AllSubscriptions.ps1
# then names the subscription as failed and keeps it on its retry list).
#
# The test copies the scripts to a temp folder, puts one error before a line of
# a step, and runs the REAL ResourceInventory.ps1 in a child pwsh through the
# shared offline harness (Tests/Helpers/PlantedRun.ps1). Placeholder ids and
# generic names only; no live Azure.
#
# Not run on Windows: the stand-ins are written for the Unix paths.

BeforeDiscovery {
    $Main = 'ResourceInventory.ps1'
    $Stopped = 'The run stopped on an error at line \d+ of ResourceInventory\.ps1: '
    $NoReport = 'No report was written: the run stopped before its end\. See the error above, fix the cause and re-run\.'
    $NoZip = 'No report was written: \S+\.zip was not created\. See the errors above, fix the cause and re-run\.'
    $WithReport = 'The report \S+\.zip was written, but the run stopped before its end\. Run the same command again\.'
    $Collection = 'The collection stopped before its end, so this run makes no report: '
    # Before: the line the error is put before; Lead: what runs first; Says: the line that names the error; Last: the last line.
    $Steps = @(
        @{ Step = 'the start of the script'; File = $Main; Before = 'if ($DebugMode) { $DebugPreference = ''Continue'' }'; Exit = 2; Zips = 0; Says = $Stopped; Last = $NoReport }
        @{ Step = 'the pre-flight checks'; File = $Main; Before = '    Write-Host "Running pre-flight checks..." -ForegroundColor Cyan'; Exit = 2; Zips = 0; Says = $Stopped; Last = $NoReport }
        @{ Step = 'the setup'; File = $Main; Before = "    CheckVersion`n    CheckCliRequirements"; Exit = 2; Zips = 0; Says = $Stopped; Last = $NoReport }
        @{ Step = 'the subscription list'; File = $Main; Before = '        $SubscriptionCount = $Subscriptions.Count'; Exit = 2; Zips = 0; Says = $Stopped; Last = $NoReport }
        @{ Step = 'the role check'; File = $Main; Before = '            $AccessDecision = Resolve-AccessPreflight'; Exit = 2; Zips = 0; Says = $Stopped; Last = $NoReport }
        @{ Step = 'the resource read'; File = $Main; Before = '            Write-Log -Message (''Extracting Resources from Subscription: '' + $SubscriptionID) -Severity ''Success'''; Exit = 2; Zips = 0; Says = $Stopped; Last = $NoReport }
        @{ Step = 'the metrics phase'; File = $Main; Before = '            Write-Log -Message (''Running Metrics Jobs'') -Severity ''Success'''; Exit = 2; Zips = 0; Says = $Collection; Last = $NoZip }
        @{ Step = 'the collectors'; File = $Main; Before = '        $CollectorFailureCircuitBreakerThreshold = '; Exit = 2; Zips = 0; Says = $Collection; Last = $NoZip }
        @{ Step = 'the release after the inventory is written'; File = $Main; Before = '    [System.GC]::WaitForPendingFinalizers()'; Exit = 2; Zips = 0; Says = $Collection; Last = $NoZip }
        @{ Step = 'the HTML report'; File = $Main; Before = '        Write-Log -Message (''Creating Summary Report'') -Severity ''Info'''; Exit = 2; Zips = 0; Says = 'HTML report generation FAILED: '; Last = $NoZip }
        @{ Step = 'the HTML report, after the page is written'; File = $Main; Lead = 'ProcessSummary; '; Before = "    ProcessSummary`n}"; Exit = 2; Zips = 0; Says = 'HTML report generation FAILED: '; Last = $NoZip }
        @{ Step = 'the list of files to zip'; File = $Main; Before = '$JsonFiles = @(Get-ChildItem -LiteralPath'; Exit = 2; Zips = 0; Says = $Stopped; Last = $NoReport }
        @{ Step = 'the last lines'; File = $Main; Before = 'Write-SkippedSubscriptionSummary -Decision $script:AccessSkipped'; Exit = 2; Zips = 1; Says = $Stopped; Last = $WithReport }
        @{ Step = 'the exit code'; File = $Main; Before = '    $DirectExitCode = if ('; Exit = 2; Zips = 1; Says = $Stopped; Last = $WithReport }
    )
    $Kinds = @(
        @{ Kind = 'a command that is not there'; Put = 'Invoke-NoSuchThing'; Text = "The term 'Invoke-NoSuchThing' is not recognized" }
        @{ Kind = 'a throw'; Put = "throw 'planted error'"; Text = 'planted error' }
    )
    $script:Cases = @(foreach ($Step in $Steps) { foreach ($Kind in $Kinds) { $Step + $Kind } })
    $script:Kinds = $Kinds
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers/PlantedRun.ps1')
    $script:Folder = New-PlantedRunFolder
    $script:SubA = '12345678-1234-1234-1234-123456789012'
    $script:SubB = '12345678-1234-1234-1234-123456789013'
    $script:BillStep = '            $ContextOk = $false'

    # A run with $Put on a line of its own before the text $Before.
    function Invoke-ErrorRun
    {
        param([string]$File = 'ResourceInventory.ps1', [string]$Before, [string]$Put, [string[]]$More = @(), [switch]$AsCommand)
        Invoke-PlantedRun -Folder $script:Folder -File $File -Find $Before -Replace ($Put + "`n" + $Before) -More $More -AsCommand:$AsCommand
    }
}

AfterAll {
    if ($script:Folder -and (Test-Path -LiteralPath $script:Folder.WorkDir)) { Remove-Item -LiteralPath $script:Folder.WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Direct run that meets <Kind> in <Step>' -Skip:$IsWindows -ForEach $script:Cases {
    It 'names the error, exits <Exit>, leaves <Zips> report zip(s) and its last line says so' {
        $Run = Invoke-ErrorRun -File $File -Before $Before -Put ($Lead + $Put)
        $Run.Console | Should -Match ('(?m)' + $Says + [regex]::Escape($Text))
        $Run.Last | Should -Match ($Last + '$')
        $Run.Zips | Should -HaveCount $Zips
        $Run.Exit | Should -Be $Exit
    }
}

Describe 'Direct run that meets <Kind> in the consumption phase' -Skip:$IsWindows -ForEach $script:Kinds {
    It 'keeps the report, names the subscription as incomplete with the command that collects it again, logs the error and exits 3' {
        $Run = Invoke-ErrorRun -Before $script:BillStep -Put $Put
        $Run.Zips | Should -HaveCount 1 -Because $Run.Console
        $Run.Console | Should -Match ('Consumption query failed for Demo Subscription 1: {0}.*\(the consumption phase stopped before its end; this subscription''s consumption is INCOMPLETE\)' -f [regex]::Escape($Text))
        $Run.ErrorLog | Should -Match ('Consumption query failed for Demo Subscription 1: ' + [regex]::Escape($Text))
        $End = $Run.Console.Substring($Run.Console.LastIndexOf('================= FAILED (consumption) =================', [System.StringComparison]::Ordinal))
        $End | Should -Match ('(?m)^  - Demo Subscription 1 \({0}\)$' -f $script:SubA)
        $End | Should -Match ('(?m)^  \./ResourceInventory\.ps1 .*-SubscriptionID {0} ' -f $script:SubA)
        $Run.Exit | Should -Be 3
    }

    It 'exits 3 and not 2 when it meets it at the exit code too, after the FAILED lines' {
        $Run = Invoke-ErrorRun -Before '    $DirectExitCode = if (' -Put $Put -More '-FailFirstRunConsumption'
        $Run.Console | Should -Match 'FAILED \(consumption\)'
        $Run.Console | Should -Match ('The run stopped on an error at line \d+ of ResourceInventory\.ps1: ' + [regex]::Escape($Text))
        $Run.Exit | Should -Be 3
    }

    It 'gives the error to its caller under -RunAllSubs, with no line of its own' {
        $Run = Invoke-ErrorRun -Before $script:BillStep -Put $Put -More '-RunAllSubs'
        $Run.Console | Should -Match ([regex]::Escape($Text))
        $Run.Console | Should -Not -Match 'The run stopped on an error|Consumption query failed'
        $Run.Zips | Should -HaveCount 0
        # The caller, the harness, does not take it either, so pwsh ends with 1.
        $Run.Exit | Should -Be 1
    }
}

Describe 'Direct run started by a command text that meets an error' -Skip:$IsWindows {
    It 'names the script and the line of the error, as one started as a file does' {
        $AsFile, $AsCommand = foreach ($Way in $false, $true) { Invoke-ErrorRun -Before '$JsonFiles = @(Get-ChildItem -LiteralPath' -Put "throw 'planted error'" -AsCommand:$Way }
        $Line = @($AsFile.Console -split "`n" | Where-Object { $_ -match 'The run stopped on an error' })
        $Line | Should -HaveCount 1 -Because $AsFile.Console
        $Line[0] | Should -Match 'The run stopped on an error at line \d+ of ResourceInventory\.ps1: planted error$'
        $Said = $Line[0].Substring($Line[0].IndexOf('The run stopped', [System.StringComparison]::Ordinal))
        @($AsCommand.Console -split "`n" | Where-Object { $_.EndsWith($Said, [System.StringComparison]::Ordinal) }) | Should -HaveCount 1 -Because $AsCommand.Console
        $AsCommand.Exit | Should -Be 2
    }
}

Describe 'Direct run whose usage file is lost before the report is zipped' -Skip:$IsWindows {
    BeforeAll { $script:EndStep = '$ConsumptionCreated = Test-Path' }

    It 'says so, makes no report and exits 2 when the file is <Lost>, and gives the error to its caller under -RunAllSubs' -ForEach @(
        @{ Lost = 'gone'; Put = 'Remove-Item -LiteralPath $Global:ConsumptionFileCsv'; Says = 'the file is not there' }
        @{ Lost = 'empty'; Put = '[System.IO.File]::WriteAllText($Global:ConsumptionFileCsv, [string]::Empty)'; Says = 'the file is empty' }
        @{ Lost = 'hidden'; Put = '$Global:ConsumptionFileCsv = (Rename-Item -LiteralPath $Global:ConsumptionFileCsv -NewName (''.'' + (Split-Path -Leaf $Global:ConsumptionFileCsv)) -PassThru).FullName'; Says = 'Could not find item ' }
        @{ Lost = 'closed to the run'; Put = '[System.IO.File]::SetUnixFileMode($Global:ConsumptionFileCsv, [System.IO.UnixFileMode]::None)'; Says = 'Permission denied' }
    ) {
        if ($Lost -eq 'closed to the run' -and (& id -u) -eq '0') { Set-ItResult -Skipped -Because 'this user reads every file'; return }
        $Line = 'The usage file \S+\.csv cannot be read back, so the 1 usage row\(s\) this run wrote would be missing from the report: ' + $Says
        $Run = Invoke-ErrorRun -Before $script:EndStep -Put $Put
        $Run.Console | Should -Match $Line
        $Run.Last | Should -Match 'No report was written: the run stopped before its end\.'
        $Run.Zips | Should -HaveCount 0
        $Run.Exit | Should -Be 2
        # The caller keeps the subscription for the next run.
        $Caller = Invoke-ErrorRun -Before $script:EndStep -Put $Put -More '-RunAllSubs'
        $Caller.Console | Should -Match 'The usage file'
        $Caller.Zips | Should -HaveCount 0
        $Caller.Exit | Should -Be 1
    }

    It 'writes the header alone and exits 0 for <Name>' -ForEach @(
        @{ Name = 'a subscription with no usage'; More = @('-NoResources') }
        @{ Name = 'a run with -SkipConsumption'; More = @('-SkipConsumption') }
    ) {
        $Run = Invoke-ErrorRun -Before $script:EndStep -Put 'if (Test-Path -LiteralPath $Global:ConsumptionFileCsv) { Remove-Item -LiteralPath $Global:ConsumptionFileCsv }' -More $More
        $Run.Console | Should -Not -Match 'cannot be read back|stopped on an error'
        $Csv = @(Get-ChildItem -LiteralPath $Run.Out -Filter 'Consumption_*.csv' -File)
        $Csv | Should -HaveCount 1
        @(Get-Content -LiteralPath $Csv[0].FullName) | Should -HaveCount 1
        $Run.Zips | Should -HaveCount 1
        $Run.Exit | Should -Be 0
    }
}

Describe 'Direct run over two subscriptions whose consumption phase stops at the second' -Skip:$IsWindows {
    It 'names the second only and keeps the rows of the first' {
        $Run = Invoke-ErrorRun -Before $script:BillStep -Put "if (`$sub.Id -eq '$script:SubB') { throw 'planted error' }" -More '-AllSubs', '-SubIds', ($script:SubA + ',' + $script:SubB)
        $Run.Console | Should -Match 'Consumption \(billing\) data is missing or incomplete for 1 subscription\(s\):'
        $End = $Run.Console.Substring($Run.Console.LastIndexOf('================= FAILED (consumption) =================', [System.StringComparison]::Ordinal))
        $End | Should -Match ('(?m)^  - Demo Subscription 2 \({0}\)$' -f $script:SubB)
        $End | Should -Not -Match 'Demo Subscription 1'
        $Run.Csv | Should -HaveCount 1
        $Run.Exit | Should -Be 3
    }

    It 'names a subscription the phase left out with no error as well' {
        $Run = Invoke-ErrorRun -Before $script:BillStep -Put "if (`$sub.Id -eq '$script:SubB') { return }" -More '-AllSubs', '-SubIds', ($script:SubA + ',' + $script:SubB)
        $Run.Console | Should -Match 'Consumption query failed for Demo Subscription 2: the consumption phase ended before it \('
        $Run.Exit | Should -Be 3
    }
}

Describe 'Direct run that meets no such error' -Skip:$IsWindows {
    It 'exits 0 with its report for <Name>' -ForEach @(
        @{ Name = 'one subscription'; More = @() }
        @{ Name = 'a subscription with no resources and no usage'; More = @('-NoResources') }
        @{ Name = 'two subscriptions'; More = @('-AllSubs', '-SubIds', '12345678-1234-1234-1234-123456789012,12345678-1234-1234-1234-123456789013') }
        @{ Name = 'a run with -SkipMetrics and -SkipConsumption'; More = @('-SkipMetrics', '-SkipConsumption') }
    ) {
        $Run = Invoke-ErrorRun -More $More
        $Run.Console | Should -Not -Match 'stopped before its end|stopped on an error|FAILED|INCOMPLETE'
        $Run.Zips | Should -HaveCount 1
        $Run.Console | Should -Match '(?m)Reporting Data File: \S+\.zip$'
        $Run.Exit | Should -Be 0
    }

    It 'goes on without a transcript when none can be started, and says so' {
        $Run = Invoke-ErrorRun -Before '    try { Start-Transcript' -Put "function Start-Transcript { throw 'planted error' }"
        $Run.Console | Should -Match 'No transcript of this run: planted error'
        $Run.Zips | Should -HaveCount 1
        $Run.Exit | Should -Be 0
    }
}

Describe 'Get-ConsumptionNotEndedEntries' {
    BeforeAll {
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
        $script:Run = @([pscustomobject]@{ Id = 'a'; Name = 'Sub A' }, [pscustomobject]@{ Id = 'b'; Name = 'Sub B' }, [pscustomobject]@{ Id = 'c'; Name = 'Sub C' })
    }

    It 'gives an entry for each subscription that neither ended nor has an entry' {
        $Entries = @(Get-ConsumptionNotEndedEntries -Subscriptions $script:Run -Ended @('A') -Entries @([pscustomobject]@{ Id = 'b' }) -ReportFolder 'folder')
        $Entries.Id | Should -Be 'c'
        $Entries[0].Complete | Should -BeFalse
        $Entries[0].ReportFolder | Should -Be 'folder'
    }

    It 'gives none when all ended, for no subscription, and when the phase was skipped for the sign-in' {
        @(Get-ConsumptionNotEndedEntries -Subscriptions $script:Run -Ended @('a', 'b', 'c') -Entries @()) | Should -HaveCount 0
        @(Get-ConsumptionNotEndedEntries -Subscriptions @() -Ended @() -Entries @()) | Should -HaveCount 0
        @(Get-ConsumptionNotEndedEntries -Subscriptions $script:Run -Ended @() -Entries @([pscustomobject]@{ Id = '(auth)' })) | Should -HaveCount 0
    }
}
