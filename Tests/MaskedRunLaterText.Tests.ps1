# Requires -Modules Pester
# =============================================================================
# MaskedRunLaterText.Tests.ps1
#
# A text that a -Obfuscate run keeps and prints later (a collector's error, a
# usage gap, the reason of a failed subscription) shows tokens there too: at the
# end of the run, when the names of an earlier subscription's resources are no
# longer in the list the run works with, in the retry list, and in a run that
# goes on after a stop. What the run decides from such a text is the same as in a
# run without -Obfuscate. A run that goes on while its PrivateNames_*.csv file
# cannot be written shows tokens all the same, in each of its streams.
#
# The seam: the whole tool, Run-AllSubscriptions.ps1 with the real
# ResourceInventory.ps1, as its own pwsh process against stand-in Azure
# (Tests/Helpers/WholeRunHarness.ps1). The wrapper writes to C:\InventoryReports
# on Windows, so these tests do not run there. Made-up names and placeholder ids
# only.
#
# Run with:
#   Invoke-Pester ./Tests/MaskedRunLaterText.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('MaskedRunLaterText_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WholeRunHarness.ps1')
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    $script:Alder = '11111111-aaaa-bbbb-cccc-111111111111'
    $script:Birch = '22222222-aaaa-bbbb-cccc-222222222222'
    $script:Cedar = '33333333-aaaa-bbbb-cccc-333333333333'
    if (-not $IsWindows) { $script:Tool = New-RdaWholeRunTool -TestBase $script:TestBase }

    # One run in its own case folder: errors in the first and the second subscription, none in the third.
    function script:Invoke-Case
    {
        param([string]$Case, [string[]]$Arguments = @(), [int]$Streams = 1, [string[]]$KillOnceIds = @(), [string]$DirectText = '')
        $CaseHome = Join-Path $script:TestBase $Case
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $File = Join-Path $CaseHome 'scenario.json'
        $ScenarioJson = [pscustomobject]@{
            Tenant          = $script:Tenant
            Subscriptions   = @(
                [pscustomobject]@{ Id = $script:Alder; Name = 'Alder Retail'; Vm = 'kestrel-a-01'; Rg = 'rg-heron-a' }
                [pscustomobject]@{ Id = $script:Birch; Name = 'Birch Payroll'; Vm = 'kestrel-b-02'; Rg = 'rg-heron-b' }
                [pscustomobject]@{ Id = $script:Cedar; Name = 'Cedar Dev'; Vm = 'kestrel-c-03'; Rg = 'rg-heron-c' })
            CollectorFaults = [pscustomobject]@{ $script:Alder = 'Machine {1} is busy, and so is its group {2} ({0})' }
            UsageFaults     = [pscustomobject]@{ $script:Alder = 'The usage of machine kestrel-a-01 in rg-heron-a cannot be read' }
            StopFaults      = [pscustomobject]@{ $script:Birch = 'Machine {1} of group {2} gave no answer' }
            KillOnceIds     = @($KillOnceIds)
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $File -Value ([string]$ScenarioJson) -Encoding utf8
        $Run = if ($DirectText) { Invoke-RdaWholeDirectRun -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -ArgumentText $DirectText -TimeoutSeconds 240 } else { Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 240 -ExtraArguments $Arguments }
        $Root = Join-Path $CaseHome 'InventoryReports'
        $Run | Add-Member -NotePropertyName Root -NotePropertyValue $Root
        $Run | Add-Member -NotePropertyName StateFile -NotePropertyValue ([string]@(Get-ChildItem -LiteralPath $Root -Filter '.resume-state-*.json' -File -Force | Where-Object { $_.Name -notlike '*stream*' } | ForEach-Object FullName)[0])
        $Run | Add-Member -NotePropertyName Why -NotePropertyValue (([string[]]$Run.Text -join "`n") + "`n" + $Run.Error)
        return $Run
    }

    # Each line that holds a real value: of the screen, of every text file, and of every text in a report zip. The file names too.
    function script:Get-RealText
    {
        param([object]$Run)
        $Real = 'alder', 'birch', 'cedar', 'kestrel', 'heron', '11111111', '22222222', '33333333', $script:Tenant, 'operator@example.com', (Split-Path $Run.Root -Parent)
        $Sources = [System.Collections.Generic.List[object]]::new()
        $Sources.Add(@{ Name = 'screen'; Lines = @($Run.Text) + $Run.Error })
        foreach ($File in @(Get-ChildItem -LiteralPath $Run.Root -Recurse -File -Force))
        {
            if ($File.Name -notlike '.*') { $Sources.Add(@{ Name = 'file name'; Lines = @($File.FullName.Substring($Run.Root.Length)) }) }
            if ($File.Extension -in '.txt', '.log' -and $File.Name -notlike '.*') { $Sources.Add(@{ Name = $File.Name; Lines = @(Get-Content -LiteralPath $File.FullName) }) }
            if ($File.Extension -ne '.zip') { continue }
            $Zip = [System.IO.Compression.ZipFile]::OpenRead($File.FullName)
            try
            {
                foreach ($Entry in @($Zip.Entries | Where-Object { $_.FullName -match '\.(log|txt|html|json|csv)$' }))
                {
                    $Reader = [System.IO.StreamReader]::new($Entry.Open())
                    try { $Sources.Add(@{ Name = $File.Name + '!' + $Entry.FullName; Lines = $Reader.ReadToEnd() -split "`r?`n" }) } finally { $Reader.Dispose() }
                }
            }
            finally { $Zip.Dispose() }
        }
        foreach ($Source in $Sources) { foreach ($Line in $Source.Lines) { foreach ($Value in $Real) { if (([string]$Line).IndexOf($Value, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { '{0}: {1}' -f $Source.Name, $Line; break } } } }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A text a -Obfuscate run keeps for later' -Skip:$IsWindows {

    BeforeAll { Add-Type -AssemblyName System.IO.Compression.FileSystem }

    It 'shows tokens at the end of a run that was killed and of the run that goes on after it (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $First = script:Invoke-Case -Case ('killed-' + $Streams) -Streams $Streams -KillOnceIds $script:Cedar -Arguments @('-Obfuscate')
        $First.Ended | Should -BeTrue -Because $First.Why
        $First.ExitCode | Should -Not -Be 0 -Because $First.Why
        script:Get-RealText -Run $First | Should -BeNullOrEmpty
        # A run that was killed itself leaves its lock; its message says to remove it.
        Get-ChildItem -LiteralPath $First.Root -Filter '.run-lock-*.json' -File -Force | Remove-Item -Force
        $Second = script:Invoke-Case -Case ('killed-' + $Streams) -Streams $Streams -KillOnceIds $script:Cedar -Arguments @('-Obfuscate', '-Resume')
        $Second.Ended | Should -BeTrue -Because $Second.Why
        script:Get-RealText -Run $Second | Should -BeNullOrEmpty
        # The errors are named at the end, after the last subscription, each under the token its machine has in the names file.
        $Rows = @(Get-ChildItem -LiteralPath $Second.Root -Filter 'PrivateNames_*.csv' -File | ForEach-Object { Import-Csv -LiteralPath $_.FullName })
        $Lines = [string[]]$Second.Text
        $Last = [array]::FindLastIndex($Lines, [Predicate[string]] { param($Line) $Line -match 'Completed subscription: |ERROR processing |complete: \d+/' })
        $End = $Lines[$Last..($Lines.Count - 1)] -join "`n"
        foreach ($Name in 'kestrel-a-01', 'kestrel-b-02')
        {
            $Tokens = @($Rows | Where-Object Name -EQ $Name | ForEach-Object Token | Sort-Object -Unique)
            $Tokens.Count | Should -BeGreaterThan 0 -Because $Second.Why
            @($Tokens | Where-Object { $End.Contains($_) }).Count | Should -BeGreaterThan 0 -Because ("{0} is named at the end:`n{1}" -f $Name, $End)
        }
        # The reasons on the retry list are kept with tokens.
        $Reasons = @((Get-Content -LiteralPath $Second.StateFile -Raw | ConvertFrom-Json).FailedAttempts | ForEach-Object { [string]$_.Reason })
        $Reasons.Count | Should -BeGreaterThan 0
        $Reasons -join "`n" | Should -Not -Match 'kestrel|heron|alder|birch|cedar'
    }

    It 'decides the same as a run without -Obfuscate (<Streams> stream(s))' -ForEach @(@{ Streams = 1 }, @{ Streams = 2 }) {
        $Got = foreach ($Case in @{ Name = 'plain'; Arguments = @() }, @{ Name = 'masked'; Arguments = @('-Obfuscate') })
        {
            $Run = script:Invoke-Case -Case ('same-{0}-{1}' -f $Case.Name, $Streams) -Streams $Streams -Arguments $Case.Arguments
            $State = Get-Content -LiteralPath $Run.StateFile -Raw | ConvertFrom-Json
            [pscustomobject]@{
                Run  = $Run
                Text = (@('exit {0}' -f $Run.ExitCode) + @($State.FailedAttempts | Sort-Object -Property Id | ForEach-Object { 'retry {0} {1} {2}' -f $_.Id, $_.Attempts, ([string]$_.Reason -split ':')[0] }) + @($State.Completed | Sort-Object | ForEach-Object { 'done {0}' -f $_ })) -join "`n"
            }
        }
        $Got[0].Text | Should -Match ('retry ' + $script:Birch) -Because $Got[0].Run.Why
        $Got[0].Run.Why | Should -Match 'Machine kestrel-a-01 is busy'
        $Got[1].Text | Should -BeExactly $Got[0].Text -Because $Got[1].Run.Why
        script:Get-RealText -Run $Got[1].Run | Should -BeNullOrEmpty
    }

    It 'shows a reason an earlier run stored with its tokens, and hides one that was stored with real names' {
        $Run = script:Invoke-Case -Case 'stored' -Arguments @('-Obfuscate')
        # Past the retry limit, so the next run names the entry with its reason.
        $State = Get-Content -LiteralPath $Run.StateFile -Raw | ConvertFrom-Json
        @($State.FailedAttempts | Where-Object Id -EQ $script:Birch)[0].Attempts = 3
        $State | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Run.StateFile -Encoding utf8
        $Next = script:Invoke-Case -Case 'stored' -Arguments @('-Obfuscate', '-Resume')
        $Line = @([string[]]$Next.Text | Where-Object { $_ -match '^Not retried: .*last reason: ' })
        $Line.Count | Should -Be 1 -Because $Next.Why
        $Line[0] | Should -Match 'Machine (prod|nonprod)_[0-9a-f-]{36} of group (prod|nonprod)_[0-9a-f-]{36} gave no answer'
        script:Get-RealText -Run $Next | Should -BeNullOrEmpty
        # As a version that kept the text of Azure left it: real names, and no names file.
        $State = Get-Content -LiteralPath $Next.StateFile -Raw | ConvertFrom-Json
        @($State.FailedAttempts | Where-Object Id -EQ $script:Birch)[0].Reason = 'Machine kestrel-b-02 of group rg-heron-b gave no answer'
        $State | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Next.StateFile -Encoding utf8
        Get-ChildItem -LiteralPath $Next.Root -Filter 'PrivateNames_*.csv' -File | Remove-Item
        $Older = script:Invoke-Case -Case 'stored' -Arguments @('-Obfuscate', '-Resume')
        $Line = @([string[]]$Older.Text | Where-Object { $_ -match '^Not retried: .*last reason: ' })
        $Line.Count | Should -Be 1 -Because $Older.Why
        $Line[0] | Should -Match 'last reason: the reason is in the logs of the run that failed\.'
        script:Get-RealText -Run $Older | Should -BeNullOrEmpty
    }
}

Describe 'A direct -Obfuscate run of one subscription with a collector that fails' -Skip:$IsWindows {

    It 'names the machine and its group by the tokens of its report' {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Run = script:Invoke-Case -Case 'direct' -DirectText "-TenantID $($script:Tenant) -SubscriptionID $($script:Alder) -Obfuscate"
        $Run.ExitCode | Should -Be 5 -Because $Run.Why
        script:Get-RealText -Run $Run | Should -BeNullOrEmpty
        $Text = [string[]]$Run.Text -join "`n"
        $Text | Should -Match 'Machine ((?:prod|nonprod)_[0-9a-f-]{36}) is busy, and so is its group ((?:prod|nonprod)_[0-9a-f-]{36})'
        $null = $Text -match 'Machine ((?:prod|nonprod)_[0-9a-f-]{36}) is busy, and so is its group ((?:prod|nonprod)_[0-9a-f-]{36})'
        $Machine = $Matches[1]; $Group = $Matches[2]
        $Rows = @(Get-ChildItem -LiteralPath $Run.Root -Filter 'PrivateNames_*.csv' -File | ForEach-Object { Import-Csv -LiteralPath $_.FullName })
        @($Rows | Where-Object Token -EQ $Machine)[0].Name | Should -Be 'kestrel-a-01'
        @($Rows | Where-Object Token -EQ $Group)[0].Name | Should -Be 'rg-heron-a'
        $Dictionary = Get-Content -LiteralPath @(Get-ChildItem -LiteralPath $Run.Root -Recurse -Filter 'ObfuscationDictionary_*.json' -File)[0].FullName -Raw
        foreach ($Token in $Machine, $Group) { $Dictionary.Contains($Token) | Should -BeTrue -Because $Token }
    }
}

Describe 'A -Obfuscate run that goes on while its names file cannot be written' -Skip:$IsWindows {

    BeforeAll { Add-Type -AssemblyName System.IO.Compression.FileSystem }

    It 'shows tokens only, the same in each stream, and says why it cannot write it (<Kind>, <Streams> stream(s))' -ForEach @(
        @{ Kind = 'read-only'; Streams = 1 }
        @{ Kind = 'read-only'; Streams = 2 }
        @{ Kind = 'open in another program'; Streams = 2 }
        @{ Kind = 'locked by another program'; Streams = 2 }
        @{ Kind = 'a folder in its place'; Streams = 2 }
    ) {
        if ($Kind -eq 'read-only' -and (& id -u) -eq '0') { Set-ItResult -Skipped -Because 'this user can write a read-only file'; return }
        $Case = 'names-{0}-{1}' -f $Kind.Replace(' ', '-'), $Streams
        # Killed in its first subscription, so the next run has all three to collect.
        $First = script:Invoke-Case -Case $Case -KillOnceIds $script:Alder -Arguments @('-Obfuscate')
        Get-ChildItem -LiteralPath $First.Root -Filter '.run-lock-*.json' -File -Force | Remove-Item -Force
        $Path = @(Get-ChildItem -LiteralPath $First.Root -Filter 'PrivateNames_*.csv' -File)[0].FullName
        $Before = Get-Content -LiteralPath $Path -Raw
        $Held = $null
        try
        {
            switch ($Kind)
            {
                'read-only' { chmod 400 $Path }
                'open in another program' { $Held = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read) }
                'locked by another program' { $Held = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) }
                default { Remove-Item -LiteralPath $Path; New-Item -ItemType Directory -Path $Path | Out-Null }
            }
            $Second = script:Invoke-Case -Case $Case -Streams $Streams -KillOnceIds $script:Alder -Arguments @('-Obfuscate', '-Resume')
        }
        finally { if ($null -ne $Held) { $Held.Dispose() } }
        $Second.Ended | Should -BeTrue -Because $Second.Why
        script:Get-RealText -Run $Second | Should -BeNullOrEmpty
        # As a run whose file is well: every collector of the second subscription fails.
        $Second.ExitCode | Should -Be 2 -Because $Second.Why
        $Lines = [string[]]$Second.Text
        if ($Kind -eq 'a folder in its place') { @($Lines | Where-Object { $_ -match '^WARNING: the file with the real names of this run could not be made in ' }).Count | Should -Be 1 -Because $Second.Why }
        else
        {
            Get-Content -LiteralPath $Path -Raw | Should -BeExactly $Before
            @($Lines | Where-Object { $_ -match '^WARNING: the file with the real names cannot be written: .*\. The run goes on and shows tokens\. It tries again until its end: ' }).Count | Should -Be 1 -Because $Second.Why
            @($Lines | Where-Object { $_ -match '^WARNING: some tokens of this run lead back to no name: their real names could not be written to ' }).Count | Should -Be 1 -Because $Second.Why
        }
        # Each stream has the tokens of the run that started it: those of the file, when that could be read.
        $Tokens = @($Lines | ForEach-Object { if ($_ -match '^\s+\[Pass\] ((?:prod|nonprod)_[0-9a-f-]{36}) ') { $Matches[1] } } | Sort-Object -Unique)
        $Tokens.Count | Should -Be 3 -Because $Second.Why
        if ($Kind -in 'read-only', 'open in another program') { $Tokens | Should -Be @($Before | ConvertFrom-Csv | Where-Object Kind -EQ 'Subscription' | ForEach-Object Token | Sort-Object) }
        $Start = if ($Streams -gt 1) { '^\[stream-\d\] processing ' } else { '^Processing subscription: ' }
        foreach ($Token in $Tokens) { @($Lines | Where-Object { $_ -match $Start -and $_.Contains($Token) }).Count | Should -Be 1 -Because $Second.Why }
    }
}

Describe 'The names of the subscriptions a run has finished' {

    BeforeAll {
        $script:RepoRoot = Split-Path $PSScriptRoot -Parent
        . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        . (Join-Path $script:RepoRoot 'Functions/MaskedScreen.Functions.ps1')
        Initialize-RdaMaskedScreenType
        function script:New-ListOf
        {
            param([string]$Sub, [string]$Name, [string]$Token)
            $List = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $List["/subscriptions/$Sub/resourcegroups/rg-heron/providers/microsoft.compute/virtualmachines/$Name"] = $Token
            return , $List
        }
    }

    It 'are masked in a later line when a line of the run named them, with the same token' {
        $Screen = [RdaMaskedScreen.ScreenV1]::new('/home/ola', [string[]]@(), [string[]]@('machine', 'busy'), [string[]]@(), [string[]]@())
        $Screen.SetResources((script:New-ListOf -Sub $script:Alder -Name 'kestrel-a-01' -Token 'prod_11110000-0000-4000-8000-000000000001'), @{ 'rg-heron' = 'prod_11110000-0000-4000-8000-000000000002' })
        $Screen.Protect('Machine kestrel-a-01 is busy') | Should -BeExactly 'Machine prod_11110000-0000-4000-8000-000000000001 is busy'
        $Screen.SetResources((script:New-ListOf -Sub $script:Birch -Name 'kestrel-b-02' -Token 'prod_22220000-0000-4000-8000-000000000001'), @{ 'rg-heron' = 'prod_22220000-0000-4000-8000-000000000002' })
        $Screen.Protect('Machine kestrel-a-01 is busy, see kestrel-a-01-nic') | Should -BeExactly 'Machine prod_11110000-0000-4000-8000-000000000001 is busy, see prod_11110000-0000-4000-8000-000000000001-nic'
        # A name of the list the run works with now comes first.
        $Screen.Protect('group rg-heron') | Should -BeExactly 'group prod_22220000-0000-4000-8000-000000000002'
    }
}

Describe 'Clear-RdaStoredReason' {

    BeforeAll { . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/MaskedScreen.Functions.ps1') }

    It 'keeps the entries and their counts, and an entry without a reason as it is' {
        $Entries = @([pscustomobject]@{ Id = 'a'; Attempts = 2; Reason = 'Machine kestrel-a-01' }, [pscustomobject]@{ Id = 'b' }, $null, [pscustomobject]@{ Id = 'c'; Reason = '' })
        Clear-RdaStoredReason -Entries $Entries
        $Entries[0].Reason | Should -BeExactly 'the reason is in the logs of the run that failed'
        $Entries[0].Attempts | Should -Be 2
        $Entries[1].PSObject.Properties['Reason'] | Should -BeNullOrEmpty
        $Entries[3].Reason | Should -BeExactly ''
        { Clear-RdaStoredReason -Entries $null } | Should -Not -Throw
    }

    It 'knows whether a run wrote its names file' {
        $Root = Join-Path $script:TestBase 'names'
        New-Item -ItemType Directory -Path $Root | Out-Null
        Test-RdaPrivateName -InventoryRoot $Root -RunId '3f9a1c2e-0000-4000-8000-000000000000' | Should -BeFalse
        Set-Content -LiteralPath (Join-Path $Root 'PrivateNames_3f9a1c2e.csv') -Value ''
        Test-RdaPrivateName -InventoryRoot $Root -RunId '3F9A1C2E-0000-4000-8000-000000000000' | Should -BeTrue
        foreach ($Other in '', $null, 'abc', '4f9a1c2e-0000-4000-8000-000000000000') { Test-RdaPrivateName -InventoryRoot $Root -RunId $Other | Should -BeFalse }
    }
}
