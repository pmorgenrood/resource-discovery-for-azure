# Requires -Modules Pester
# =============================================================================
# NetworkAdviceDirectRun.Tests.ps1
#
# The last line of the network wait (Wait-RdaNetworkRecovery in
# Functions/Common.Functions.ps1) when Azure could not be reached for the whole
# wait.
#
# WHY THIS TEST EXISTS
# --------------------
# ResourceInventory.ps1 has no -Resume parameter, so advice that names -Resume
# gives a person who ran it directly a command that fails before it starts. And
# a wrapper or stream run that stops on the network may have saved nothing yet
# (the sign-in, the subscription list, the up-front checks), or may have been
# started with -Fresh, which -Resume cannot follow. These tests prove that a
# direct run is told to run its own command again, without -Resume, and that a
# wrapper or stream run is pointed at the command the run prints at its end,
# naming no switch.
#
# The seam: Pester mocks of Start-Sleep, Write-Log and the endpoint check, and
# ResourceInventory.ps1 read as syntax. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkAdviceDirectRun.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $script:InventoryAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
}

Describe 'The network wait''s last line' {

    BeforeEach {
        Reset-RdaNetworkState
        Mock Start-Sleep { }
        Mock Write-Log { }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $false; Status = $null; Failure = 'DNS failed' } }
    }

    AfterEach {
        Reset-RdaNetworkState
    }

    It 'tells a direct run to run the same ResourceInventory.ps1 command again, without -Resume' {
        $Global:RdaDirectRun = $true
        Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Error' -and ([string]$Message).Contains('stopping safely', [System.StringComparison]::OrdinalIgnoreCase) -and ([string]$Message).Contains('run the same ResourceInventory.ps1 command again', [System.StringComparison]::OrdinalIgnoreCase) -and -not ([string]$Message).Contains('-Resume', [System.StringComparison]::OrdinalIgnoreCase) }
    }

    It 'points a wrapper or stream run at the command it prints at its end, naming no switch' {
        Wait-RdaNetworkRecovery -Activity 'a test call' | Should -BeFalse
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Error' -and ([string]$Message).Contains('stopping safely', [System.StringComparison]::OrdinalIgnoreCase) -and ([string]$Message).EndsWith('Once Azure can be reached, run the command this run prints at its end to go on.', [System.StringComparison]::Ordinal) -and -not ([string]$Message).Contains('-Resume', [System.StringComparison]::OrdinalIgnoreCase) }
    }

    It 'is given to ResourceInventory.ps1, which takes no -Resume' {
        @($script:InventoryAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Not -Contain 'Resume'
    }

    It 'knows a direct run: ResourceInventory.ps1 marks it after the reset, in the block a -RunAllSubs run skips' {
        $Block = @($script:InventoryAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -eq '-not $RunAllSubs.IsPresent' -and $_.Clauses[0].Item2.Extent.Text -match 'Reset-RdaNetworkState' })
        $Block.Count | Should -Be 1
        $Text = $Block[0].Clauses[0].Item2.Extent.Text
        $Text | Should -MatchExactly '\$Global:RdaDirectRun = \$true'
        $Text.IndexOf('$Global:RdaDirectRun = $true', [System.StringComparison]::Ordinal) | Should -BeGreaterThan $Text.IndexOf('Reset-RdaNetworkState', [System.StringComparison]::Ordinal)
    }

    It 'clears the direct-run mark at each reset, so a later wrapper run in the session gets the wrapper''s advice' {
        $Global:RdaDirectRun = $true
        Reset-RdaNetworkState
        $Global:RdaDirectRun | Should -BeFalse
    }
}

Describe 'The reason kept for a subscription a wrapper or stream run did not collect for the network' {

    It 'points at the command the run prints at its end, naming no switch, in <File>' -ForEach @(
        @{ File = 'Run-AllSubscriptions.ps1'; Count = 1 }
        @{ File = 'Run-AllSubscriptions.Stream.ps1'; Count = 3 }
    ) {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $File), [ref]$null, [ref]$null)
        $Reasons = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and ([string]$n.Value).StartsWith('not collected: Azure could not be reached', [System.StringComparison]::Ordinal) }, $true) | ForEach-Object { [string]$_.Value })
        $Reasons | Should -HaveCount $Count
        foreach ($Reason in $Reasons)
        {
            $Reason.EndsWith('to go on, run the command this run prints at its end', [System.StringComparison]::Ordinal) -or $Reason.EndsWith('to go on, run the command the run prints at its end', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Reason
            $Reason.Contains('-Resume', [System.StringComparison]::Ordinal) | Should -BeFalse -Because $Reason
        }
    }
}
