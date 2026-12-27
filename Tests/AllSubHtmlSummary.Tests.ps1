# New-RdaAllSubHtmlSummary unit tests
# =============================================================================
# Offline, self-contained tests for the aggregate all-subscriptions HTML summary
# (New-RdaAllSubHtmlSummary in Functions/AllSubHtmlSummary.Functions.ps1). They
# build a synthetic set of per-subscription report folders (each a
# ResourcesReport<id>/ with a loose Inventory_*.json and a stub .html) in a temp
# dir, invoke the builder against them, and assert on the produced HTML: run
# totals equal the sum of fixtures, one row per subscription, self-containment
# (no external CDN refs), obfuscation posture detection, health banners,
# -Detailed charts, -SinceTime scoping, and fail-soft behaviour on an unreadable
# inventory.
#
# No live Azure and no real GUIDs: obfuscated fixtures mint prod_/nonprod_
# tokens at runtime with [guid]::NewGuid(). The only literal GUID in this file
# is the Azure documentation placeholder (12345678-1234-1234-1234-123456789012),
# used by the obfuscation-redaction tests to prove a passed-in tenant id is
# suppressed under -Obfuscated.
# =============================================================================

BeforeAll {
    # Dot-source the function library under test so New-RdaAllSubHtmlSummary (and
    # its render helpers) load into the test scope.
    $FunctionsFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/AllSubHtmlSummary.Functions.ps1'
    if (-not (Test-Path $FunctionsFile)) { throw "AllSubHtmlSummary.Functions.ps1 not found at $FunctionsFile" }
    . $FunctionsFile
    # The wrapper loads Common before it passes metrics entries: their two kinds
    # are told apart by Test-MetricsIncompleteEntry there.
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')

    $script:TmpRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('AllSubHtmlSummaryTest_' + [guid]::NewGuid().ToString())
    New-Item -ItemType Directory -Path $script:TmpRoot -Force | Out-Null

    # Build one synthetic per-subscription report folder.
    #   -Services : hashtable of serviceName -> record count
    #   -SubName  : the Subscription value stamped on every record
    #   -Obfuscated : use prod_ GUID tokens for record Name + Subscription
    #   -NoHtml   : omit the sibling .html (to exercise the "no report" link)
    #   -BadInventory : write non-JSON so the fail-soft path is exercised
    function New-SubFolder
    {
        param(
            [Parameter(Mandatory)][string]$Root,
            [hashtable]$Services = @{},
            [string]$SubName = 'Contoso Prod',
            [switch]$Obfuscated,
            [switch]$NoHtml,
            [switch]$BadInventory,
            [switch]$WithTags
        )
        $Id = [guid]::NewGuid().ToString('N').Substring(0, 12)
        $Dir = Join-Path $Root ("ResourcesReport$Id")
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null

        if ($BadInventory)
        {
            'this is not valid json {{{' | Out-File -FilePath (Join-Path $Dir "Inventory_$Id.json") -Encoding utf8
        }
        else
        {
            $EffSubName = if ($Obfuscated) { 'prod_' + [guid]::NewGuid().ToString() } else { $SubName }
            $Inv = [ordered]@{ Version = '3.2.3' }
            foreach ($Svc in $Services.Keys)
            {
                $Recs = @()
                for ($i = 0; $i -lt $Services[$Svc]; $i++)
                {
                    $RecName = if ($Obfuscated) { 'prod_' + [guid]::NewGuid().ToString() } else { "$Svc-$i" }
                    $Rec = [ordered]@{ Name = $RecName; Subscription = $EffSubName; Location = 'eastus'; ResourceGroup = 'rg-app' }
                    if ($WithTags)
                    {
                        # Tag shape as it appears in a real Inventory json: an array
                        # of { Name; Value } objects (the thing that used to render
                        # as "(obj)").
                        $Rec['Tags'] = @(
                            [ordered]@{ Name = 'env'; Value = 'prod' },
                            [ordered]@{ Name = 'owner'; Value = 'team-a' }
                        )
                    }
                    $Recs += $Rec
                }
                $Inv[$Svc] = $Recs
            }
            ($Inv | ConvertTo-Json -Depth 10) | Out-File -FilePath (Join-Path $Dir "Inventory_$Id.json") -Encoding utf8
        }

        if (-not $NoHtml)
        {
            '<!DOCTYPE html><html><body>stub per-sub report</body></html>' | Out-File -FilePath (Join-Path $Dir "ResourcesReport_$Id.html") -Encoding utf8
        }
        return $Dir
    }

    function New-Run { $Dir = Join-Path $script:TmpRoot ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8)); New-Item -ItemType Directory -Path $Dir -Force | Out-Null; $Dir }
    function Get-Card { param($Html, $Label) ([regex]::Match($Html, ('<div class="n">([0-9,]+)</div><div class="l">' + [regex]::Escape($Label)))).Groups[1].Value }
}

AfterAll {
    if ($script:TmpRoot -and (Test-Path $script:TmpRoot)) { Remove-Item -Path $script:TmpRoot -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'New-RdaAllSubHtmlSummary aggregate report' {

    It 'produces a self-contained HTML whose totals equal the sum of the fixtures' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2; StorageAcc = 1 } -SubName 'Sub A' | Out-Null
        New-SubFolder -Root $Run -Services @{ AppServices = 2 } -SubName 'Sub B' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw

        Test-Path -Path $Out | Should -BeTrue
        (Get-Card $Html 'Total resources') | Should -Be '5' -Because '2+1+2 across the two fixtures'
        (Get-Card $Html 'Subscriptions') | Should -Be '2'
        # Self-contained: no external CDN/js/css references.
        ($Html -match '(?i)src="https?://' -or $Html -match '(?i)href="https?://' -or $Html -match '(?i)cdn|googleapis|jsdelivr') | Should -BeFalse
        # No <script> at all (pure static HTML).
        ($Html -match '<script') | Should -BeFalse
    }

    It 'renders exactly one table row per subscription plus the header row' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub A' | Out-Null
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub B' | Out-Null
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub C' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw
        ([regex]::Matches($Html, '<tr>')).Count | Should -Be 4 -Because '3 subscription rows + 1 header row'
    }

    It 'counts an empty subscription and surfaces -FailedSubscriptions in the totals + banner' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 3 } -SubName 'Sub A' | Out-Null
        New-SubFolder -Root $Run -Services @{} -SubName 'Empty Sub' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -FailedSubscriptions @('BrokenSub1', 'BrokenSub2') | Out-Null
        $Html = Get-Content -Path $Out -Raw
        (Get-Card $Html 'Empty (0 resources)') | Should -Be '1'
        (Get-Card $Html 'Failed') | Should -Be '2'
        $Html | Should -Match 'failed to process'
        $Html | Should -Match '1 subscription\(s\) have 0 resources in their report'
    }

    It 'counts a collector that wrote some of its rows as partly collected, not as one that threw' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub A' | Out-Null
        $Out = Join-Path $Run 'main.html'
        $Partial = [pscustomobject]@{ Id = 'sub-a'; Module = 'AVDUsers'; Message = 'AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled).'; Facts = ''; Incomplete = $true }
        $Threw = [pscustomobject]@{ Id = 'sub-a'; Module = 'VMSS'; Message = 'collector error' }

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -CollectorFailures @($Partial) | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match '<b>1 collector\(s\) partly collected</b> in 1 subscription\(s\) across the run \(collectors that could not read all of their rows after their retries \(throttling, a timeout, a server error or a partial answer\), or that wrote errors that did not stop them; the rows they read are in the inventory files of the reports\)\.'
        $Html | Should -Not -Match 'resource types in the report'
        $Html | Should -Not -Match 'threw during collection'
        $Html | Should -Not -MatchExactly 'MISSING'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -CollectorFailures @($Partial, $Threw) | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match '<b>1 collector failure\(s\)</b> across the run \(individual resource types that threw during collection\)\.'
        $Html | Should -Match '<b>1 collector\(s\) partly collected</b>'
        # The partly collected banner comes before the one of the collectors that threw.
        $PartialAt = $Html.IndexOf('<b>1 collector(s) partly collected</b>', [System.StringComparison]::Ordinal)
        $ThrewAt = $Html.IndexOf('<b>1 collector failure(s)</b>', [System.StringComparison]::Ordinal)
        $PartialAt | Should -BeGreaterThan -1
        $ThrewAt | Should -BeGreaterThan $PartialAt
    }

    It 'counts one collector partly collected in two subscriptions as one collector in two subscriptions' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub A' | Out-Null
        $Out = Join-Path $Run 'main.html'
        $Partial = @(foreach ($Sub in 'sub-a', 'sub-b') { [pscustomobject]@{ Id = $Sub; Module = 'AVDUsers'; Message = 'AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled).'; Facts = ''; Incomplete = $true } })
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -CollectorFailures $Partial | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match ([regex]::Escape('<b>1 collector(s) partly collected</b> in 2 subscription(s) across the run'))
        $Html | Should -Not -Match ([regex]::Escape('<b>2 collector(s) partly collected</b>'))
    }

    It 'the comment above the -CollectorFailures parameter of Extension/Summary.ps1 says it takes both kinds of entry' {
        $Lines = @(Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Summary.ps1'))
        $At = [array]::IndexOf($Lines, '    $CollectorFailures = @(),')
        $At | Should -BeGreaterThan 0
        $From = $At
        while ($From -gt 0 -and $Lines[$From - 1].TrimStart().StartsWith('#')) { $From-- }
        $Said = (@($Lines[$From..($At - 1)] | ForEach-Object { $_.TrimStart() -replace '^#\s?', '' }) -join ' ')
        $Said | Should -Match 'Incomplete = \$true' -Because $Said
        $Said | Should -Match 'partly collected' -Because $Said
    }

    It 'says what a report with 0 resources means, without naming read access as a cause' {
        # Every subscription a run collects passed the up-front role check, and a
        # report lists only the types a collector covers, so a subscription with
        # only virtual networks has 0 resources in its report.
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 3 } -SubName 'Sub A' | Out-Null
        New-SubFolder -Root $Run -Services @{} -SubName 'Network Only Sub' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match 'hold no resources of the types this tool reports'
        $Html | Should -Not -Match 'Reader'
        $Html | Should -Not -Match 'permission'
    }

    It 'names each stream whose summary could not be read, with its count, and does not count it as failed' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -SubName 'Sub A' | Out-Null
        $Out = Join-Path $Run 'main.html'
        $Streams = @(
            [pscustomobject]@{ StreamId = 0; SubCount = 3 }
            [pscustomobject]@{ StreamId = 2; SubCount = 1 }
        )

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -UnreadableStreams $Streams | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match ([regex]::Escape('<div class="banner err"><b>The summary of stream 0 could not be read.</b> Its 3 subscription(s) are not confirmed; check the consolidated zip for their reports.</div>'))
        $Html | Should -Match ([regex]::Escape('<div class="banner err"><b>The summary of stream 2 could not be read.</b> Its 1 subscription(s) are not confirmed; check the consolidated zip for their reports.</div>'))
        (Get-Card $Html 'Failed') | Should -Be '0' -Because 'an unreadable stream summary is not a failed subscription'
        $Html | Should -Not -Match 'failed to process'

        # Same fixed text under -Obfuscated: it holds stream numbers and counts only.
        $ObfOut = Join-Path $Run 'main-obf.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $ObfOut -Obfuscated -UnreadableStreams $Streams | Out-Null
        (Get-Content -Path $ObfOut -Raw) | Should -Match ([regex]::Escape('The summary of stream 0 could not be read.</b> Its 3 subscription(s) are not confirmed'))
    }

    It 'says a stream summary that is missing is missing, not that it could not be read' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -SubName 'Sub A' | Out-Null
        $Out = Join-Path $Run 'main.html'
        $Streams = @(
            [pscustomobject]@{ StreamId = 0; SubCount = 3; Reason = 'Missing' }
            [pscustomobject]@{ StreamId = 2; SubCount = 1; Reason = 'Unreadable' }
        )

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -UnreadableStreams $Streams | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match ([regex]::Escape('<div class="banner err"><b>The summary of stream 0 is missing.</b> Its 3 subscription(s) are not confirmed; check the consolidated zip for their reports.</div>'))
        $Html | Should -Not -Match ([regex]::Escape('The summary of stream 0 could not be read.'))
        $Html | Should -Match ([regex]::Escape('<div class="banner err"><b>The summary of stream 2 could not be read.</b> Its 1 subscription(s) are not confirmed; check the consolidated zip for their reports.</div>'))
        (Get-Card $Html 'Failed') | Should -Be '0' -Because 'a missing stream summary is not a failed subscription'
    }

    It 'detects obfuscated posture from prod_/nonprod_ tokens' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 3; StorageAcc = 2 } -Obfuscated | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match 'privacy-banner obfuscated'
        $Html | Should -Not -Match 'privacy-banner identifiable'
    }

    It 'defaults to identifiable posture for real names' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 3 } -SubName 'Contoso Production' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match 'privacy-banner identifiable'
    }

    It 'shows the obfuscated banner under -Obfuscated when the reports hold no records to sample' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{} -Obfuscated | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match 'privacy-banner obfuscated'
        $Html | Should -Not -Match 'privacy-banner identifiable'
    }

    It 'says safe to share only under -Obfuscated, not when names only look masked in a sample' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ PublicIP = 3 } -Obfuscated | Out-Null
        $Sampled = Join-Path $Run 'sampled.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Sampled | Out-Null
        $Html = Get-Content -Path $Sampled -Raw
        $Html | Should -Match 'privacy-banner obfuscated'
        $Html | Should -Not -Match 'Safe to share|no real identifiers are present'
        $Html | Should -Match 'Only a sample was checked'

        $Console = @(New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Sampled 6>&1 | ForEach-Object { [string]$_ } | Where-Object { $_ -like '*Privacy:*' })
        $Console[0] | Should -BeLike '* Privacy: obfuscated (sample only; review before sharing).'

        $Told = Join-Path $Run 'told.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Told -Obfuscated | Out-Null
        Get-Content -Path $Told -Raw | Should -Match 'Safe to share'
    }

    It 'says Privacy: <Expected> on the console line when the reports hold no records to sample (-Obfuscated: <Obf>)' -ForEach @(
        @{ Obf = $true; Expected = 'obfuscated' }
        @{ Obf = $false; Expected = 'identifiable' }
    ) {
        $Run = New-Run
        if ($Obf) { New-SubFolder -Root $Run -Services @{} -Obfuscated | Out-Null } else { New-SubFolder -Root $Run -Services @{} -SubName 'sub-a' | Out-Null }
        $Out = Join-Path $Run 'main.html'

        $Printed = @(New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated:$Obf 6>&1 | ForEach-Object { [string]$_ })
        $Line = @($Printed | Where-Object { $_ -like '*Privacy:*' })
        $Line.Count | Should -Be 1
        $Line[0] | Should -BeLike ('* failed. Privacy: {0}.' -f $Expected)
    }

    It 'shows the identifiable banner without -Obfuscated when the reports hold no records to sample' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{} -SubName 'sub-a' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Html | Should -Match 'privacy-banner identifiable'
        $Html | Should -Not -Match 'privacy-banner obfuscated'
    }

    It 'renders run-wide charts only when -Detailed is passed' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2; StorageAcc = 1; AppServices = 1 } -SubName 'Sub A' | Out-Null

        $OutPlain = Join-Path $Run 'plain.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $OutPlain | Out-Null
        ((Get-Content $OutPlain -Raw) -match '<svg') | Should -BeFalse -Because 'Tier 1 (default) renders no charts'

        $OutDetailed = Join-Path $Run 'detailed.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $OutDetailed -Detailed | Out-Null
        ([regex]::Matches((Get-Content $OutDetailed -Raw), '<svg')).Count | Should -Be 2 -Because 'donut + bar'
    }

    It 'shows 3 of 2,000 resources as 0.2% in the donut, on every PowerShell version' {
        $Svg = New-DonutChart -Data @([pscustomobject]@{ Label = 'StorageAcc'; Value = 1997 }, [pscustomobject]@{ Label = 'AKS'; Value = 3 })
        $Svg | Should -Match ([regex]::Escape('<title>AKS: 3 (0.2%)</title>'))
    }

    It 'shows 1 of 2,000 resources as 0% in the donut: an exact half goes to the even digit' {
        $Svg = New-DonutChart -Data @([pscustomobject]@{ Label = 'StorageAcc'; Value = 1999 }, [pscustomobject]@{ Label = 'AKS'; Value = 1 })
        $Svg | Should -Match ([regex]::Escape('<title>AKS: 1 (0%)</title>'))
    }

    It 'is fail-soft: an unreadable inventory does not abort the summary' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 4 } -SubName 'Good Sub' | Out-Null
        New-SubFolder -Root $Run -BadInventory | Out-Null
        $Out = Join-Path $Run 'main.html'

        { New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out } | Should -Not -Throw
        $Html = Get-Content -Path $Out -Raw
        (Get-Card $Html 'Total resources') | Should -Be '4' -Because 'the good sub still counts; the bad one is skipped'
        $Html | Should -Match 'unreadable inventory'
    }

    It 'scopes to -SinceTime, excluding older report folders' {
        $Run = New-Run
        $OldDir = New-SubFolder -Root $Run -Services @{ VirtualMachines = 9 } -SubName 'Old Sub'
        # Backdate the old folder well before the cutoff.
        (Get-Item $OldDir).LastWriteTime = (Get-Date).AddDays(-2)
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -SubName 'New Sub' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -SinceTime (Get-Date).AddHours(-1) | Out-Null
        $Html = Get-Content -Path $Out -Raw
        (Get-Card $Html 'Total resources') | Should -Be '2' -Because 'only the recent folder is in scope'
        (Get-Card $Html 'Subscriptions') | Should -Be '1'
    }

    It 'with -ReportFolders the folders the list names are in scope whatever their time (a share whose clock runs behind)' {
        $Run = New-Run
        $Behind = New-SubFolder -Root $Run -Services @{ VirtualMachines = 4 } -SubName 'Behind Sub'
        (Get-Item $Behind).LastWriteTime = (Get-Date).AddDays(-2)
        $Other = New-SubFolder -Root $Run -Services @{ VirtualMachines = 9 } -SubName 'Other Sub'
        (Get-Item $Other).LastWriteTime = (Get-Date).AddDays(-2)
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -SinceTime (Get-Date).AddHours(-1) -ReportFolders @((Split-Path $Behind -Leaf)) | Out-Null
        $Html = Get-Content -Path $Out -Raw
        (Get-Card $Html 'Total resources') | Should -Be '4' -Because 'the listed folder counts although its time is before the start; the unlisted one does not'
    }

    It 'the wrapper does not test the time of the report folders whose HTML it copies, since the list of this run''s zips already scopes them' {
        $Wrapper = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper | Should -Not -Match '\$_\.LastWriteTime -ge \$RunStartTime'
    }
}

Describe 'New-RdaAllSubHtmlSummaryFromZip (rebuild from consolidated zip)' {

    BeforeAll {
        # Build a synthetic consolidated outer zip that mirrors the real layout:
        # an outer zip whose members are per-subscription ResourcesReport*.zip
        # files, each of which contains that sub's loose Inventory_*.json + .html
        # at the archive root (flat) - exactly what a customer bundle looks like.
        function New-ConsolidatedZip
        {
            param([Parameter(Mandatory)][string]$Root, [switch]$WithTags)
            $SrcDir = Join-Path $Root ('src_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $InnerDir = Join-Path $Root ('inner_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
            New-Item -ItemType Directory -Path $SrcDir, $InnerDir -Force | Out-Null

            $F1 = New-SubFolder -Root $SrcDir -Services @{ VirtualMachines = 2; StorageAcc = 1 } -SubName 'Sub A' -WithTags:$WithTags
            $F2 = New-SubFolder -Root $SrcDir -Services @{ AppServices = 3 } -SubName 'Sub B' -WithTags:$WithTags
            foreach ($F in @($F1, $F2))
            {
                $Base = Split-Path $F -Leaf                       # ResourcesReport<id>
                $InnerZip = Join-Path $InnerDir ($Base + '.zip')  # ResourcesReport<id>.zip
                # Flat entries at the archive root, matching the real per-sub zip.
                Compress-Archive -Path (Join-Path $F '*') -DestinationPath $InnerZip -Force
            }
            $Outer = Join-Path $Root ('AllSubscriptions_ResourcesReport_test_' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.zip')
            Compress-Archive -Path (Join-Path $InnerDir '*') -DestinationPath $Outer -Force
            return $Outer
        }
    }

    It 'reconstructs per-sub folders and builds a summary whose link targets exist' {
        $Run = New-Run
        $Outer = New-ConsolidatedZip -Root $Run
        $OutDir = Join-Path $Run 'rebuilt'

        $Html = New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory $OutDir
        Test-Path -Path $Html | Should -BeTrue
        $Content = Get-Content -Path $Html -Raw
        (Get-Card $Content 'Total resources') | Should -Be '6' -Because '2+1+3 across the two subs'
        (Get-Card $Content 'Subscriptions') | Should -Be '2'

        # Every per-sub folder was reconstructed with its .html (the link target).
        $SubFolders = @(Get-ChildItem -Path $OutDir -Directory -Filter 'ResourcesReport*')
        $SubFolders.Count | Should -Be 2
        foreach ($Sf in $SubFolders)
        {
            @(Get-ChildItem -Path $Sf.FullName -Filter '*.html' -File).Count | Should -BeGreaterThan 0
        }

        # Each href in the table resolves to a real file under the output dir.
        $Links = [regex]::Matches($Content, 'href="([^"]+\.html)"') | ForEach-Object { $_.Groups[1].Value }
        $Links.Count | Should -Be 2
        foreach ($L in $Links)
        {
            Test-Path -Path (Join-Path $OutDir $L) | Should -BeTrue -Because "link '$L' must resolve on disk"
        }
    }

    It 'rebuilds the zip of a -Service run with its scope: the scope banner and the scoped empty wording, not the full-run sentence' {
        $Run = New-Run
        $SrcDir = Join-Path $Run 'src'
        $InnerDir = Join-Path $Run 'inner'
        New-Item -ItemType Directory -Path $SrcDir, $InnerDir -Force | Out-Null
        $F1 = New-SubFolder -Root $SrcDir -Services @{ AVD = 1 } -SubName 'Sub A'
        $F2 = New-SubFolder -Root $SrcDir -Services @{} -SubName 'Sub B'
        foreach ($F in @($F1, $F2)) { Compress-Archive -Path (Join-Path $F '*') -DestinationPath (Join-Path $InnerDir ((Split-Path $F -Leaf) + '.zip')) -Force }
        # The page the run wrote at the zip's root, with the collectors it picked.
        New-RdaAllSubHtmlSummary -RunOutputDirectory $SrcDir -HtmlFile (Join-Path $InnerDir 'MainSummary.html') -Service @('AVD', 'AVDUsers') *> $null
        $Outer = Join-Path $Run 'AllSubscriptions_ResourcesReport_service.zip'
        Compress-Archive -Path (Join-Path $InnerDir '*') -DestinationPath $Outer -Force

        New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory (Join-Path $Run 'rebuilt_service') *> $null
        $Content = Get-Content -LiteralPath (Join-Path $Run 'rebuilt_service/MainSummary.html') -Raw
        $Content | Should -Match ([regex]::Escape('This run collected only these collectors (-Service): AVD, AVDUsers.'))
        $Content | Should -Match ([regex]::Escape('They hold none of the resource types of the collectors this run collected (AVD, AVDUsers)'))
        $Content | Should -Match ([regex]::Escape('<div class="l">Total resources (AVD, AVDUsers only)</div>'))
        $Content | Should -Not -Match ([regex]::Escape('They hold no resources of the types this tool reports'))

        # The page of a run of every collector names no scope; a page that names no collector of this code stops the rebuild.
        $Every = Join-Path $Run 'every'
        New-Item -ItemType Directory -Path $Every -Force | Out-Null
        New-RdaAllSubHtmlSummary -RunOutputDirectory $SrcDir -HtmlFile (Join-Path $Every 'MainSummary.html') *> $null
        (Get-Content -LiteralPath (Join-Path $Every 'MainSummary.html') -Raw) | Should -Match ([regex]::Escape('They hold no resources of the types this tool reports'))
        Get-RdaZipServiceScope -Staging $Every | Should -BeNullOrEmpty
        $Bad = Join-Path $Run 'bad'
        New-Item -ItemType Directory -Path $Bad -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Bad 'MainSummary.html') -Value '<div class="banner warn"><b>This run collected only these collectors (-Service): AVD, NotACollector.</b></div>'
        { Get-RdaZipServiceScope -Staging $Bad } | Should -Throw '*names a -Service collector this code does not have*'
        # -Service takes a name in any letter case, and the page writes it as given.
        Set-Content -LiteralPath (Join-Path $Bad 'MainSummary.html') -Value '<div class="banner warn"><b>This run collected only these collectors (-Service): avd.</b></div>'
        @(Get-RdaZipServiceScope -Staging $Bad) | Should -Be @('avd')
    }

    It 'rebuilds the zip of a -Service run that has no MainSummary.html with the scope its <Case> RunSummary.log names' -ForEach @(
        @{ Case = 'plain'; Obfuscated = $false }
        @{ Case = 'masked'; Obfuscated = $true }
    ) {
        # The run's RunSummary.log, as the wrapper writes it (Get-RunSummaryLogContent).
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
        $Run = New-Run
        $SrcDir = Join-Path $Run 'src'
        $InnerDir = Join-Path $Run 'inner'
        New-Item -ItemType Directory -Path $SrcDir, $InnerDir -Force | Out-Null
        $F1 = New-SubFolder -Root $SrcDir -Services @{ AVD = 1 } -SubName 'Sub A'
        $F2 = New-SubFolder -Root $SrcDir -Services @{} -SubName 'Sub B'
        foreach ($F in @($F1, $F2)) { Compress-Archive -Path (Join-Path $F '*') -DestinationPath (Join-Path $InnerDir ((Split-Path $F -Leaf) + '.zip')) -Force }
        # No MainSummary.html at the root, as when the run could not build it; work is left, so the guide is written.
        $Settings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -SkipMetrics $true) -Service @('AVD')
        $Log = @(Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ Service = [string[]]@('AVD'); SkipMetrics = [switch]::Present }) -Version '1.2.3' -Visible 3 -Eligible 3 -Processed 3 -FailedSubscriptions @([pscustomobject]@{ Name = 'Sub C'; Id = 'sub-c' }) -CommandSettings $Settings -WorkLeft -Obfuscated:$Obfuscated)
        $Log | Should -Contain $(if ($Obfuscated) { '  -Service <value omitted>' } else { '  -Service AVD' })
        Set-Content -LiteralPath (Join-Path $InnerDir 'RunSummary.log') -Value $Log -Encoding utf8
        $Outer = Join-Path $Run 'AllSubscriptions_ResourcesReport_service_nopage.zip'
        Compress-Archive -Path (Join-Path $InnerDir '*') -DestinationPath $Outer -Force

        New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory (Join-Path $Run 'rebuilt_nopage') *> $null
        $Content = Get-Content -LiteralPath (Join-Path $Run 'rebuilt_nopage/MainSummary.html') -Raw
        $Content | Should -Match ([regex]::Escape('This run collected only these collectors (-Service): AVD, AVDUsers.'))
        $Content | Should -Match ([regex]::Escape('<div class="l">Total resources (AVD, AVDUsers only)</div>'))
        $Content | Should -Not -Match ([regex]::Escape('They hold no resources of the types this tool reports'))
    }

    It 'a masked -Service run with nothing left to do and no MainSummary.html stops the rebuild with the reason, and the help of the rebuild script says so' {
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
        $Settings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -SkipMetrics $true) -Service @('AVD')
        $Log = @(Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ Service = [string[]]@('AVD'); SkipMetrics = [switch]::Present }) -Version '1.2.3' -Visible 3 -Eligible 3 -Processed 3 -CommandSettings $Settings -Obfuscated)
        $Log | Should -Contain '  -Service <value omitted>'
        @($Log | Where-Object { $_ -like '*Which flag to use*' }).Count | Should -Be 0 -Because 'a finished run writes no guide'
        $Dir = Join-Path (New-Run) 'staging'
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Dir 'RunSummary.log') -Value $Log -Encoding utf8
        { Get-RdaZipServiceScope -Staging $Dir } | Should -Throw '*neither it nor a MainSummary.html names its collectors. A masked log leaves the value out*rebuild from the zip as the run wrote it, with its MainSummary.html.'
        $Help = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Build-MainSummaryFromZip.ps1') -Raw
        $Help | Should -Match 'A masked zip of a finished -Service run that holds no MainSummary\.html\s+names them nowhere, so the rebuild stops'
        $Help | Should -Match 'old\s+or new, except the masked one named above'
    }

    It 'the comments of the rebuild say a zip of this version holds MainSummary.html, and an earlier one or one whose main summary could not be built holds none' {
        $Root = Split-Path $PSScriptRoot -Parent
        $Said = {
            param([string]$File)
            $Tokens = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $File), [ref]$Tokens, [ref]$null)
            ((@($Tokens | Where-Object { $_.Kind -eq 'Comment' } | ForEach-Object { $_.Text -replace '^#\s?', '' })) -join ' ') -replace '\s+', ' '
        }
        foreach ($File in 'Functions/AllSubHtmlSummary.Functions.ps1', 'Build-MainSummaryFromZip.ps1')
        {
            $Text = & $Said $File
            $Text | Should -Not -Match 'carries no summary|carries no aggregate summary' -Because $File
            $Text | Should -Match 'A zip this version writes also holds (a )?MainSummary\.html at its root' -Because $File
            $Text | Should -Match 'a zip from an earlier version, or one whose main summary could not be built \(the run warns and ships( the zip)? (it )?without (it|one)\), holds (no summary|none)' -Because $File
        }
        # As the wrapper does: it folds MainSummary.html into the zip it ships, and only warns when the page cannot be built.
        $Wrapper = Get-Content -LiteralPath (Join-Path $Root 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper | Should -Match ([regex]::Escape('Write-Host ("WARNING: Could not build the main summary: {0}" -f $_.Exception.Message) -ForegroundColor Yellow'))
        $Wrapper | Should -Match ([regex]::Escape("Copy-RdaBundleSummary -MainSummaryFile `$MainSummaryFile -BundleStage `$BundleStage -ReportFolders `$BundleReportFolders"))
    }

    It 'reads the collectors only for a scope to check: a copy of the code with no Services folder rebuilds a zip with no scope, and refuses a scope' {
        # A copy of the summary library with no Services folder beside it, as a rebuild copied on its own has.
        $Tree = Join-Path (New-Run) 'tree-without-services'
        New-Item -ItemType Directory -Path (Join-Path $Tree 'Functions') -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/AllSubHtmlSummary.Functions.ps1') -Destination (Join-Path $Tree 'Functions')
        Test-Path -LiteralPath (Join-Path $Tree 'Services') | Should -BeFalse
        $Staging = Join-Path $Tree 'staging'
        New-Item -ItemType Directory -Path $Staging -Force | Out-Null
        $Head = @('Resource Discovery for Azure - run summary', 'Non-obfuscated run: contains real subscription names/ids.', 'Tool version    : 1.2.3', '', 'Parameters:')
        # Dot-sourced in a child scope, so the copy's functions do not replace this file's. Any error stops it, so a
        # listing of the missing Services folder fails the test instead of only writing an error.
        $Ask = { param($Library, $Dir) $ErrorActionPreference = 'Stop'; . $Library; Get-RdaZipServiceScope -Staging $Dir }
        $Library = Join-Path $Tree 'Functions/AllSubHtmlSummary.Functions.ps1'
        # No page and no log; a log with no -Service; a page with no scope banner: no scope, and no error.
        @(& $Ask $Library $Staging) | Should -BeNullOrEmpty
        Set-Content -LiteralPath (Join-Path $Staging 'RunSummary.log') -Value ($Head + @('  -SkipMetrics', '', 'Subscriptions:'))
        @(& $Ask $Library $Staging) | Should -BeNullOrEmpty
        Set-Content -LiteralPath (Join-Path $Staging 'MainSummary.html') -Value '<div class="banner">Every collector ran.</div>'
        @(& $Ask $Library $Staging) | Should -BeNullOrEmpty
        # A scope to check: no collector is known, so it is refused, from the page and from the log.
        Set-Content -LiteralPath (Join-Path $Staging 'MainSummary.html') -Value '<div class="banner warn"><b>This run collected only these collectors (-Service): AVD, AVDUsers.</b></div>'
        { & $Ask $Library $Staging } | Should -Throw '*the MainSummary.html of the zip names a -Service collector this code does not have*'
        Remove-Item -LiteralPath (Join-Path $Staging 'MainSummary.html')
        Set-Content -LiteralPath (Join-Path $Staging 'RunSummary.log') -Value ($Head + @('  -Service AVD', '', 'Subscriptions:'))
        { & $Ask $Library $Staging } | Should -Throw '*the RunSummary.log of the zip names a -Service collector this code does not have*'
    }

    It 'a zip with no MainSummary.html gives the -Service names of its RunSummary.log as the run picks them, and stops when they cannot be read' {
        $Dir = Join-Path (New-Run) 'staging'
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Log = Join-Path $Dir 'RunSummary.log'
        $Head = @('Resource Discovery for Azure - run summary', 'Non-obfuscated run: contains real subscription names/ids.', 'Tool version    : 1.2.3', '', 'Parameters:')
        # Names as a run is given them (one text split by commas, or several), in any letter case.
        Set-Content -LiteralPath $Log -Value ($Head + @('  -Service avdusers,VirtualMachines', '  -SkipMetrics', '', 'Subscriptions:'))
        @(Get-RdaZipServiceScope -Staging $Dir) | Should -Be @('AVDUsers', 'VirtualMachines')
        Set-Content -LiteralPath $Log -Value ($Head + @('  -Service AVD VirtualMachines', '', 'Subscriptions:'))
        @(Get-RdaZipServiceScope -Staging $Dir) | Should -Be @('AVD', 'AVDUsers', 'VirtualMachines')
        # Sorted by name, whatever the folder each collector file is in (Compute holds VirtualMachines, Containers holds AKS).
        Set-Content -LiteralPath $Log -Value ($Head + @('  -Service VirtualMachines,AKS', '', 'Subscriptions:'))
        @(Get-RdaZipServiceScope -Staging $Dir) | Should -Be @('AKS', 'VirtualMachines')
        # A run of every collector, or no log: no scope.
        Set-Content -LiteralPath $Log -Value ($Head + @('  -SkipMetrics', '', 'Subscriptions:'))
        Get-RdaZipServiceScope -Staging $Dir | Should -BeNullOrEmpty
        Remove-Item -LiteralPath $Log
        Get-RdaZipServiceScope -Staging $Dir | Should -BeNullOrEmpty
        # A name that is no collector, and a masked log that leaves the value out with no guide to name it.
        Set-Content -LiteralPath $Log -Value ($Head + @('  -Service AVD,NotACollector', '', 'Subscriptions:'))
        { Get-RdaZipServiceScope -Staging $Dir } | Should -Throw '*names a -Service collector this code does not have*'
        Set-Content -LiteralPath $Log -Value ($Head + @('  -Service <value omitted>', '', 'Subscriptions:'))
        { Get-RdaZipServiceScope -Staging $Dir } | Should -Throw '*says the run had -Service, but neither it nor a MainSummary.html names its collectors*'
        # A plain log whose -Service value is empty has no masked value to explain: its message says only that the collectors are not named.
        Set-Content -LiteralPath $Log -Value ($Head + @('  -Service ', '', 'Subscriptions:'))
        $Message = try { Get-RdaZipServiceScope -Staging $Dir; '' } catch { $_.Exception.Message }
        $Message | Should -BeLike '*names its collectors.'
        $Message | Should -Not -BeLike '*A masked log*'
    }

    It 'emits a portable bundle with -PackageZip' {
        $Run = New-Run
        $Outer = New-ConsolidatedZip -Root $Run
        $OutDir = Join-Path $Run 'rebuilt_pkg'

        New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory $OutDir -PackageZip | Out-Null
        Test-Path -Path ($OutDir + '.zip') | Should -BeTrue -Because '-PackageZip zips the reconstructed folder'
    }

    It 'rebuilt summary: every Folder link resolves after the -PackageZip bundle is unzipped to a fresh folder' {
        $Run = New-Run
        $Outer = New-ConsolidatedZip -Root $Run
        $OutDir = Join-Path $Run 'rebuilt_folder'
        New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory $OutDir -PackageZip | Out-Null

        $Fresh = Join-Path $Run ('fresh_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        Expand-Archive -LiteralPath ($OutDir + '.zip') -DestinationPath $Fresh
        $Html = Get-Content -LiteralPath (Join-Path $Fresh 'MainSummary.html') -Raw
        $Links = @([regex]::Matches($Html, '<a class="folder" href="([^"]+)">') | ForEach-Object { $_.Groups[1].Value })
        $Links.Count | Should -Be 2
        foreach ($L in $Links)
        {
            Test-Path -LiteralPath (Join-Path $Fresh ([uri]::UnescapeDataString($L))) -PathType Container | Should -BeTrue -Because "Folder link '$L' must resolve after unzip"
        }
    }

    It 'throws on an archive that holds no per-subscription reports' {
        $Run = New-Run
        $Junk = Join-Path $Run 'junk.zip'
        'nothing useful' | Out-File -FilePath (Join-Path $Run 'readme.txt') -Encoding utf8
        Compress-Archive -Path (Join-Path $Run 'readme.txt') -DestinationPath $Junk -Force
        { New-RdaAllSubHtmlSummaryFromZip -InputZip $Junk -OutputDirectory (Join-Path $Run 'rebuilt_junk') } | Should -Throw
    }

    It 're-renders per-sub reports so Tags show key=value, not (obj)' {
        $Run = New-Run
        $Outer = New-ConsolidatedZip -Root $Run -WithTags
        $OutDir = Join-Path $Run 'rebuilt_tags'

        New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory $OutDir | Out-Null

        # A per-sub report (not the aggregate MainSummary) must now render tags
        # as key=value with no "(obj)" placeholder, proving the re-render used the
        # current Summary.ps1 rather than the stale html baked into the zip.
        $SubHtml = Get-ChildItem -Path $OutDir -Recurse -Filter '*.html' -File |
            Where-Object { $_.Name -notlike 'MainSummary*' } | Select-Object -First 1
        $SubHtml | Should -Not -BeNullOrEmpty
        $Content = Get-Content -Path $SubHtml.FullName -Raw
        $Content | Should -Not -Match '\(obj\)'
        $Content | Should -Match 'env=prod'
        # And it is a freshly rendered report, not the stub that was in the zip.
        $Content | Should -Not -Match 'stub per-sub report'
    }

    It 'keeps the original per-sub html verbatim with -KeepOriginalReports' {
        $Run = New-Run
        $Outer = New-ConsolidatedZip -Root $Run -WithTags
        $OutDir = Join-Path $Run 'rebuilt_keep'

        New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory $OutDir -KeepOriginalReports | Out-Null

        $SubHtml = Get-ChildItem -Path $OutDir -Recurse -Filter '*.html' -File |
            Where-Object { $_.Name -notlike 'MainSummary*' } | Select-Object -First 1
        (Get-Content -Path $SubHtml.FullName -Raw) | Should -Match 'stub per-sub report' -Because 'the original zip html is preserved, not re-rendered'
    }

    It 'excludes a leftover *_revealed.zip so no de-obfuscated report leaks into the reconstruction or the -PackageZip bundle' {
        # Regression for the PII leak vector: the reveal engine names only the OUTER
        # zip *_revealed.zip and rewrites the inner html/json members IN PLACE (their
        # names carry no _revealed marker). A member-name-only filter would let those
        # real-data members through; the guard must exclude at the zip/folder
        # SELECTION level. Build a consolidated zip that carries one legitimate
        # obfuscated inner report PLUS a leftover ResourcesReport_<id>_revealed.zip
        # whose members hold a real (identifiable) marker, then assert the marker
        # never reaches the reconstruction or the shareable bundle.
        $Run = New-Run
        $Marker = 'REAL-IDENTIFIER-DO-NOT-LEAK'
        $Stage = Join-Path $Run ('revsrc_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        $InnerDir = Join-Path $Run ('revinner_' + [guid]::NewGuid().ToString('N').Substring(0, 6))
        New-Item -ItemType Directory -Path $Stage, $InnerDir -Force | Out-Null

        # Legitimate obfuscated per-sub report -> ResourcesReport<id>.zip
        $Good = New-SubFolder -Root $Stage -Services @{ VirtualMachines = 2 } -Obfuscated
        $GoodBase = Split-Path $Good -Leaf
        Compress-Archive -Path (Join-Path $Good '*') -DestinationPath (Join-Path $InnerDir ($GoodBase + '.zip')) -Force

        # Leftover de-obfuscated report: members keep their normal names (real data),
        # only the inner zip carries the _revealed suffix.
        $RevId = [guid]::NewGuid().ToString('N').Substring(0, 12)
        $RevSrc = Join-Path $Run ('rev_' + $RevId)
        New-Item -ItemType Directory -Path $RevSrc -Force | Out-Null
        ([ordered]@{ Version = '3.2.3'; VirtualMachines = @([ordered]@{ Name = $Marker; Subscription = $Marker; Location = 'eastus'; ResourceGroup = 'rg-app' }) } | ConvertTo-Json -Depth 10) |
            Out-File -FilePath (Join-Path $RevSrc "Inventory_$RevId.json") -Encoding utf8
        ('<!DOCTYPE html><html><body>' + $Marker + '</body></html>') | Out-File -FilePath (Join-Path $RevSrc "ResourcesReport_$RevId.html") -Encoding utf8
        Compress-Archive -Path (Join-Path $RevSrc '*') -DestinationPath (Join-Path $InnerDir ("ResourcesReport_${RevId}_revealed.zip")) -Force

        $Outer = Join-Path $Run ('AllSubscriptions_ResourcesReport_revtest_' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.zip')
        Compress-Archive -Path (Join-Path $InnerDir '*') -DestinationPath $Outer -Force

        $OutDir = Join-Path $Run 'rebuilt_rev'
        New-RdaAllSubHtmlSummaryFromZip -InputZip $Outer -OutputDirectory $OutDir -PackageZip | Out-Null

        # The legit obfuscated sub is still reconstructed; the revealed one is not.
        @(Get-ChildItem -Path $OutDir -Directory -Filter 'ResourcesReport*').Count | Should -Be 1
        @(Get-ChildItem -Path $OutDir -Recurse -Force | Where-Object { $_.Name -like '*_revealed*' }).Count |
            Should -Be 0 -Because 'no *_revealed* artefact may be reconstructed on disk'

        # The real identifier must appear nowhere in the reconstructed folder.
        @(Get-ChildItem -Path $OutDir -Recurse -File | Where-Object { (Get-Content -Path $_.FullName -Raw) -match [regex]::Escape($Marker) }).Count |
            Should -Be 0 -Because 'the de-obfuscated marker must not land in the reconstruction'

        # ...nor in the shareable -PackageZip bundle.
        $Bundle = $OutDir + '.zip'
        Test-Path -Path $Bundle | Should -BeTrue
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Bundle)
        try
        {
            @($Archive.Entries | Where-Object { $_.FullName -like '*_revealed*' }).Count |
                Should -Be 0 -Because 'the portable bundle must carry no *_revealed* entry'
        }
        finally { $Archive.Dispose() }
    }
}

Describe 'New-RdaAllSubHtmlSummary obfuscation redaction (shareable-bundle leak guard)' {

    It 'renders health entries that carry no report folder under strict mode' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } | Out-Null
        $Out = Join-Path $Run 'main.html'
        try
        {
            Set-StrictMode -Version Latest
            { New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out `
                    -ConsumptionFailedSubs @([pscustomobject]@{ Name = 'Billing-Sub'; Id = '12345678-1234-1234-1234-123456789012' }) `
                    -MetricsFailedSubs @([pscustomobject]@{ Name = 'Metrics-Sub'; Id = '12345678-1234-1234-1234-123456789012' }) 6>$null } | Should -Not -Throw
        }
        finally { Set-StrictMode -Off }
        Get-Content -Path $Out -Raw | Should -Match 'Metrics auth-skipped: 1 subscription\(s\)'
    }

    It 'under -Obfuscated suppresses the tenant id and renders health banners counts-only (no subscription names)' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -Obfuscated | Out-Null
        $Out = Join-Path $Run 'main.html'
        # Azure documentation placeholder GUID (not a real tenant).
        $RealTenant = '12345678-1234-1234-1234-123456789012'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated `
            -TenantId $RealTenant `
            -FailedSubscriptions @('Contoso-Prod-Sub') `
            -ConsumptionFailedSubs @([pscustomobject]@{ Name = 'Fabrikam-Billing'; Id = '12345678-1234-1234-1234-123456789012' }) `
            -MetricsFailedSubs @([pscustomobject]@{ Name = 'Northwind-Metrics'; Id = '12345678-1234-1234-1234-123456789012' }) | Out-Null
        $Html = Get-Content -Path $Out -Raw

        # No real identifiers reach the shareable summary.
        $Html | Should -Not -Match ([regex]::Escape($RealTenant))
        $Html | Should -Not -Match 'Tenant:'
        $Html | Should -Not -Match 'Contoso-Prod-Sub'
        $Html | Should -Not -Match 'Fabrikam-Billing'
        $Html | Should -Not -Match 'Northwind-Metrics'
        # But the banners (and their counts) still render so the operator sees the health signal.
        $Html | Should -Match 'failed to process'
        $Html | Should -Match 'consumption \(billing\) issues'
        $Html | Should -Match 'Metrics auth-skipped: 1 subscription\(s\)'
    }

    It 'without -Obfuscated a non-obfuscated bundle still lists the affected subscription names' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -SubName 'Contoso Production' | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out `
            -TenantId '12345678-1234-1234-1234-123456789012' `
            -ConsumptionFailedSubs @([pscustomobject]@{ Name = 'Fabrikam-Billing'; Id = '12345678-1234-1234-1234-123456789012' }) | Out-Null
        $Html = Get-Content -Path $Out -Raw

        $Html | Should -Match 'Tenant:' -Because 'an identifiable bundle shows the tenant'
        $Html | Should -Match 'Fabrikam-Billing' -Because 'an identifiable bundle names the affected subs'
    }

    It '<Case>: counts each subscription with a consumption failure once and shows the sign-in skips as their own count' -ForEach @(
        @{ Case = 'without -Obfuscated'; Obfuscated = $false }
        @{ Case = 'with -Obfuscated'; Obfuscated = $true }
    ) {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -Obfuscated:$Obfuscated | Out-Null
        $Out = Join-Path $Run 'main.html'
        # Fabrikam-Billing twice (two of its pages failed), and the '(auth)'
        # sign-in rows of two subscriptions, one of them twice.
        $Rows = @(
            [pscustomobject]@{ Name = 'Fabrikam-Billing'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'page 2 failed' }
            [pscustomobject]@{ Name = 'Fabrikam-Billing'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'page 3 failed' }
            [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'skipped'; SubscriptionId = '00000000-0000-0000-0000-00000000000a' }
            [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'skipped'; SubscriptionId = '00000000-0000-0000-0000-00000000000b' }
            [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'skipped'; SubscriptionId = '00000000-0000-0000-0000-00000000000b' }
        )
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated:$Obfuscated -ConsumptionFailedSubs $Rows | Out-Null
        $Html = Get-Content -Path $Out -Raw

        $Html | Should -Match '<b>1 subscription\(s\) had consumption \(billing\) issues\.</b>'
        $Html | Should -Match '<b>Consumption skipped for sign-in on 2 subscription\(s\)\.</b>'
        $Html | Should -Not -Match '0000000a|0000000b' -Because 'the sign-in rows are counted, not named'
        if ($Obfuscated) { $Html | Should -Not -Match 'Fabrikam-Billing' }
    }
}

# A consumption failure entry names the report folder its run writes to
# (ReportFolder, set by ResourceInventory.ps1). The row of that folder says
# 'consumption incomplete', so the summary says which subscription is missing
# cost data even when every name on it is an obfuscation token.
Describe 'New-RdaAllSubHtmlSummary marks the row of a subscription whose consumption failed' {
    BeforeAll {
        # Health tag of the row whose report link points into the given folder.
        function Get-RowHealth
        {
            param([string]$Html, [string]$Folder)
            $M = [regex]::Match($Html, ('<td><span class="tag [a-z]+">([^<]*)</span></td><td><a href="' + [regex]::Escape($Folder) + '[/\\]'))
            if ($M.Success) { return $M.Groups[1].Value }
            return '<no row for this folder>'
        }
    }

    It 'under -Obfuscated, only the failed subscription''s row says consumption incomplete and no real name appears' {
        $Run = New-Run
        $A = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -Obfuscated)
        $B = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -Obfuscated)
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated `
            -ConsumptionFailedSubs @([pscustomobject]@{ Name = 'Fabrikam-Billing'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'usage page failed'; ReportFolder = $B }) | Out-Null
        $Html = Get-Content -Path $Out -Raw

        Get-RowHealth -Html $Html -Folder $B | Should -Be 'consumption incomplete'
        Get-RowHealth -Html $Html -Folder $A | Should -Be 'ok'
        $Html | Should -Match '<b>1 subscription\(s\) had consumption \(billing\) issues\.</b>' -Because 'the banner is unchanged'
        $Html | Should -Not -Match 'Fabrikam-Billing'
        $Html | Should -Not -Match '12345678-1234-1234-1234-123456789012'
    }

    It 'without -Obfuscated, the row is marked the same way' {
        $Run = New-Run
        $A = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -SubName 'Contoso Production')
        $B = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Fabrikam Billing')
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out `
            -ConsumptionFailedSubs @([pscustomobject]@{ Name = 'Fabrikam Billing'; Id = '12345678-1234-1234-1234-123456789012'; ReportFolder = $B }) | Out-Null
        $Html = Get-Content -Path $Out -Raw

        Get-RowHealth -Html $Html -Folder $B | Should -Be 'consumption incomplete'
        Get-RowHealth -Html $Html -Folder $A | Should -Be 'ok'
    }

    It 'the row of a subscription whose metrics were skipped for sign-in says metrics incomplete, under -Obfuscated too' {
        $Run = New-Run
        $A = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -Obfuscated)
        $B = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -Obfuscated)
        $C = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -Obfuscated)
        $Out = Join-Path $Run 'main.html'
        $Skip = 'Metrics phase skipped: no usable Azure context/token after one reconnect attempt.'
        $MetricsSkips = @(
            [pscustomobject]@{ Name = 'y'; Id = 'sub-b'; Message = $Skip; ReportFolder = $B }
            [pscustomobject]@{ Name = 'z'; Id = 'sub-c'; Message = $Skip; ReportFolder = $C }
        )

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated `
            -ConsumptionFailedSubs @([pscustomobject]@{ Name = 'x'; Id = 'sub-c'; ReportFolder = $C }) `
            -MetricsFailedSubs $MetricsSkips | Out-Null
        $Html = Get-Content -Path $Out -Raw

        Get-RowHealth -Html $Html -Folder $B | Should -Be 'metrics incomplete'
        Get-RowHealth -Html $Html -Folder $C | Should -Be 'consumption and metrics incomplete'
        Get-RowHealth -Html $Html -Folder $A | Should -Be 'ok'
    }

    It 'a subscription with 0 resources whose consumption failed says consumption incomplete and still counts as empty' {
        $Run = New-Run
        $E = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{} -Obfuscated)
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -Obfuscated | Out-Null
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated `
            -ConsumptionFailedSubs @([pscustomobject]@{ Name = 'x'; Id = 'sub-e'; ReportFolder = $E }) | Out-Null
        $Html = Get-Content -Path $Out -Raw

        Get-RowHealth -Html $Html -Folder $E | Should -Be 'consumption incomplete'
        Get-Card $Html 'Empty (0 resources)' | Should -Be '1'
    }

    It 'an entry with no usable ReportFolder marks no row: <Case>' -TestCases @(
        @{ Case = 'no ReportFolder field (an entry written before the field existed)'; Entry = { param($A) [pscustomobject]@{ Name = 'x'; Id = 'sub-x' } } },
        @{ Case = 'null'; Entry = { param($A) [pscustomobject]@{ Name = 'x'; Id = 'sub-x'; ReportFolder = $null } } },
        @{ Case = 'empty'; Entry = { param($A) [pscustomobject]@{ Name = 'x'; Id = 'sub-x'; ReportFolder = '' } } },
        @{ Case = 'whitespace'; Entry = { param($A) [pscustomobject]@{ Name = 'x'; Id = 'sub-x'; ReportFolder = '   ' } } },
        @{ Case = 'a number'; Entry = { param($A) [pscustomobject]@{ Name = 'x'; Id = 'sub-x'; ReportFolder = 5 } } },
        @{ Case = 'a folder of another run'; Entry = { param($A) [pscustomobject]@{ Name = 'x'; Id = 'sub-x'; ReportFolder = 'ResourcesReport000000000000' } } },
        @{ Case = 'the folder name with a path in front'; Entry = { param($A) [pscustomobject]@{ Name = 'x'; Id = 'sub-x'; ReportFolder = ('/somewhere/' + $A) } } },
        @{ Case = 'the sign-in skip entry without a ReportFolder'; Entry = { param($A) [pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)' } } }
    ) {
        $Run = New-Run
        $A = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -Obfuscated)
        $Out = Join-Path $Run 'main.html'

        { New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated -ConsumptionFailedSubs @((& $Entry $A)) | Out-Null } | Should -Not -Throw
        Get-RowHealth -Html (Get-Content -Path $Out -Raw) -Folder $A | Should -Be 'ok'
    }

    It 'a consumption phase skipped for sign-in marks the row of the folder it names, and the banner still does not count it' {
        $Run = New-Run
        $A = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -Obfuscated)
        $B = Split-Path -Leaf (New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -Obfuscated)
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated `
            -ConsumptionFailedSubs @([pscustomobject]@{ Name = '(all subscriptions)'; Id = '(auth)'; Message = 'Consumption phase skipped'; ReportFolder = $B }) | Out-Null
        $Html = Get-Content -Path $Out -Raw

        Get-RowHealth -Html $Html -Folder $B | Should -Be 'consumption incomplete'
        Get-RowHealth -Html $Html -Folder $A | Should -Be 'ok'
        $Html | Should -Not -Match 'had consumption \(billing\) issues' -Because 'the banner does not count a sign-in skip (unchanged)'
    }
}

# The metrics phase of ResourceInventory.ps1 (CreateMetricsJob), lifted from its
# AST and run as written, records the report folder on the entry it adds when
# the sign-in cannot be refreshed, as the consumption phase does, so the main
# summary can mark that row.
Describe 'ResourceInventory.ps1 names the report folder when metrics are skipped for sign-in' {
    BeforeAll {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'CreateMetricsJob' }, $true))
        if ($Fn.Count -ne 1) { throw 'CreateMetricsJob was not found in ResourceInventory.ps1.' }
        . ([scriptblock]::Create($Fn[0].Extent.Text))
        # Get-ReportFolderName, which the lifted function calls for the folder name.
        $Helper = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Get-ReportFolderName' }, $true))
        if ($Helper.Count -ne 1) { throw 'Get-ReportFolderName was not found in ResourceInventory.ps1.' }
        . ([scriptblock]::Create($Helper[0].Extent.Text))
        # Write-Log, which the lifted function calls.
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
        function Test-DataPlaneAuthReady { param($Phase) $false }
        Mock Write-Log { }
    }

    BeforeEach {
        $script:Saved = @{}
        foreach ($Name in @('MetricsFailedSubs', 'Subscriptions', 'DefaultPath', 'AzMetrics')) { $script:Saved[$Name] = Get-Variable -Name $Name -Scope Global -ValueOnly -ErrorAction SilentlyContinue }
    }

    AfterEach {
        foreach ($Name in $script:Saved.Keys) { Set-Variable -Name $Name -Scope Global -Value $script:Saved[$Name] }
        Remove-Variable -Name SkipMetrics, SubscriptionID -Scope Script -ErrorAction SilentlyContinue
    }

    It 'records ReportFolder, the run''s report folder name, on each subscription''s entry' {
        $Global:MetricsFailedSubs = @()
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Beta' })
        $Sep = [IO.Path]::DirectorySeparatorChar
        $Global:DefaultPath = (Join-Path $TestDrive 'ResourcesReport202611020000000000000') + $Sep
        $script:SkipMetrics = [switch]$false
        $script:SubscriptionID = 'sub-b'
        CreateMetricsJob
        @($Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs[0].Id | Should -Be 'sub-b'
        $Global:MetricsFailedSubs[0].ReportFolder | Should -Be 'ResourcesReport202611020000000000000'
    }

    It 'records ReportFolder on the (subscription) entry when no subscription matches' {
        $Global:MetricsFailedSubs = @()
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        $Sep = [IO.Path]::DirectorySeparatorChar
        $Global:DefaultPath = (Join-Path $TestDrive 'ResourcesReport202611020000000000001') + $Sep
        $script:SkipMetrics = [switch]$false
        $script:SubscriptionID = 'sub-missing'
        CreateMetricsJob
        @($Global:MetricsFailedSubs).Count | Should -Be 1
        $Global:MetricsFailedSubs[0].Name | Should -Be '(subscription)'
        $Global:MetricsFailedSubs[0].Id | Should -Be 'sub-missing'
        $Global:MetricsFailedSubs[0].ReportFolder | Should -Be 'ResourcesReport202611020000000000001'
    }
}

Describe 'MainSummary Folder link (each row links to its report folder)' {

    It 'gives every row a relative Folder link that resolves to its report folder' {
        $Run = New-Run
        $A = New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -SubName 'Sub A'
        $B = New-SubFolder -Root $Run -Services @{ AppServices = 1 } -SubName 'Sub B' -NoHtml
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw

        $Html | Should -Match '<th>Folder</th>'
        $Links = @([regex]::Matches($Html, '<a class="folder" href="([^"]+)">') | ForEach-Object { $_.Groups[1].Value })
        $Links.Count | Should -Be 2 -Because 'one Folder link per row, also for a row with no per-sub html'
        ($Links | Sort-Object) | Should -Be (@(((Split-Path $A -Leaf) + '/'), ((Split-Path $B -Leaf) + '/')) | Sort-Object)
        foreach ($L in $Links)
        {
            $L | Should -Not -Match '^(/|[A-Za-z]:|\\\\)' -Because 'the link is relative, never an absolute local path'
            Test-Path -LiteralPath (Join-Path $Run ([uri]::UnescapeDataString($L))) -PathType Container | Should -BeTrue
        }
        $Html | Should -Not -Match ([regex]::Escape($Run)) -Because 'no local path leaks into the page'
    }

    It 'URL-encodes the folder name in the Folder link and in the Report link' {
        $Run = New-Run
        $Dir = New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub A'
        $HtmlName = (Get-ChildItem -LiteralPath $Dir -Filter '*.html').Name
        $Odd = Join-Path $Run 'ResourcesReport a#b&c%d'
        Move-Item -LiteralPath $Dir -Destination $Odd
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        $Html = Get-Content -Path $Out -Raw

        $Html | Should -Match ([regex]::Escape('<a class="folder" href="ResourcesReport%20a%23b%26c%25d/">'))
        $Html | Should -Match ([regex]::Escape(('<a href="ResourcesReport%20a%23b%26c%25d/{0}">' -f $HtmlName))) -Because 'the Report link is encoded and joined with / too, on every OS'
        foreach ($Href in @([regex]::Matches($Html, '<a (?:class="folder" )?href="([^"]+)">') | ForEach-Object { $_.Groups[1].Value }))
        {
            Test-Path -LiteralPath (Join-Path $Run ([uri]::UnescapeDataString($Href))) | Should -BeTrue -Because "link '$Href' must resolve"
        }
    }

    It 'still writes a summary a caller puts elsewhere to move it beside the folders later' {
        $Run = New-Run
        New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub A' | Out-Null
        $Elsewhere = Join-Path $script:TmpRoot ('work_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Elsewhere -Force | Out-Null
        $Out = Join-Path $Elsewhere 'MainSummary.html'

        { New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out } | Should -Not -Throw
        Move-Item -LiteralPath $Out -Destination (Join-Path $Run 'MainSummary.html')
        $Html = Get-Content -LiteralPath (Join-Path $Run 'MainSummary.html') -Raw
        foreach ($Href in @([regex]::Matches($Html, '<a (?:class="folder" )?href="([^"]+)">') | ForEach-Object { $_.Groups[1].Value }))
        {
            Test-Path -LiteralPath (Join-Path $Run ([uri]::UnescapeDataString($Href))) | Should -BeTrue -Because "link '$Href' resolves once the page sits in the run folder"
        }
    }

    It 'under -Obfuscated the Folder link holds only the report stamp, no real name' {
        $Run = New-Run
        $A = New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -Obfuscated
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out -Obfuscated -FailedSubscriptions @('Contoso-Prod-Sub') | Out-Null
        $Html = Get-Content -Path $Out -Raw
        $Links = @([regex]::Matches($Html, '<a class="folder" href="([^"]+)">') | ForEach-Object { $_.Groups[1].Value })
        $Links | Should -Be @((Split-Path $A -Leaf) + '/')
        $Links[0] | Should -Match '^ResourcesReport_?[0-9a-f]+/$'
        $Html | Should -Not -Match 'Contoso-Prod-Sub'
    }

    It 'gives the unreadable-inventory row a Folder link too' {
        $Run = New-Run
        $Bad = New-SubFolder -Root $Run -BadInventory
        $Out = Join-Path $Run 'main.html'

        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        (Get-Content -Path $Out -Raw) | Should -Match ([regex]::Escape(('<a class="folder" href="{0}/">' -f (Split-Path $Bad -Leaf))))
    }

    It 'keeps the empty-table row spanning every column' {
        $Run = New-Run
        $Out = Join-Path $Run 'main.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Out | Out-Null
        (Get-Content -Path $Out -Raw) | Should -Match '<td colspan="5" class="muted">No per-subscription reports'
    }

}

Describe 'ConvertTo-RdaBundleLink and Copy-RdaBundleSummary (consolidated zip copy of MainSummary)' {

    It 'keeps a Folder link whose folder is in the bundle and mutes one whose folder is not' {
        $Root = New-Run
        New-Item -ItemType Directory -Path (Join-Path $Root 'HTML_1') -Force | Out-Null
        $In = '<td><a class="folder" href="HTML_1/">folder &#8599;</a></td><td><a class="folder" href="HTML_2/">folder &#8599;</a></td>'

        $OutHtml = ConvertTo-RdaBundleLink -Html $In -BundleRoot $Root

        $OutHtml | Should -Be '<td><a class="folder" href="HTML_1/">folder &#8599;</a></td><td><span class="muted">no folder</span></td>'
    }

    It 'mutes a Folder link that would leave the bundle root' {
        $Root = New-Run
        New-Item -ItemType Directory -Path (Join-Path $Root 'HTML_1') -Force | Out-Null
        $In = '<a class="folder" href="../">folder &#8599;</a><a class="folder" href="HTML_1/../HTML_1/">folder &#8599;</a><a class="folder" href="%2E%2E/">folder &#8599;</a>'

        (ConvertTo-RdaBundleLink -Html $In -BundleRoot $Root) | Should -Be ('<span class="muted">no folder</span>' * 3)
    }

    It 'decodes an encoded folder name before it looks for the folder' {
        $Root = New-Run
        New-Item -ItemType Directory -Path (Join-Path $Root 'HTML a#b') -Force | Out-Null
        $In = '<a class="folder" href="HTML%20a%23b/">folder &#8599;</a>'
        (ConvertTo-RdaBundleLink -Html $In -BundleRoot $Root) | Should -Be $In
    }

    It 'keeps a Report link whose html is in the bundle and mutes one that is not, or that leaves its folder' {
        $Root = New-Run
        New-Item -ItemType Directory -Path (Join-Path $Root 'HTML_1') -Force | Out-Null
        'x' | Set-Content -LiteralPath (Join-Path $Root 'HTML_1/r a.html')
        $Keep = '<a href="HTML_1/r%20a.html">open &#8599;</a>'
        $Gone = @('<a href="HTML_2/r.html">open &#8599;</a>', '<a href="HTML_1/missing.html">open &#8599;</a>', '<a href="HTML_1/../HTML_1/r%20a.html">open &#8599;</a>', '<a href="HTML_1%2Fr%20a.html">open &#8599;</a>', '<a href="HTML_1">open &#8599;</a>')
        (ConvertTo-RdaBundleLink -Html ($Keep + ($Gone -join '')) -BundleRoot $Root) | Should -Be ($Keep + ('<span class="muted">no report</span>' * $Gone.Count))
    }

    It 'Copy-RdaBundleSummary: after the bundle is unzipped to a fresh folder every link resolves, and a row with no staged folder is muted' {
        $Run = New-Run
        $A = New-SubFolder -Root $Run -Services @{ VirtualMachines = 2 } -SubName 'Sub A'
        $B = New-SubFolder -Root $Run -Services @{ AppServices = 1 } -SubName 'Sub B' -NoHtml
        New-SubFolder -Root $Run -Services @{ AppServices = 1 } -SubName 'Sub C' | Out-Null   # left out of the bundle
        $Summary = Join-Path $Run 'MainSummary_x.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory $Run -HtmlFile $Summary | Out-Null
        $Stage = Join-Path $script:TmpRoot ('stage_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Stage -Force | Out-Null

        Copy-RdaBundleSummary -MainSummaryFile $Summary -BundleStage $Stage -ReportFolders @((Get-Item -LiteralPath $A), (Get-Item -LiteralPath $B))

        $Zip = $Stage + '.zip'
        Compress-Archive -Path (Join-Path $Stage '*') -DestinationPath $Zip -Force
        $Fresh = $Stage + '_fresh'
        Expand-Archive -LiteralPath $Zip -DestinationPath $Fresh
        $Html = Get-Content -LiteralPath (Join-Path $Fresh 'MainSummary.html') -Raw
        $AHtml = 'HTML' + (Split-Path $A -Leaf).Substring('ResourcesReport'.Length)
        $Html | Should -Match ([regex]::Escape(('<a class="folder" href="{0}/">' -f $AHtml)))
        $Html | Should -Not -Match ('href="ResourcesReport') -Because 'every href points at a staged HTML folder'
        ([regex]::Matches($Html, '<span class="muted">no folder</span>')).Count | Should -Be 2 -Because 'the row with no html and the row left out have no staged folder'
        ([regex]::Matches($Html, '<span class="muted">no report</span>')).Count | Should -Be 2 -Because 'the row with no html, and the row left out of the bundle'
        ([regex]::Matches($Html, '>open &#8599;</a>')).Count | Should -Be 1
        foreach ($Href in @([regex]::Matches($Html, '<a (?:class="folder" )?href="([^"]+)">') | ForEach-Object { $_.Groups[1].Value }))
        {
            Test-Path -LiteralPath (Join-Path $Fresh ([uri]::UnescapeDataString($Href))) | Should -BeTrue -Because "link '$Href' must resolve after unzip"
        }
    }

    It 'Copy-RdaBundleSummary stages the html even when there is no summary file' {
        $Run = New-Run
        $A = New-SubFolder -Root $Run -Services @{ VirtualMachines = 1 } -SubName 'Sub A'
        $Stage = Join-Path $script:TmpRoot ('stage_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Stage -Force | Out-Null
        Copy-RdaBundleSummary -MainSummaryFile $null -BundleStage $Stage -ReportFolders @(Get-Item -LiteralPath $A)
        @(Get-ChildItem -LiteralPath $Stage -Recurse -File).Count | Should -Be 1
        Test-Path -LiteralPath (Join-Path $Stage 'MainSummary.html') | Should -BeFalse
    }

    It 'is what the wrapper calls for the bundle copy of the summary' {
        $Wrapper = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'Run-AllSubscriptions.ps1') -Raw
        $Wrapper | Should -Match 'Copy-RdaBundleSummary -MainSummaryFile \$MainSummaryFile -BundleStage \$BundleStage'
        $Wrapper | Should -Match '\$BundleReportFolders = @\(Get-ChildItem -LiteralPath \$InventoryRoot ' -Because 'a [ or ] in the folder path is not a wildcard'
        $Wrapper | Should -Not -Match "-replace 'href=""ResourcesReport'" -Because 'the href rewrite lives in Copy-RdaBundleSummary only'
    }
}
