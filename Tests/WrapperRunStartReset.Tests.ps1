# Requires -Modules Pester
# =============================================================================
# WrapperRunStartReset.Tests.ps1
#
# A second Run-AllSubscriptions.ps1 run in the same PowerShell session after a
# run that lost the network.
#
# WHY THIS TEST EXISTS
# --------------------
# Once the network wait gives up, $Global:RdaNetworkDown stays set in the
# session, and every later call stops waiting at once. A PowerShell window keeps
# its globals between runs, so a second run in the same window would stop on
# its first subscription although Azure is back, unless the wrapper resets the
# network state at its start (Reset-RdaNetworkState). This test proves that the
# second run collects every subscription.
#
# The seam: one pwsh process that runs the wrapper twice (pwsh -Command), against
# stand-in Azure and a stand-in ResourceInventory.ps1 whose scenario file is
# swapped between the runs (Tests/Helpers/WrapperProcessHarness.ps1). The wrapper
# writes to C:\InventoryReports on Windows, so this test does not run there.
#
# Run with:
#   Invoke-Pester ./Tests/WrapperRunStartReset.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('WrapperRunStartReset_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A wrapper run after one that lost the network, in the same session' -Skip:$IsWindows {

    It 'starts with the network state reset and collects every subscription' {
        $CaseHome = Join-Path $script:TestBase 'case'
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $Subs = @('A', 'B' | ForEach-Object { [pscustomobject]@{ Id = ('sub-' + $_.ToLowerInvariant()); Name = ('Sub ' + $_) } })
        $First = Join-Path $CaseHome 'first.json'
        $Second = Join-Path $CaseHome 'second.json'
        Set-Content -LiteralPath $First -Value ([string]([pscustomobject]@{ Tenant = $script:Tenant; Subscriptions = $Subs; NetDownIds = @('sub-a') } | ConvertTo-Json -Depth 4)) -Encoding utf8
        Set-Content -LiteralPath $Second -Value ([string]([pscustomobject]@{ Tenant = $script:Tenant; Subscriptions = $Subs } | ConvertTo-Json -Depth 4)) -Encoding utf8
        $Command = [string[]]@(
            ("& '{0}' -TenantID '{1}' -ParallelStreams 1" -f [string]($script:Tool.Wrapper), [string]($script:Tenant))
            "[Console]::Out.WriteLine('marker: first run ended ' + `$LASTEXITCODE)"
            ("`$env:RDA_STANDIN_AZURE = '{0}'" -f [string]($Second))
            ("& '{0}' -TenantID '{1}' -ParallelStreams 1 -Fresh" -f [string]($script:Tool.Wrapper), [string]($script:Tenant))
            "[Console]::Out.WriteLine('marker: second run ended ' + `$LASTEXITCODE)"
        ) -join '; '
        $Info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
        foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', $Command)) { $Info.ArgumentList.Add($Arg) }
        $Info.UseShellExecute = $false
        $Info.RedirectStandardInput = $true
        $Info.RedirectStandardOutput = $true
        $Info.RedirectStandardError = $true
        $Info.Environment['HOME'] = $CaseHome
        $Info.Environment['RDA_STANDIN_HOME'] = $CaseHome
        $Info.Environment['PSModulePath'] = $script:Tool.Modules
        $Info.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
        $Info.Environment['PATH'] = $script:Tool.Bin + [IO.Path]::PathSeparator + $env:PATH
        $Info.Environment['RDA_STANDIN_AZURE'] = $First
        $Info.Environment['NO_COLOR'] = '1'
        $Proc = [System.Diagnostics.Process]::Start($Info)
        $Proc.StandardInput.Close()
        $Out = $Proc.StandardOutput.ReadToEndAsync()
        $Err = $Proc.StandardError.ReadToEndAsync()
        $Ended = $Proc.WaitForExit(240000)
        if (-not $Ended) { $Proc.Kill($true) }
        $Proc.WaitForExit()
        $Text = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n")
        $Why = ([string[]]$Text -join "`n") + "`n" + [string]$Err.Result
        $Ended | Should -BeTrue -Because $Why
        @($Text | Where-Object { [string]::Equals([string]$_, 'marker: first run ended 2', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        @($Text | Where-Object { ([string]$_).StartsWith('marker: second run ended ', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        # Only the first run names subscriptions it did not collect.
        @($Text | Where-Object { ([string]$_).StartsWith('Not Collected:', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 1 -Because $Why
        # The second run collected both subscriptions (each call of the stand-in is listed).
        $Called = @(Get-Content -LiteralPath (Join-Path $CaseHome 'called.txt'))
        @($Called | Where-Object { $_ -eq 'sub-a' }).Count | Should -Be 2 -Because $Why
        @($Called | Where-Object { $_ -eq 'sub-b' }).Count | Should -Be 1 -Because $Why
    }
}
