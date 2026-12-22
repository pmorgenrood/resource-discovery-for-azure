# Requires -Modules Pester
# =============================================================================
# ObfuscateScreenWarning.Tests.ps1
#
# -Obfuscate masks the report files. What Run-AllSubscriptions.ps1 prints is
# not masked: its lines name each subscription and its id, and the wrapper
# transcript (a copy of the screen) keeps them. So a -Obfuscate run says so in
# one warning line, before the first line that names a subscription, and a
# run without -Obfuscate does not print it.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1
# (Tests/Helpers/WrapperProcessHarness.ps1). The wrapper writes to
# C:\InventoryReports on Windows, so this test does not run there. Made-up
# subscription names and placeholder ids only.
#
# Run with:
#   Invoke-Pester ./Tests/ObfuscateScreenWarning.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:Warning = 'WARNING: -Obfuscate masks the report files only. This screen and the wrapper transcript (RunAllSubscriptions_transcript_*.txt) show real subscription names and ids: do not share them.'
}

Describe 'The warning a -Obfuscate run of the wrapper prints about its screen' -Skip:$IsWindows {

    BeforeAll {
        $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
        $script:TestBase = Join-Path $TmpBase ('ObfuscateScreenWarning_' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        $script:Tenant = '12345678-1234-1234-1234-123456789012'

        # One run of the wrapper in its own case folder: its lines, and the text
        # of the wrapper transcript it wrote.
        function script:Invoke-Case
        {
            param([string]$Case, [string[]]$Arguments)
            $CaseHome = Join-Path $script:TestBase $Case
            New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
            $File = Join-Path $CaseHome 'scenario.json'
            $ScenarioJson = [pscustomobject]@{
                Tenant        = $script:Tenant
                Subscriptions = @('A', 'B' | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Contoso Sub ' + $_) } })
            } | ConvertTo-Json -Depth 4
            Set-Content -LiteralPath $File -Value ([string]$ScenarioJson) -Encoding utf8
            $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams 1 -TimeoutSeconds 180 -ExtraArguments $Arguments
            $Transcript = @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Filter 'RunAllSubscriptions_transcript_*.txt' -File -ErrorAction SilentlyContinue)
            $Run | Add-Member -NotePropertyName Transcript -NotePropertyValue $(if ($Transcript.Count -eq 1) { Get-Content -LiteralPath $Transcript[0].FullName -Raw } else { $null })
            $Run | Add-Member -NotePropertyName Why -NotePropertyValue (([string[]]$Run.Text -join "`n") + "`n" + $Run.Error)
            return $Run
        }
    }

    AfterAll {
        if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'prints the warning once under -Obfuscate, before the first line that names a subscription, and the transcript keeps it' {
        $Run = script:Invoke-Case -Case 'masked' -Arguments @('-Obfuscate')
        $Run.Ended | Should -BeTrue -Because $Run.Why
        $Lines = [string[]]$Run.Text
        $At = @(for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -ceq $script:Warning) { $i } })
        $At.Count | Should -Be 1 -Because $Run.Why
        $First = @(for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i].Contains('Contoso Sub ')) { $i } })[0]
        # What the warning says: the screen names the subscriptions by their real names.
        $First | Should -Not -BeNullOrEmpty -Because $Run.Why
        $At[0] | Should -BeLessThan $First -Because $Run.Why
        $Lines | Should -Contain 'Processing subscription: Contoso Sub A (sub-a)'
        $Run.Transcript | Should -Not -BeNullOrEmpty -Because 'the run writes its wrapper transcript'
        $Run.Transcript.Contains($script:Warning) | Should -BeTrue
        $Run.Transcript.Contains('Contoso Sub A') | Should -BeTrue -Because 'the transcript keeps the real names the warning names'
    }

    It 'prints no such warning without -Obfuscate' {
        $Run = script:Invoke-Case -Case 'plain' -Arguments @()
        $Run.Ended | Should -BeTrue -Because $Run.Why
        @([string[]]$Run.Text | Where-Object { $_.Contains('-Obfuscate masks the report files') }) | Should -BeNullOrEmpty
    }
}
