#Requires -Version 7.0
# =============================================================================
# PartRevealedReport.Tests.ps1
#
# A masked report that Reveal.ps1 turned back in part is still a masked one:
# Protect-RdaReport.ps1 does not mask it a second time, and Merge-RecoveryData
# does not join it with a plain bundle. Each choice of -Fields is tried alone and
# with each other one. A report turned back whole (-All) is plain.
#
# The report has no diagnostics log here, as one Merge-RecoveryData built has
# none, so only its rows can say that it is masked.
#
# Offline: a masked and a plain run of the real ResourceInventory.ps1 over the
# synthetic estate (Helpers/SyntheticReportZip.ps1), with made-up names; the
# subscription id is the documentation placeholder.
#
# Run with: Invoke-Pester ./Tests/PartRevealedReport.Tests.ps1 -Output Detailed
# =============================================================================

BeforeDiscovery {
    $Fields = @('ResourceGroup', 'Subscription', 'Tag', 'ResourceName', 'ResourceId', 'FreeText')
    $script:Choices = @(
        for ($I = 0; $I -lt $Fields.Count; $I++)
        {
            @{ Choice = $Fields[$I]; Fields = @($Fields[$I]) }
            for ($K = $I + 1; $K -lt $Fields.Count; $K++) { @{ Choice = ($Fields[$I] + ', ' + $Fields[$K]); Fields = @($Fields[$I], $Fields[$K]) } }
        }
        @{ Choice = 'all but Subscription'; Fields = @($Fields | Where-Object { $_ -ne 'Subscription' }) }
        @{ Choice = 'all but ResourceGroup'; Fields = @($Fields | Where-Object { $_ -ne 'ResourceGroup' }) }
        @{ Choice = 'all but ResourceName'; Fields = @($Fields | Where-Object { $_ -ne 'ResourceName' }) }
    )
}

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:Pwsh = (Get-Process -Id $PID).Path
    . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RecoveryMerge.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RevealObfuscation.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:MaskedRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot
    $script:PlainRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain
    foreach ($Run in $script:MaskedRun, $script:PlainRun)
    {
        if ($Run.Exit -ne 0 -or [string]::IsNullOrEmpty($Run.ZipPath)) { throw ("A run ended {0} with no report zip:`n{1}" -f $Run.Exit, $Run.Console) }
    }
    $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaPartRevealed_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $script:ZipName = Split-Path -Leaf $script:MaskedRun.ZipPath

    # The masked report as a merge of two masked bundles builds it.
    foreach ($Side in 'gap', 'rec')
    {
        $Dir = Join-Path $script:Work ('masked-' + $Side)
        [System.IO.Compression.ZipFile]::ExtractToDirectory($script:MaskedRun.ZipPath, $Dir)
        Copy-Item -LiteralPath $script:MaskedRun.DictionaryPath -Destination $Dir
    }
    $script:Merged = Merge-RecoveryData -GapBundlePath (Join-Path $script:Work 'masked-gap') -RecoveryBundlePath (Join-Path $script:Work 'masked-rec') -OutputPath (Join-Path $script:Work 'merged') -WarningAction SilentlyContinue
    $script:PlainBundle = Join-Path $script:Work 'plain'
    [System.IO.Compression.ZipFile]::ExtractToDirectory($script:PlainRun.ZipPath, $script:PlainBundle)

    # The report with $Fields turned back ($null: all of them), in a folder of its own.
    function script:Get-Revealed([string[]]$Fields)
    {
        $Dir = Join-Path $script:Work ('revealed-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void][System.IO.Directory]::CreateDirectory($Dir)
        $Zip = Join-Path $Dir $script:ZipName
        $Choice = if ($null -eq $Fields) { @{ All = $true } } else { @{ Fields = $Fields } }
        Invoke-RdaReveal -InputZip $script:Merged.OutputZip -DictionaryPath $script:Merged.OutputDictionary -OutputZip $Zip @Choice *> $null
        return $Zip
    }

    function script:Invoke-Protect([string]$Path)
    {
        $Out = Join-Path $script:Work ('out-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Text = & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Protect-RdaReport.ps1') -Path $Path -OutputDirectory $Out 2>&1 | ForEach-Object { [string]$_ }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = (@($Text) -join "`n"); Out = $Out }
    }
}

AfterAll {
    Remove-RdaTestReportZip $script:MaskedRun
    Remove-RdaTestReportZip $script:PlainRun
    if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A masked report turned back in part' {
    It 'has no diagnostics log, so only its rows say that it is masked' {
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($script:Merged.OutputZip)
        try { @($Archive.Entries | Where-Object { $_.Name -like 'Diagnostics_*' }).Count | Should -Be 0 } finally { $Archive.Dispose() }
    }

    It 'is not masked again and not merged with a plain bundle: -Fields <Choice>' -ForEach $script:Choices {
        $Zip = script:Get-Revealed $Fields
        $R = script:Invoke-Protect $Zip
        $R.ExitCode | Should -Be 1 -Because $R.Text
        $R.Text | Should -Match 'already masked'
        Test-Path -LiteralPath $R.Out | Should -BeFalse

        $Bundle = Join-Path (Split-Path -Parent $Zip) 'bundle'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Bundle)
        foreach ($Pair in @($script:PlainBundle, $Bundle), @($Bundle, $script:PlainBundle))
        {
            $To = Join-Path (Split-Path -Parent $Zip) 'joined'
            { Merge-RecoveryData -GapBundlePath $Pair[0] -RecoveryBundlePath $Pair[1] -OutputPath $To -WarningAction SilentlyContinue } |
                Should -Throw -ExpectedMessage ("*neither bundle has an ObfuscationDictionary*masked names and ids were found in the * bundle '{0}' (*" -f $Bundle)
            Test-Path -LiteralPath $To | Should -BeFalse
        }
    }

    It 'says why, and what to do, when only the number of tokens tells it' {
        $R = script:Invoke-Protect (script:Get-Revealed @('ResourceGroup', 'Subscription'))
        $R.Text | Should -Match 'reads as already masked: more than half of its resources have a masked name'
        $R.Text | Should -Match 'Mask the plain report of that run'
        $R.Text | Should -Match 'only an inventory run with -Obfuscate can mask them'
    }
}

Describe 'A masked report turned back whole' {
    It 'is plain: it can be masked, and is merged with a plain bundle' {
        $Zip = script:Get-Revealed $null
        $R = script:Invoke-Protect $Zip
        $R.ExitCode | Should -Be 0 -Because $R.Text

        $Bundle = Join-Path (Split-Path -Parent $Zip) 'bundle'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Bundle)
        $Joined = Merge-RecoveryData -GapBundlePath $script:PlainBundle -RecoveryBundlePath $Bundle -OutputPath (Join-Path (Split-Path -Parent $Zip) 'joined') -WarningAction SilentlyContinue
        Test-Path -LiteralPath $Joined.OutputZip | Should -BeTrue
    }
}
