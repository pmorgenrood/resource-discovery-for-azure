# =============================================================================
# ProtectRdaReportRecoveryMerge.Tests.ps1
#
# Protect-RdaReport.ps1 on a report Merge-RecoveryData rebuilt. The merge writes
# the report page again with Extension/Summary.ps1 from the merged inventory,
# with no run time (no "Setup and resource discovery" or "Total collection"
# line) and under Summary.ps1's own title, 'Azure Resource Inventory'; a run
# writes the setup time on every page, under 'Azure Resource Inventory - <report
# name>'. The masker takes the merged page and writes the masked page with no
# run time and that title. A run's page with its run times cut out is still
# refused.
#
# Offline: a plain run of the real ResourceInventory.ps1 over the synthetic
# estate (Helpers/SyntheticReportZip.ps1), with Az PowerShell stand-ins and
# made-up names; the subscription id is the documentation placeholder.
#
# Run with: Invoke-Pester ./Tests/ProtectRdaReportRecoveryMerge.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:Pwsh = (Get-Process -Id $PID).Path
    . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RecoveryMerge.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    function script:Invoke-Protect([string]$Path, [string]$Out)
    {
        $Text = & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Protect-RdaReport.ps1') -Path $Path -OutputDirectory $Out 2>&1 | ForEach-Object { [string]$_ }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = @($Text) }
    }

    function script:Read-Zip([string]$Zip)
    {
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip)
        try
        {
            $Out = [ordered]@{}
            foreach ($E in $Archive.Entries)
            {
                $Reader = [System.IO.StreamReader]::new($E.Open())
                try { $Out[$E.FullName] = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
            }
            return $Out
        }
        finally { $Archive.Dispose() }
    }

    $script:PlainRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain
    if ($script:PlainRun.Exit -ne 0 -or [string]::IsNullOrEmpty($script:PlainRun.ZipPath))
    {
        throw ("The plain run ended {0} with no report zip:`n{1}" -f $script:PlainRun.Exit, $script:PlainRun.Console)
    }
    $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectMerged_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $script:ZipName = Split-Path -Leaf $script:PlainRun.ZipPath
    $script:Stamp = $script:ZipName -replace '^ResourcesReport_(.+)\.zip$', '$1'
    $script:PageName = 'ResourcesReport_{0}.html' -f $script:Stamp

    # The gap and the recovery bundle: the plain report's files, as a run leaves them in its folder.
    $Gap = Join-Path $script:Work 'gap'
    $Rec = Join-Path $script:Work 'rec'
    foreach ($Dir in $Gap, $Rec) { [System.IO.Compression.ZipFile]::ExtractToDirectory($script:PlainRun.ZipPath, $Dir) }
    $script:Merged = Merge-RecoveryData -GapBundlePath $Gap -RecoveryBundlePath $Rec -OutputPath (Join-Path $script:Work 'merged') -WarningAction SilentlyContinue
}

AfterAll {
    Remove-RdaTestReportZip $script:PlainRun
    if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Protect-RdaReport.ps1 masks a report Merge-RecoveryData rebuilt' {
    It 'has a merged report zip whose page has no run time and the merge''s title' {
        (Split-Path -Leaf $script:Merged.OutputZip) | Should -Be $script:ZipName
        $Page = (script:Read-Zip $script:Merged.OutputZip)[$script:PageName]
        $Page | Should -Not -BeNullOrEmpty
        $Page | Should -Not -Match 'Setup and resource discovery:|Total collection \(all phases\):'
        $Page | Should -Match '<h1>Azure Resource Inventory</h1>'
    }

    It 'masks it, and writes the masked page with no run time and the merge''s title' {
        $Out = Join-Path $script:Work 'out-merged'
        $R = script:Invoke-Protect -Path $script:Merged.OutputZip -Out $Out
        ($R.Text -join "`n") | Should -Not -Match 'run times are not as a run writes them'
        $R.ExitCode | Should -Be 0
        $Masked = @(Get-ChildItem -LiteralPath $Out -Recurse -File -Filter $script:ZipName)
        $Masked.Count | Should -Be 1
        $Members = script:Read-Zip $Masked[0].FullName
        $Page = $Members[$script:PageName]
        $Page | Should -Not -BeNullOrEmpty
        $Page | Should -Not -Match 'Setup and resource discovery:|Total collection \(all phases\):'
        $Page | Should -Match '<h1>Azure Resource Inventory</h1>'
        $Members[('Inventory_ResourcesReport_{0}.json' -f $script:Stamp)] | Should -Match ((Get-RdaTokenPattern).TrimStart('^').TrimEnd('$'))
        ($Members.Values -join "`n") | Should -Not -Match 'rg-demo|Demo Subscription|12345678-1234-1234-1234-123456789012'
    }

    It 'still refuses a run''s page with its run times cut out' {
        $Dir = Join-Path $script:Work 'cut'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($script:PlainRun.ZipPath, $Dir)
        $PagePath = Join-Path $Dir $script:PageName
        $Text = [System.IO.File]::ReadAllText($PagePath)
        $Cut = $Text -replace '<div><b>Setup and resource discovery:</b> [^<]*</div>', '' -replace '<div><b>Total collection \(all phases\):</b> [^<]*</div>', ''
        $Cut | Should -Not -Be $Text
        $Cut | Should -Not -Match '<h1>Azure Resource Inventory</h1>' -Because 'a run titles its page with the report name'
        [System.IO.File]::WriteAllText($PagePath, $Cut)
        $CutZip = Join-Path (Join-Path $script:Work 'cutzip') $script:ZipName
        [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $CutZip))
        [System.IO.Compression.ZipFile]::CreateFromDirectory($Dir, $CutZip)

        $Out = Join-Path $script:Work 'out-cut'
        $R = script:Invoke-Protect -Path $CutZip -Out $Out
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match ([regex]::Escape("the report page's run times are not as a run writes them"))
        Test-Path -LiteralPath $Out | Should -BeFalse
    }
}
