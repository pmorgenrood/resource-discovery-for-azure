# Requires -Modules Pester
# =============================================================================
# NetworkWaitSchedule.Tests.ps1
#
# When the network wait (Wait-RdaNetworkRecovery in Functions/Common.Functions.ps1)
# checks Azure, and how it gives up, on a clock the test sets.
#
# WHY THIS TEST EXISTS
# --------------------
# The wait checks Azure at 15, 45 and 105 s, then every 120 s; no check of that
# schedule starts at or after 10 minutes. Two failure shapes.
# One: each failed check's own time (up to 15 s) charged to the budget on top of
# the sleeps, so with slow failed checks the later checks move later, the last
# ones drop, and the run stops after about 9 minutes 15 s without seeing Azure
# come back in the last window.
# Two: the wait giving up without having asked Azure after its last pause. A
# laptop sleeps during a pause; on Windows the wait's clock counts that time, so
# on wake the deadline has passed and the run stops although Azure may answer.
# The same when the first check is due at or after the deadline: no check at all.
# And one try right after the wake is not enough: a name lookup fails at once
# while the link is not back yet.
# These tests give the wait a short schedule and checks that take a known time,
# and prove that each check starts within a second after its time, that a check
# in the last window before the deadline still runs and can end the wait, that no
# check of the schedule runs past the deadline, that every way to give up comes
# right after a check that followed the last pause, that this last check lasts
# the check's own 15 s at most (a try that fails before that is made again
# after 3 s, a try that hangs is the only one), and that the last line states the
# time on the wait's clock. And, in a pwsh of its own, that a schedule whose
# sum passes the range of a 32-bit number ends after one check.
#
# The seam: Pester mocks of the endpoint check, of Write-Log, of Start-Sleep and of
# Get-RdaElapsedSeconds, so the clock is a number the test moves: a pause adds its
# seconds (and a jump, when the test lets the machine sleep), a check adds the
# seconds it takes. No real seconds pass, whatever the load of the host. No
# machine is put to sleep: the jump of the clock stands for it. The last test
# runs child pwsh processes, with functions in the place of the endpoint check
# and of Start-Sleep. No network, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkWaitSchedule.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $script:GaveUp = 'Error: [network] Azure could not be reached for {0}; stopping safely. Once Azure can be reached, run the command this run prints at its end to go on.'
    $script:Answered = 'Info: [network] Azure answered again (HTTP 400) after {0}; repeating the same call'
    $script:LastCheck = 'Info: [network] the time for the wait is over; one last check before giving up (health check {0})'
    $script:FailedTry = 'Warning: [network] health check {0}, try {1}: no answer within 15 s'
}

Describe 'Wait-RdaNetworkRecovery on a clock the test sets' {

    BeforeEach {
        Reset-RdaNetworkState
        $script:Fake = 0.0
        # What happened, in order: 'pause' or 'check'.
        $script:Events = [System.Collections.Generic.List[string]]::new()
        $script:Starts = [System.Collections.Generic.List[double]]::new()
        $script:Limits = [System.Collections.Generic.List[double]]::new()
        $script:Lines = [System.Collections.Generic.List[string]]::new()
        # A check takes $script:Takes seconds (one number per check, the last one for the
        # rest) and finds Azure from check $script:OkFrom on.
        $script:Takes = @(0.6)
        $script:OkFrom = [int]::MaxValue
        # The seconds the clock jumps during a pause, by the number of the pause: the machine slept.
        $script:Jumps = @{}
        $script:Pauses = 0
        # False: a pause does not move the clock (a host whose clock stands still).
        $script:PausesMoveTheClock = $true
        Mock Write-Log { $script:Lines.Add(('{0}: {1}' -f $Severity, $Message)) }
        Mock Get-RdaElapsedSeconds { $script:Fake }
        Mock Start-Sleep {
            $script:Pauses++
            $script:Events.Add('pause')
            if ($script:PausesMoveTheClock) { $script:Fake += [double]$Seconds }
            if ($script:Jumps.ContainsKey($script:Pauses)) { $script:Fake += [double]$script:Jumps[$script:Pauses] }
        }
        Mock Test-RdaAzureEndpoint {
            # A wait that does not end would make checks without end: the test stops it.
            if ($script:Starts.Count -ge 60) { throw 'the wait did not end: 60 checks were made' }
            $script:Events.Add('check')
            $script:Starts.Add([math]::Round($script:Fake, 4))
            $script:Limits.Add([math]::Round($TimeoutSeconds, 4))
            $script:Fake += [double]$script:Takes[[math]::Min($script:Starts.Count, $script:Takes.Count) - 1]
            if ($script:Starts.Count -ge $script:OkFrom) { return [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
            [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'no answer within 15 s' }
        }
    }

    AfterEach {
        Reset-RdaNetworkState
    }

    Context 'the checks of the schedule' {

        It 'waits at most 10 minutes with 7 checks, the numbers the guide gives for each parallel stream' {
            $script:Takes = @(15)
            Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
            @($script:Starts) | Should -Be @(15, 45, 105, 225, 345, 465, 585)
            $script:Fake | Should -Be 600
            $Guide = (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'docs/network-resilience.md') -Raw) -replace '\s+', ' '
            $Guide.Contains('each waits at most 10 minutes and asks Azure at most 7 times in one wait, 15, 45, 105, 225, 345, 465 and 585 seconds after its failure.', [System.StringComparison]::Ordinal) | Should -BeTrue
        }

        It 'starts each check within a second after its time although each failed check takes 0.6 s, and ends the wait on a check in the last window' {
            # Schedule 1 s: checks due at 1, 2, 3 and 4 s before the 5 s deadline. Only the last one finds Azure.
            $script:OkFrom = 4
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeTrue
            $script:Starts.Count | Should -Be 4
            foreach ($I in 0..3)
            {
                $script:Starts[$I] | Should -BeGreaterOrEqual ($I + 1)
                $script:Starts[$I] | Should -BeLessThan ($I + 2)
            }
            # The check in the last window gets what is left of the budget, not its full 15 s.
            $script:Limits[3] | Should -BeLessOrEqual (5 - $script:Starts[3] + 0.001)
            Test-RdaNetworkDown | Should -BeFalse
            $script:Lines[-1] | Should -BeExactly ($script:Answered -f '00:05')
        }

        It 'starts no check at or after the deadline, and ends each check''s own limit at the deadline' {
            # Each failed check takes 1.5 s: check 1 at 1 s ends at 2.5 s, so check 2
            # (due at 2 s) starts at once with 0.5 s left before the 3 s deadline.
            $script:Takes = @(1.5)
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 | Should -BeFalse
            $script:Starts.Count | Should -Be 2
            foreach ($I in 0..($script:Starts.Count - 1))
            {
                $script:Starts[$I] | Should -BeLessThan 3
                $script:Limits[$I] | Should -BeLessOrEqual (3 - $script:Starts[$I] + 0.001)
            }
            Test-RdaNetworkDown | Should -BeTrue
        }

        It 'states the time it took when Azure answers in the last window: 01:01' {
            $script:Takes = @(0.4)
            $script:OkFrom = 1
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(61) -BudgetSeconds 100 | Should -BeTrue
            $script:Lines[-1] | Should -BeExactly ($script:Answered -f '01:01')
        }
    }

    Context 'every way to give up comes right after a check that followed the last pause' {

        It 'the next check is due at or after the deadline, after a pause and a check: gives up with no other check, and says 00:03' {
            # Checks due at 1 and 2 s: the first at 1.0 s, the second at 2.6 s (a check starts
            # at most 1 s late); the third is due at the 3 s deadline. The clock reads 3.2 s.
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 | Should -BeFalse
            @($script:Events) | Should -Be @('pause', 'check', 'pause', 'check')
            $script:Fake | Should -BeGreaterThan 3.1
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '00:03')
            @($script:Lines | Where-Object { $_ -like '*one last check*' }) | Should -HaveCount 0
            Test-RdaNetworkDown | Should -BeTrue
        }

        It 'the default schedule, each check failing at once: seven checks, the last at 585 s, and gives up then, before the 600 s: 09:45' {
            $script:Takes = @(0)
            Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
            @($script:Starts) | Should -Be @(15, 45, 105, 225, 345, 465, 585)
            @($script:Events) | Should -Be (@('pause', 'check') * 7)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '09:45')
            @($script:Lines | Where-Object { $_ -like '*one last check*' }) | Should -HaveCount 0
        }

        It 'the default schedule, each check failing after its full 15 s: seven checks, the last at 585 s, and gives up at the deadline with no other check: 10:00' {
            $script:Takes = @(15)
            Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
            @($script:Starts) | Should -Be @(15, 45, 105, 225, 345, 465, 585)
            @($script:Events) | Should -Be (@('pause', 'check') * 7)
            $script:Limits[6] | Should -Be 15
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '10:00')
            Test-RdaNetworkDown | Should -BeTrue
        }

        It 'no time is left because the check before ran past the deadline, with no pause since: gives up with no other check, and says 00:03' {
            # The check at 1 s gets a limit of 2 s and takes 2.5 s (a slow name lookup): the clock reads 3.5 s.
            $script:Takes = @(2.5)
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 | Should -BeFalse
            @($script:Events) | Should -Be @('pause', 'check')
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '00:03')
            @($script:Lines | Where-Object { $_ -like '*one last check*' }) | Should -HaveCount 0
            Test-RdaNetworkDown | Should -BeTrue
        }

        It 'under a millisecond is left after a check, with no pause since: gives up without an error and with no other check, and says 00:02' {
            # The check at 1 s takes 1.9995 s: 0.0005 s is left, less than the smallest limit a check takes.
            $script:Takes = @(1.9995)
            $script:Back = 'not set'
            { $script:Back = Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 } | Should -Not -Throw
            $script:Back | Should -BeFalse
            @($script:Events) | Should -Be @('pause', 'check')
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '00:02')
            Test-RdaNetworkDown | Should -BeTrue
        }
    }

    Context 'the last check, after a pause that ended past the deadline or with no check due before it' {

        It 'the clock passes the deadline during a pause (the machine slept for 4000 s) and every try fails at once: five tries, 3 s apart, each with what is left of the 15 s, then gives up: 66:54' {
            # Check 1 at 1.0 s fails after 0.6 s. During the pause before check 2 the clock
            # jumps: it reads 4002.6 s, long past the 5 s deadline. Each try of the last check
            # fails at once, as a name lookup does while the link is not back.
            $script:Takes = @(0.6, 0)
            $script:Jumps = @{ 2 = 4000 }
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeFalse
            @($script:Events) | Should -Be (@('pause', 'check') * 6)
            @($script:Starts) | Should -Be @(1, 4002.6, 4005.6, 4008.6, 4011.6, 4014.6)
            @($script:Limits) | Should -Be @(4, 15, 12, 9, 6, 3)
            @($script:Lines | Where-Object { $_ -ceq ($script:LastCheck -f 2) }) | Should -HaveCount 1
            foreach ($Try in 1..5) { @($script:Lines | Where-Object { $_ -ceq ($script:FailedTry -f 2, $Try) }) | Should -HaveCount 1 }
            $script:Lines[-2] | Should -BeExactly ($script:FailedTry -f 2, 5)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '66:54')
            Test-RdaNetworkDown | Should -BeTrue
        }

        It 'a try that hangs for its whole 15 s is the only one: no pause and no try after it: 66:57' {
            $script:Takes = @(0.6, 15)
            $script:Jumps = @{ 2 = 4000 }
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeFalse
            @($script:Events) | Should -Be @('pause', 'check', 'pause', 'check')
            $script:Starts[1] | Should -Be 4002.6
            $script:Limits[1] | Should -Be 15
            @($script:Lines | Where-Object { $_ -ceq ($script:LastCheck -f 2) }) | Should -HaveCount 1
            $script:Lines[-2] | Should -BeExactly ($script:FailedTry -f 2, 1)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '66:57')
        }

        It 'a try that takes 5 s: the next try, 3 s later, gets the 7 s that are left and is the last: 66:55' {
            $script:Takes = @(0.6, 5)
            $script:Jumps = @{ 2 = 4000 }
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeFalse
            @($script:Events) | Should -Be @('pause', 'check', 'pause', 'check', 'pause', 'check')
            @($script:Starts) | Should -Be @(1, 4002.6, 4010.6)
            @($script:Limits) | Should -Be @(4, 15, 7)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '66:55')
        }

        It 'a try that takes 11.5 s is the last: under 1 s would be left after the pause, so no pause comes after it and no try: 66:54' {
            $script:Takes = @(0.6, 11.5)
            $script:Jumps = @{ 2 = 4000 }
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeFalse
            @($script:Events) | Should -Be @('pause', 'check', 'pause', 'check')
            @($script:Limits) | Should -Be @(4, 15)
            $script:Lines[-2] | Should -BeExactly ($script:FailedTry -f 2, 1)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '66:54')
        }

        It 'a try that takes 8 s: the next gets the 4 s that are left after the pause, then one of 1 s, and the wait gives up right after it: 66:56' {
            $script:Takes = @(0.6, 8, 0)
            $script:Jumps = @{ 2 = 4000 }
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeFalse
            @($script:Events) | Should -Be (@('pause', 'check') * 4)
            @($script:Starts) | Should -Be @(1, 4002.6, 4013.6, 4016.6)
            @($script:Limits) | Should -Be @(4, 15, 4, 1)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '66:56')
        }

        It 'gives each try what is left of the 15 s to a tenth of a second, rounded down' {
            $script:Takes = @(0.6, 2.35, 0)
            $script:Jumps = @{ 2 = 4000 }
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeFalse
            @($script:Limits) | Should -Be @(4, 15, 9.6, 6.6, 3.6)
        }

        It 'Azure answers the third try of the last check: the wait goes on, and says 66:48' {
            $script:Takes = @(0.6, 0)
            $script:Jumps = @{ 2 = 4000 }
            $script:OkFrom = 4
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeTrue
            @($script:Events) | Should -Be (@('pause', 'check') * 4)
            $script:Starts[3] | Should -Be 4008.6
            $script:Lines[-1] | Should -BeExactly ($script:Answered -f '66:48')
            Test-RdaNetworkDown | Should -BeFalse
        }

        It 'the last pause ends at the deadline (it ran 15 s over) and the try takes its 15 s: the wait takes the budget plus one check''s limit, 10:15, and no longer' {
            # The default schedule; each failed check takes its full limit. The pause before the
            # check due at 585 s ends at 600 s, so no time is left: the last check, one try of 15 s.
            $script:Takes = @(15)
            $script:Jumps = @{ 7 = 15 }
            Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
            @($script:Starts) | Should -Be @(15, 45, 105, 225, 345, 465, 600)
            @($script:Events) | Should -Be (@('pause', 'check') * 7)
            $script:Limits[6] | Should -Be 15
            @($script:Lines | Where-Object { $_ -ceq ($script:LastCheck -f 7) }) | Should -HaveCount 1
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '10:15')
        }

        It 'the first check is due at or after the deadline (schedule <Schedule> s, budget <Budget> s) and the try takes its 15 s: one try, at once, and says 00:15' -ForEach @(
            @{ Schedule = 5; Budget = 5 }
            @{ Schedule = 15; Budget = 10 }
        ) {
            $script:Takes = @(15)
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @($Schedule) -BudgetSeconds $Budget | Should -BeFalse
            @($script:Events) | Should -Be @('check')
            $script:Starts[0] | Should -Be 0
            $script:Limits[0] | Should -Be 15
            @($script:Lines | Where-Object { $_ -ceq ($script:LastCheck -f 1) }) | Should -HaveCount 1
            $script:Lines[-2] | Should -BeExactly ($script:FailedTry -f 1, 1)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '00:15')
            Test-RdaNetworkDown | Should -BeTrue
        }

        It 'the first check is due at the deadline and every try fails at once: five tries at 0, 3, 6, 9 and 12 s, then gives up right after the last: 00:12' {
            $script:Takes = @(0)
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(5) -BudgetSeconds 5 | Should -BeFalse
            @($script:Events) | Should -Be @('check', 'pause', 'check', 'pause', 'check', 'pause', 'check', 'pause', 'check')
            @($script:Starts) | Should -Be @(0, 3, 6, 9, 12)
            @($script:Limits) | Should -Be @(15, 12, 9, 6, 3)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '00:12')
        }

        It 'the tries end after five also on a clock that does not move during the pauses' {
            $script:Takes = @(0)
            $script:PausesMoveTheClock = $false
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(5) -BudgetSeconds 5 | Should -BeFalse
            @($script:Events) | Should -Be @('check', 'pause', 'check', 'pause', 'check', 'pause', 'check', 'pause', 'check')
            @($script:Limits) | Should -Be @(15, 12, 9, 6, 3)
            $script:Lines[-1] | Should -BeExactly ($script:GaveUp -f '00:00')
        }

        It 'the first check is due at the deadline, and Azure answers the first try: goes on, and says 00:00' {
            $script:Takes = @(0.4)
            $script:OkFrom = 1
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(5) -BudgetSeconds 5 | Should -BeTrue
            @($script:Events) | Should -Be @('check')
            $script:Lines[-1] | Should -BeExactly ($script:Answered -f '00:00')
            Test-RdaNetworkDown | Should -BeFalse
        }

        It 'a wait after one that gave up returns false at once: no pause, no check and no line (the wait before it ended on a check)' {
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 | Should -BeFalse
            $script:Events[-1] | Should -Be 'check'
            $EventsBefore = $script:Events.Count
            $LinesBefore = $script:Lines.Count
            Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 | Should -BeFalse
            $script:Events.Count | Should -Be $EventsBefore
            $script:Lines.Count | Should -Be $LinesBefore
        }
    }
}

Describe 'Wait-RdaNetworkRecovery in a pwsh of its own' {

    BeforeAll {
        $script:CountRoot = Join-Path $TestDrive ('wait-count-{0}' -f [guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $script:CountRoot -ItemType Directory
        # The check of Azure, the pause and the log are stand-ins. The log writes the line 'log'. The check writes the
        # line 'check', fails at once, and ends the process with exit code 25 at its 25th call, so a wait that does not
        # end ends the run. The pause takes no time.
        # NormalView: the error's message is written whole, before where it stands.
        $script:CountText = @'
$ErrorActionPreference = '__PREF__'
$ErrorView = 'NormalView'
. '__COMMON__'
function Global:Write-Log { param($Message, $Severity) [Console]::Out.WriteLine('log') }
function Global:Start-Sleep { param($Seconds) }
$Global:RdaTestChecks = 0
function Global:Test-RdaAzureEndpoint { param([double]$TimeoutSeconds) $Global:RdaTestChecks++; [Console]::Out.WriteLine('check'); if ($Global:RdaTestChecks -ge 25) { [Environment]::Exit(25) }; [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'stand-in: no answer' } }
[Console]::Out.WriteLine('before the wait')
__SET__
$Back = Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(__SCHEDULE__) -BudgetSeconds 5
[Console]::Out.WriteLine('after the wait: ' + $Back)
'@
        function Invoke-RdaTestWaitChild
        {
            param([string]$Text)
            $Script = Join-Path $script:CountRoot ('child-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
            Set-Content -LiteralPath $Script -Value $Text -Encoding utf8
            $Start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Script)) { $Start.ArgumentList.Add($Arg) }
            $Start.RedirectStandardOutput = $true
            $Start.RedirectStandardError = $true
            $Start.UseShellExecute = $false
            $Child = [System.Diagnostics.Process]::Start($Start)
            try
            {
                $Out = $Child.StandardOutput.ReadToEndAsync()
                $Err = $Child.StandardError.ReadToEndAsync()
                $Ended = $Child.WaitForExit(60000)
                if (-not $Ended) { $Child.Kill($true); $Child.WaitForExit() }
                [pscustomobject]@{ Ended = $Ended; ExitCode = $Child.ExitCode; Lines = @($Out.GetAwaiter().GetResult() -split "`r?`n" | Where-Object { $_ }); Error = $Err.GetAwaiter().GetResult() }
            }
            finally { $Child.Dispose() }
        }
    }

    It 'gives up after one check when the sum of the schedule passes the range of a 32-bit number (preference <Preference>)' -ForEach @(
        @{ Preference = 'SilentlyContinue' }
        @{ Preference = 'Continue' }
        @{ Preference = 'Stop' }
    ) {
        # Schedule 1 s and 2,147,483,647 s, budget 5 s: the check at 1 s; the next one would be due long after the deadline.
        $Text = $script:CountText.Replace('__PREF__', $Preference).Replace('__COMMON__', (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1').Replace("'", "''")).Replace('__SET__', '').Replace('__SCHEDULE__', '1, 2147483647')
        $Run = Invoke-RdaTestWaitChild -Text $Text
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the wait'
        @($Run.Lines | Where-Object { $_ -eq 'check' }).Count | Should -Be 1
        $Run.Lines | Should -Contain 'after the wait: False'
        $Run.ExitCode | Should -Be 0
    }
}
