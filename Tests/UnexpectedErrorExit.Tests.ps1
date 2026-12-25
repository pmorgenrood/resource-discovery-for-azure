# A run of all subscriptions in which an error the run does not expect loses
# something: it never ends with exit code 0, and the next run is whole.
#
#   - An error while a failed subscription is noted: it is named as failed.
#   - A subscription the run lost, with no report and no record of why: named
#     under Not Collected with the command that goes on, exit code 2, and the
#     resume state is kept. That command collects it; one that is lost on three
#     runs in a row is past the retry limit, and the command then says so.
#   - An error where the run works out whether a subscription failed, or the exit
#     code: 2, and the last lines say 2 too.
#   - An error at the consolidated zip: 2 when the run has a report. The next
#     -Resume run puts the reports into a zip and collects none again.
#   - An error where the subscriptions are sorted by state (enabled or not): 1,
#     before any is collected and with the resume state as it was.
#   - A run that rightly has nothing to collect, and a clean run, keep their codes.
#
# Each run is a pwsh process of its own from a copy of the tool, with stand-in Az
# modules (Helpers/WrapperProcessHarness.ps1) and a stand-in ResourceInventory.ps1.
# The error is planted in a copy: a command that does not exist, or a subscription
# that is passed over. Linux and macOS only, as the other tests that run the
# wrapper as a process.
#
# Run with: Invoke-Pester ./Tests/UnexpectedErrorExit.Tests.ps1 -Output Detailed

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('UnexpectedErrorTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    if ($IsWindows) { return }

    # What each copy of the wrapper has planted: { Old; New; Count } texts.
    $Bad = 'Invoke-NoSuchThing'
    $Plants = [ordered]@{
        plain     = @()
        catch     = @(@{ Old = '$ErrRecord = $_'; New = "`$ErrRecord = `$_; $Bad"; Count = 2 })
        lost      = @(
            @{ Old = '$SubIndex++'; New = '$SubIndex++; if ($Sub.Id -eq ''sub-c'') { continue }'; Count = 1 }
            @{ Old = '$Slices[$i % $StreamCount].Add($PendingSubscriptions[$i])'; New = 'if ($PendingSubscriptions[$i].Id -ne ''sub-c'') { $Slices[$i % $StreamCount].Add($PendingSubscriptions[$i]) }'; Count = 1 }
        )
        lostlater = @(@{ Old = 'Write-Host "Processing subscription: $($Sub.Name) ($($Sub.Id))"'; New = 'if ($Sub.Id -eq ''sub-c'') { continue }; Write-Host "Processing subscription: $($Sub.Name) ($($Sub.Id))"'; Count = 2 })
        flag      = @(@{ Old = '$SubscriptionsFailed = @($FailedSubscriptions |'; New = "`$SubscriptionsFailed = @($Bad |"; Count = 1; Line = $true })
        code      = @(@{ Old = '$WrapperExitCode = Get-WrapperExitCode '; New = "`$WrapperExitCode = $Bad "; Count = 1 })
        sort      = @(@{ Old = '$Subscriptions = @($AllSubscriptions | Where-Object { $_.State -eq'; New = "`$Subscriptions = @($Bad | Where-Object { `$_.State -eq"; Count = 1 })
        sortrest  = @(@{ Old = '$Excluded = @($AllSubscriptions | Where-Object { $_.State -ne'; New = "`$Excluded = @($Bad | Where-Object { `$_.State -ne"; Count = 1 })
        zip       = @(@{ Old = "if (Test-Path -LiteralPath `$InventoryRoot -PathType Container)`n{`n    # This run's own report zips"; New = "if ($Bad)`n{`n    # This run's own report zips"; Count = 1 })
    }
    $script:Tools = @{}
    foreach ($Name in $Plants.Keys)
    {
        $Tool = New-RdaWrapperProcessTool -TestBase (Join-Path $script:TestBase $Name)
        $Text = (Get-Content -LiteralPath $Tool.Wrapper -Raw).Replace("`r`n", "`n")
        foreach ($Plant in $Plants[$Name])
        {
            $Pattern = [regex]::Escape($Plant.Old)
            if ($Plant.Line) { $Pattern = '(?m)^' + $Pattern }
            $Found = [regex]::Matches($Text, $Pattern).Count
            if ($Found -ne $Plant.Count) { throw "The wrapper has '$($Plant.Old)' $Found times, not $($Plant.Count): plant '$Name' again." }
            $Text = [regex]::Replace($Text, $Pattern, $Plant.New.Replace('$', '$$'))
        }
        Set-Content -LiteralPath $Tool.Wrapper -Value $Text -Encoding utf8 -NoNewline
        $Inventory = Join-Path (Split-Path -Parent $Tool.Wrapper) 'ResourceInventory.ps1'
        # FailIds: this subscription's inventory fails.
        $InventoryText = Get-Content -LiteralPath $Inventory -Raw
        Set-Content -LiteralPath $Inventory -Encoding utf8 -NoNewline -Value $InventoryText.Replace('$Stamp = (Get-Date -Format', "if (@(`$Scenario.FailIds) -contains `$SubscriptionID) { throw 'stand-in: the inventory failed' }`n`$Stamp = (Get-Date -Format")
        # NoRoleIds: the caller has no role on this subscription.
        $NoRole = 'if (@((Get-RdaStandInScenario).NoRoleIds) -contains $Matches[1]) { return & $Answer 200 @{ value = @() } }'
        foreach ($Module in @(Get-ChildItem -LiteralPath $Tool.Modules -Recurse -File -Filter 'Az.Accounts.psm1'))
        {
            $ModuleText = Get-Content -LiteralPath $Module.FullName -Raw
            foreach ($What in 'roleAssignments', 'permissions')
            {
                $ModuleText = [regex]::Replace($ModuleText, ('(?m)^    if \(\$Path -match ''\^/subscriptions/\(\[\^/\?\]\+\)/providers/Microsoft\\\.Authorization/{0}\\\?''\)\s*\{{' -f $What), { param($M) $M.Value + ' ' + $NoRole + ';' })
            }
            if ([regex]::Matches($ModuleText, [regex]::Escape($NoRole)).Count -ne 2) { throw 'The stand-in Az.Accounts does not answer the role check as this test expects.' }
            # DisabledIds: the state of these subscriptions is Disabled.
            $AllEnabled = "State = 'Enabled'; TenantId = "
            if ([regex]::Matches($ModuleText, [regex]::Escape($AllEnabled)).Count -ne 1) { throw 'The stand-in Az.Accounts does not list the subscriptions as this test expects.' }
            $ModuleText = $ModuleText.Replace($AllEnabled, 'State = $(if (@($Scenario.DisabledIds) -contains $_.Id) { ''Disabled'' } else { ''Enabled'' }); TenantId = ')
            Set-Content -LiteralPath $Module.FullName -Value $ModuleText -Encoding utf8 -NoNewline
        }
        $script:Tools[$Name] = $Tool
    }

    # The runs of one case, one after another in one home. Each run is { Tool; Args;
    # FailIds; NoRoleIds; DisabledIds }; Args 'PRINTED' runs the command the run before it printed.
    # Runs in a thread of its own, so it uses only what it is given.
    $script:OneCase = {
        param([hashtable]$Case, [hashtable]$Tools, [string]$TestBase, [string]$Tenant, [string]$Harness)
        . $Harness
        $CaseHome = Join-Path $TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $Root = Join-Path $CaseHome 'InventoryReports'
        $null = New-Item -ItemType Directory -Path $Root -Force
        $Scenario = Join-Path $CaseHome 'scenario.json'
        $Runs = @()
        $Printed = @()
        foreach ($Run in $Case.Runs)
        {
            @{ Tenant = $Tenant; Subscriptions = @($Case.Subs | ForEach-Object { @{ Id = $_; Name = ('Name ' + $_) } }); FailIds = @($Run['FailIds'] | Where-Object { $_ }); NoRoleIds = @($Run['NoRoleIds'] | Where-Object { $_ }); DisabledIds = @($Run['DisabledIds'] | Where-Object { $_ }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
            $Called = Join-Path $CaseHome 'called.txt'
            Remove-Item -LiteralPath $Called -Force -ErrorAction SilentlyContinue
            $Zips = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_*.zip' | ForEach-Object { $_.FullName })
            $Extra = if ($Run['Args'] -eq 'PRINTED') { $Printed } else { @($Run['Args'] | Where-Object { $_ }) }
            $R = Invoke-RdaWrapperProcess -Tool $Tools[$Run.Tool] -CaseHome $CaseHome -Scenario $Scenario -Tenant $Tenant -Streams $Case.Streams -ExtraArguments $Extra
            # The command under 'Run this command to go on:', without the script and the tenant.
            $At = [array]::IndexOf([string[]]$R.Text, 'Run this command to go on:')
            $Command = if ($At -ge 0) { $R.Text[$At + 1].Trim() } else { '' }
            $Printed = @(($Command -replace '^\./Run-AllSubscriptions\.ps1 -TenantID \S+ ?', '') -split ' ' | Where-Object { $_ })
            $State = Get-ChildItem -LiteralPath $Root -Force -File -Filter '.resume-state-*.json' | Select-Object -First 1
            $Reports = @()
            foreach ($Zip in @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_*.zip' | Where-Object { $_.FullName -notin $Zips }))
            {
                $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip.FullName)
                try { $Reports += @($Archive.Entries | Where-Object { $_.Name -like 'ResourcesReport*.zip' } | ForEach-Object { $_.Name -replace '^ResourcesReport_\d{17}', '' -replace '\.zip$', '' } | Sort-Object) }
                finally { $Archive.Dispose() }
            }
            $Runs += [pscustomobject]@{
                ExitCode  = $R.ExitCode
                Text      = $R.Text
                CodeLines = @($R.Text | Where-Object { $_ -like 'Exit code*' })
                Why       = ($R.Text -join ' | ') + ' ' + $R.Error
                Command   = $Command
                Called    = @(if (Test-Path -LiteralPath $Called) { Get-Content -LiteralPath $Called | Sort-Object })
                State     = if ($State) { Get-Content -LiteralPath $State.FullName -Raw | ConvertFrom-Json } else { $null }
                StateText = if ($State) { Get-Content -LiteralPath $State.FullName -Raw } else { '' }
                Reports   = $Reports
            }
        }
        [pscustomobject]@{ Name = $Case.Name; Runs = $Runs }
    }

    $Two = 'sub-a', 'sub-b'
    $Three = 'sub-a', 'sub-b', 'sub-c'
    $Guids = '00000000-0000-0000-0000-00000000000a', '00000000-0000-0000-0000-00000000000b'
    $Cases = @(
        @{ Name = 'catch, 1'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'catch'; FailIds = $Two }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        # Several streams with one subscription to collect: the wrapper collects it itself.
        @{ Name = 'catch, 2'; Streams = 2; Subs = @('sub-a'); Runs = @(@{ Tool = 'catch'; FailIds = @('sub-a') }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'lost, 1'; Streams = 1; Subs = $Three; Runs = @(@{ Tool = 'lost' }, @{ Tool = 'plain'; Args = 'PRINTED' }) }
        @{ Name = 'lost, 2'; Streams = 2; Subs = $Three; Runs = @(@{ Tool = 'lost' }, @{ Tool = 'plain'; Args = 'PRINTED' }) }
        @{ Name = 'lost again'; Streams = 1; Subs = $Three; Runs = @(@{ Tool = 'lostlater' }, @{ Tool = 'lostlater'; Args = 'PRINTED' }, @{ Tool = 'lostlater'; Args = 'PRINTED' }, @{ Tool = 'plain'; Args = 'PRINTED' }) }
        @{ Name = 'flag, 1'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'flag'; FailIds = @('sub-a') }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'flag, 2'; Streams = 2; Subs = $Two; Runs = @(@{ Tool = 'flag'; FailIds = @('sub-a') }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'code, 1'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'code' }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'code, 2'; Streams = 2; Subs = $Two; Runs = @(@{ Tool = 'code' }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'zip, 1'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'zip' }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'zip, 2'; Streams = 2; Subs = $Two; Runs = @(@{ Tool = 'zip' }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'sort, a new run'; Streams = 1; Subs = $Three; Runs = @(@{ Tool = 'sort' }) }
        @{ Name = 'sort, a run that goes on'; Streams = 1; Subs = $Three; Runs = @(@{ Tool = 'plain'; FailIds = @('sub-c') }, @{ Tool = 'sort'; Args = @('-Resume') }, @{ Tool = 'plain'; Args = @('-Resume') }) }
        @{ Name = 'sort, the rest'; Streams = 1; Subs = $Three; Runs = @(@{ Tool = 'sortrest'; DisabledIds = @('sub-b') }) }
        @{ Name = 'all disabled'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'plain'; DisabledIds = $Two }) }
        @{ Name = 'one disabled'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'plain'; DisabledIds = @('sub-b') }) }
        @{ Name = 'one disabled, -IncludeDisabled'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'plain'; DisabledIds = @('sub-b'); Args = @('-IncludeDisabled') }) }
        @{ Name = 'one disabled, -SubscriptionID'; Streams = 1; Subs = $Guids; Runs = @(@{ Tool = 'plain'; DisabledIds = @($Guids[1]); Args = @('-SubscriptionID', $Guids[0]) }) }
        @{ Name = 'no role on any'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'plain'; NoRoleIds = $Two }) }
        @{ Name = 'no role on one'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'plain'; NoRoleIds = @('sub-b') }) }
        @{ Name = 'no role on the rest'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'plain'; FailIds = @('sub-b') }, @{ Tool = 'plain'; Args = @('-Resume'); NoRoleIds = @('sub-b') }) }
        @{ Name = 'no retry list'; Streams = 1; Subs = $Two; Runs = @(@{ Tool = 'plain' }, @{ Tool = 'plain'; Args = @('-ResumeFailedOnly') }) }
    )
    $CaseText = $script:OneCase.ToString()
    $Tools = $script:Tools; $Base = $script:TestBase; $Tenant = $script:Tenant; $Harness = Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1'
    $script:Results = @{}
    $Cases | ForEach-Object -ThrottleLimit 3 -Parallel { & ([scriptblock]::Create($using:CaseText)) $_ $using:Tools $using:Base $using:Tenant $using:Harness } | ForEach-Object { $script:Results[$_.Name] = $_.Runs }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A run that met an error it does not expect' -Skip:$IsWindows {
    It 'an error while a failed subscription is noted: it is named as failed, and the next run is whole (<_>)' -ForEach 'catch, 1', 'catch, 2' {
        $One, $Two = $script:Results[$_]
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.CodeLines | Should -Be @('Exit code 2: one or more subscriptions failed (see Subscriptions Failed); no consolidated zip was made.') -Because $One.Why
        $One.Text | Should -Contain ('Subscriptions Failed:    {0} ({1})' -f $One.Called.Count, (@($One.Called | ForEach-Object { 'Name ' + $_ }) -join ', ')) -Because $One.Why
        $One.Text | Should -Not -Contain 'Resume state cleared (clean run).'
        $Two.ExitCode | Should -Be 0 -Because $Two.Why
        $Two.Reports | Should -Be $One.Called -Because $Two.Why
    }

    It 'a subscription the run lost: named with exit code 2, and the printed command collects it (<_>)' -ForEach 'lost, 1', 'lost, 2' {
        $One, $Two = $script:Results[$_]
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.Reports | Should -Be @('sub-a', 'sub-b') -Because $One.Why
        $One.Text | Should -Contain 'Not Collected:           1 (Name sub-c) - this run has no report of them and no record of why (look for an error above)' -Because $One.Why
        $One.CodeLines | Should -Be @('Exit code 2: a subscription has no report and no record of why (see Not Collected); the resume state is kept.') -Because $One.Why
        $One.Command | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume' -f $script:Tenant)
        @($One.State.CompletedSubscriptionIds | Sort-Object) | Should -Be @('sub-a', 'sub-b') -Because $One.Why
        $Two.ExitCode | Should -Be 0 -Because $Two.Why
        $Two.Called | Should -Be @('sub-c') -Because $Two.Why
        $Two.Reports | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $Two.Why
    }

    It 'a subscription lost on three runs in a row: the printed command collects it past the retry limit' {
        $One, $Two, $Three, $Four = $script:Results['lost again']
        foreach ($Run in $One, $Two, $Three)
        {
            $Run.ExitCode | Should -Be 2 -Because $Run.Why
            $Run.Text | Should -Contain 'Not Collected:           1 (Name sub-c) - this run has no report of them and no record of why (look for an error above)' -Because $Run.Why
        }
        $Two.Command | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume' -f $script:Tenant)
        $Three.Command | Should -Be ('./Run-AllSubscriptions.ps1 -TenantID {0} -Resume -RetryLimitReached' -f $script:Tenant)
        $Four.ExitCode | Should -Be 0 -Because $Four.Why
        $Four.Called | Should -Be @('sub-c') -Because $Four.Why
        $Four.Reports | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $Four.Why
    }

    It 'an error where the run counts its failed subscriptions: exit code 2 in the text and the process (<_>)' -ForEach 'flag, 1', 'flag, 2' {
        $One, $Two = $script:Results[$_]
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.CodeLines | Should -Be @('Exit code 2: a subscription of this run is not complete (see the lines above); the resume state is kept.') -Because $One.Why
        $Two.ExitCode | Should -Be 0 -Because $Two.Why
        $Two.Called | Should -Be @('sub-a') -Because $Two.Why
        $Two.Reports | Should -Be @('sub-a', 'sub-b') -Because $Two.Why
    }

    It 'an error where the exit code is worked out: exit code 2 in the text and the process, and the state is kept (<_>)' -ForEach 'code, 1', 'code, 2' {
        $One, $Two = $script:Results[$_]
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.CodeLines | Should -Be @('Exit code 2: the exit code of this run could not be worked out (look for an error above); the resume state is kept.') -Because $One.Why
        $One.Reports | Should -Be @('sub-a', 'sub-b') -Because $One.Why
        $One.Text | Should -Not -Contain 'Resume state cleared (clean run).'
        $Two.ExitCode | Should -Be 0 -Because $Two.Why
        $Two.Called | Should -BeNullOrEmpty -Because $Two.Why
        $Two.Reports | Should -Be @('sub-a', 'sub-b') -Because $Two.Why
    }

    It 'an error at the consolidated zip: exit code 2, and the next -Resume run puts the reports into one (<_>)' -ForEach 'zip, 1', 'zip, 2' {
        $One, $Two = $script:Results[$_]
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.Reports | Should -BeNullOrEmpty -Because $One.Why
        $One.CodeLines | Should -Be @('Exit code 2: no consolidated zip was made (see the FAILED banner above).') -Because $One.Why
        $One.Text | Should -Contain 'This run has reports, but no consolidated zip was made of them (look for an error above).' -Because $One.Why
        $Two.ExitCode | Should -Be 0 -Because $Two.Why
        $Two.Called | Should -BeNullOrEmpty -Because $Two.Why
        $Two.Reports | Should -Be @('sub-a', 'sub-b') -Because $Two.Why
    }

    It 'an error where the subscriptions are sorted by state: exit code 1, nothing collected and no state written (<Name>)' -ForEach @(
        @{ Name = 'sort, a new run'; Sorted = 0 }
        @{ Name = 'sort, the rest'; Sorted = 2 }
    ) {
        $One = $script:Results[$Name][0]
        $One.ExitCode | Should -Be 1 -Because $One.Why
        $One.Text | Should -Contain ('ERROR: The list of subscriptions could not be sorted by state: 3 visible, {0} sorted. Look for an error above. Nothing was collected (exit 1).' -f $Sorted) -Because $One.Why
        $One.Called | Should -BeNullOrEmpty -Because $One.Why
        $One.StateText | Should -BeNullOrEmpty -Because $One.Why
    }

    It 'an error where the subscriptions are sorted by state, in a run that goes on: the resume state stays as it was, and the next run is whole' {
        $One, $Two, $Three = $script:Results['sort, a run that goes on']
        $One.ExitCode | Should -Be 2 -Because $One.Why
        $One.StateText | Should -Not -BeNullOrEmpty
        $Two.ExitCode | Should -Be 1 -Because $Two.Why
        $Two.Called | Should -BeNullOrEmpty -Because $Two.Why
        $Two.StateText | Should -BeExactly $One.StateText -Because $Two.Why
        $Three.ExitCode | Should -Be 0 -Because $Three.Why
        $Three.Called | Should -Be @('sub-c') -Because $Three.Why
        $Three.Reports | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because $Three.Why
    }
}

Describe 'A run that rightly collects less, or nothing' -Skip:$IsWindows {
    It 'subscriptions that are not enabled: <Name>' -ForEach @(
        @{ Name = 'all disabled'; Code = 0; Called = @() }
        @{ Name = 'one disabled'; Code = 0; Called = @('sub-a') }
        @{ Name = 'one disabled, -IncludeDisabled'; Code = 0; Called = @('sub-a', 'sub-b') }
        @{ Name = 'one disabled, -SubscriptionID'; Code = 0; Called = @('00000000-0000-0000-0000-00000000000a') }
    ) {
        $One = $script:Results[$Name][0]
        $One.ExitCode | Should -Be $Code -Because $One.Why
        $One.Called | Should -Be $Called -Because $One.Why
        @($One.Text | Where-Object { $_ -like '*could not be sorted by state*' }) | Should -BeNullOrEmpty
    }

    It 'no read role on any subscription: exit code 1' {
        $One = $script:Results['no role on any'][0]
        $One.ExitCode | Should -Be 1 -Because $One.Why
        $One.Called | Should -BeNullOrEmpty
    }

    It 'no read role on one: exit code 0, and the line counts it' {
        $One = $script:Results['no role on one'][0]
        $One.ExitCode | Should -Be 0 -Because $One.Why
        $One.CodeLines | Should -Be @('Exit code 0: completed; 1 subscription(s) skipped as not readable (listed above).') -Because $One.Why
        $One.Reports | Should -Be @('sub-a') -Because $One.Why
        $One.Text | Should -Not -Contain 'Run this command to go on:'
    }

    It 'no read role on what is left of the run: exit code 0 with the reports it has' {
        $One = $script:Results['no role on the rest'][1]
        $One.ExitCode | Should -Be 0 -Because $One.Why
        $One.Called | Should -BeNullOrEmpty -Because $One.Why
        $One.Reports | Should -Be @('sub-a') -Because $One.Why
    }

    It '-ResumeFailedOnly after a clean run: exit code 1, as there is no unfinished run' {
        $One, $Two = $script:Results['no retry list']
        $One.ExitCode | Should -Be 0 -Because $One.Why
        $One.CodeLines | Should -Be @('Exit code 0: clean run, no failures of any kind.') -Because $One.Why
        $Two.ExitCode | Should -Be 1 -Because $Two.Why
        $Two.Called | Should -BeNullOrEmpty -Because $Two.Why
    }
}
