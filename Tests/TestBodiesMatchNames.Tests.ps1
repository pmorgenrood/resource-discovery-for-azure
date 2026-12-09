# Tests whose bodies must keep the structure that makes them check what their
# names say. Each case is read from the test file's own syntax tree:
#
#   - The comment above the -CollectorFailures parameter of Extension/Summary.ps1
#     is checked by a test of its own, and the behavioural test of a collector
#     partly collected in two subscriptions does not read that comment.
#   - The test of the rebuild of a -Service zip with its scope builds the page of
#     a run of every collector with the summary code, and keeps no capture of the
#     summary call that nothing reads.
#   - No test of the consolidated zip build loads the wrapper's functions again:
#     the file loads them once, before its tests.
#
# Run with: Invoke-Pester ./Tests/TestBodiesMatchNames.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    # The It blocks of a test file: the name each one has and its body's syntax tree.
    function script:Get-ItBlocks
    {
        param([string]$File)
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $File), [ref]$null, [ref]$null)
        foreach ($Call in @($Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -eq 'It' }, $true)))
        {
            $Name = @($Call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.StringConstantType -ne 'BareWord' })[0]
            $Body = @($Call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] })[0]
            if ($null -ne $Name -and $null -ne $Body) { [pscustomobject]@{ Name = $Name.Value; Body = $Body } }
        }
    }
    # The commands a body calls, by name.
    function script:Get-CalledCommands
    {
        param($Body)
        @($Body.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
    }
}

Describe 'The tests of the summary pages check what their names say' {
    BeforeAll { $script:Its = @(script:Get-ItBlocks -File 'Tests/AllSubHtmlSummary.Tests.ps1') }

    It 'the comment above the -CollectorFailures parameter is read by a test of its own, which builds no page' {
        $Own = @($script:Its | Where-Object { $_.Name -like 'the comment above the -CollectorFailures parameter of Extension/Summary.ps1*' })
        $Own.Count | Should -Be 1
        $Own[0].Body.Extent.Text | Should -Match 'Extension/Summary\.ps1'
        @(script:Get-CalledCommands -Body $Own[0].Body) | Should -Not -Contain 'New-RdaAllSubHtmlSummary'
        # No other test of the file reads that comment.
        @($script:Its | Where-Object { $_.Name -notlike 'the comment above the -CollectorFailures parameter*' -and $_.Body.Extent.Text -match "'Extension/Summary\.ps1'" -and $_.Body.Extent.Text -match 'IndexOf' }).Count | Should -Be 0
        $Behaviour = @($script:Its | Where-Object { $_.Name -like 'counts one collector partly collected in two subscriptions*' })
        $Behaviour.Count | Should -Be 1
        $Behaviour[0].Body.Extent.Text | Should -Not -Match 'Extension/Summary\.ps1'
    }

    It 'the rebuild of a -Service zip with its scope writes the page of a run of every collector and keeps no capture that nothing reads' {
        $Scope = @($script:Its | Where-Object { $_.Name -like 'rebuilds the zip of a -Service run with its scope*' })
        $Scope.Count | Should -Be 1
        $Text = $Scope[0].Body.Extent.Text
        # The page of a run of every collector is written by the summary code, then read for its scope.
        $Written = $Text.IndexOf("New-RdaAllSubHtmlSummary -RunOutputDirectory `$SrcDir -HtmlFile (Join-Path `$Every 'MainSummary.html')", [System.StringComparison]::Ordinal)
        $Read = $Text.IndexOf('Get-RdaZipServiceScope -Staging $Every', [System.StringComparison]::Ordinal)
        $Written | Should -BeGreaterThan -1
        $Read | Should -BeGreaterThan $Written
        $Text.Contains('They hold no resources of the types this tool reports') | Should -BeTrue
        # No call of the summary code has its result assigned to a variable.
        $Text | Should -Not -Match '\$\w+\s*=\s*New-RdaAllSubHtmlSummary\b'
    }
}

Describe 'The tests of the consolidated zip build load the wrapper functions once' {
    It 'no test loads the wrapper functions again by dot-sourcing them' {
        $Its = @(script:Get-ItBlocks -File 'Tests/ConsolidatedZipBuild.Tests.ps1')
        $Its.Count | Should -BeGreaterThan 10
        $Again = foreach ($It in $Its)
        {
            foreach ($Call in @($It.Body.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot }, $true)))
            {
                if ($Call.Extent.Text -match 'RunAllSubscriptions\.Functions\.ps1') { $It.Name }
            }
        }
        @($Again) | Should -BeNullOrEmpty
    }
}
