#
# Metrics left incomplete because Azure Monitor kept failing (entries with
# Complete = $false, written by Extension/Metrics.ps1) are counted and listed
# apart from metrics skipped because the sign-in could not be refreshed (entries
# without Complete), in each place a run reports them:
#   - the wrapper's end-of-run console summary (Run-AllSubscriptions.ps1);
#   - RunSummary.log (Get-RunSummaryLogContent);
#   - each report's Diagnostics log (Write-RdaShareableDiagnosticsLog);
#   - the main summary (New-RdaAllSubHtmlSummary).
# An incomplete entry from a VM size lookup (Source = 'VmSizes') is named as VM
# sizes, not Azure Monitor, in the console banner and the main summary.
#
# The wrapper needs Azure to run end to end, so its metrics blocks are lifted
# from its AST and run as written, as Tests/FailureListSameName.Tests.ps1 does.
#
# Run with: Invoke-Pester ./Tests/MetricsIncompleteLabels.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/AllSubHtmlSummary.Functions.ps1')

    $ParseErrors = $null
    $WrapperAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$ParseErrors)
    if ($ParseErrors) { throw ('Run-AllSubscriptions.ps1 does not parse: ' + (($ParseErrors | ForEach-Object { $_.Message }) -join '; ')) }
    $script:Top = @($WrapperAst.EndBlock.Statements)

    # The top-level statements from the first that matches $From up to, and not
    # including, the first after it that matches $Before.
    function script:Get-TopTextBefore
    {
        param([string]$From, [string]$Before)
        $F = -1; $B = -1
        for ($i = 0; $i -lt $script:Top.Count; $i++)
        {
            if ($F -lt 0 -and $script:Top[$i].Extent.Text -match $From) { $F = $i; continue }
            if ($F -ge 0 -and $script:Top[$i].Extent.Text -match $Before) { $B = $i; break }
        }
        if ($F -lt 0 -or $B -le $F) { throw "Top-level statements not found in Run-AllSubscriptions.ps1: $From .. $Before" }
        return (@($script:Top[$F..($B - 1)] | ForEach-Object { $_.Extent.Text }) -join "`n")
    }

    # Every metrics statement of the console summary: from the sign-in block to
    # the collector failures that follow it.
    $script:ConsoleText = Get-TopTextBefore '^\$MetricsFailures = ' '^\$CollectorFailuresList = '

    # The run-wide globals the code under test reads; this session's values go back in AfterAll.
    $script:TotalNames = @('MetricsFailedSubs', 'CollectorFailures', 'ConsumptionFailedSubs')
    $script:SessionValues = @{}
    foreach ($Name in $script:TotalNames)
    {
        $Existing = Get-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue
        $script:SessionValues[$Name] = if ($Existing) { @{ Value = $Existing.Value } } else { $null }
    }

    function script:Invoke-Block
    {
        param([string]$Text)
        @(. ([scriptblock]::Create($Text)) 6>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.InformationRecord]) { [string]$_.MessageData } else { [string]$_ } })
    }

    $script:AuthMessage = 'Metrics phase skipped: no usable Azure context/token after one reconnect attempt.'
    $script:IncompleteTwo = 'Azure Monitor requests for 2 resource(s) still failed after their retries (throttling, timeout or server error); their metrics are recorded as errors.'
    $script:IncompleteOne = 'Azure Monitor requests for 1 resource(s) still failed after their retries (throttling, timeout or server error); their metrics are recorded as errors.'
    # One subscription skipped for the sign-in, two with incomplete metrics.
    $script:Mixed = @(
        [pscustomobject]@{ Name = 'sub-a'; Id = 'sub-a'; Message = $script:AuthMessage; ReportFolder = 'ResourcesReport_a' }
        [pscustomobject]@{ Name = 'sub-c'; Id = 'sub-c'; Message = $script:IncompleteOne; ReportFolder = 'ResourcesReport_c'; Complete = $false }
        [pscustomobject]@{ Name = 'sub-b'; Id = 'sub-b'; Message = $script:IncompleteTwo; ReportFolder = 'ResourcesReport_b'; Complete = $false }
    )
}

AfterAll {
    foreach ($Name in $script:TotalNames)
    {
        if ($null -ne $script:SessionValues[$Name]) { Set-Variable -Name $Name -Scope Global -Value $script:SessionValues[$Name].Value }
        else { Remove-Variable -Name $Name -Scope Global -ErrorAction SilentlyContinue }
    }
}

Describe 'Run-AllSubscriptions.ps1 console summary: metrics incomplete apart from metrics auth-skipped' {

    It 'counts and lists the subscriptions with incomplete metrics apart from those skipped for the sign-in' {
        $Global:MetricsFailedSubs = $script:Mixed
        $Lines = Invoke-Block $script:ConsoleText
        $Text = [string[]]$Lines -join "`n"

        $Text | Should -Match 'Metrics Auth Failures:\s+1 subscription\(s\)'
        $Text | Should -Match 'Metrics Incomplete:\s+2 subscription\(s\)'
        @($Lines | Where-Object { $_ -like '  - sub-a (sub-a)*' }) | Should -Be @('  - sub-a (sub-a)')
        @($Lines | Where-Object { $_ -like '  - sub-b (sub-b)*' -or $_ -like '  - sub-c (sub-c)*' }) | Should -Be @("  - sub-b (sub-b): $script:IncompleteTwo", "  - sub-c (sub-c): $script:IncompleteOne")
    }

    It 'prints only the incomplete count when no subscription was skipped for the sign-in' {
        $Global:MetricsFailedSubs = @($script:Mixed | Where-Object { $_.Id -ne 'sub-a' })
        $Lines = Invoke-Block $script:ConsoleText

        @($Lines | Where-Object { $_ -like 'Metrics Auth Failures*' }).Count | Should -Be 0
        @($Lines | Where-Object { $_ -match '^Metrics Incomplete:\s+2 subscription\(s\)$' }).Count | Should -Be 1
    }

    It 'prints no incomplete count when every entry is a sign-in skip' {
        $Global:MetricsFailedSubs = @($script:Mixed | Where-Object { $_.Id -eq 'sub-a' })
        $Lines = Invoke-Block $script:ConsoleText

        @($Lines | Where-Object { $_ -like 'Metrics Incomplete*' }).Count | Should -Be 0
        @($Lines | Where-Object { $_ -match '^Metrics Auth Failures:\s+1 subscription\(s\)' }).Count | Should -Be 1
    }
}

Describe 'RunSummary.log: metrics incomplete apart from metrics auth-skipped' {

    It 'gives each its own count and detail section' {
        $Lines = @(Get-RunSummaryLogContent -Visible 3 -Excluded 0 -Eligible 3 -Processed 3 -Skipped 0 -MetricsFailedSubs $script:Mixed)
        $Text = [string[]]$Lines -join "`n"

        $Text | Should -Match '(?m)^  Metrics auth-skipped subs\s+:\s+1\s*$'
        $Text | Should -Match '(?m)^  Metrics incomplete subs\s+:\s+2\s*$'

        $AuthAt = [array]::IndexOf($Lines, 'Metrics auth-skipped subscriptions (detail):')
        $AuthAt | Should -BeGreaterOrEqual 0
        $Lines[$AuthAt + 1] | Should -Be "  - sub-a (sub-a): $script:AuthMessage"
        $Lines[$AuthAt + 2] | Should -Be ''

        $IncompleteAt = [array]::IndexOf($Lines, 'Metrics incomplete subscriptions (detail):')
        $IncompleteAt | Should -BeGreaterOrEqual 0
        @($Lines[($IncompleteAt + 1)..($IncompleteAt + 2)]) | Should -Be @("  - sub-b (sub-b): $script:IncompleteTwo", "  - sub-c (sub-c): $script:IncompleteOne")
    }

    It 'gives each its own count, without names, in an obfuscated run' {
        $Text = @(Get-RunSummaryLogContent -Obfuscated -Visible 3 -Excluded 0 -Eligible 3 -Processed 3 -Skipped 0 -MetricsFailedSubs $script:Mixed) -join "`n"

        $Text | Should -Match '(?m)^  Metrics auth-skipped subs\s+:\s+1\s*$'
        $Text | Should -Match '(?m)^  Metrics incomplete subs\s+:\s+2\s*$'
        $Text | Should -Not -Match 'sub-[abc]'
    }
}

Describe 'Diagnostics log: metrics incomplete apart from metrics auth-skipped' {

    It 'gives each its own count and lines' {
        $Global:MetricsFailedSubs = $script:Mixed
        $Global:CollectorFailures = @()
        $Global:ConsumptionFailedSubs = @()
        $DiagDir = Join-Path $TestDrive 'diagnostics'
        New-Item -ItemType Directory -Path $DiagDir -Force | Out-Null

        $DiagFile = Write-RdaShareableDiagnosticsLog -DefaultPath ($DiagDir + [IO.Path]::DirectorySeparatorChar) -ReportName 'ResourcesReport' -RunDateTime '20261102000000000' -Version '0.0.0' -PhaseTimings $null 6>$null
        $DiagFile | Should -Not -BeNullOrEmpty
        $Lines = @(Get-Content -LiteralPath $DiagFile)

        $AuthAt = [array]::IndexOf($Lines, 'Metrics auth-skipped subscriptions: 1')
        $AuthAt | Should -BeGreaterOrEqual 0
        # No failure text is written: the line holds the subscription's label and the fixed words.
        $Lines[$AuthAt + 1] | Should -Be '  [sub <guid>] (message not kept)'
        $Lines[$AuthAt + 2] | Should -Be ''

        $IncompleteAt = [array]::IndexOf($Lines, 'Metrics incomplete subscriptions: 2')
        $IncompleteAt | Should -BeGreaterOrEqual 0
        @($Lines[($IncompleteAt + 1)..($IncompleteAt + 2)]) | Should -Be @('  [sub <guid>] (message not kept)', '  [sub <guid>] (message not kept)')
    }
}

Describe 'Main summary: metrics incomplete apart from metrics auth-skipped' {

    It 'shows each with its own banner, count and subscriptions' {
        $Run = Join-Path $TestDrive 'main-summary'
        New-Item -ItemType Directory -Path $Run -Force | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -MetricsFailedSubs $script:Mixed | Out-Null
        $Html = Get-Content -LiteralPath $Out -Raw

        $Html | Should -Match '<b>Metrics auth-skipped: 1 subscription\(s\)\.</b>[^<]*: sub-a</div>'
        $Html | Should -Match '<b>Metrics incomplete: 2 subscription\(s\)\.</b>[^<]*: sub-b, sub-c</div>'
    }

    It 'shows each with its own banner and count, without names, under -Obfuscated' {
        $Run = Join-Path $TestDrive 'main-summary-obfuscated'
        New-Item -ItemType Directory -Path $Run -Force | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated -MetricsFailedSubs $script:Mixed | Out-Null
        $Html = Get-Content -LiteralPath $Out -Raw

        $Html | Should -Match '<b>Metrics auth-skipped: 1 subscription\(s\)\.</b>'
        $Html | Should -Match '<b>Metrics incomplete: 2 subscription\(s\)\.</b>'
        $Html | Should -Not -Match 'sub-[abc]'
    }
}

# The banners give the reasons the entries give (Extension/Metrics.ps1 writes them
# in the Message), not a fixed list of reasons that may not have happened.
Describe 'End banners: the reasons the Azure Monitor requests still failed' {

    BeforeAll {
        $script:Reasoned = @(
            [pscustomobject]@{ Name = 'sub-t'; Id = 'sub-t'; Message = 'Azure Monitor requests for 1 resource(s) still failed after their retries (timeout); their metrics are recorded as errors.'; ReportFolder = 'ResourcesReport_t'; Complete = $false }
            [pscustomobject]@{ Name = 'sub-u'; Id = 'sub-u'; Message = 'Azure Monitor requests for 3 resource(s) still failed after their retries (server error, timeout); their metrics are recorded as errors.'; ReportFolder = 'ResourcesReport_u'; Complete = $false }
        )
    }

    It 'gives each reason once, in the order the entries give them' {
        Get-MetricsIncompleteReasons -Entries $script:Reasoned | Should -BeExactly 'timeout, server error'
        Get-MetricsIncompleteReasons -Entries @([pscustomobject]@{ Name = 'x'; Id = 'x'; Message = 'm'; Complete = $false }) | Should -BeExactly ''
    }

    It 'names those reasons, and no other, in the console banner' {
        $Lines = @(Write-MetricsIncompleteBanner -Entries $script:Reasoned -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Contain 'Metrics are incomplete for 2 subscription(s): Azure Monitor requests still failed after their retries (timeout, server error):'
        ($Lines -join "`n") | Should -Not -MatchExactly 'retries \(throttling'
    }

    It 'names those reasons in the main summary, with and without names (<Obfuscated>)' -ForEach @(
        @{ Obfuscated = $false; Tail = ' for: sub-t, sub-u</div>' }
        @{ Obfuscated = $true; Tail = ' for those subscriptions.</div>' }
    ) {
        $Run = Join-Path $TestDrive ('reasons-' + $Obfuscated)
        New-Item -ItemType Directory -Path $Run -Force | Out-Null
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated:$Obfuscated -MetricsFailedSubs $script:Reasoned | Out-Null
        $Html = Get-Content -LiteralPath $Out -Raw
        $Html.Contains('<b>Metrics incomplete: 2 subscription(s).</b> Azure Monitor requests still failed after their retries (timeout, server error)' + $Tail) | Should -BeTrue -Because $Html
        $Html | Should -Not -MatchExactly 'retries \(throttling'
    }
}

# A subscription of which Azure Monitor finds none of the resources (HTTP 404) is
# metrics incomplete too. A 404 is not retried, so no banner may say that it was.
Describe 'End banners: a subscription whose resources Azure Monitor did not find' {

    BeforeAll {
        $script:NoneFound = 'Azure Monitor found none of the {0} resources it was asked for (HTTP 404); their metrics are recorded as errors.'
        $script:NotFoundOnly = @(
            [pscustomobject]@{ Name = 'sub-g'; Id = 'sub-g'; Message = ($script:NoneFound -f 2); ReportFolder = 'ResourcesReport_g'; Complete = $false }
            [pscustomobject]@{ Name = 'sub-h'; Id = 'sub-h'; Message = ($script:NoneFound -f 14); ReportFolder = 'ResourcesReport_h'; Complete = $false }
        )
        $script:TimedOut = [pscustomobject]@{ Name = 'sub-t'; Id = 'sub-t'; Message = 'Azure Monitor requests for 1 resource(s) still failed after their retries (timeout); their metrics are recorded as errors.'; ReportFolder = 'ResourcesReport_t'; Complete = $false }
        $script:Both = @($script:NotFoundOnly[0], $script:TimedOut, $script:NotFoundOnly[1])

        function script:Get-MetricsBanner
        {
            param([object[]]$Entries, [bool]$Obfuscated)
            $Run = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $Run -Force | Out-Null
            $Out = Join-Path $Run 'main.html'
            New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated:$Obfuscated -MetricsFailedSubs $Entries | Out-Null
            [regex]::Matches((Get-Content -LiteralPath $Out -Raw), '<b>Metrics incomplete:.*?</div>') | ForEach-Object { $_.Value }
        }
    }

    It 'reads the reason from the words the metrics phase writes' {
        (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Metrics.ps1') -Raw).Contains("'" + $script:NoneFound + "'") | Should -BeTrue
        Get-MetricsIncompleteReasons -Entries $script:NotFoundOnly | Should -BeExactly 'resources not found'
        Get-MetricsIncompleteReasons -Entries $script:Both | Should -BeExactly 'resources not found, timeout'
    }

    It 'says in the console banner that the resources were not found, not that requests were retried' {
        $Lines = @(Write-MetricsIncompleteBanner -Entries $script:NotFoundOnly -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Be @(
            ''
            '=================== FAILED (metrics) ==================='
            'Metrics are incomplete for 2 subscription(s): resources not found by Azure Monitor (HTTP 404):'
            '  - sub-g (sub-g)'
            '  - sub-h (sub-h)'
            'advice'
            '========================================================'
        )
    }

    It 'lists each subscription under its own reason in the console banner when both happened' {
        $Lines = @(Write-MetricsIncompleteBanner -Entries $script:Both -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Be @(
            ''
            '=================== FAILED (metrics) ==================='
            'Metrics are incomplete for 1 subscription(s): Azure Monitor requests still failed after their retries (timeout):'
            '  - sub-t (sub-t)'
            'Metrics are incomplete for 2 subscription(s): resources not found by Azure Monitor (HTTP 404):'
            '  - sub-g (sub-g)'
            '  - sub-h (sub-h)'
            'advice'
            '========================================================'
        )
    }

    It 'says so in the main summary, with and without names (<Obfuscated>)' -ForEach @(
        @{ Obfuscated = $false; Tail = ' for: sub-g, sub-h</div>' }
        @{ Obfuscated = $true; Tail = ' for those subscriptions.</div>' }
    ) {
        script:Get-MetricsBanner -Entries $script:NotFoundOnly -Obfuscated $Obfuscated |
            Should -BeExactly ('<b>Metrics incomplete: 2 subscription(s).</b> Resources not found by Azure Monitor (HTTP 404)' + $Tail)
    }

    It 'names both reasons in the main summary, each with its subscriptions or their number (<Obfuscated>)' -ForEach @(
        @{ Obfuscated = $false; Failed = ' for 1 subscription(s): sub-t. '; NotFound = ' for 2 subscription(s): sub-g, sub-h</div>' }
        @{ Obfuscated = $true; Failed = ' for 1 subscription(s). '; NotFound = ' for 2 subscription(s).</div>' }
    ) {
        script:Get-MetricsBanner -Entries $script:Both -Obfuscated $Obfuscated |
            Should -BeExactly ('<b>Metrics incomplete: 3 subscription(s).</b> Azure Monitor requests still failed after their retries (timeout)' + $Failed + 'Resources not found by Azure Monitor (HTTP 404)' + $NotFound)
    }
}

# Requests given up earlier in the same PowerShell session can hold every request slot.
# The metrics phase then sends no request, so the banners must not say that requests
# failed after their retries.
Describe 'End banners: a subscription for which no Azure Monitor request was sent' {

    BeforeAll {
        $script:NotSentMessage = 'Metrics not collected: {0} Azure Monitor request(s) given up earlier in this PowerShell session are still stuck and hold every request slot, so no request was sent. Run the tool again in a new PowerShell window.'
        $script:NotSentText = 'no Azure Monitor request was sent (stuck requests from earlier in this PowerShell session hold every request slot; use a new PowerShell window)'
        $script:NotSentOnly = @(
            [pscustomobject]@{ Name = 'sub-k'; Id = 'sub-k'; Message = ($script:NotSentMessage -f 2); ReportFolder = 'ResourcesReport_k'; Complete = $false }
            [pscustomobject]@{ Name = 'sub-l'; Id = 'sub-l'; Message = ($script:NotSentMessage -f 20); ReportFolder = 'ResourcesReport_l'; Complete = $false }
        )
        $script:AllThree = @(
            $script:NotSentOnly[0]
            [pscustomobject]@{ Name = 'sub-g'; Id = 'sub-g'; Message = 'Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.'; ReportFolder = 'ResourcesReport_g'; Complete = $false }
            [pscustomobject]@{ Name = 'sub-t'; Id = 'sub-t'; Message = 'Azure Monitor requests for 1 resource(s) still failed after their retries (timeout); their metrics are recorded as errors.'; ReportFolder = 'ResourcesReport_t'; Complete = $false }
        )
        function script:Get-MetricsBanner
        {
            param([object[]]$Entries, [bool]$Obfuscated)
            $Run = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $Run -Force | Out-Null
            $Out = Join-Path $Run 'main.html'
            New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated:$Obfuscated -MetricsFailedSubs $Entries | Out-Null
            [regex]::Matches((Get-Content -LiteralPath $Out -Raw), '<b>Metrics incomplete:.*?</div>') | ForEach-Object { $_.Value }
        }
    }

    It 'is known by the words the metrics phase writes' {
        (Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Metrics.ps1') -Raw).Contains("'" + $script:NotSentMessage + "'") | Should -BeTrue
        $Groups = @(Get-MetricsIncompleteGroups -Entries $script:NotSentOnly)
        $Groups.Count | Should -Be 1
        $Groups[0].Text | Should -BeExactly $script:NotSentText
    }

    It 'says in the console banner that no request was sent, not that requests failed after their retries' {
        $Lines = @(Write-MetricsIncompleteBanner -Entries $script:NotSentOnly -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Be @(
            ''
            '=================== FAILED (metrics) ==================='
            ('Metrics are incomplete for 2 subscription(s): {0}:' -f $script:NotSentText)
            '  - sub-k (sub-k)'
            '  - sub-l (sub-l)'
            'advice'
            '========================================================'
        )
    }

    It 'names the records of failed metrics in the report only when a request failed or a resource was not found (<Case>)' -ForEach @(
        @{ Case = 'no request was sent'; Ids = @('sub-k'); Notes = 0 }
        @{ Case = 'resources not found'; Ids = @('sub-g'); Notes = 1 }
        @{ Case = 'requests failed'; Ids = @('sub-t'); Notes = 1 }
        @{ Case = 'all three'; Ids = @('sub-k', 'sub-g', 'sub-t'); Notes = 1 }
    ) {
        $Global:MetricsFailedSubs = @($script:AllThree | Where-Object { $Ids -contains $_.Id })
        $Lines = Invoke-Block $script:ConsoleText
        @($Lines | Where-Object { $_ -match '^Metrics Incomplete:' }).Count | Should -Be 1
        @($Lines | Where-Object { $_ -eq '  Note: the failed metrics are in the output report with MetricError set.' }).Count | Should -Be $Notes
    }

    It 'lists each subscription under its own reason in the console banner next to the other two' {
        $Lines = @(Write-MetricsIncompleteBanner -Entries $script:AllThree -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Be @(
            ''
            '=================== FAILED (metrics) ==================='
            'Metrics are incomplete for 1 subscription(s): Azure Monitor requests still failed after their retries (timeout):'
            '  - sub-t (sub-t)'
            'Metrics are incomplete for 1 subscription(s): resources not found by Azure Monitor (HTTP 404):'
            '  - sub-g (sub-g)'
            ('Metrics are incomplete for 1 subscription(s): {0}:' -f $script:NotSentText)
            '  - sub-k (sub-k)'
            'advice'
            '========================================================'
        )
    }

    It 'says so in the main summary, with and without names (<Obfuscated>)' -ForEach @(
        @{ Obfuscated = $false; Tail = ' for: sub-k, sub-l</div>' }
        @{ Obfuscated = $true; Tail = ' for those subscriptions.</div>' }
    ) {
        script:Get-MetricsBanner -Entries $script:NotSentOnly -Obfuscated $Obfuscated |
            Should -BeExactly ('<b>Metrics incomplete: 2 subscription(s).</b> ' + ($script:NotSentText -creplace '^no', 'No') + $Tail)
    }
}

# A VM size lookup that still failed (Get-RdaVmSizeSkus) is filed with the metrics
# entries so -Resume collects the subscription again, but with Source = 'VmSizes':
# the banners must name VM sizes, not Azure Monitor, or the operator looks at the
# wrong Azure service.
Describe 'End banners: a VM size entry is named as VM sizes, a metrics entry keeps its text' {

    BeforeAll {
        $script:SizesMessage = 'VM sizes (CPU and memory) could not be read for one or more regions; those virtual machines and scale sets have blank sizes.'
        $script:SizesOnly = @([pscustomobject]@{ Name = 'sub-d'; Id = 'sub-d'; Message = $script:SizesMessage; ReportFolder = 'ResourcesReport_d'; Complete = $false; Source = 'VmSizes' })
        $script:WithSizes = @($script:Mixed) + $script:SizesOnly
    }

    It 'names VM sizes in the console banner, not Azure Monitor' {
        $Lines = @(Write-MetricsIncompleteBanner -Entries $script:SizesOnly -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Text = [string[]]$Lines -join "`n"
        $Text | Should -MatchExactly 'VM sizes incomplete: 1 subscription\(s\)\. Compute VM size lookups still failed after their retries for: sub-d'
        $Text | Should -Not -MatchExactly 'Azure Monitor'
        $Lines | Should -Contain '=================== FAILED (VM sizes) ==================='
        $Text | Should -Not -MatchExactly 'FAILED \(metrics\)'
        # The wrapper's exit-code line points at the same banner.
        $Exit = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -MetricsIncomplete $true -MetricsEntries $script:SizesOnly)
        $Exit[0] | Should -BeExactly 'Exit code 3: the VM sizes of one or more subscriptions are incomplete (see FAILED (VM sizes)); the rest of the report was made.'
    }

    It 'keeps the Azure Monitor line in the console banner for metrics entries' {
        $Lines = @(Write-MetricsIncompleteBanner -Entries $script:WithSizes -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Contain 'Metrics are incomplete for 2 subscription(s): Azure Monitor requests still failed after their retries (throttling, timeout or server error):'
        $Lines | Should -Contain 'VM sizes incomplete: 1 subscription(s). Compute VM size lookups still failed after their retries for: sub-d (sub-d)'
    }

    # One subscription can fail both Azure Monitor and the VM size lookup. The two
    # entries share Name and Id, so a dedupe before splitting by Source drops one.
    It 'lists both failure types for one subscription in the console banner (<Order>)' -ForEach @(
        @{ Order = 'metrics first'; SizesFirst = $false }
        @{ Order = 'VM sizes first'; SizesFirst = $true }
    ) {
        $MetricsEntry = [pscustomobject]@{ Name = 'sub-e'; Id = 'sub-e'; Message = 'm'; ReportFolder = 'ResourcesReport_e'; Complete = $false }
        $SizesEntry = [pscustomobject]@{ Name = 'sub-e'; Id = 'sub-e'; Message = $script:SizesMessage; ReportFolder = 'ResourcesReport_e'; Complete = $false; Source = 'VmSizes' }
        $Entries = if ($SizesFirst) { @($SizesEntry, $MetricsEntry) } else { @($MetricsEntry, $SizesEntry) }
        $Lines = @(Write-MetricsIncompleteBanner -Entries $Entries -Advice @('advice') 6>&1 | ForEach-Object { [string]$_ })
        $Lines | Should -Contain 'Metrics are incomplete for 1 subscription(s): Azure Monitor requests still failed after their retries:'
        $Lines | Should -Contain 'VM sizes incomplete: 1 subscription(s). Compute VM size lookups still failed after their retries for: sub-e (sub-e)'
        $Lines | Should -Contain '=================== FAILED (metrics and VM sizes) ==================='
    }

    It 'names VM sizes in the main summary, with and without names' -ForEach @(
        @{ Obfuscated = $false; Names = ' for: sub-d</div>' }
        @{ Obfuscated = $true; Names = ' for those subscriptions.</div>' }
    ) {
        $Run = Join-Path $TestDrive ('sizes-' + $Obfuscated)
        New-Item -ItemType Directory -Path $Run -Force | Out-Null
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated:$Obfuscated -MetricsFailedSubs $script:SizesOnly | Out-Null
        $Html = Get-Content -LiteralPath $Out -Raw
        $Html.Contains('<b>VM sizes incomplete: 1 subscription(s).</b> Compute VM size lookups still failed after their retries' + $Names) | Should -BeTrue
        if ($Obfuscated) { $Html | Should -Not -Match 'sub-d' }
        $Html | Should -Not -MatchExactly 'Azure Monitor'
        $Html | Should -Not -MatchExactly 'Metrics incomplete'
    }

    It 'keeps the metrics banner for metrics entries next to a VM size entry' {
        $Run = Join-Path $TestDrive 'sizes-mixed'
        New-Item -ItemType Directory -Path $Run -Force | Out-Null
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -MetricsFailedSubs $script:WithSizes | Out-Null
        $Html = Get-Content -LiteralPath $Out -Raw
        $Html | Should -MatchExactly '<b>Metrics incomplete: 2 subscription\(s\)\.</b> Azure Monitor requests still failed after their retries \(throttling, timeout or server error\) for: sub-b, sub-c</div>'
        $Html | Should -MatchExactly '<b>VM sizes incomplete: 1 subscription\(s\)\.</b>[^<]*: sub-d</div>'
    }

    It 'shows the VM sizes banner, then the collectors partly collected, then the collectors that threw' {
        $Run = Join-Path $TestDrive 'sizes-order'
        New-Item -ItemType Directory -Path $Run -Force | Out-Null
        $Out = Join-Path $Run 'main.html'
        $Partial = [pscustomobject]@{ Id = 'sub-a'; Module = 'AVDUsers'; Message = 'AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled).'; Facts = ''; Incomplete = $true }
        $Threw = [pscustomobject]@{ Id = 'sub-a'; Module = 'VMSS'; Message = 'collector error' }
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -MetricsFailedSubs $script:SizesOnly -CollectorFailures @($Threw, $Partial) | Out-Null
        $Html = Get-Content -LiteralPath $Out -Raw
        $At = @('<b>VM sizes incomplete: 1 subscription(s).</b>', '<b>1 collector(s) partly collected</b>', '<b>1 collector failure(s)</b>' | ForEach-Object { $Html.IndexOf($_, [System.StringComparison]::Ordinal) })
        $At[0] | Should -BeGreaterThan -1
        $At[1] | Should -BeGreaterThan $At[0]
        $At[2] | Should -BeGreaterThan $At[1]
    }
}
