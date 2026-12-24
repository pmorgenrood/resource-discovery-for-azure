# Requires -Modules Pester
# =============================================================================
# VmSizesReportLabels.Tests.ps1
#
# How a run reports a VM size lookup that still failed after its retries
# (Get-RdaVmSizeSkus adds an entry to $Global:MetricsFailedSubs with
# Source = 'VmSizes', so -Resume collects the subscription again).
#
# WHY THIS TEST EXISTS
# --------------------
# Such an entry is not an Azure Monitor gap: no metric row is missing and no
# MetricError is set; its virtual machines and scale sets have blank CPU and
# memory. Each place a run reports it names it as VM sizes, apart from metrics:
#   - the wrapper's end-of-run console summary (Run-AllSubscriptions.ps1);
#   - the retry-list reason (Get-IncompleteDataReason);
#   - RunSummary.log (Get-RunSummaryLogContent);
#   - each report's diagnostics log (Write-RdaShareableDiagnosticsLog);
#   - the main summary's row mark (New-RdaAllSubHtmlSummary);
#   - a direct run's end banner (ResourceInventory.ps1), which lists a
#     subscription with both kinds of entry under both.
# Protect-RdaReport.ps1 reads RunSummary.log, the diagnostics log and the main
# summary back (Functions/OfflineObfuscation.Functions.ps1), so each reader
# takes the VM sizes lines and writes them again as a -Obfuscate run writes
# them, and still reads a log with no VM sizes lines.
#
# The wrapper and ResourceInventory.ps1 need Azure to run end to end, so their
# blocks are lifted from their AST and run as written, as
# Tests/MetricsIncompleteLabels.Tests.ps1 does.
#
# Run with:
#   Invoke-Pester ./Tests/VmSizesReportLabels.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/AllSubHtmlSummary.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/OfflineObfuscation.Functions.ps1')

    $ParseErrors = $null
    $WrapperAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$ParseErrors)
    if ($ParseErrors) { throw ('Run-AllSubscriptions.ps1 does not parse: ' + ([string[]]($ParseErrors | ForEach-Object { $_.Message }) -join '; ')) }
    $Top = @($WrapperAst.EndBlock.Statements)
    $F = -1; $B = -1
    for ($i = 0; $i -lt $Top.Count; $i++)
    {
        if ($F -lt 0 -and $Top[$i].Extent.Text -cmatch '^\$MetricsFailures = ') { $F = $i; continue }
        if ($F -ge 0 -and $Top[$i].Extent.Text -cmatch '^\$CollectorFailuresList = ') { $B = $i; break }
    }
    if ($F -lt 0 -or $B -le $F) { throw 'The console summary metrics statements were not found in Run-AllSubscriptions.ps1.' }
    $script:ConsoleText = ([string[]]@($Top[$F..($B - 1)] | ForEach-Object { $_.Extent.Text }) -join "`n")

    # A direct run's end banner: the statement that calls Write-MetricsIncompleteBanner
    # and the one before it, which builds the list its advice uses.
    $RiAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$null, [ref]$ParseErrors)
    if ($ParseErrors) { throw 'ResourceInventory.ps1 does not parse.' }
    $Calls = @($RiAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Write-MetricsIncompleteBanner' }, $true))
    if ($Calls.Count -ne 1) { throw ('Expected one Write-MetricsIncompleteBanner call in ResourceInventory.ps1, found {0}.' -f [string]($Calls.Count)) }
    $Statement = $Calls[0].Parent
    $Block = @($Statement.Parent.Statements)
    $At = [array]::IndexOf($Block, $Statement)
    if ($At -lt 1) { throw 'The direct-run banner call has no statement before it.' }
    $script:DirectBannerText = $Block[$At - 1].Extent.Text + "`n" + $Statement.Extent.Text

    $script:TotalNames = @('MetricsFailedSubs', 'CollectorFailures', 'ConsumptionFailedSubs')
    $script:SessionValues = @{}
    foreach ($Name in $script:TotalNames)
    {
        $Existing = Get-Variable -Scope Global | Where-Object { $_.Name -eq $Name }
        $script:SessionValues[$Name] = if ($Existing) { @{ Value = $Existing.Value } } else { $null }
    }

    function script:Invoke-Block
    {
        param([string]$Text)
        @(. ([scriptblock]::Create($Text)) 6>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.InformationRecord]) { [string]$_.MessageData } else { [string]$_ } })
    }

    $script:SizesMessage = 'VM sizes (CPU and memory) could not be read for one or more regions; those virtual machines and scale sets have blank sizes.'
    $script:Sizes = [pscustomobject]@{ Name = 'sub-d'; Id = 'sub-d'; Message = $script:SizesMessage; ReportFolder = 'ResourcesReport_d'; Complete = $false; Source = 'VmSizes' }
    $script:MetricsE = [pscustomobject]@{ Name = 'sub-e'; Id = 'sub-e'; Message = 'm'; ReportFolder = 'ResourcesReport_e'; Complete = $false }
    $script:SizesE = [pscustomobject]@{ Name = 'sub-e'; Id = 'sub-e'; Message = $script:SizesMessage; ReportFolder = 'ResourcesReport_e'; Complete = $false; Source = 'VmSizes' }
}

AfterAll {
    Remove-Variable -Name 'MetricsFailedSubs', 'CollectorFailures', 'ConsumptionFailedSubs' -Scope Global -ErrorAction SilentlyContinue
    foreach ($Name in $script:TotalNames)
    {
        if ($null -ne $script:SessionValues[$Name]) { Set-Variable -Name $Name -Scope Global -Value $script:SessionValues[$Name].Value }
    }
}

Describe 'Console summary: a VM size gap is named as VM sizes' {

    It 'lists it under VM Sizes Incomplete, with no metrics line and no MetricError note' {
        $Global:MetricsFailedSubs = @($script:Sizes)
        $Lines = Invoke-Block $script:ConsoleText
        @($Lines | Where-Object { $_ -cmatch '^VM Sizes Incomplete:\s+1 subscription\(s\)$' }) | Should -HaveCount 1
        $Lines | Should -Contain "  - sub-d (sub-d): $script:SizesMessage"
        @($Lines | Where-Object { ([string]$_).StartsWith('Metrics Incomplete', [System.StringComparison]::OrdinalIgnoreCase) -or ([string]$_).Contains('MetricError', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0
    }

    It 'lists one subscription under both when it has both kinds of entry' {
        $Global:MetricsFailedSubs = @($script:MetricsE, $script:SizesE)
        $Lines = Invoke-Block $script:ConsoleText
        @($Lines | Where-Object { $_ -cmatch '^Metrics Incomplete:\s+1 subscription\(s\)$' }) | Should -HaveCount 1
        @($Lines | Where-Object { $_ -cmatch '^VM Sizes Incomplete:\s+1 subscription\(s\)$' }) | Should -HaveCount 1
        $Lines | Should -Contain '  - sub-e (sub-e): m'
        $Lines | Should -Contain "  - sub-e (sub-e): $script:SizesMessage"
    }
}

Describe 'Retry-list reason: a VM size gap is named as VM sizes' {

    It 'says VM sizes for a VM size entry and Metrics only for a metrics entry' {
        Get-IncompleteDataReason -MetricsEntries @($script:Sizes) | Should -BeExactly "VM sizes incomplete: $script:SizesMessage"
        Get-IncompleteDataReason -MetricsEntries @($script:MetricsE, $script:SizesE) | Should -BeExactly "Metrics and VM sizes incomplete: m $script:SizesMessage"
        Get-IncompleteDataReason -MetricsEntries @($script:MetricsE) | Should -BeExactly 'Metrics incomplete: m'
    }
}

Describe 'RunSummary.log: a VM size gap has its own count and detail, and reads back' {

    It 'counts it under VM sizes, not metrics, and lists it under its own detail' {
        $Lines = @(Get-RunSummaryLogContent -InvocationParameters @{} -Version '3.2.3' -Visible 1 -Eligible 1 -Processed 1 -MetricsFailedSubs @($script:Sizes))
        $Lines | Should -Contain '  Metrics incomplete subs       : 0'
        $Lines | Should -Contain '  VM sizes incomplete subs      : 1'
        $Lines | Should -Not -Contain 'Metrics incomplete subscriptions (detail):'
        $At = [array]::IndexOf($Lines, 'VM sizes incomplete subscriptions (detail):')
        $At | Should -BeGreaterOrEqual 0
        $Lines[$At + 1] | Should -Be "  - sub-d (sub-d): $script:SizesMessage"
    }

    It 'writes no VM sizes line for a run with none, as earlier logs read' {
        $Lines = @(Get-RunSummaryLogContent -InvocationParameters @{} -Version '3.2.3' -Visible 1 -Eligible 1 -Processed 1 -MetricsFailedSubs @($script:MetricsE))
        @($Lines | Where-Object { ([string]$_).Contains('VM sizes', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -HaveCount 0
        { ConvertFrom-RdaRunSummaryText -Lines $Lines } | Should -Not -Throw
    }

    It 'is read back by the offline mask and written again as a -Obfuscate run writes it' {
        $Entries = @($script:MetricsE, $script:SizesE)
        $Exit = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -MetricsIncomplete $true -MetricsEntries $Entries)
        # With the run's times, as the wrapper writes them, so the read-back can be written again.
        $Plain = @(Get-RunSummaryLogContent -InvocationParameters @{} -Version '3.2.3' -Visible 1 -Eligible 1 -Processed 1 -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00') -MetricsFailedSubs $Entries -ExitCodeLines $Exit)
        $Back = (ConvertFrom-RdaRunSummaryText -Lines $Plain).Arguments
        @($Back.MetricsFailedSubs | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }) | Should -HaveCount 1
        @($Back.MetricsFailedSubs | Where-Object { (Test-MetricsIncompleteEntry -Entry $_) -and -not (Test-VmSizesIncompleteEntry -Entry $_) }) | Should -HaveCount 1
        $Masked = @(Get-RunSummaryLogContent @Back -Obfuscated)
        $Masked | Should -Contain '  VM sizes incomplete subs      : 1'
        $Masked | Should -Contain '  Metrics incomplete subs       : 1'
        $Masked | Should -Contain ('  ' + $Exit[0])
        # A count line the writer does not write for this run is refused.
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -creplace '^  VM sizes incomplete subs      : 1$', '  VM sizes incomplete subs      : 2') } | Should -Throw
    }
}

Describe 'Exit code lines: the offline mask knows the VM sizes banner names' {

    It 'holds the exit code 3 line for VM sizes, and for metrics and VM sizes' {
        $Set = Get-RdaExitCodeLineSet
        $Set.Contains('Exit code 3: the VM sizes of one or more subscriptions are incomplete (see FAILED (VM sizes)); the rest of the report was made.') | Should -BeTrue
        $Set.Contains('Exit code 3: the metrics and VM sizes of one or more subscriptions are incomplete (see FAILED (metrics and VM sizes)); the rest of the report was made.') | Should -BeTrue
        $Set.Contains('Exit code 3: the metrics of one or more subscriptions are incomplete (see FAILED (metrics)); the rest of the report was made.') | Should -BeTrue
    }
}

Describe 'Diagnostics log: a VM size gap has its own section, and reads back' {

    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Dir | Out-Null
        $Global:CollectorFailures = @()
        $Global:ConsumptionFailedSubs = @()
    }

    It 'counts it under VM sizes, not under metrics incomplete' {
        $Global:MetricsFailedSubs = @($script:Sizes)
        $File = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Dir + [IO.Path]::DirectorySeparatorChar) -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $null 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }
        $Lines = @(Get-Content -LiteralPath $File)
        $Lines | Should -Contain 'Metrics incomplete subscriptions: 0'
        $At = [array]::IndexOf($Lines, 'VM sizes incomplete subscriptions: 1')
        $At | Should -BeGreaterThan ([array]::IndexOf($Lines, 'Consumption failed/incomplete subscriptions: 0'))
        $Lines[$At + 1] | Should -Be '  [sub <guid>] (message not kept)'
    }

    It 'is read back as a VM size entry and written again as a -Obfuscate run writes it' {
        $Global:MetricsFailedSubs = @($script:MetricsE, $script:SizesE)
        $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Id = 'sub-e'; Message = 'c'; PageAtFailure = 2; RecordsCollected = 9 })
        $PlainFile = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Dir + [IO.Path]::DirectorySeparatorChar) -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $null 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }
        $ExpectedFile = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Dir + [IO.Path]::DirectorySeparatorChar) -ReportName 'E' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $null -Obfuscated 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }
        $Parsed = ConvertFrom-RdaDiagnosticsText -Lines (Get-Content -LiteralPath $PlainFile) -ReportFolder 'f'
        @($Parsed.MetricsFailedSubs | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }) | Should -HaveCount 1
        $Parsed.ConsumptionFailedSubs[0].Facts | Should -Be 'page=2 records=9'
        $Global:MetricsFailedSubs = @($Parsed.MetricsFailedSubs); $Global:ConsumptionFailedSubs = @($Parsed.ConsumptionFailedSubs)
        $AgainFile = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Dir + [IO.Path]::DirectorySeparatorChar) -ReportName 'A' -RunDateTime '1' -Version $Parsed.Version -PhaseTimings $Parsed.PhaseTimings -Obfuscated 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }
        @(Get-Content -LiteralPath $AgainFile | Where-Object { -not ([string]$_).StartsWith('Generated (UTC)', [System.StringComparison]::OrdinalIgnoreCase) }) | Should -Be @(Get-Content -LiteralPath $ExpectedFile | Where-Object { -not ([string]$_).StartsWith('Generated (UTC)', [System.StringComparison]::OrdinalIgnoreCase) })
    }

    It 'still reads a log with no VM sizes section, as earlier versions wrote it' {
        $Global:MetricsFailedSubs = @($script:MetricsE)
        $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Id = 'sub-e'; Message = 'c' })
        $File = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Dir + [IO.Path]::DirectorySeparatorChar) -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $null 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }
        $Lines = @(Get-Content -LiteralPath $File)
        $At = [array]::IndexOf($Lines, 'VM sizes incomplete subscriptions: 0')
        $At | Should -BeGreaterThan 0
        $Earlier = @($Lines[0..($At - 2)])
        $Parsed = ConvertFrom-RdaDiagnosticsText -Lines $Earlier -ReportFolder 'f'
        @($Parsed.MetricsFailedSubs) | Should -HaveCount 1
        @($Parsed.ConsumptionFailedSubs) | Should -HaveCount 1
        # A count that does not fit its section is refused, in the sixth section as in the others.
        { ConvertFrom-RdaDiagnosticsText -Lines @($Lines -creplace '^VM sizes incomplete subscriptions: 0$', 'VM sizes incomplete subscriptions: 1') -ReportFolder 'f' } | Should -Throw
    }

    # A log with failure text in its entries, as a writer that kept the text wrote it:
    # five sections, and a consumption message that holds a blank line and a line
    # that reads like the sixth header.
    It 'reads such a log with five sections, keeping the message whole and adding no VM size entry' {
        $Global:MetricsFailedSubs = @($script:MetricsE)
        $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Id = 'sub-e'; Message = 'c' })
        $File = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Dir + [IO.Path]::DirectorySeparatorChar) -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $null 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }
        $Lines = @(Get-Content -LiteralPath $File)
        $At = [array]::IndexOf($Lines, 'VM sizes incomplete subscriptions: 0')
        $Five = @($Lines[0..($At - 2)])
        $Last = $Five.Count - 1
        $Five[$Last] = $Five[$Last] -creplace '\(message not kept\)$', 'usage page 3 failed'
        $Old = @($Five) + @('', 'VM sizes incomplete subscriptions: 1', 'old message tail')
        $Parsed = ConvertFrom-RdaDiagnosticsText -Lines $Old -ReportFolder 'f'
        @($Parsed.MetricsFailedSubs | Where-Object { Test-VmSizesIncompleteEntry -Entry $_ }) | Should -HaveCount 0
        @($Parsed.ConsumptionFailedSubs) | Should -HaveCount 1
        $Parsed.ConsumptionFailedSubs[0].Message | Should -BeExactly ("usage page 3 failed`n`nVM sizes incomplete subscriptions: 1`nold message tail")
    }

    It 'refuses such a log, adding no VM size entry, when the message also holds a line that reads like an entry' {
        $Global:MetricsFailedSubs = @($script:MetricsE)
        $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Id = 'sub-e'; Message = 'c' })
        $File = Write-RdaShareableDiagnosticsLog -DefaultPath ([string]$script:Dir + [IO.Path]::DirectorySeparatorChar) -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $null 6>&1 | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }
        $Lines = @(Get-Content -LiteralPath $File)
        $At = [array]::IndexOf($Lines, 'VM sizes incomplete subscriptions: 0')
        $Five = @($Lines[0..($At - 2)])
        $Last = $Five.Count - 1
        $Five[$Last] = $Five[$Last] -creplace '\(message not kept\)$', 'usage page 3 failed'
        $Old = @($Five) + @('', 'VM sizes incomplete subscriptions: 1', '  [sub <guid>] old message tail')
        $Message = ({ ConvertFrom-RdaDiagnosticsText -Lines $Old -ReportFolder 'f' } | Should -Throw -PassThru).Exception.Message
        $Message.Contains('one way only', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Message
    }
}

Describe 'Main summary: a VM size gap marks its row VM sizes, and reads back' {

    BeforeAll {
        $script:MainDir = Join-Path $TestDrive 'main'
        $script:Folders = foreach ($S in '20261113080000000dddd', '20261113080000000eeee')
        {
            $Folder = Join-Path $script:MainDir ('ResourcesReport' + $S); New-Item -ItemType Directory -Path $Folder -Force | Out-Null
            '{"VirtualMachines":[],"Version":"3.2.3"}' | Set-Content -LiteralPath (Join-Path $Folder "Inventory_ResourcesReport_$S.json")
            '<html></html>' | Set-Content -LiteralPath (Join-Path $Folder "ResourcesReport_$S.html")
            'ResourcesReport' + $S
        }
        $script:Entries = @(
            [pscustomobject]@{ Name = 'sub-d'; Id = 'sub-d'; Message = $script:SizesMessage; ReportFolder = $script:Folders[0]; Complete = $false; Source = 'VmSizes' }
            [pscustomobject]@{ Name = 'sub-e'; Id = 'sub-e'; Message = 'm'; ReportFolder = $script:Folders[1]; Complete = $false }
            [pscustomobject]@{ Name = 'sub-e'; Id = 'sub-e'; Message = $script:SizesMessage; ReportFolder = $script:Folders[1]; Complete = $false; Source = 'VmSizes' }
        )
        function script:Get-MainHtml
        {
            param($M, [switch]$Obf)
            $Out = Join-Path $script:MainDir ([guid]::NewGuid().ToString('N') + '.html')
            $null = New-RdaAllSubHtmlSummary -RunOutputDirectory $script:MainDir -HtmlFile $Out -ReportFolders $script:Folders -MetricsFailedSubs $M -Obfuscated:$Obf *>&1
            (Get-Content -LiteralPath $Out -Raw) -creplace '<b>Generated:</b>[^<]*', ''
        }
    }

    It 'marks the rows VM sizes incomplete, and metrics and VM sizes incomplete' {
        $Plain = script:Get-MainHtml $script:Entries
        $Rows = @(foreach ($Folder in $script:Folders[0..1]) { [regex]::Match($Plain, ('<tr><td>(?:(?!</tr>).)*?' + [regex]::Escape($Folder) + '(?:(?!</tr>).)*?</tr>'), [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant').Value })
        $Rows[0] | Should -MatchExactly '<span class="tag warn">VM sizes incomplete</span>'
        $Rows[1] | Should -MatchExactly '<span class="tag warn">metrics and VM sizes incomplete</span>'
    }

    It 'is read back by the offline mask and written again as a -Obfuscated run writes it' {
        $Plain = script:Get-MainHtml $script:Entries
        $Run = [pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = $script:Entries }
        $Marks = ConvertFrom-RdaMainSummaryMark -Html $Plain -RunSummary $Run
        (script:Get-MainHtml $Marks.MetricsFailedSubs -Obf) | Should -Be (script:Get-MainHtml $script:Entries -Obf)
        # A run summary that counts the VM size entries as metrics does not fit the page.
        $AsMetrics = [pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = @($script:Entries | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Id = $_.Id; Complete = $false } }) }
        ({ ConvertFrom-RdaMainSummaryMark -Html $Plain -RunSummary $AsMetrics } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'run summary'
    }

    # The offline mask writes the page again from what the plain page shows. A subscription
    # whose resources were not found (HTTP 404, not retried) must not come back as a failed request.
    It 'keeps the resources not found apart from the failed requests when the offline mask writes the page again (<Case>)' -ForEach @(
        @{ Case = 'not found only'; Failed = 0; Banner = '<b>Metrics incomplete: 2 subscription(s).</b> Resources not found by Azure Monitor (HTTP 404) for those subscriptions.</div>' }
        @{ Case = 'both'; Failed = 1; Banner = '<b>Metrics incomplete: 3 subscription(s).</b> Azure Monitor requests still failed after their retries for 1 subscription(s). Resources not found by Azure Monitor (HTTP 404) for 2 subscription(s).</div>' }
        @{ Case = 'both, next to a sign-in skip'; Failed = 1; Auth = 1; Banner = '<b>Metrics incomplete: 3 subscription(s).</b> Azure Monitor requests still failed after their retries for 1 subscription(s). Resources not found by Azure Monitor (HTTP 404) for 2 subscription(s).</div>' }
    ) {
        $Entries = @(
            if ($Auth) { [pscustomobject]@{ Name = 'sub-a'; Id = 'sub-a'; Message = 'Metrics phase skipped'; ReportFolder = '' } }
            foreach ($Name in 'sub-g', 'sub-h') { [pscustomobject]@{ Name = $Name; Id = $Name; Message = 'Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.'; ReportFolder = ''; Complete = $false } }
            if ($Failed) { [pscustomobject]@{ Name = 'sub-t'; Id = 'sub-t'; Message = 'm'; ReportFolder = ''; Complete = $false } }
        )
        $Marks = ConvertFrom-RdaMainSummaryMark -Html (script:Get-MainHtml $Entries) -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = $Entries })
        $Masked = script:Get-MainHtml $Marks.MetricsFailedSubs -Obf
        $Masked.Contains($Banner, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Masked
        $Masked | Should -Be (script:Get-MainHtml $Entries -Obf)
    }

    # The same for a subscription for which no request was sent: it must not come back as a failed request.
    It 'keeps the subscriptions with no request sent apart when the offline mask writes the page again (<Case>)' -ForEach @(
        @{ Case = 'not sent only'; NotFound = 0; Failed = 0; Auth = 0; Text = '<b>Metrics incomplete: 2 subscription(s).</b> No Azure Monitor request was sent (stuck requests from earlier in this PowerShell session hold every request slot; use a new PowerShell window) for those subscriptions.</div>' }
        @{ Case = 'with failed requests'; NotFound = 0; Failed = 1; Auth = 0; Text = 'Azure Monitor requests still failed after their retries for 1 subscription(s). No Azure Monitor request was sent (stuck requests from earlier in this PowerShell session hold every request slot; use a new PowerShell window) for 2 subscription(s).</div>' }
        @{ Case = 'with resources not found'; NotFound = 1; Failed = 0; Auth = 0; Text = 'Resources not found by Azure Monitor (HTTP 404) for 1 subscription(s). No Azure Monitor request was sent (stuck requests from earlier in this PowerShell session hold every request slot; use a new PowerShell window) for 2 subscription(s).</div>' }
        @{ Case = 'with both and a sign-in skip'; NotFound = 1; Failed = 1; Auth = 1; Text = 'Azure Monitor requests still failed after their retries for 1 subscription(s). Resources not found by Azure Monitor (HTTP 404) for 1 subscription(s). No Azure Monitor request was sent (stuck requests from earlier in this PowerShell session hold every request slot; use a new PowerShell window) for 2 subscription(s).</div>' }
    ) {
        $Entries = @(
            if ($Auth) { [pscustomobject]@{ Name = 'sub-a'; Id = 'sub-a'; Message = 'Metrics phase skipped'; ReportFolder = '' } }
            foreach ($Name in 'sub-g', 'sub-h') { [pscustomobject]@{ Name = $Name; Id = $Name; Message = 'Metrics not collected: 2 Azure Monitor request(s) given up earlier in this PowerShell session are still stuck and hold every request slot, so no request was sent. Run the tool again in a new PowerShell window.'; ReportFolder = ''; Complete = $false } }
            if ($NotFound) { [pscustomobject]@{ Name = 'sub-n'; Id = 'sub-n'; Message = 'Azure Monitor found none of the 2 resources it was asked for (HTTP 404); their metrics are recorded as errors.'; ReportFolder = ''; Complete = $false } }
            if ($Failed) { [pscustomobject]@{ Name = 'sub-t'; Id = 'sub-t'; Message = 'm'; ReportFolder = ''; Complete = $false } }
        )
        $Marks = ConvertFrom-RdaMainSummaryMark -Html (script:Get-MainHtml $Entries) -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = $Entries })
        $Masked = script:Get-MainHtml $Marks.MetricsFailedSubs -Obf
        $Masked.Contains($Text, [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Masked
        $Masked | Should -Be (script:Get-MainHtml $Entries -Obf)
    }

    # A report on disk can name such a subscription under the words of the failed requests.
    It 'masks a page that names the subscriptions with no request sent as failed requests, with the words of that page' {
        $Entries = @(foreach ($Name in 'sub-g', 'sub-h') { [pscustomobject]@{ Name = $Name; Id = $Name; Message = 'm'; ReportFolder = ''; Complete = $false } })
        $Page = script:Get-MainHtml $Entries
        $Page.Contains('</b> Azure Monitor requests still failed after their retries for: sub-g, sub-h</div>', [System.StringComparison]::Ordinal) | Should -BeTrue
        $Recorded = @(foreach ($Name in 'sub-g', 'sub-h') { [pscustomobject]@{ Name = $Name; Id = $Name; Message = 'Metrics not collected: 2 Azure Monitor request(s) given up earlier in this PowerShell session are still stuck and hold every request slot, so no request was sent. Run the tool again in a new PowerShell window.'; Complete = $false } })
        $Marks = ConvertFrom-RdaMainSummaryMark -Html $Page -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = $Recorded })
        $Masked = script:Get-MainHtml $Marks.MetricsFailedSubs -Obf
        $Masked.Contains('<b>Metrics incomplete: 2 subscription(s).</b> Azure Monitor requests still failed after their retries for those subscriptions.</div>', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Masked
    }

    It 'does not fit a run summary that counts one VM size entry fewer than the page, with the same metrics entries' {
        $Plain = script:Get-MainHtml $script:Entries
        $Fewer = [pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = @($script:Entries[1], $script:Entries[2]) }
        ({ ConvertFrom-RdaMainSummaryMark -Html $Plain -RunSummary $Fewer } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'run summary'
    }
}

Describe 'Direct run end banner: one subscription with both kinds is listed under both' {

    It 'lists the subscription under metrics and under VM sizes' {
        $Global:MetricsFailedSubs = @($script:MetricsE, $script:SizesE)
        $Text = "function Get-DirectRunRetryCommand { 'retry command' }`n`$RetryTenant = 't'`n`$RetryArgs = @{}`n" + $script:DirectBannerText
        $Lines = Invoke-Block $Text
        $Lines | Should -Contain 'Metrics are incomplete for 1 subscription(s): Azure Monitor requests still failed after their retries:'
        $Lines | Should -Contain 'VM sizes incomplete: 1 subscription(s). Compute VM size lookups still failed after their retries for: sub-e (sub-e)'
    }
}
