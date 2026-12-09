# Requires -Modules Pester
# =============================================================================
# NetworkGuide.Tests.ps1
#
# docs/network-resilience.md names the command a run prints after a network
# stop as the run prints it.
#
# WHY THIS TEST EXISTS
# --------------------
# After the network wait gave up, a reader of the guide runs what it says. The
# run prints the -Resume command, or the -Fresh command when a run that
# continues it is not safe: a run that continues can then skip a subscription
# and carry its earlier report. A guide that names only -Resume sends that
# reader to the run the tool itself says not to start.
#
# The seam: the guide's text and the line the wrapper prints. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkGuide.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:Guide = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/network-resilience.md') -Raw
    $script:Flat = $script:Guide -replace '\s+', ' '
}

Describe 'The network guide' {
    It 'says in its first table that the printed command is -Resume, or -Fresh when a run that continues is not safe' {
        $script:Guide.Contains('| Exactly the command printed at the end of the run: `Run-AllSubscriptions.ps1 ... -Resume`, or `Run-AllSubscriptions.ps1 ... -Fresh` when the run says a run that continues it is not safe. For a direct run, the same `ResourceInventory.ps1` command again. |', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Guide.Contains('The command printed at the end of the run (`Run-AllSubscriptions.ps1 ... -Resume`)', [System.StringComparison]::Ordinal) | Should -BeFalse
    }

    It 'says the same where it gives the command to run, and names the one case in which -Fresh is the command' {
        $script:Flat.Contains('run the command it printed. It is the original command with `-Resume` (or with `-Fresh`, when the run says a run that continues it is not safe: the resume state on disk may not hold this run''s records, so a run that continues it can skip a subscription and carry its earlier report):', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Flat.Contains('- `-Fresh`: it starts a new run and collects every subscription again, the completed ones included. The one exception: the run printed the `-Fresh` command itself, because a run that continues it is not safe.', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'names the heading the run prints for the subscriptions it did not reach' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper.Contains('Write-Host ("Not Collected:           {0} ({1}) - Azure could not be reached for 10 minutes', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Guide.Contains('`Not Collected (network)`', [System.StringComparison]::Ordinal) | Should -BeFalse
        $Readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw
        $Readme.Contains('`Not Collected (network)`', [System.StringComparison]::Ordinal) | Should -BeFalse
    }
}
