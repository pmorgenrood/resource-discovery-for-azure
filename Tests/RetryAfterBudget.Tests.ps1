# Requires -Modules Pester
# =============================================================================
# RetryAfterBudget.Tests.ps1
#
# How a Resource Graph page (Invoke-AzGraphPage) and a per-resource metric
# request (Get-RdaMetricRetryPlan in Extension/Metrics.ps1) wait on a 429 that
# carries Retry-After.
#
# WHY THIS TEST EXISTS
# --------------------
# Azure does not serve a request sent before its Retry-After ends, and gives a
# new delay instead. A wait cut to a fixed cap (60 s, 120 s) sends the request
# early and spends an attempt on an answer known in advance. These tests prove
# the full Retry-After is waited from one budget for the whole request, and a
# Retry-After longer than what is left of that budget ends the request without
# sending it again. A batch request (Get-BatchRetryWait) keeps the same rule;
# its end-to-end case is in Tests/MetricsBatch.Tests.ps1.
#
# The seam: Invoke-AzRestMethod and Start-Sleep are mocked for the Graph page,
# as in Tests/AzGraphQueryRetry.Tests.ps1; the two metric waits are pure and
# are lifted from Metrics.ps1 by their AST, as in
# Tests/MetricsThrottleRetryAfter.Tests.ps1.
#
# No live Azure. Run with:
#   Invoke-Pester ./Tests/RetryAfterBudget.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $Repo = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')
    function Invoke-AzRestMethod { param($Method, $Path, $Payload, $Uri) }
    $script:Sub = '12345678-1234-1234-1234-123456789012'

    function script:New-Throttle([string]$RetryAfter)
    {
        [pscustomobject]@{ StatusCode = 429; Content = '{"error":{"code":"RateLimiting","message":"slow down"}}'; Headers = @{ 'Retry-After' = $RetryAfter } }
    }
    function script:New-Answer
    {
        [pscustomobject]@{ StatusCode = 200; Content = '{"totalRecords":1,"count":1,"data":[{"count_":3}],"facets":[],"resultTruncated":"false"}'; Headers = @{} }
    }

    $MetricsSrc = Get-Content -LiteralPath (Join-Path $Repo 'Extension/Metrics.ps1') -Raw
    $Ast = [System.Management.Automation.Language.Parser]::ParseInput($MetricsSrc, [ref]$null, [ref]$null)
    foreach ($Name in @('Get-RdaMetricRetryPlan', 'Get-BatchRetryWait'))
    {
        $FnAst = $Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $Name }, $true) | Select-Object -First 1
        if (-not $FnAst) { throw ('{0} was not found in Extension/Metrics.ps1' -f [string]($Name)) }
        . ([scriptblock]::Create($FnAst.Extent.Text))
    }
    $script:MaxRetryAfter = [double]([regex]::Match($MetricsSrc, '(?m)^\s*\$MetricMaxRetryAfterSeconds\s*=\s*(\d+)').Groups[1].Value)
}

Describe 'A Resource Graph page answered 429 with Retry-After' {

    BeforeEach {
        $script:Sleeps = [System.Collections.Generic.List[double]]::new()
        Mock -CommandName Start-Sleep -MockWith { $script:Sleeps.Add([double]$Seconds) }
    }

    It 'waits the full 300 s once and is then answered, with no request at 60 or 120 s' {
        $script:Answers = [System.Collections.Generic.Queue[object]]::new()
        $script:Answers.Enqueue((New-Throttle '300'))
        $script:Answers.Enqueue((New-Answer))
        Mock -CommandName Invoke-AzRestMethod -MockWith { $script:Answers.Dequeue() }

        $Page = Invoke-AzGraphPage -Query 'resources | summarize count()' -SubscriptionId $script:Sub
        $Page.Ok | Should -BeTrue
        $Page.Attempts | Should -Be 2
        @($script:Sleeps) | Should -Be @(300)
    }

    It 'ends without asking again once a Retry-After is longer than what is left of its wait' {
        Mock -CommandName Invoke-AzRestMethod -MockWith { New-Throttle '300' }

        # 300 s and 300 s fit the 600 s budget; a third 300 s does not.
        $Page = Invoke-AzGraphPage -Query 'resources | summarize count()' -SubscriptionId $script:Sub -MaxRetryAfterSeconds 600
        $Page.Ok | Should -BeFalse
        $Page.Attempts | Should -Be 3
        @($script:Sleeps) | Should -Be @(300, 300)
        $Page.Error | Should -MatchExactly 'Retry\-After'
        Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 3
    }

    It 'ends at once, unsent, when the first Retry-After is longer than the whole wait' {
        Mock -CommandName Invoke-AzRestMethod -MockWith { New-Throttle '3600' }

        $Page = Invoke-AzGraphPage -Query 'resources | summarize count()' -SubscriptionId $script:Sub
        $Page.Ok | Should -BeFalse
        $script:Sleeps | Should -HaveCount 0
        Should -Invoke -CommandName Invoke-AzRestMethod -Exactly -Times 1
    }
}

Describe 'A metric request answered 429 with Retry-After' {

    BeforeAll {
        function script:Plan([hashtable]$Over)
        {
            $P = @{ Attempt = 0; Throttled = $true; ThrottledAttempts = 1; RetryAfterSeconds = 0; Permanent = $false; MaxRetries = 3; MaxThrottleRetries = 6; MaxRetryAfterSeconds = $script:MaxRetryAfter }
            foreach ($K in $Over.Keys) { $P[$K] = $Over[$K] }
            Get-RdaMetricRetryPlan @P
        }
    }

    It 'waits the full 300 s, not a cap of 60 or 120 s' {
        $P = Plan @{ RetryAfterSeconds = 300 }
        $P.Retry | Should -BeTrue
        $P.SleepSeconds | Should -Be 300
    }

    It 'ends, unsent, when the Retry-After is longer than what is left of the request''s wait' {
        $P = Plan @{ RetryAfterSeconds = 300; RetryAfterWaited = ($script:MaxRetryAfter - 299) }
        $P.Retry | Should -BeFalse
        $P.SleepSeconds | Should -Be 0
        (Plan @{ RetryAfterSeconds = 300; RetryAfterWaited = ($script:MaxRetryAfter - 300) }).SleepSeconds | Should -Be 300
    }

    It 'ends, unsent, when the backoff it would sleep (longer than a short Retry-After) is more than what is left' {
        # Attempt 5, throttled: backoff min(min(2^5, 30) * 2, 60) = 60 s, longer than the 5 s Retry-After;
        # 590 s waited of 600 leaves 10 s, so the 60 s sleep would end at 650 s.
        $P = Plan @{ Attempt = 5; ThrottledAttempts = 5; RetryAfterSeconds = 5; RetryAfterWaited = 590; MaxRetryAfterSeconds = 600 }
        $P.Retry | Should -BeFalse
        $P.SleepSeconds | Should -Be 0
        (Plan @{ Attempt = 5; ThrottledAttempts = 5; RetryAfterSeconds = 5; RetryAfterWaited = 540; MaxRetryAfterSeconds = 600 }).SleepSeconds | Should -Be 60
    }

    It 'adds each Retry-After it waits to the request''s budget' {
        $Src = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Metrics.ps1') -Raw
        $Src | Should -MatchExactly '-MaxRetryAfterSeconds \$CallMaxRetryAfterSeconds -RetryAfterWaited \$RetryAfterWaited -JitterSeconds \$Jitter'
        $Src | Should -MatchExactly 'if \(\$Throttled -and \$RetryAfterSeconds -gt 0\) \{ \$RetryAfterWaited \+= \$Plan\.SleepSeconds \}'
        $Src | Should -MatchExactly 'Start-Sleep -Seconds \$Plan\.SleepSeconds'
    }

    It 'counts the jitter in the budget: six Retry-After 100 s waits with 0.999 s jitter refuse the sixth' {
        # 5 waits of 100.999 s = 504.995 s; the sixth would end at 605.994 s, past 600.
        $Waited = 0.0
        $Sent = 0
        for ($I = 1; $I -le 6; $I++)
        {
            $P = Plan @{ Attempt = $I - 1; ThrottledAttempts = $I; RetryAfterSeconds = 100; RetryAfterWaited = $Waited; MaxRetryAfterSeconds = 600; JitterSeconds = 0.999 }
            if (-not $P.Retry) { break }
            [math]::Abs($P.SleepSeconds - 100.999) | Should -BeLessThan 1e-9
            $Waited += $P.SleepSeconds
            $Sent++
        }
        $Sent | Should -Be 5
        $Waited | Should -BeLessOrEqual 600
    }
}

Describe 'A batch metric request answered 429 with Retry-After' {

    BeforeAll {
        function script:BatchWait([hashtable]$Over)
        {
            $P = @{ Attempt = 0; Throttled = $true; RetryAfterSeconds = 0; RetryAfterWaited = 0; MaxRetryAfterSeconds = $script:MaxRetryAfter }
            foreach ($K in $Over.Keys) { $P[$K] = $Over[$K] }
            Get-BatchRetryWait @P
        }
    }

    It 'waits the full 300 s, not a cap of 60 s' {
        $W = BatchWait @{ RetryAfterSeconds = 300 }
        $W.Send | Should -BeTrue
        $W.SleepSeconds | Should -Be 300
    }

    It 'ends, unsent, when the Retry-After is longer than the whole wait or than what is left of it' {
        $W = BatchWait @{ RetryAfterSeconds = 3600 }
        $W.Send | Should -BeFalse
        $W.SleepSeconds | Should -Be 0
        (BatchWait @{ RetryAfterSeconds = 300; RetryAfterWaited = ($script:MaxRetryAfter - 299) }).Send | Should -BeFalse
        (BatchWait @{ RetryAfterSeconds = 300; RetryAfterWaited = ($script:MaxRetryAfter - 300) }).SleepSeconds | Should -Be 300
    }

    It 'ends, unsent, when the backoff it would sleep (longer than a short Retry-After) is more than what is left' {
        # Attempt 5, throttled: backoff 60 s, longer than the 5 s Retry-After; 590 s waited of 600 leaves 10 s.
        $W = BatchWait @{ Attempt = 5; RetryAfterSeconds = 5; RetryAfterWaited = 590; MaxRetryAfterSeconds = 600 }
        $W.Send | Should -BeFalse
        $W.SleepSeconds | Should -Be 0
        $W.PlannedSeconds | Should -Be 60
        (BatchWait @{ Attempt = 5; RetryAfterSeconds = 5; RetryAfterWaited = 540; MaxRetryAfterSeconds = 600 }).SleepSeconds | Should -Be 60
    }

    It 'keeps 2^attempt s for other failures and doubles it, at most 60 s, for a throttled answer without Retry-After' {
        (BatchWait @{ Throttled = $false; Attempt = 2 }).SleepSeconds | Should -Be 4
        (BatchWait @{ Throttled = $false; Attempt = 6 }).SleepSeconds | Should -Be 30
        (BatchWait @{ Attempt = 2 }).SleepSeconds | Should -Be 8
        (BatchWait @{ Attempt = 6 }).SleepSeconds | Should -Be 60
        (BatchWait @{ RetryAfterSeconds = 3; Attempt = 2 }).SleepSeconds | Should -Be 8
    }

    It 'is what the batch path sleeps on, and each Retry-After it waits is added to the request''s budget' {
        $Src = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Metrics.ps1') -Raw
        $Src | Should -MatchExactly '\$Wait = Get-BatchRetryWait -Attempt \$Attempt -Throttled \$Throttled -RetryAfterSeconds \$RetryAfter -RetryAfterWaited \$RetryAfterWaited -MaxRetryAfterSeconds \$CallMaxRetryAfterSeconds -JitterSeconds \$Jitter'
        $Src | Should -MatchExactly 'if \(-not \$Wait\.Send\)'
        $Src | Should -MatchExactly '\$Backoff = \$Wait\.SleepSeconds'
        $Src | Should -MatchExactly 'if \(\$Throttled -and \$RetryAfter -gt 0\) \{ \$RetryAfterWaited \+= \$Backoff \}'
        $Src | Should -MatchExactly 'Start-Sleep -Seconds \$Backoff\r?\n'
    }

    It 'counts the jitter in the budget: six Retry-After 100 s waits with 0.999 s jitter refuse the sixth' {
        $Waited = 0.0
        $Sent = 0
        for ($I = 1; $I -le 6; $I++)
        {
            $W = BatchWait @{ Attempt = $I - 1; RetryAfterSeconds = 100; RetryAfterWaited = $Waited; MaxRetryAfterSeconds = 600; JitterSeconds = 0.999 }
            if (-not $W.Send) { [math]::Abs($W.PlannedSeconds - 100.999) | Should -BeLessThan 1e-9; break }
            [math]::Abs($W.SleepSeconds - 100.999) | Should -BeLessThan 1e-9
            $Waited += $W.SleepSeconds
            $Sent++
        }
        $Sent | Should -Be 5
        $Waited | Should -BeLessOrEqual 600
    }
}
