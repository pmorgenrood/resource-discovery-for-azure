# The time limit of a whole run (Run-AllSubscriptions.ps1 -TimeLimitMinutes).
#
#   - Once it is over the run starts no new subscription, finishes the one it
#     collects (one whose metrics are read can end earlier:
#     MetricsProgress.Tests.ps1), builds the report of what it has, names the
#     rest under Not Collected with the command that goes on, and ends with exit
#     code 2.
#   - Each run, and each parallel stream, starts at least one subscription, and no
#     failed run is counted for one that was not started. So the printed command,
#     run again and again, comes to the end: exit code 0 and one zip of them all.
#   - A limit that is not over before the last subscription starts changes nothing.
#   - With -ResumeFailedOnly, -SubscriptionID and -PreflightOnly, and with a
#     network loss in the same run.
#   - With a call that never answers left behind in the process: it ends all the same.
#   - The limit is in minutes, read from the script's own line.
#
# Each run is a pwsh process of its own from a copy of the tool, with stand-in Az
# modules (Helpers/WrapperProcessHarness.ps1) and a stand-in ResourceInventory.ps1.
# In that copy the limit counts seconds, not minutes, so a limit of 1 is over
# before the first subscription starts. Linux and macOS only, as the other tests
# that run the wrapper as a process.
#
# Run with: Invoke-Pester ./Tests/RunTimeLimit.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('RunTimeLimitTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    $script:SubOne = '11111111-1111-1111-1111-111111111111'
    if ($IsWindows) { return }

    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    $WrapperText = Get-Content -LiteralPath $script:Tool.Wrapper -Raw
    $InMinutes = '.AddMinutes($TimeLimitMinutes)'
    if (-not $WrapperText.Contains($InMinutes)) { throw ('The wrapper has no {0}, so its copy cannot count seconds.' -f $InMinutes) }
    Set-Content -LiteralPath $script:Tool.Wrapper -Value $WrapperText.Replace($InMinutes, '.AddSeconds($TimeLimitMinutes)') -Encoding utf8 -NoNewline
    $Inventory = Join-Path (Split-Path -Parent $script:Tool.Wrapper) 'ResourceInventory.ps1'
    $InventoryText = Get-Content -LiteralPath $Inventory -Raw
    # FailIds: this subscription's inventory fails.
    Set-Content -LiteralPath $Inventory -Encoding utf8 -NoNewline -Value $InventoryText.Replace('$Stamp = (Get-Date -Format', "if (@(`$Scenario.FailIds) -contains `$SubscriptionID) { throw 'stand-in: the inventory failed' }`n`$Stamp = (Get-Date -Format")

    # The runs of one case, one after another in one home. Each run is { Args;
    # FailIds; NetDownIds; StuckIds }; Args 'PRINTED' runs the command the run before it
    # printed. Runs in a thread of its own, so it uses only what it is given.
    $script:OneCase = {
        param([hashtable]$Case, [object]$Tool, [string]$TestBase, [string]$Tenant, [string]$Harness)
        . $Harness
        $CaseHome = Join-Path $TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $Root = Join-Path $CaseHome 'InventoryReports'
        $null = New-Item -ItemType Directory -Path $Root -Force
        $Scenario = Join-Path $CaseHome 'scenario.json'
        $Runs = @()
        $Printed = @()
        foreach ($Run in $Case.Runs)
        {
            @{ Tenant = $Tenant; Subscriptions = @($Case.Subs | ForEach-Object { @{ Id = $_; Name = ('Name ' + $_) } }); FailIds = @($Run['FailIds'] | Where-Object { $_ }); NetDownIds = @($Run['NetDownIds'] | Where-Object { $_ }); StuckIds = @($Run['StuckIds'] | Where-Object { $_ }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
            $Called = Join-Path $CaseHome 'called.txt'
            Remove-Item -LiteralPath $Called -Force -ErrorAction SilentlyContinue
            $Zips = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_*.zip' | ForEach-Object { $_.FullName })
            $Extra = if ($Run.Args -eq 'PRINTED') { $Printed } else { @($Run.Args) }
            $R = Invoke-RdaWrapperProcess -Tool $Tool -CaseHome $CaseHome -Scenario $Scenario -Tenant $Tenant -Streams $Case.Streams -ExtraArguments $Extra
            # The command under 'Run this command to go on:', without the script and the tenant.
            $At = [array]::IndexOf([string[]]$R.Text, 'Run this command to go on:')
            $Command = if ($At -ge 0) { $R.Text[$At + 1].Trim() } else { '' }
            $Printed = @(($Command -replace '^\./Run-AllSubscriptions\.ps1 -TenantID \S+ ?', '') -split ' ' | Where-Object { $_ })
            $State = Get-ChildItem -LiteralPath $Root -Force -File -Filter '.resume-state-*.json' | Select-Object -First 1
            $Reports = @()
            foreach ($Zip in @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_*.zip' | Where-Object { $_.FullName -notin $Zips }))
            {
                $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip.FullName)
                try
                {
                    $Reports += @($Archive.Entries | Where-Object { $_.Name -like 'ResourcesReport*.zip' } | ForEach-Object { $_.Name -replace '^ResourcesReport_\d{17}', '' -replace '\.zip$', '' } | Sort-Object)
                    $Entry = $Archive.Entries | Where-Object { $_.Name -eq 'RunSummary.log' } | Select-Object -First 1
                    $Log = if ($Entry) { $Reader = [System.IO.StreamReader]::new($Entry.Open()); try { $Reader.ReadToEnd() } finally { $Reader.Dispose() } } else { '' }
                }
                finally { $Archive.Dispose() }
            }
            $Runs += [pscustomobject]@{
                ExitCode = $R.ExitCode
                Text     = $R.Text
                Why      = ($R.Text -join ' | ') + ' ' + $R.Error
                Command  = $Command
                Called   = @(if (Test-Path -LiteralPath $Called) { Get-Content -LiteralPath $Called | Sort-Object })
                State    = if ($State) { Get-Content -LiteralPath $State.FullName -Raw | ConvertFrom-Json } else { $null }
                Reports  = $Reports
                Log      = $Log
            }
        }
        [pscustomobject]@{ Name = $Case.Name; Runs = $Runs }
    }

    $Limit = '-TimeLimitMinutes', '1'
    $Cases = @(
        @{ Name = 'one at a time'; Streams = 1; Subs = 'sub-a', 'sub-b', 'sub-c'; Runs = @(@{ Args = $Limit }, @{ Args = 'PRINTED' }, @{ Args = 'PRINTED' }) }
        @{ Name = 'two streams'; Streams = 2; Subs = 'sub-a', 'sub-b', 'sub-c', 'sub-d'; Runs = @(@{ Args = $Limit }, @{ Args = 'PRINTED' }) }
        @{ Name = 'not over'; Streams = 1; Subs = 'sub-a', 'sub-b'; Runs = @(@{ Args = '-TimeLimitMinutes', '100000' }) }
        @{ Name = 'retry list'; Streams = 1; Subs = 'sub-a', 'sub-b', 'sub-c'; Runs = @(@{ Args = @(); FailIds = 'sub-a', 'sub-b' }, @{ Args = @('-ResumeFailedOnly') + $Limit }, @{ Args = 'PRINTED' }) }
        @{ Name = 'one subscription'; Streams = 1; Subs = $script:SubOne, 'sub-b'; Runs = @(@{ Args = @('-SubscriptionID', $script:SubOne) + $Limit }) }
        @{ Name = 'checks only'; Streams = 1; Subs = 'sub-a', 'sub-b'; Runs = @(@{ Args = @('-PreflightOnly') + $Limit }) }
        @{ Name = 'network loss'; Streams = 1; Subs = 'sub-a', 'sub-b', 'sub-c'; Runs = @(@{ Args = $Limit; NetDownIds = @('sub-a') }) }
        @{ Name = 'a call that never answers'; Streams = 1; Subs = 'sub-a', 'sub-b'; Runs = @(@{ Args = $Limit; StuckIds = @('sub-a') }, @{ Args = 'PRINTED' }) }
        @{ Name = 'a failure'; Streams = 1; Subs = 'sub-a', 'sub-b'; Runs = @(@{ Args = $Limit; FailIds = @('sub-a') }, @{ Args = 'PRINTED' }, @{ Args = 'PRINTED' }) }
        @{ Name = 'masked'; Streams = 1; Subs = 'sub-a', 'sub-b'; Runs = @(@{ Args = @('-Obfuscate') + $Limit }, @{ Args = 'PRINTED' }) }
    )
    $CaseText = $script:OneCase.ToString()
    $Tool = $script:Tool; $Base = $script:TestBase; $Tenant = $script:Tenant; $Harness = Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1'
    $script:Results = @{}
    $Cases | ForEach-Object -ThrottleLimit 3 -Parallel { & ([scriptblock]::Create($using:CaseText)) $_ $using:Tool $using:Base $using:Tenant $using:Harness } | ForEach-Object { $script:Results[$_.Name] = $_.Runs }

    $script:LimitLine = 'Time limit: 1 minute(s) (-TimeLimitMinutes) are over; no new subscription is started.'
    $script:LimitReason = 'Exit code 2: the time limit (-TimeLimitMinutes) was over before every subscription was collected (see Not Collected); the resume state is kept'
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A run whose time limit is over' -Skip:$IsWindows {
    It 'starts one subscription, names the rest and ends with exit code 2, and the printed command comes to the end' {
        $One, $Two, $Three = $script:Results['one at a time']
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.Called | Should -Be @('sub-a') -Because $One.Why
        $One.Reports | Should -Be @('sub-a') -Because $One.Why
        @($One.Text | Where-Object { $_ -eq $script:LimitLine }).Count | Should -Be 1 -Because $One.Why
        $One.Text | Should -Contain 'Not Collected:           2 (Name sub-b, Name sub-c) - the time limit of 1 minute(s) (-TimeLimitMinutes) was over before the run collected them; no failed run is counted for them' -Because $One.Why
        $One.Command | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -TimeLimitMinutes 1' -f $script:Tenant)
        @($One.Text | Where-Object { $_.StartsWith($script:LimitReason) }).Count | Should -Be 1 -Because $One.Why
        $One.State.CompletedSubscriptionIds | Should -Be @('sub-a')
        @($One.State.FailedAttempts) | Should -BeNullOrEmpty

        $Two.ExitCode | Should -Be 2 -Because $Two.Why
        $Two.Called | Should -Be @('sub-b') -Because $Two.Why
        $Two.Reports | Should -Be @('sub-a', 'sub-b') -Because $Two.Why

        $Three.ExitCode | Should -Be 0 -Because $Three.Why
        $Three.Called | Should -Be @('sub-c') -Because $Three.Why
        $Three.Reports | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $Three.Why
        $Three.Text | Should -Not -Contain $script:LimitLine
        $Three.State | Should -BeNullOrEmpty
    }

    It 'with two streams: each stream starts one, and the printed command comes to the end' {
        $One, $Two = $script:Results['two streams']
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.Called.Count | Should -Be 2 -Because $One.Why
        $One.Reports | Should -Be $One.Called -Because $One.Why
        @($One.Text | Where-Object { $_ -like ('*' + $script:LimitLine) }).Count | Should -Be 2 -Because $One.Why
        @($One.Text | Where-Object { $_ -like 'Not Collected:           2 (*' }).Count | Should -Be 1 -Because $One.Why
        @($One.Text | Where-Object { $_.StartsWith($script:LimitReason) }).Count | Should -Be 1 -Because $One.Why
        @($One.State.FailedAttempts) | Should -BeNullOrEmpty
        @($One.Text | Where-Object { $_ -like 'Subscriptions Failed:*' -and $_ -notmatch ': +0' }) | Should -BeNullOrEmpty

        $Two.ExitCode | Should -Be 0 -Because $Two.Why
        $Two.Reports | Should -Be @('sub-a', 'sub-b', 'sub-c', 'sub-d') -Because $Two.Why
    }

    It 'in a masked run: the command keeps -Obfuscate and the log of the zip names no subscription' {
        $One, $Two = $script:Results['masked']
        $One.ExitCode | Should -Be 2 -Because $One.Why
        # The tenant by its token, which the next run takes.
        $One.Command | Should -Match '^\./Run-AllSubscriptions\.ps1 -TenantID [0-9a-f-]{36} -Resume -Obfuscate -TimeLimitMinutes 1$'
        $One.Command | Should -Not -Match $script:Tenant
        $One.Log | Should -BeLike '*the time limit (-TimeLimitMinutes) was over before every subscription was collected*'
        $One.Log | Should -Not -Match 'Name sub-'
        $One.Log | Should -Not -Match '-Resume -Obfuscate -TimeLimitMinutes'
        # The subscriptions that are left are named by token, so the run says how to look one up.
        @($One.Text | Where-Object { $_ -like 'To see which subscription a token is: *' }).Count | Should -Be 1 -Because $One.Why
        $Two.ExitCode | Should -Be 0 -Because $Two.Why
    }

    It 'a subscription that fails does not use up the failed runs of the others, and the runs go on to them' {
        $One, $Two, $Three = $script:Results['a failure']
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.Called | Should -Be @('sub-a') -Because $One.Why
        @($One.State.FailedAttempts | ForEach-Object { '{0} {1}' -f $_.Id, $_.Attempts }) | Should -Be @('sub-a 1')
        $Two.Called | Should -Be @('sub-a') -Because $Two.Why
        $Three.ExitCode | Should -Be 0 -Because $Three.Why
        $Three.Reports | Should -Be @('sub-a', 'sub-b') -Because $Three.Why
    }
}

Describe 'A time limit with the other ways to run' -Skip:$IsWindows {
    It 'a limit that is not over changes nothing' {
        $One = $script:Results['not over'][0]
        $One.ExitCode | Should -Be 0 -Because $One.Why
        $One.Reports | Should -Be @('sub-a', 'sub-b') -Because $One.Why
        $One.Why | Should -Not -Match 'imeLimitMinutes|Time limit:'
    }

    It '-ResumeFailedOnly: the rest of the retry list keeps its count, and the printed command collects it and all the reports' {
        $null, $Two, $Three = $script:Results['retry list']
        $Two.ExitCode | Should -Be 2 -Because $Two.Why
        $Two.Called | Should -Be @('sub-a') -Because $Two.Why
        @($Two.Text | Where-Object { $_.StartsWith($script:LimitReason) }).Count | Should -Be 1 -Because $Two.Why
        @($Two.State.FailedAttempts | ForEach-Object { '{0} {1}' -f $_.Id, $_.Attempts }) | Should -Be @('sub-b 1')
        $Three.ExitCode | Should -Be 0 -Because $Three.Why
        $Three.Called | Should -Be @('sub-b') -Because $Three.Why
        $Three.Reports | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $Three.Why
    }

    It '-SubscriptionID: the one subscription is started all the same' {
        $One = $script:Results['one subscription'][0]
        $One.ExitCode | Should -Be 0 -Because $One.Why
        $One.Reports | Should -Be @($script:SubOne) -Because $One.Why
        $One.Text | Should -Not -Contain $script:LimitLine
    }

    It '-PreflightOnly: the checks run to their end' {
        $One = $script:Results['checks only'][0]
        $One.ExitCode | Should -Be 0 -Because $One.Why
        $One.Text | Should -Contain 'Every check passed.' -Because $One.Why
        $One.Called | Should -BeNullOrEmpty
        $One.Text | Should -Not -Contain $script:LimitLine
    }

    It 'a network loss: the run names the rest once, as not collected for the network' {
        $One = $script:Results['network loss'][0]
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.Called | Should -Be @('sub-a') -Because $One.Why
        $One.Text | Should -Not -Contain $script:LimitLine
        @($One.Text | Where-Object { $_ -like 'Not Collected:*' }).Count | Should -Be 1 -Because $One.Why
    }

    It 'a call that never answers: the run ends with exit code 2, and the printed command comes to the end' {
        $One, $Two = $script:Results['a call that never answers']
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.Called | Should -Be @('sub-a') -Because $One.Why
        @($One.Text | Where-Object { $_.StartsWith($script:LimitReason) }).Count | Should -Be 1 -Because $One.Why
        $Two.ExitCode | Should -Be 0 -Because $Two.Why
        $Two.Reports | Should -Be @('sub-a', 'sub-b') -Because $Two.Why
    }

    It 'a limit under 1 is refused before anything is done' {
        $CaseHome = Join-Path $script:TestBase 'zero'
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        $Scenario = Join-Path $CaseHome 'scenario.json'
        @{ Tenant = $script:Tenant; Subscriptions = @(@{ Id = 'sub-a'; Name = 'Name sub-a' }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
        $R = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $Scenario -Tenant $script:Tenant -Streams 1 -ExtraArguments '-TimeLimitMinutes', '0'
        $R.ExitCode | Should -Be 1
        $R.Error | Should -Match 'TimeLimitMinutes'
        @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Force) | Should -BeNullOrEmpty
    }
}

Describe 'The unit of -TimeLimitMinutes' {
    It 'is a minute: a limit of 90 is over 90 minutes after the start, and without a limit there is no end' {
        # The script's own line, as it is: the runs above use a copy that counts seconds.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Set = $Ast.Find({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Left.Extent.Text -eq '$TimeLimitEnd' }, $true)
        $Set | Should -Not -BeNullOrEmpty
        $End = [scriptblock]::Create("param([int]`$TimeLimitMinutes)`n" + $Set.Extent.Text + "`n`$TimeLimitEnd")
        $Now = [datetime]::UtcNow
        ((& $End -TimeLimitMinutes 90) - $Now).TotalMinutes | Should -BeGreaterOrEqual 90
        ((& $End -TimeLimitMinutes 90) - $Now).TotalMinutes | Should -BeLessThan 91
        & $End | Should -BeNullOrEmpty
    }
}
