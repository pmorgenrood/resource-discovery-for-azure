# Requires -Modules Pester
# =============================================================================
# WayOnLines.Tests.ps1
#
# Every line of the shipped scripts that the scan below takes for one that names
# a way on (what to run next) is in a list, by its file and its text.
#
# WHY THIS TEST EXISTS
# --------------------
# When a run that continues this one is not safe, a line that says "re-run",
# "-Resume" or "-ResumeFailedOnly" sends its reader to the run the tool itself
# says not to start. Tests/RetryCommandSettings.Tests.ps1 holds the known lines
# of Run-AllSubscriptions.ps1 and of its function files to that rule one by
# one. It cannot see a line it
# does not know: a new one, one in another file, one that was changed to name
# another way, or one that is gone. This test sees
# each of those among the lines its scan takes (below: no comment line, a quote
# in it, and one of the scan's words for a way on): the lines are compared
# with the list in Tests/Fixtures/WayOnLines.txt, so a change to any of them
# fails here until the line was read against the rule and the list holds it.
#
# The seam: the source text only. No run, no Azure.
#
# To bring the list up to date after a line was read against the rule, write the
# lines the failed test prints into Tests/Fixtures/WayOnLines.txt (one
# "<file><TAB><line>" per line).
#
# Run with:
#   Invoke-Pester ./Tests/WayOnLines.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    # The words a line names a way on with.
    $script:WayOn = [regex]::new('re-?run|run (it|the tool|this|the same|the command|again)|running again|-Resume(FailedOnly)?\b|-Fresh\b|new run|continue (the|this) run|continues (the|this) run|start over|run .{0,40}again|try again|retry-list', [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')

    # A line counts when it is no comment line, holds a quote (text a run can print or write) and names a way on.
    function Test-WayOnLine([string]$Line)
    {
        $Text = $Line.Trim()
        if ($Text.Length -eq 0 -or $Text.StartsWith('#', [System.StringComparison]::Ordinal)) { return $false }
        if ($Text.IndexOf([char]"'") -lt 0 -and $Text.IndexOf([char]'"') -lt 0) { return $false }
        return $script:WayOn.IsMatch($Text)
    }

    # "<file><TAB><line>" for every such line of every shipped script: the scripts in the repository's
    # folder itself, and every script under Functions, Extension and Services.
    function Get-WayOnLine
    {
        $Files = @(Get-ChildItem -LiteralPath $script:RepoRoot -File -Filter '*.ps1')
        foreach ($Folder in 'Functions', 'Extension', 'Services') { $Files += @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot $Folder) -File -Recurse -Filter '*.ps1') }
        foreach ($File in $Files)
        {
            $Relative = $File.FullName.Substring($script:RepoRoot.Length).TrimStart('\', '/').Replace('\', '/')
            foreach ($Line in [System.IO.File]::ReadAllLines($File.FullName))
            {
                if (Test-WayOnLine $Line) { $Relative + "`t" + $Line.Trim() }
            }
        }
    }

    # How many times each entry is there.
    function Get-Count([string[]]$Entries)
    {
        $Count = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
        foreach ($Entry in $Entries) { if ($Count.ContainsKey($Entry)) { $Count[$Entry]++ } else { $Count[$Entry] = 1 } }
        , $Count
    }
}

Describe 'The lines of the shipped scripts that name a way on' {
    It 'are the lines of the list: none is new or changed, and none of the list is gone' {
        $ListFile = Join-Path $PSScriptRoot 'Fixtures/WayOnLines.txt'
        $Listed = @([System.IO.File]::ReadAllLines($ListFile) | Where-Object { $_.Length -gt 0 })
        $Found = @(Get-WayOnLine)
        $Found.Count | Should -BeGreaterThan 100 -Because 'the scan reads the scripts of the repository'
        $InList = Get-Count $Listed
        $InCode = Get-Count $Found
        $NotListed = @($InCode.Keys | Where-Object { -not $InList.ContainsKey($_) -or $InList[$_] -lt $InCode[$_] } | Sort-Object)
        $Gone = @($InList.Keys | Where-Object { -not $InCode.ContainsKey($_) -or $InCode[$_] -lt $InList[$_] } | Sort-Object)
        $NotListed | Should -HaveCount 0 -Because ("these lines name a way on and are not in Tests/Fixtures/WayOnLines.txt (new or changed). Read each against the rule (only a new run when a run that continues is not safe), then add it:`n" + ($NotListed -join "`n"))
        $Gone | Should -HaveCount 0 -Because ("these lines of Tests/Fixtures/WayOnLines.txt are not in the scripts (changed or gone). Check that the place still names its way on, then take them out:`n" + ($Gone -join "`n"))
    }

    It 'the scan takes <Case> for a line that names a way on' -ForEach @(
        @{ Case = 'a re-run with a switch'; Line = '            Write-Host "Re-run with -ResumeFailedOnly to pick up anything left." -ForegroundColor Yellow' }
        @{ Case = 'a way on in words, with no switch'; Line = '            Write-Host "Then continue the run with the retry-list mode to pick up anything left." -ForegroundColor Yellow' }
        @{ Case = 'a way on in a message list'; Line = "        `$Messages += 'Or re-run with -ResumeFailedOnly.'" }
        @{ Case = 'the same command, later'; Line = "    'run the same ResourceInventory.ps1 command again later'" }
        @{ Case = 'a new run'; Line = '    Write-Host ("Start a new run to retry them: {0}." -f $FreshCommand)' }
    ) {
        Test-WayOnLine $Line | Should -BeTrue
    }

    It 'the scan leaves out <Case>' -ForEach @(
        @{ Case = 'a comment line'; Line = '    # Re-run with -Resume to collect them.' }
        @{ Case = 'a line with no text in quotes'; Line = '    if ($Resume -and -not $Fresh) { $Mode = 1 }' }
        @{ Case = 'a line that names no way on'; Line = '    Write-Host "Resume state cleared (clean run)." -ForegroundColor Green' }
    ) {
        Test-WayOnLine $Line | Should -BeFalse
    }
}
