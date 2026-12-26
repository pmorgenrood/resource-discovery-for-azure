# Requires -Modules Pester
# =============================================================================
# MaskedRunScreen.Tests.ps1
#
# A -Obfuscate run of Run-AllSubscriptions.ps1 prints and logs tokens: no
# subscription name, subscription id, tenant id, account or home folder of
# the customer is on its screen, in its transcript or in its failure log. The
# file PrivateNames_*.csv, which stays on the machine, says which name each
# token stands for. A run without -Obfuscate prints and logs real names. The exit
# code is the same with and without -Obfuscate.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1
# (Tests/Helpers/WrapperProcessHarness.ps1), and ResourceInventory.ps1 itself in
# a direct run (Tests/Helpers/InnerRunHarness.ps1). The wrapper writes to
# C:\InventoryReports on Windows, so its tests do not run there. Made-up
# subscription names and placeholder ids only.
#
# Run with:
#   Invoke-Pester ./Tests/MaskedRunScreen.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('MaskedRunScreen_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    $script:Retail = '11111111-aaaa-bbbb-cccc-111111111111'
    $script:Payroll = '22222222-aaaa-bbbb-cccc-222222222222'
    $script:MaskedStart = 'Masked run (-Obfuscate): this screen and all logs show tokens, not real names or ids.'
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'What a -Obfuscate run of the wrapper prints and logs' -Skip:$IsWindows {

    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase

        # One run of the wrapper in its own case folder: its lines, its text files and its names file.
        function script:Invoke-Case
        {
            param([string]$Case, [string[]]$Arguments, [int]$Streams = 1, [string[]]$NetDownIds = @(), [string[]]$WarnIds = @())
            $CaseHome = Join-Path $script:TestBase $Case
            New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
            $File = Join-Path $CaseHome 'scenario.json'
            $ScenarioJson = [pscustomobject]@{
                Tenant        = $script:Tenant
                Subscriptions = @([pscustomobject]@{ Id = $script:Retail; Name = 'Contoso Retail' }, [pscustomobject]@{ Id = $script:Payroll; Name = 'fabrikam-payroll' })
                NetDownIds    = @($NetDownIds)
                WarnIds       = @($WarnIds)
            } | ConvertTo-Json -Depth 4
            Set-Content -LiteralPath $File -Value ([string]$ScenarioJson) -Encoding utf8
            foreach ($Old in 'called.txt') { Remove-Item -LiteralPath (Join-Path $CaseHome $Old) -ErrorAction Ignore }
            $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 180 -ExtraArguments $Arguments
            $Root = Join-Path $CaseHome 'InventoryReports'
            $Called = Join-Path $CaseHome 'called.txt'
            $Files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.txt', '.log' -and $_.Name -notlike '.*' })
            $Run | Add-Member -NotePropertyName Root -NotePropertyValue $Root
            $Run | Add-Member -NotePropertyName Files -NotePropertyValue $Files
            $Run | Add-Member -NotePropertyName Called -NotePropertyValue @(if (Test-Path -LiteralPath $Called) { Get-Content -LiteralPath $Called })
            $Run | Add-Member -NotePropertyName Names -NotePropertyValue @(Get-ChildItem -LiteralPath $Root -Filter 'PrivateNames_*.csv' -File -ErrorAction SilentlyContinue)
            $Run | Add-Member -NotePropertyName Why -NotePropertyValue (([string[]]$Run.Text -join "`n") + "`n" + $Run.Error)
            return $Run
        }

        # Each real value of the case that a line of the screen or of a text file holds.
        function script:Get-RealText
        {
            param([object]$Run)
            $Real = 'Contoso', 'Retail', 'fabrikam', 'payroll', '11111111', '22222222', $script:Tenant, 'operator@example.com', (Split-Path $Run.Root -Parent)
            foreach ($Source in @(@{ Name = 'screen'; Lines = @($Run.Text) + $Run.Error }) + @($Run.Files | ForEach-Object { @{ Name = $_.Name; Lines = @(Get-Content -LiteralPath $_.FullName) } }))
            {
                foreach ($Line in $Source.Lines) { foreach ($Value in $Real) { if (([string]$Line).IndexOf($Value, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { '{0}: {1}' -f $Source.Name, $Line } } }
            }
        }
    }

    It 'shows tokens only, names them in one file for the owner, and ends as a plain run does (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Run = script:Invoke-Case -Case ('masked-' + $Streams) -Streams $Streams -Arguments @('-Obfuscate')
        $Run.Ended | Should -BeTrue -Because $Run.Why
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        script:Get-RealText -Run $Run | Should -BeNullOrEmpty
        # The start line comes before the first token, once.
        $Lines = [string[]]$Run.Text
        $Start = @(for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i].StartsWith($script:MaskedStart)) { $i } })
        $Token = @(for ($i = 0; $i -lt $Lines.Count; $i++) { if ($Lines[$i] -match '\bprod_[0-9a-f]{8}-') { $i } })
        $Start.Count | Should -Be 1 -Because $Run.Why
        $Token.Count | Should -BeGreaterThan 0 -Because $Run.Why
        $Start[0] | Should -BeLessThan $Token[0]
        # The names file says who each token is.
        $Run.Names.Count | Should -Be 1 -Because $Run.Why
        if (-not $IsWindows) { $Run.Names[0].UnixMode | Should -BeExactly '-rw-------' }
        $Rows = @(Import-Csv -LiteralPath $Run.Names[0].FullName)
        foreach ($Pair in @{ Id = $script:Retail; Name = 'Contoso Retail' }, @{ Id = $script:Payroll; Name = 'fabrikam-payroll' })
        {
            $Row = @($Rows | Where-Object { $_.Id -eq $Pair.Id -and $_.Name -eq $Pair.Name })
            $Row.Count | Should -Be 1 -Because $Pair.Name
            ($Lines -join "`n").Contains($Row[0].Token) | Should -BeTrue -Because $Run.Why
        }
        @($Rows | Where-Object Id -EQ $script:Tenant).Count | Should -Be 1
    }

    It 'keeps every line of the screen in the transcript, in the same order (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Run = script:Invoke-Case -Case ('masked-lines-' + $Streams) -Streams $Streams -Arguments @('-Obfuscate')
        $File = @($Run.Files | Where-Object Name -Like 'RunAllSubscriptions_transcript_*.txt')
        $File.Count | Should -Be 1 -Because $Run.Why
        $Kept = @(Get-Content -LiteralPath $File[0].FullName | Where-Object { $_.Trim() -and $_ -notmatch '^(\*{22}|PowerShell transcript|Start time|End time)' })
        $Shown = @([string[]]$Run.Text | Where-Object { $_.Trim() })
        $From = [array]::IndexOf($Shown, $Kept[0])
        $From | Should -BeGreaterOrEqual 0
        $Kept.Count | Should -BeGreaterThan 20
        if ($Streams -gt 1) { @($Shown | Where-Object { $_ -match '^\[stream-\d\] processing ' }).Count | Should -Be 2 -Because 'each stream line is shown once' }
        $Shown[$From..($From + $Kept.Count - 1)] | Should -Be $Kept
    }

    It 'names the computer of another run by one token, in the lines about its lock and its sign-in copy' {
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        $Machine = 'zofia-laptop'
        $Root = Join-Path $script:TestBase 'other-machine/InventoryReports'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $Time = [datetime]::UtcNow.AddHours(-1).ToString('o')
        [ordered]@{ MachineName = $Machine; ProcessId = 4242; ProcessStartTimeUtc = $Time; RunStartTimeUtc = $Time; HeartbeatUtc = $Time } | ConvertTo-Json | Set-Content -LiteralPath (Get-RunLockPath -InventoryRoot $Root -Tenant $script:Tenant)
        $Copy = '.rda-stream-azcontext-{0}-4242-{1}-{2}.json' -f $Machine, [datetime]::UtcNow.AddHours(-1).ToString("yyyyMMdd'T'HHmmssfff'Z'"), [guid]::NewGuid().ToString('N')
        Set-Content -LiteralPath (Join-Path $Root $Copy) -Value '{}'
        $Run = script:Invoke-Case -Case 'other-machine' -Arguments @('-Obfuscate')
        $Run.ExitCode | Should -Be 1 -Because $Run.Why
        script:Get-RealText -Run $Run | Should -BeNullOrEmpty
        $Row = @(Import-Csv -LiteralPath $Run.Names[0].FullName | Where-Object Name -CEQ $Machine)
        $Row.Count | Should -Be 1 -Because $Run.Why
        $Row[0].Kind | Should -Be 'Host'
        foreach ($Lines in @(, [string[]]$Run.Text) + @($Run.Files | Where-Object Name -Like 'RunAllSubscriptions_transcript_*.txt' | ForEach-Object { , [string[]]@(Get-Content -LiteralPath $_.FullName) }))
        {
            # The path of the sign-in copy, in the command that removes it, holds the name.
            @($Lines | Where-Object { $_.Replace($Copy, '').Contains($Machine) }) | Should -BeNullOrEmpty
            foreach ($Words in 'Held by:      process 4242 on {0}, started', 'The lock is from another machine, {0}, so', 'To check, on {0}: Get-Process', 'is running on {0}), remove', 'by a run on another machine ({0}), so')
            {
                @($Lines | Where-Object { $_.Contains($Words -f $Row[0].Token) }).Count | Should -Be 1 -Because (($Words -f $Row[0].Token) + "`n" + $Run.Why)
            }
        }
    }

    It 'keeps each warning of a stream in the transcript, once, with tokens' {
        $Run = script:Invoke-Case -Case 'warned' -Streams 2 -Arguments @('-Obfuscate') -WarnIds $script:Retail, $script:Payroll
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        script:Get-RealText -Run $Run | Should -BeNullOrEmpty
        $Rows = @(Import-Csv -LiteralPath $Run.Names[0].FullName)
        $Kept = @(Get-Content -LiteralPath @($Run.Files | Where-Object Name -Like 'RunAllSubscriptions_transcript_*.txt')[0].FullName)
        foreach ($Id in $script:Retail, $script:Payroll)
        {
            $Token = @($Rows | Where-Object { $_.Id -eq $Id -and $_.Kind -eq 'Subscription' })[0].Token -replace '^.*_', ''
            foreach ($N in 'first', 'second') { @($Kept -ceq ('WARNING: stand-in: the {0} warning for {1}' -f $N, $Token)).Count | Should -Be 1 -Because $Run.Why }
        }
    }

    It 'says once at the end how many lines the run could not mask, those of its streams too' {
        $Filter = Join-Path (Split-Path $script:Tool.Wrapper -Parent) 'Functions/MaskedScreen.Functions.ps1'
        $Real = [System.IO.File]::ReadAllText($Filter)
        # A filter that fails on the line each stream prints for its subscription.
        $Broken = $Real.Replace('try { return Mask(text); }', 'try { if (text.Contains("] processing ")) { throw new InvalidOperationException(); } return Mask(text); }')
        $Broken | Should -Not -BeExactly $Real
        try
        {
            [System.IO.File]::WriteAllText($Filter, $Broken)
            $Run = script:Invoke-Case -Case 'left-out' -Streams 2 -Arguments @('-Obfuscate')
        }
        finally { [System.IO.File]::WriteAllText($Filter, $Real) }
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        @([string[]]$Run.Text | Where-Object { $_ -match 'a line could not be masked and is left out' }).Count | Should -Be 2 -Because $Run.Why
        @([string[]]$Run.Text | Where-Object { $_ -match 'could not be masked and are left out' }) | Should -Be @('WARNING: 2 line(s) of this run could not be masked and are left out of the screen and the logs.')
        script:Get-RealText -Run $Run | Should -BeNullOrEmpty
    }

    It 'keeps the exit code, and says how to find the name of a subscription that is not complete (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Plain = script:Invoke-Case -Case ('down-plain-' + $Streams) -Streams $Streams -NetDownIds $script:Payroll -Arguments @()
        $Masked = script:Invoke-Case -Case ('down-masked-' + $Streams) -Streams $Streams -NetDownIds $script:Payroll -Arguments @('-Obfuscate')
        $Plain.ExitCode | Should -Not -Be 0 -Because $Plain.Why
        $Masked.ExitCode | Should -Be $Plain.ExitCode -Because $Masked.Why
        script:Get-RealText -Run $Masked | Should -BeNullOrEmpty
        $Command = @([string[]]$Masked.Text | Where-Object { $_ -match '^To see which subscription a token is: (.+)$' } | ForEach-Object { $_ -replace '^To see which subscription a token is: ', '' })
        $Command.Count | Should -Be 1 -Because $Masked.Why
        # As typed at a prompt of that user.
        $env:RDA_TEST_TYPED = $Command[0]
        $Old = $env:HOME
        try
        {
            $env:HOME = Split-Path $Masked.Root -Parent
            $Found = & (Join-Path $PSHOME 'pwsh') -NoLogo -NoProfile -NonInteractive -Command '. ([scriptblock]::Create($env:RDA_TEST_TYPED)) | ForEach-Object Name'
        }
        finally { $env:HOME = $Old; $env:RDA_TEST_TYPED = $null }
        $Found | Should -Be 'fabrikam-payroll'
        # A plain run names the subscription itself and says nothing of tokens.
        ($Plain.Text -join "`n") | Should -Match 'fabrikam-payroll'
        ($Plain.Text -join "`n") | Should -Not -Match 'token is:|PrivateNames|Masked run'
        $Plain.Names.Count | Should -Be 0
    }

    It 'names a subscription without a report by its token, with the reason, in RunSummary.log and MainSummary.html of the zip' {
        $Run = script:Invoke-Case -Case 'summary' -NetDownIds $script:Payroll -Arguments @('-Obfuscate')
        $Token = @(Import-Csv -LiteralPath $Run.Names[0].FullName | Where-Object { $_.Id -eq $script:Payroll -and $_.Kind -eq 'Subscription' })[0].Token
        $ZipFile = @(Get-ChildItem -LiteralPath $Run.Root -Filter 'AllSubscriptions_ResourcesReport_*.zip' -File)
        $ZipFile.Count | Should -Be 1 -Because $Run.Why
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Zip = [System.IO.Compression.ZipFile]::OpenRead($ZipFile[0].FullName)
        try
        {
            foreach ($Name in 'RunSummary.log', 'MainSummary.html')
            {
                $Reader = [System.IO.StreamReader]::new($Zip.GetEntry($Name).Open())
                $Text = try { $Reader.ReadToEnd() } finally { $Reader.Dispose() }
                $Text | Should -Match ([regex]::Escape($Token) + ': \S') -Because $Name
                $Text | Should -Not -Match 'fabrikam|Contoso|22222222' -Because $Name
            }
        }
        finally { $Zip.Dispose() }
    }

    It 'says at the end which reports lack their Marketplace usage, also for a report an earlier run made (<Case>)' -ForEach @(@{ Case = 'plain'; Arguments = @() }, @{ Case = 'masked'; Arguments = @('-Obfuscate') }) {
        # The first run completes one subscription only; its report record then says that the plan has no Marketplace list.
        $First = script:Invoke-Case -Case ('market-' + $Case) -NetDownIds $script:Payroll -Arguments $Arguments
        ($First.Text -join "`n") | Should -Not -Match 'Marketplace Not Included'
        $StateFile = @(Get-ChildItem -LiteralPath $First.Root -Filter '.resume-state-*.json' -File -Force)[0].FullName
        $State = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
        $Record = @($State.CompletedReports | Where-Object Id -EQ $script:Retail)
        $Record.Count | Should -Be 1 -Because $First.Why
        $Record[0] | Add-Member -NotePropertyName NoMarketplace -NotePropertyValue $true
        $State | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $StateFile -Encoding utf8
        $Run = script:Invoke-Case -Case ('market-' + $Case) -Arguments (@($Arguments) + '-Resume')
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Run.Called | Should -Be @($script:Payroll)
        $Lines = [string[]]$Run.Text
        $At = [array]::IndexOf($Lines, 'Marketplace Not Included: 1 subscription(s) - Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports:')
        $At | Should -BeGreaterThan 0 -Because $Run.Why
        $Want = '  - Contoso Retail ({0})' -f $script:Retail
        if ($Case -eq 'masked')
        {
            $Token = @(Import-Csv -LiteralPath $Run.Names[0].FullName | Where-Object { $_.Id -eq $script:Retail -and $_.Kind -eq 'Subscription' })[-1].Token
            $Want = '  - {0} ({1})' -f $Token, ($Token -replace '^.*_', '')
            script:Get-RealText -Run $Run | Should -BeNullOrEmpty
        }
        $Lines[$At + 1] | Should -BeExactly $Want
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Zip = [System.IO.Compression.ZipFile]::OpenRead(@(Get-ChildItem -LiteralPath $Run.Root -Filter 'AllSubscriptions_ResourcesReport_*.zip' -File | Sort-Object -Property LastWriteTime)[-1].FullName)
        try
        {
            $Reader = [System.IO.StreamReader]::new($Zip.GetEntry('RunSummary.log').Open())
            $Text = try { $Reader.ReadToEnd() } finally { $Reader.Dispose() }
        }
        finally { $Zip.Dispose() }
        $Text | Should -Match '(?m)^  Marketplace not included subs : 1\r?$'
        $Text | Should -Match ('(?m)^Marketplace not included subscriptions \(.*\):\r?\n' + [regex]::Escape($(if ($Case -eq 'masked') { '  - ' + $Token } else { $Want })) + '\r?$')
    }

    It 'takes a token of an earlier masked run as -SubscriptionID and collects that subscription only, under the same token' {
        $First = script:Invoke-Case -Case 'typed' -Arguments @('-Obfuscate')
        $Token = @(Import-Csv -LiteralPath $First.Names[0].FullName | Where-Object Id -EQ $script:Payroll)[0].Token
        $Second = script:Invoke-Case -Case 'typed' -Arguments @('-Obfuscate', '-SubscriptionID', $Token)
        $Second.ExitCode | Should -Be 0 -Because $Second.Why
        $Second.Called | Should -Be @($script:Payroll)
        ($Second.Text -join "`n").Contains($Token) | Should -BeTrue -Because $Second.Why
        script:Get-RealText -Run $Second | Should -BeNullOrEmpty
        $Second.Names.Count | Should -Be 2 -Because 'each run has a names file of its own'
    }

    It 'stops before any work for a token that no names file holds, and never collects all subscriptions (<Case>)' -ForEach @(@{ Case = 'plain'; Arguments = @() }, @{ Case = 'masked'; Arguments = @('-Obfuscate') }) {
        $Run = script:Invoke-Case -Case ('unknown-' + $Case) -Arguments (@($Arguments) + '-SubscriptionID', 'prod_5c1e7a90-0000-4000-8000-000000000001')
        $Run.ExitCode | Should -Be 1 -Because $Run.Why
        $Run.Called | Should -BeNullOrEmpty
        ($Run.Text -join "`n") | Should -Match "ERROR: -SubscriptionID 'prod_5c1e7a90-0000-4000-8000-000000000001' cannot be used: it is a token of a masked run"
        ($Run.Text -join "`n") | Should -Match 'Next: use the machine of that masked run, or pass the real id\.'
    }

    It 'says that an id Azure does not know may be a token, when the names file is gone' {
        $Run = script:Invoke-Case -Case 'gone' -Arguments @('-Obfuscate', '-SubscriptionID', '5c1e7a90-0000-4000-8000-000000000001')
        $Run.ExitCode | Should -Not -Be 0 -Because $Run.Why
        $Run.Called | Should -BeNullOrEmpty
        ($Run.Text -join "`n") | Should -Match 'it is a token of that run, not an Azure id'
        $Plain = script:Invoke-Case -Case 'gone-plain' -Arguments @('-SubscriptionID', '5c1e7a90-0000-4000-8000-000000000001')
        $Plain.ExitCode | Should -Be $Run.ExitCode -Because $Plain.Why
        ($Plain.Text -join "`n") | Should -Not -Match 'token of that run'
    }

    It 'shows real names and keeps no names file without -Obfuscate' {
        $Run = script:Invoke-Case -Case 'plain' -Arguments @()
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        [string[]]$Run.Text | Should -Contain ('Processing subscription: Contoso Retail ({0})' -f $script:Retail)
        ($Run.Text -join "`n") | Should -Not -Match 'Masked run|PrivateNames|\bprod_'
        $Run.Names.Count | Should -Be 0
    }
}

Describe 'What a direct -Obfuscate run prints and logs' {

    BeforeAll {
        function script:Invoke-Direct
        {
            param([string]$Case, [switch]$Masked, [switch]$DebugOutput)
            $Out = Join-Path $script:TestBase ('direct-' + $Case)
            New-Item -ItemType Directory -Path $Out -Force | Out-Null
            $Arguments = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'Helpers/InnerRunHarness.ps1'), '-Tree', $script:RepoRoot, '-Out', ($Out + '/'), '-SubIds', $script:Retail)
            if ($Masked) { $Arguments += '-Obfuscate' }
            $Text = @(& (Join-Path $PSHOME 'pwsh') @Arguments 2>&1 | ForEach-Object { [string]$_ })
            return [pscustomobject]@{ Out = $Out; Text = $Text; ExitCode = $LASTEXITCODE; Files = @(Get-ChildItem -LiteralPath $Out -Recurse -File); Why = ($Text -join "`n") }
        }
    }

    It 'shows tokens only on the screen and in its logs, and names the file that holds the real names' {
        $Plain = script:Invoke-Direct -Case 'plain'
        $Run = script:Invoke-Direct -Case 'masked' -Masked
        $Plain.ExitCode | Should -Be 0 -Because $Plain.Why
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Plain.Why | Should -Match 'Demo Subscription 1'
        $Text = @($Run.Text) + @($Run.Files | Where-Object { $_.Extension -in '.log', '.txt' } | ForEach-Object { Get-Content -LiteralPath $_.FullName })
        @($Text | Where-Object { $_ -match 'Demo Subscription|11111111|DISK-INFRA|RG-INFRA|12345678-1234' }) | Should -BeNullOrEmpty
        @($Run.Files | Where-Object { $_.Name -match '11111111' }) | Should -BeNullOrEmpty
        $Names = @($Run.Files | Where-Object Name -Like 'PrivateNames_*.csv')
        $Names.Count | Should -Be 1 -Because $Run.Why
        $Run.Why | Should -Match ([regex]::Escape($Names[0].Name))
        $Rows = @(Import-Csv -LiteralPath $Names[0].FullName)
        @($Rows | Where-Object { $_.Id -eq $script:Retail -and $_.Name -eq 'Demo Subscription 1' }).Count | Should -Be 1
        # The report uses the same token for the subscription as the screen.
        $Dictionary = @($Run.Files | Where-Object Name -Like 'ObfuscationDictionary_*.json')
        $Dictionary.Count | Should -Be 1 -Because $Run.Why
        (Get-Content -LiteralPath $Dictionary[0].FullName -Raw).Contains(@($Rows | Where-Object { $_.Id -eq $script:Retail -and $_.Kind -eq 'Subscription' })[0].Token) | Should -BeTrue
        # The report zip, which can be shared, does not hold the names file.
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Zip = [System.IO.Compression.ZipFile]::OpenRead(@($Run.Files | Where-Object Extension -EQ '.zip')[0].FullName)
        try { @($Zip.Entries | Where-Object FullName -Match 'PrivateNames|Transcript|DebugLog|ErrorLog') | Should -BeNullOrEmpty } finally { $Zip.Dispose() }
    }

    It 'says how many lines it could not mask when it ends with <End>' -Skip:$IsWindows -ForEach @(
        @{ End = 'an error nothing takes'; Before = '$JsonFiles = @(Get-ChildItem -LiteralPath'; Says = 'The run stopped on an error' }
        @{ End = 'no report zip'; Before = '    if ($ReportInputsReady) { Compress-RdaReportArchive'; Says = 'No report was written: ' }
    ) {
        . (Join-Path $PSScriptRoot 'Helpers/PlantedRun.ps1')
        $Folder = New-PlantedRunFolder
        try
        {
            # A filter that fails on one line that each run prints.
            $Filter = Join-Path $Folder.Tree 'Functions/MaskedScreen.Functions.ps1'
            $Real = [System.IO.File]::ReadAllText($Filter)
            $Broken = $Real.Replace('try { return Mask(text); }', 'try { if (text.Contains("Compressing Resources Output")) { throw new InvalidOperationException(); } return Mask(text); }')
            $Broken | Should -Not -BeExactly $Real
            [System.IO.File]::WriteAllText($Filter, $Broken)
            $Run = Invoke-PlantedRun -Folder $Folder -Find $Before -Replace ("throw 'planted error'`n" + $Before) -More '-Obfuscate'
            $Run.Exit | Should -Be 2 -Because $Run.Console
            $Run.Console | Should -Match $Says
            @($Run.Console -split "`n" | Where-Object { $_ -match 'WARNING: \d+ line\(s\) of this run could not be masked and are left out of the screen and the logs\.$' }).Count | Should -Be 1 -Because $Run.Console
        }
        finally { Remove-Item -LiteralPath $Folder.WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
