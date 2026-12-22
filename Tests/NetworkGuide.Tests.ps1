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
    It 'says in its first table that the printed command is -Resume, or -Fresh when the run says to start a new run' {
        $script:Guide.Contains('| Exactly the command printed at the end of the run: `Run-AllSubscriptions.ps1 ... -Resume`, or `Run-AllSubscriptions.ps1 ... -Fresh` when the run says to start a new run (a run that continues it is not safe, or a report zip that run would have to carry is gone). For a direct run, the same `ResourceInventory.ps1` command again. |', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Guide.Contains('The command printed at the end of the run (`Run-AllSubscriptions.ps1 ... -Resume`)', [System.StringComparison]::Ordinal) | Should -BeFalse
    }

    It 'says the same where it gives the command to run, and names the one case in which -Fresh is the command' {
        $script:Flat.Contains('run the command it printed. It is the original command with `-Resume` (or with `-Fresh`, when the run says a run that continues it is not safe: the resume state on disk may not hold this run''s records, so a run that continues it can skip a subscription and carry its earlier report; or when a report zip that run would have to carry is gone and cannot be put into a new consolidated zip):', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Flat.Contains('- `-Fresh`: it starts a new run and collects every subscription again, the completed ones included. The one exception: the run printed the `-Fresh` command itself, because a run that continues it is not safe, or because a report zip that run would have to carry is gone.', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'gives both reasons the run has for printing the -Fresh command in each sentence that holds the words of one ("not safe", "is gone") after -Fresh' {
        # The two reasons, as the run words them: the one of Get-FreshOnlyReason, and the one for a report zip that is gone.
        $Functions = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1') -Raw
        $Functions.Contains('return "the resume state on disk may not hold this run''s records, so a run that continues it can skip one of them and carry its earlier report', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper.Contains("'a report zip that is gone cannot be put into a new consolidated zip'", [System.StringComparison]::Ordinal) | Should -BeTrue
        # Each sentence of the guide that holds "not safe" or "is gone" after `-Fresh` holds both. There are three.
        $Sentences = @([regex]::Matches($script:Flat, '[^.|]*-Fresh`[^.|]*\b(not safe|is gone)\b[^.|]*[.|]') | ForEach-Object { $_.Value })
        $Sentences.Count | Should -Be 3 -Because ($Sentences -join ' // ')
        foreach ($Sentence in $Sentences)
        {
            $Sentence | Should -Match 'not safe' -Because $Sentence
            $Sentence | Should -Match 'is gone' -Because $Sentence
        }
    }

    It 'says which stream stops when the network wait gives up in a parallel run, in its first table as in the streams section' {
        $script:Guide.Contains('Stops safely: it starts no further subscription (with parallel streams, the stream that hit the loss starts none of its share; the others go on)', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Flat.Contains('When a stream''s wait gives up, that stream starts no further subscription of its share. The other streams keep their own state', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'names the AVD user count calls among the calls that are not sent once the network is marked down' {
        $script:Flat.Contains('Once the network is marked down, the process sends no further up-front check, switch to a subscription, usage page, Marketplace usage page, Foundry account read, metric request, VM size lookup or AVD user count call, and it starts no new sign-in.', [System.StringComparison]::Ordinal) | Should -BeTrue
        # That the collector sends no call once the wait gave up is run in Tests/AVDUsers.Tests.ps1.
    }

    It 'names 5 among the exit codes of a run that stopped while collecting' {
        $script:Flat.Contains('**A `Run-AllSubscriptions.ps1` run that stopped while collecting (exit `2`, `3` or `5`):**', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Flat.Contains('| `5` | As `3`, and a collector also failed. |', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'names the heading the run prints for the subscriptions it did not reach' {
        $Wrapper = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper.Contains('Write-Host ("Not Collected:           {0} ({1}) - Azure could not be reached for 10 minutes', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Guide.Contains('`Not Collected (network)`', [System.StringComparison]::Ordinal) | Should -BeFalse
        $Readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw
        $Readme.Contains('`Not Collected (network)`', [System.StringComparison]::Ordinal) | Should -BeFalse
        # Both name the heading as the run prints it, and the one for a report the stop left incomplete.
        $script:Flat.Contains('is named under `Not Collected`', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Readme.Contains('are named under `Not Collected`', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Wrapper.Contains('Write-Host ("Stopped By Network:      {0} ({1}) - Azure could not be reached for 10 minutes', [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:Flat.Contains('named under `Stopped By Network`', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Readme.Contains('(`Stopped By Network`)', [System.StringComparison]::Ordinal) | Should -BeTrue
    }
}
