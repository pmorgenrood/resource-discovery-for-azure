# Requires -Modules Pester
# =============================================================================
# NetworkWaitSchedule.Tests.ps1
#
# When the network wait (Wait-RdaNetworkRecovery in Functions/Common.Functions.ps1)
# checks Azure, measured on the real clock.
#
# WHY THIS TEST EXISTS
# --------------------
# The wait checks Azure at 15, 45 and 105 s, then every 120 s, until 10 minutes
# have passed. The failure shape: each failed check's own time (up to 15 s)
# charged to the budget on top of the sleeps, so with slow failed checks the
# later checks move later, the last ones drop, and the run stops after about
# 9 minutes 15 s without seeing Azure come back in the last window. The other
# tests of the wait mock Start-Sleep, so their clock does not move. These tests
# run real sleeps with a short schedule and checks that take a known time, and
# prove that each check starts at its time, that a check in the last window
# before the deadline still runs and can end the wait, that no check runs past
# the deadline, and that the last line states the time measured.
#
# The seam: a Pester mock of the endpoint check that takes 0.6 s or more, and
# of Write-Log. Start-Sleep is real. No network, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkWaitSchedule.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
}

Describe 'Wait-RdaNetworkRecovery on the real clock' {

    BeforeEach {
        Reset-RdaNetworkState
        $script:Starts = [System.Collections.Generic.List[double]]::new()
        $script:Limits = [System.Collections.Generic.List[double]]::new()
        $script:Clock = [System.Diagnostics.Stopwatch]::StartNew()
        Mock Write-Log { }
    }

    AfterEach {
        Reset-RdaNetworkState
    }

    It 'starts each check at its time although each failed check takes 0.6 s, and ends the wait on a check in the last window' {
        # Schedule 1 s: checks at 1, 2, 3 and 4 s before the 5 s deadline. Only the
        # last one finds Azure.
        $script:OkFrom = 4
        Mock Test-RdaAzureEndpoint {
            $script:Starts.Add($script:Clock.Elapsed.TotalSeconds)
            $script:Limits.Add($TimeoutSeconds)
            [System.Threading.Thread]::Sleep(600)
            if ($script:Starts.Count -ge $script:OkFrom) { return [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
            [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'no answer within 15 s' }
        }
        $script:Clock.Restart()
        Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 5 | Should -BeTrue
        $script:Starts.Count | Should -Be 4
        foreach ($I in 0..3)
        {
            $script:Starts[$I] | Should -BeGreaterOrEqual ($I + 1 - 0.05)
            $script:Starts[$I] | Should -BeLessThan ($I + 1 + 1.0)
        }
        Test-RdaNetworkDown | Should -BeFalse
    }

    It 'starts no check at or after the deadline, and ends each check''s own limit at the deadline' {
        # Each failed check takes 1.5 s: check 1 at 1 s ends at 2.5 s, so check 2
        # (due at 2 s) starts at once with 0.5 s left before the 3 s deadline.
        Mock Test-RdaAzureEndpoint {
            $script:Starts.Add($script:Clock.Elapsed.TotalSeconds)
            $script:Limits.Add($TimeoutSeconds)
            [System.Threading.Thread]::Sleep(1500)
            [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'no answer within 15 s' }
        }
        $script:Clock.Restart()
        Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 | Should -BeFalse
        $script:Starts.Count | Should -Be 2
        foreach ($I in 0..($script:Starts.Count - 1))
        {
            $script:Starts[$I] | Should -BeLessThan 3
            $script:Limits[$I] | Should -BeLessOrEqual (3 - $script:Starts[$I] + 0.1)
        }
        Test-RdaNetworkDown | Should -BeTrue
    }

    It 'states the time measured when it gives up' {
        Mock Test-RdaAzureEndpoint {
            $script:Starts.Add($script:Clock.Elapsed.TotalSeconds)
            [System.Threading.Thread]::Sleep(600)
            [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'no answer within 15 s' }
        }
        $script:Clock.Restart()
        Wait-RdaNetworkRecovery -Activity 'a test call' -ScheduleSeconds @(1) -BudgetSeconds 3 | Should -BeFalse
        $Spent = $script:Clock.Elapsed.TotalSeconds
        # Checks due at 1 and 2 s (each starts at most 1 s late), each 0.6 s.
        $script:Starts.Count | Should -Be 2
        $Spent | Should -BeLessThan 3.5
        $Text = '00:' + ([int][math]::Floor($Spent)).ToString('00', [cultureinfo]::InvariantCulture)
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Error' -and ([string]$Message).Contains('could not be reached for ' + $Text + ';', [System.StringComparison]::OrdinalIgnoreCase) }
    }
}
