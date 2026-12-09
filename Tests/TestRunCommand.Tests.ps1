# The run command a test file gives in its comments runs that file.
# Run with: Invoke-Pester ./Tests/TestRunCommand.Tests.ps1 -Output Detailed
#
# Each Tests/*.Tests.ps1 says how to run it ('Run with: Invoke-Pester ./Tests/<file> ...'). A copied header that
# names another file runs the wrong tests, so every Invoke-Pester command in a test file's comments must name
# that file.

Describe 'The Invoke-Pester command in a test file''s comments' {
    It 'names <Name>, the file it is in' -ForEach @(
        Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' -File | Sort-Object Name | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } }
    ) {
        $Named = @(Get-Content -LiteralPath $Path | Where-Object { $_ -match '^\s*#.*\bInvoke-Pester\s+(\S+\.Tests\.ps1)' } | ForEach-Object { [regex]::Match($_, '\bInvoke-Pester\s+(\S+\.Tests\.ps1)').Groups[1].Value })
        foreach ($Target in $Named) { (Split-Path -Path $Target -Leaf) | Should -BeExactly $Name -Because ('{0} gives the command Invoke-Pester {1}' -f $Name, $Target) }
    }
}
