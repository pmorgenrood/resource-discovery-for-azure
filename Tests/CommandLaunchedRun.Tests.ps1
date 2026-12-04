# Requires -Modules Pester
# =============================================================================
# CommandLaunchedRun.Tests.ps1
#
# A run started with `pwsh -Command`, as schedulers and pipelines often start
# it, when an Azure call was given up while it still waited
# (Get-RdaCommandLineKind and Exit-RdaProcess in Functions/Common.Functions.ps1).
#
# WHY THIS TEST EXISTS
# --------------------
# A given-up call keeps a thread that a plain `exit` waits for, so the process
# does not end. A run ends its own process at once only when it owns it: as the
# startup script of `pwsh -File`, or of `pwsh -Command` whose text runs only the
# tool's script; pwsh ends a -Command process when its command is done
# (about_Pwsh), so ending it at once cuts nothing short. The failure shape: a
# run started by `pwsh -Command "./Run-AllSubscriptions.ps1"` that leaves its
# process open, or that tells a person with no window to close one. These tests
# prove which command lines count as owned, that such a run ends with its exit
# code, and that a run in any other command line says what to do instead.
#
# The seam: argument lists for the reader; Run-AllSubscriptions.ps1 as its own
# pwsh -Command process against stand-in Azure, a stand-in
# ResourceInventory.ps1 and a compiled cmdlet that never returns
# (Tests/Helpers/WrapperProcessHarness.ps1). The wrapper writes to
# C:\InventoryReports on Windows, so the process test does not run there.
#
# Run with:
#   Invoke-Pester ./Tests/CommandLaunchedRun.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $script:Script = [System.IO.Path]::GetFullPath((Join-Path $TestDrive 'tool/Run-AllSubscriptions.ps1'))
}

Describe 'Get-RdaCommandLineKind' {

    It 'is <Kind> for <Case>' -ForEach @(
        @{ Case = 'an interactive session'; Kind = 'Session'; Rest = @() }
        @{ Case = 'an interactive session with options'; Kind = 'Session'; Rest = @('-NoLogo', '-NoProfile') }
        @{ Case = '-Command & ''<script>'' with arguments'; Kind = 'ScriptOnly'; Rest = @('-NoProfile', '-Command', "& '<script>' -TenantID 'tenant-a' -ParallelStreams 2") }
        @{ Case = '-Command with exit $LASTEXITCODE after the script'; Kind = 'ScriptOnly'; Rest = @('-Command', "& '<script>' -Fresh; exit `$LASTEXITCODE") }
        # Variable names are read without regard to case; under tr-TR a case-blind match that uses the culture reads i and I apart.
        @{ Case = '-Command with exit $lastexitcode in lower case after the script'; Kind = 'ScriptOnly'; Rest = @('-Command', "& '<script>'; exit `$lastexitcode") }
        @{ Case = '-c with the bare script path'; Kind = 'ScriptOnly'; Rest = @('-c', '<script>') }
        @{ Case = '-ExecutionPolicy Bypass before -Command'; Kind = 'ScriptOnly'; Rest = @('-ExecutionPolicy', 'Bypass', '-Command', "& '<script>'") }
        @{ Case = '-EncodedCommand of the script'; Kind = 'ScriptOnly'; Rest = @('-EncodedCommand', '<encoded>') }
        @{ Case = '-Command with more after the script'; Kind = 'Command'; Rest = @('-Command', "& '<script>'; Send-Report") }
        @{ Case = '-Command with a subexpression in an argument'; Kind = 'Command'; Rest = @('-Command', "& '<script>' -TenantID `$(Get-TenantId)") }
        @{ Case = '-Command of another script'; Kind = 'Command'; Rest = @('-Command', "& '/elsewhere/Other.ps1'") }
        @{ Case = '-NoExit before -Command'; Kind = 'Command'; Rest = @('-NoExit', '-Command', "& '<script>'") }
        @{ Case = '-File of the script'; Kind = 'Command'; Rest = @('-File', '<script>') }
        @{ Case = 'the script path as pwsh''s first value'; Kind = 'Command'; Rest = @('<script>') }
    ) {
        $Encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes(("& '{0}'" -f [string]($script:Script))))
        $Arguments = @('/usr/bin/pwsh') + @($Rest | ForEach-Object { $_.Replace('<script>', $script:Script).Replace('<encoded>', $Encoded) })
        Get-RdaCommandLineKind -ScriptPath $script:Script -ProcessArguments $Arguments | Should -Be $Kind
    }

    It 'is Command for a command line it cannot read' {
        Get-RdaCommandLineKind -ScriptPath $script:Script -ProcessArguments @('/usr/bin/pwsh', '-EncodedCommand', 'not base64 at all') | Should -Be 'Command'
    }
}

Describe 'Run-AllSubscriptions.ps1 under pwsh -Command with a call that never returns' -Skip:$IsWindows {

    BeforeAll {
        $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
        $script:TestBase = Join-Path $TmpBase ('CommandLaunchedRun_' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        $script:Tenant = '12345678-1234-1234-1234-123456789012'
    }

    AfterAll {
        if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'ends its process with the run''s exit code and gives no advice meant for a prompt' {
        $CaseHome = Join-Path $script:TestBase 'case'
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $File = Join-Path $CaseHome 'scenario.json'
        $ScenarioJson = [pscustomobject]@{
            Tenant        = $script:Tenant
            Subscriptions = @('A', 'B' | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Sub ' + $_) } })
            NetDownIds    = @('sub-a')
            StuckCall     = $true
        } | ConvertTo-Json -Depth 4
        Set-Content -LiteralPath $File -Value ([string]$ScenarioJson) -Encoding utf8
        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams 1 -TimeoutSeconds 180 -Launch Command
        $Why = ([string[]]$Run.Text -join "`n") + "`n" + $Run.Error
        $Run.Ended | Should -BeTrue -Because ('a given-up call must not keep a -Command run open: ' + $Why)
        $Run.ExitCode | Should -Be 2 -Because $Why
        ([string[]]$Run.Text -join "`n") | Should -MatchExactly 'ending this process directly'
        ([string[]]$Run.Text -join "`n") | Should -Not -MatchExactly 'close its window'
    }
}
