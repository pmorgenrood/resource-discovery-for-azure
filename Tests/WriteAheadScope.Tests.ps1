# Requires -Modules Pester
# =============================================================================
# WriteAheadScope.Tests.ps1
#
# Which key the write-ahead count of a sequential -SubscriptionID run is saved
# under.
#
# WHY THIS TEST EXISTS
# --------------------
# Before it collects a subscription, the wrapper saves one more failed run of
# it in the resume state file (the write-ahead count), so a run that is killed
# mid-way still has that run counted. A run with -SubscriptionID names its
# state file, and reads it back, with the key '<tenant>/subscriptions/<id>'. The
# failure shape: a write-ahead save keyed by the tenant id alone, which the next
# run of the same command reads as another run's file, so the counted run is
# lost. This test kills such a run right after the write-ahead save and reads
# the file with the run's own key.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1),
# which kills the wrapper's process when it is called for sub-a. The wrapper
# writes to C:\InventoryReports on Windows, so this test does not run there.
#
# Run with:
#   Invoke-Pester ./Tests/WriteAheadScope.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('WriteAheadScope_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    # -SubscriptionID takes a subscription GUID only.
    $script:SubA = '11111111-0000-0000-0000-00000000000a'
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A sequential -SubscriptionID run killed after its write-ahead save' -Skip:$IsWindows {

    It 'keeps the counted run under the key its next run reads' {
        $CaseHome = Join-Path $script:TestBase 'case'
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $File = Join-Path $CaseHome 'scenario.json'
        $ScenarioJson = [pscustomobject]@{
            Tenant        = $script:Tenant
            Subscriptions = @([pscustomobject]@{ Id = $script:SubA; Name = 'Sub A' }, [pscustomobject]@{ Id = '22222222-0000-0000-0000-00000000000b'; Name = 'Sub B' })
            KillIds       = @($script:SubA)
        } | ConvertTo-Json -Depth 4
        Set-Content -LiteralPath $File -Value ([string]$ScenarioJson) -Encoding utf8
        $Root = Join-Path $CaseHome 'InventoryReports'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null

        $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams 1 -TimeoutSeconds 180 -ExtraArguments @('-SubscriptionID', $script:SubA)
        $Why = ([string[]]$Run.Text -join "`n") + "`n" + $Run.Error
        $Run.Ended | Should -BeTrue -Because $Why
        # The stand-in was reached, so the write-ahead save came before the kill.
        Test-Path -LiteralPath (Join-Path $CaseHome 'called.txt') | Should -BeTrue -Because $Why
        @(Get-Content -LiteralPath (Join-Path $CaseHome 'called.txt')) | Should -Be @($script:SubA) -Because $Why
        $Run.ExitCode | Should -Not -Be 0 -Because $Why

        $Scope = Get-ResumeStateScope -Tenant $script:Tenant -SubscriptionID $script:SubA
        $State = Get-ResumeStatePath -InventoryRoot $Root -Tenant $Scope
        Test-Path -LiteralPath $State -PathType Leaf | Should -BeTrue -Because $Why
        $Entry = @(Get-FailedAttempts -Path $State -Tenant $Scope | Where-Object { $null -ne $_ -and $_.Id -eq $script:SubA })
        $Entry | Should -HaveCount 1 -Because (Get-Content -LiteralPath $State -Raw)
        [int]$Entry[0].Attempts | Should -Be 1
    }
}
