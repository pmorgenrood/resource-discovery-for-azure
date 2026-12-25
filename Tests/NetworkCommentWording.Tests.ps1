# Requires -Modules Pester
# =============================================================================
# NetworkCommentWording.Tests.ps1
#
# The comments of the network-resilience code and of its tests state what the
# code does and what each test proves, in the present tense.
#
# WHY THIS TEST EXISTS
# --------------------
# A public source comment is read as the rule the code keeps. The failure shape:
# a comment that tells the story of an earlier version of the code, so a reader
# cannot tell the rule the code keeps from the one it replaced. These tests read
# every comment of the network test files and helper, and the comments in and
# above each network function, and reject the phrases of such a story (the list
# below, with the cases it must and must not find).
#
# The seam: the source text only. No network, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkCommentWording.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent

    # Phrases that tell what earlier code did instead of what this code does.
    $script:HistoryPattern = [regex]::new(
        '\b(always said|ran without|sat still|showed up|was read as|were read as|were dropped|used to (be|say|wait|hang|run|end|stop|sit|give|write|keep)|no longer|previously|as before|now|any ?more|before (this|the) (change|fix)|was (fixed|changed)|the old (code|line|text|behaviou?r))\b',
        [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant')

    # This file holds the phrases as test data, outside comments, so it is read too.
    $script:TestFiles = @(
        'AbandonedCallsAcrossRuns', 'BoundedAzCallForms', 'BoundedAzCalls', 'BoundedCommandForms', 'BoundedCommandProcess',
        'BoundedContextSwitch', 'BoundedHardError', 'CommandLaunchedRun', 'CommonFunctionsLoad', 'DirectRunNetworkStop',
        'MetricsNetworkRecovery', 'MetricsStuckRequests', 'NetworkAdviceDirectRun', 'NetworkCommentWording', 'NetworkFailureReading',
        'NetworkHelperContracts', 'NetworkOlderRuntime', 'NetworkResilience', 'NetworkStopPartialReport', 'NetworkStrictMode',
        'NetworkTlsFailure', 'NetworkWaitInputs', 'NetworkWaitOtherHost', 'NetworkWaitSchedule', 'PreCollectionNetwork', 'RetryAfterBudget',
        'VmSizeStatuslessRetry', 'VmSizeSubscriptionKey', 'VmSizesReportLabels', 'WrapperEndStuckCall', 'WrapperProcessHarness',
        'WrapperRunStartReset', 'WriteAheadScope'
    ) | ForEach-Object { 'Tests/' + $_ + '.Tests.ps1' }
    $script:TestFiles += 'Tests/Helpers/WrapperProcessHarness.ps1'

    $script:Functions = @(
        'Exit-RdaProcess', 'Get-BatchRetryWait', 'Get-ConsumptionErrorStatusCode', 'Get-MetricsIncompleteHeading',
        'Get-NetworkStopIncompleteReason', 'Get-RdaAbandonedCallQueue', 'Get-RdaBoundedCallPool', 'Get-RdaBoundedCallState',
        'Get-RdaCallTimeoutSeconds', 'Get-RdaCommandLineKind', 'Get-RdaElapsedSeconds', 'Get-RdaExceptionChain', 'Get-RdaMetricRetryPlan', 'Get-RdaMetricsToken',
        'Get-RdaRetryAfterSeconds', 'Get-RdaStuckCallCount', 'Get-RdaUpFrontNetworkStopLine', 'Get-RdaVmSizeSkus',
        'Invoke-ConsumptionCallWithRetry', 'Invoke-RdaBoundedAzCall', 'Invoke-RdaBoundedCommand', 'Reset-RdaNetworkState',
        'Restore-FailedAttemptCount', 'Switch-RdaProcessTenant', 'Test-RdaAzureEndpoint', 'Test-RdaBoundedTimeout',
        'Test-RdaNetworkDown', 'Test-RdaNetworkFailure', 'Test-RdaOwnsProcessExit', 'Test-VmSizesIncompleteEntry',
        'Wait-RdaNetworkRecovery'
    )

    # The text after '#' on each comment line, as file:line entries.
    function Get-CommentHits([string]$RelativePath, [string[]]$Lines, [int]$First, [int]$Last)
    {
        for ($i = $First; $i -le $Last; $i++)
        {
            $Hash = $Lines[$i].IndexOf([char]'#')
            if ($Hash -lt 0) { continue }
            $Text = $Lines[$i].Substring($Hash + 1)
            if ($script:HistoryPattern.IsMatch($Text)) { [string]$RelativePath + ':' + [string]($i + 1) + ': ' + $Lines[$i].Trim() }
        }
    }
}

Describe 'The network test files and the harness' {
    It 'all exist, so none drops out of the scan' {
        $Missing = @($script:TestFiles | Where-Object { -not (Test-Path -LiteralPath (Join-Path $script:RepoRoot $_)) })
        $Missing | Should -HaveCount 0 -Because ([string[]]$Missing -join ', ')
    }

    It 'hold no comment that tells what an earlier version did' {
        $Hits = foreach ($Path in $script:TestFiles)
        {
            $Lines = [System.IO.File]::ReadAllLines((Join-Path $script:RepoRoot $Path))
            Get-CommentHits -RelativePath $Path -Lines $Lines -First 0 -Last ($Lines.Count - 1)
        }
        @($Hits) | Should -HaveCount 0 -Because ([string[]]@($Hits) -join [Environment]::NewLine)
    }
}

Describe 'The network functions' {
    BeforeAll {
        # Every product script, parsed once: each named function, its lines, and the comment
        # blocks above it up to the code before it (the section header included).
        $script:Found = [System.Collections.Generic.Dictionary[string, bool]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $script:FunctionSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:Functions, [System.StringComparer]::OrdinalIgnoreCase)
        $script:FunctionHits = [System.Collections.Generic.List[string]]::new()
        $Scripts = Get-ChildItem -LiteralPath $script:RepoRoot -Recurse -File |
            Where-Object { ($_.Extension.Equals('.ps1', [System.StringComparison]::OrdinalIgnoreCase) -or $_.Extension.Equals('.psm1', [System.StringComparison]::OrdinalIgnoreCase)) -and -not $_.FullName.StartsWith((Join-Path $script:RepoRoot 'Tests'), [System.StringComparison]::Ordinal) }
        foreach ($Script in $Scripts)
        {
            $Tokens = $null; $Errors = $null
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Script.FullName, [ref]$Tokens, [ref]$Errors)
            $Defs = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
            $Lines = $null
            foreach ($Def in $Defs)
            {
                $Name = $Def.Name.Substring($Def.Name.IndexOf([char]':') + 1)
                if (-not $script:FunctionSet.Contains($Name)) { continue }
                $script:Found[$Name] = $true
                if ($null -eq $Lines) { $Lines = [System.IO.File]::ReadAllLines($Script.FullName) }
                $Relative = $Script.FullName.Substring($script:RepoRoot.Length + 1)
                $Top = $Def.Extent.StartLineNumber - 1
                while ($Top -gt 0 -and ($Lines[$Top - 1].Trim().Length -eq 0 -or $Lines[$Top - 1].TrimStart().StartsWith([char]'#'))) { $Top-- }
                foreach ($Hit in @(Get-CommentHits -RelativePath $Relative -Lines $Lines -First $Top -Last ($Def.Extent.EndLineNumber - 1))) { $script:FunctionHits.Add($Hit) }
            }
        }
    }

    It 'are all found, so none drops out of the scan' {
        $Missing = @($script:Functions | Where-Object { -not $script:Found.ContainsKey($_) })
        $Missing | Should -HaveCount 0 -Because ([string[]]$Missing -join ', ')
    }

    It 'hold no comment, in them or above them, that tells what an earlier version did' {
        # Each hit once, compared as Ordinal text.
        $Hits = @([System.Collections.Generic.SortedSet[string]]::new([string[]]$script:FunctionHits, [System.StringComparer]::Ordinal))
        $Hits | Should -HaveCount 0 -Because ([string[]]$Hits -join [Environment]::NewLine)
    }
}

Describe 'The phrase list' {
    It 'finds the story phrase in "<Text>"' -ForEach @(
        @{ Text = 'The line always said "run the same command again".' }
        @{ Text = 'these calls ran without one, so a call could hang' }
        @{ Text = 'no retry ran and the stream sat still for hours' }
        @{ Text = 'Every one of them was read as network loss' }
        @{ Text = 'It now ends after one wait.' }
    ) {
        $script:HistoryPattern.IsMatch($Text) | Should -BeTrue
    }

    It 'leaves present-tense text alone: "<Text>"' -ForEach @(
        @{ Text = 'A call in flight when the connection dies may never return.' }
        @{ Text = 'The known form of a kept entry.' }
        @{ Text = 'Used by every error path that stops the run.' }
    ) {
        $script:HistoryPattern.IsMatch($Text) | Should -BeFalse
    }
}
