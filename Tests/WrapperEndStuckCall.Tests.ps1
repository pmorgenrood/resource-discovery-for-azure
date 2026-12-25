# Requires -Modules Pester
# =============================================================================
# WrapperEndStuckCall.Tests.ps1
#
# How Run-AllSubscriptions.ps1 ends its own process, at each of its last
# exits, while an Azure call it gave up still waits.
#
# WHY THIS TEST EXISTS
# --------------------
# A call given up on a dead connection keeps waiting, and a plain `exit` waits
# for it for good, so the run never ends. Every last exit of the wrapper goes
# through Exit-RdaProcess, which ends the process directly when it owns it.
# These tests prove each of them does: no consolidated zip (exit 2), a
# per-stream state file that could not be moved aside (exit 1), a run with an
# exit code other than 0 (here 3), and a clean run (exit 0).
#
# The seam: the wrapper's own last lines, from "$EndThroughExitRdaProcess =" to
# its end, read from Run-AllSubscriptions.ps1 and run as the startup script of a
# child pwsh after Functions/Common.Functions.ps1, with the variables they read
# set for each case, and a thread job that never returns in the list of
# given-up calls (as a metrics request left on a dead connection is).
#
# No Azure. Run with:
#   Invoke-Pester ./Tests/WrapperEndStuckCall.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:PwshPath = (Get-Process -Id $PID).Path
    $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
    $At = $Wrapper.IndexOf('$EndThroughExitRdaProcess = ', [System.StringComparison]::Ordinal)
    if ($At -lt 0) { throw 'The last exits of Run-AllSubscriptions.ps1 were not found.' }
    $script:Tail = $Wrapper.Substring($At)

    # Runs the tail in a child pwsh with $Settings (variable name to value text)
    # and a stuck call; returns whether it ended within 60 s, its exit code and its text.
    function script:Invoke-Tail
    {
        param([hashtable]$Settings)
        $Script = Join-Path $TestDrive ('tail-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
        $Lines = @(
            ('. ''{0}''' -f [string]((Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1').Replace("'", "''")))
            '$Stuck = Start-ThreadJob -ScriptBlock { [System.Threading.Thread]::Sleep(600000) }'
            '(Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue($Stuck)'
            '$WrapperTranscriptStarted = $false'
            '$WrapperEndsProcess = $true'
            '$BundleBuildError = $null'
            '$InventoryFolderGone = $false'
            '$StreamStateNotMoved = @()'
            '$WrapperExitCode = 0'
        ) + @($Settings.Keys | ForEach-Object { '${0} = {1}' -f [string]($_), [string]($Settings[$_]) })
        Set-Content -LiteralPath $Script -Value ([string](([string[]]$Lines -join "`n") + "`n" + $script:Tail)) -Encoding utf8
        $Start = [System.Diagnostics.ProcessStartInfo]::new($script:PwshPath)
        foreach ($Arg in @('-NoProfile', '-NonInteractive', '-File', $Script)) { $Start.ArgumentList.Add($Arg) }
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        $Child = [System.Diagnostics.Process]::Start($Start)
        $Out = $Child.StandardOutput.ReadToEndAsync()
        $Err = $Child.StandardError.ReadToEndAsync()
        $Ended = $Child.WaitForExit(60000)
        if (-not $Ended) { $Child.Kill($true); $Child.WaitForExit() }
        [pscustomobject]@{ Ended = $Ended; ExitCode = $Child.ExitCode; Text = ($Out.GetAwaiter().GetResult() + $Err.GetAwaiter().GetResult()) }
    }
}

Describe 'The last exits of Run-AllSubscriptions.ps1 with a given-up call still waiting' -Skip:$IsWindows {

    It 'ends its own process with exit <Code> when <Case>' -ForEach @(
        @{ Case = 'no consolidated zip was made'; Settings = @{ BundleBuildError = "'stand-in: the zip could not be built'" }; Code = 2 }
        @{ Case = 'the inventory folder is gone'; Settings = @{ InventoryFolderGone = '$true' }; Code = 2 }
        @{ Case = 'a per-stream state file could not be moved aside'; Settings = @{ StreamStateNotMoved = '@([pscustomobject]@{ Path = ''x'' })' }; Code = 1 }
        @{ Case = 'the run has another exit code'; Settings = @{ WrapperExitCode = '3' }; Code = 3 }
        @{ Case = 'the run is clean'; Settings = @{}; Code = 0 }
    ) {
        $Run = script:Invoke-Tail -Settings $Settings
        $Run.Ended | Should -BeTrue -Because 'a plain exit waits for the stuck call for good'
        $Run.ExitCode | Should -Be $Code -Because $Run.Text
        $Run.Text | Should -MatchExactly 'ending this process directly'
    }
}

# A run started at a prompt, or by a command that does more after it, does not end
# the process: it is the person's. The stuck call must not keep it open once they
# leave it.
Describe 'A process that ran the tool with a given-up call still waiting, once it is left' {
    BeforeAll {
        $script:Inner = Join-Path $TestDrive 'inner.ps1'
        Set-Content -LiteralPath $script:Inner -Encoding utf8 -Value @(
            ('. ''{0}''' -f [string]((Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1').Replace("'", "''")))
            'Start-RdaStopNotice -ScriptPath $PSCommandPath -Line ''stopped'''
            '(Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue((Start-ThreadJob -ScriptBlock { [System.Threading.Thread]::Sleep(600000) }))'
            'Exit-RdaProcess -Code 3 -OwnsProcess $false'
        )
    }

    It 'ends with its own exit code: <Case>' -ForEach @(
        @{ Case = 'a session that is left with exit 7'; Session = $true; Line = 'this PowerShell session closes within about 5 seconds when you leave it.' }
        @{ Case = 'a command that goes on after the run and ends with exit 7'; Session = $false; Line = 'this pwsh process ends within about 5 seconds once its command is done.' }
    ) {
        # Twice in one process: the second run sets nothing up again.
        $Steps = @("& '{0}'" -f $script:Inner.Replace("'", "''")) * 2 + '"run ended: $LASTEXITCODE"' + 'exit 7'
        $Start = [System.Diagnostics.ProcessStartInfo]::new($script:PwshPath)
        foreach ($Arg in @('-NoProfile', '-NonInteractive') + $(if (-not $Session) { '-Command', ($Steps -join '; ') })) { $Start.ArgumentList.Add($Arg) }
        $Start.RedirectStandardInput = $true
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        $Child = [System.Diagnostics.Process]::Start($Start)
        $Out = $Child.StandardOutput.ReadToEndAsync()
        $Err = $Child.StandardError.ReadToEndAsync()
        if ($Session) { foreach ($Step in $Steps) { $Child.StandardInput.WriteLine($Step) } }
        $Child.StandardInput.Close()
        $Ended = $Child.WaitForExit(40000)
        if (-not $Ended) { $Child.Kill($true); $Child.WaitForExit() }
        $Text = $Out.GetAwaiter().GetResult() + $Err.GetAwaiter().GetResult()
        $Text | Should -Match 'run ended: 3' -Because 'the run hands its exit code back and the process goes on'
        $Ended | Should -BeTrue -Because ('the call given up holds the process open for 10 minutes. ' + $Text)
        $Child.ExitCode | Should -Be 7 -Because $Text
        $Text.Contains($Line) | Should -BeTrue -Because $Text
    }
}
