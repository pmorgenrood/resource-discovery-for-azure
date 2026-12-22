# Requires -Modules Pester
# =============================================================================
# ResumeStateSaveExit.Tests.ps1
#
# The exit code and the last lines of a run in which a save of the resume state
# failed and no later save worked. Such a run never ends with exit code 0, with
# any switch, whether or not a resume state file is there when it ends:
#   - with the file there and kept, the FAILED (resume state not saved) banner
#     prints and the exit line names it;
#   - with no file there (the run read the per-stream state files of an
#     unfinished parallel run and could not write the file), or with a file the
#     run clears at its end, no banner prints: the exit line names the WARNING
#     of the failed save and says what the consolidated zip holds, and no line
#     of the run says "clean run";
#   - with the consolidated zip lost while the run summary is added to it, the
#     state is kept and the exit line says nothing of what a zip holds.
# The cause here is a folder with content where the save puts its temporary
# file; the WARNING of the failed save names it with the command that removes
# it. Each case runs on with the folder still there, then removes the folder
# with the command the run printed, typed to the letter, and runs again: the
# next runs end as they did before.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1).
# This file adds three keys to the stand-in collector of its own tool copy:
# FailIds (the collection of these subscriptions throws), BlockIds (from the
# collection of these subscriptions on, that folder is there) and
# OtherRunFileIds (while these subscriptions are collected, another run writes a
# per-stream state file of its own). A copy of the tool's stand-in modules
# holds the lost-zip seam of Tests/ParallelResume.Tests.ps1: its Az.Accounts
# defines a global Add-Type that, called from Add-ItemsToZipArchive while the
# scenario says LoseZipOnFold, removes the zip and fails, as on a full disk.
# The two warnings of
# Invoke-FoldedStreamStateCleanup and the lines of Write-NotCollectedSummary
# are also read from a direct call, and the offline mask reads the log of the
# zips these runs build (ConvertFrom-RdaRunSummaryText).
#
# Run with:
#   Invoke-Pester ./Tests/ResumeStateSaveExit.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('ResumeStateSaveExit_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    # Made-up subscription ids in the form Azure gives them, by letter.
    $script:IdOf = @{}
    $script:LetterOf = @{}
    foreach ($Letter in 'A', 'B', 'C', 'D', 'E', 'F')
    {
        $L = $Letter.ToLowerInvariant()
        $script:IdOf[$Letter] = ('{0}{0}{0}{0}{0}{0}{0}{0}-0000-4000-8000-00000000000{0}' -f $L)
        $script:LetterOf[$script:IdOf[$Letter]] = $Letter
    }
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    $script:Banner = '============== FAILED (resume state not saved) =============='
    $script:BannerLine = 'Exit code 2: the resume state could not be saved (see the FAILED banner above).'
    $script:KeptLine = 'Exit code 2: a per-stream resume state file is kept (named above).'
    # The exit line of such a run when no banner prints, by what its consolidated zip holds.
    $script:SaveOwn = 'Exit code 2: a save of the resume state failed in this run and no later save worked (see the WARNING above); the consolidated zip holds the reports this run collected.'
    $script:SaveCarried = 'Exit code 2: a save of the resume state failed in this run and no later save worked (see the WARNING above); this run collected no subscription, and the consolidated zip holds only reports carried from an earlier run.'
    $script:SaveBoth = 'Exit code 2: a save of the resume state failed in this run and no later save worked (see the WARNING above); the consolidated zip holds the reports this run collected and reports carried from an earlier run.'
    $script:EarlyLine = 'Exit code 2: a save of the resume state failed in this run and no later save worked (see the WARNING above); this mode builds no consolidated zip.'
    $script:SaveNoZip = 'Exit code 2: a save of the resume state failed in this run and no later save worked (see the WARNING above).'
    $script:LostZip = 'ERROR: The consolidated zip was lost while the run summary was added to it: the zip is not on disk.'
    $script:CleanLine = 'Exit code 0: clean run, no failures of any kind.'
    $script:Cleared = 'Resume state cleared (clean run).'
    $script:ClearedNotClean = 'Resume state cleared, but not a clean run: a save of the resume state failed in this run (see the WARNING above).'
    # {0}: the resume state file's name; {1}: the per-stream state files' names.
    $script:KeptReadAgain = 'WARNING: The resume state file {0} could not be written or read back with every record of the per-stream state files this run read at startup, so they are kept and a later -Resume reads them again: {1}'
    $script:KeptNotRead = 'WARNING: The resume state file {0} could not be written or read back with every record of the per-stream state files this run read at startup, so they are kept: {1}. The resume state file does not hold this run''s id. When an earlier run''s resume state file is there, a later run that continues that run does not use them and moves them aside, so it may not see what this run completed or failed. Once the file can be written, start the next run with -Fresh.'

    function script:New-CaseHome
    {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        return $CaseHome
    }

    # A folder with content where every save of the resume state puts its temporary file: no save can work.
    function script:New-SaveBlock([string]$CaseHome)
    {
        $Folder = (Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant) + '.tmp'
        New-Item -ItemType Directory -Path $Folder -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $Folder 'keep.txt') -Value 'x' -Encoding utf8
        return $Folder
    }

    # Takes the command a run printed in its WARNING about that folder, to the letter, and runs it.
    function script:Remove-ByPrintedCommand($Run, [string]$Folder)
    {
        $Lead = ('WARNING: {0} is a folder with content, so no write of the resume state can succeed while it is there. Check what it holds, then remove it: ' -f $Folder)
        $Said = @($Run.Text | Where-Object { $_.StartsWith($Lead, [System.StringComparison]::Ordinal) } | Select-Object -Unique)
        $Said.Count | Should -Be 1 -Because $Run.Why
        $Command = $Said[0].Substring($Lead.Length)
        $Command | Should -Be ("Remove-Item -LiteralPath '{0}' -Recurse -Force" -f $Folder)
        & ([scriptblock]::Create($Command))
        Test-Path -LiteralPath $Folder | Should -BeFalse -Because 'the printed command removes the folder'
    }

    # The lines of a run that say "clean run", apart from the one that says it is not one.
    function script:Get-CleanWords($Run)
    {
        @($Run.Text | Where-Object { $_ -match 'clean run' -and $_ -ne $script:ClearedNotClean })
    }

    # The warning of a run about the per-stream state files it read at its start and keeps.
    function script:Get-KeptWarning($Run)
    {
        @($Run.Text | Where-Object { $_ -like 'WARNING: The resume state file * could not be written or read back with every record of the per-stream state files this run read at startup*' })
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A run in which a save of the resume state failed and no later save worked' -Skip:$IsWindows {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        # Three keys for the stand-in collector of this file's tool: FailIds, BlockIds and OtherRunFileIds. The
        # scenario file names the folder and the file of the last two (SaveBlockFolder, OtherRunFile).
        $Inner = Join-Path (Split-Path -Parent $script:Tool.Wrapper) 'ResourceInventory.ps1'
        $Body = Get-Content -LiteralPath $Inner -Raw
        $Mark = '# One bounded call that never answers is given up and left behind in this process,'
        if ($Body.IndexOf($Mark, [System.StringComparison]::Ordinal) -lt 0) { throw 'The stand-in collector does not hold the line the keys of this file go before.' }
        $Keys = @(
            "if (@(`$Scenario.FailIds) -contains `$SubscriptionID) { throw 'stand-in: the collection failed' }"
            "if (@(`$Scenario.BlockIds) -contains `$SubscriptionID) { `$null = New-Item -ItemType Directory -Path `$Scenario.SaveBlockFolder -Force; Set-Content -LiteralPath (Join-Path `$Scenario.SaveBlockFolder 'keep.txt') -Value 'x' -Encoding utf8 }"
            "if (@(`$Scenario.OtherRunFileIds) -contains `$SubscriptionID) { Set-Content -LiteralPath `$Scenario.OtherRunFile -Value ('{{`"Tenant`":`"{0}`",`"StreamId`":`"7`",`"RunId`":`"another-run`",`"Completed`":[],`"FailedAttempts`":[]}}' -f `$TenantID) -Encoding utf8 }"
        ) -join "`n"
        Set-Content -LiteralPath $Inner -Value $Body.Replace($Mark, ($Keys + "`n" + $Mark)) -Encoding utf8
        $script:StateLeaf = Split-Path -Leaf (Get-ResumeStatePath -InventoryRoot (Join-Path $script:TestBase 'InventoryReports') -Tenant $script:Tenant)
        $script:StreamLeaves = @(0, 1 | ForEach-Object { $script:StateLeaf -replace '\.json$', ('-stream-{0}.json' -f $_) })
        # The per-stream state file another run writes (OtherRunFileIds).
        $script:OtherLeaf = $script:StateLeaf -replace '\.json$', '-stream-7.json'
        # The same tool with the lost-zip seam (see the head of this file), for the runs that ask for it.
        $LoseZipModules = Join-Path $script:TestBase 'lose-zip-modules'
        Copy-Item -LiteralPath $script:Tool.Modules -Destination $LoseZipModules -Recurse -Force
        $LoseZip = @'

function global:Add-Type
{
    [CmdletBinding()]
    param([string[]]$AssemblyName, [string]$TypeDefinition, [string]$Namespace, [string]$Name, [string[]]$MemberDefinition, [string[]]$UsingNamespace, [string[]]$Path, [string[]]$LiteralPath, [string]$Language, [string[]]$ReferencedAssemblies, [switch]$PassThru, [switch]$IgnoreWarnings)
    $Caller = @(Get-PSCallStack)[1]
    if ($Caller.FunctionName -eq 'Add-ItemsToZipArchive' -and (Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json).LoseZipOnFold)
    {
        Remove-Item -LiteralPath ([string]$Caller.GetFrameVariables()['ZipPath'].Value) -Force
        throw 'stand-in: No space left on device'
    }
    Microsoft.PowerShell.Utility\Add-Type @PSBoundParameters
}
'@
        Add-Content -LiteralPath (Join-Path $LoseZipModules 'Az.Accounts/99.0.0/Az.Accounts.psm1') -Value $LoseZip -Encoding utf8
        $script:LoseZipTool = [pscustomobject]@{ Wrapper = $script:Tool.Wrapper; Modules = $LoseZipModules; Bin = $script:Tool.Bin }

        # One run of the wrapper in $CaseHome. Returns its exit code and lines, the subscriptions it collected, the
        # subscriptions whose report its new consolidated zip holds, the exit code lines of RunSummary.log in that
        # zip, whether a resume state file is there after it, and the names of the per-stream state files left.
        # -LoseZip: the consolidated zip is lost while the run summary is added to it (the lost-zip seam).
        function script:Invoke-Step
        {
            param([string]$CaseHome, [string[]]$Names = @('A', 'B', 'C', 'D'), [hashtable]$Scenario = @{}, [int]$Streams = 2, [string[]]$ExtraArguments = @(), [switch]$LoseZip)
            $Root = Join-Path $CaseHome 'InventoryReports'
            $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
            $Body = @{
                Tenant          = $script:Tenant
                Subscriptions   = @($Names | ForEach-Object { [pscustomobject]@{ Id = $script:IdOf[$_]; Name = ('Sub ' + $_) } })
                SaveBlockFolder = (Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant) + '.tmp'
                OtherRunFile    = Join-Path $Root $script:OtherLeaf
            }
            foreach ($Key in $Scenario.Keys) { $Body[$Key] = @($Scenario[$Key] | ForEach-Object { $script:IdOf[[string]$_] }) }
            if ($LoseZip) { $Body['LoseZipOnFold'] = $true }
            Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
            $CalledFile = Join-Path $CaseHome 'called.txt'
            $CalledBefore = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile }).Count
            $OuterBefore = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
            $Run = Invoke-RdaWrapperProcess -Tool $(if ($LoseZip) { $script:LoseZipTool } else { $script:Tool }) -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 240 -ExtraArguments $ExtraArguments
            if (-not $Run.Ended) { throw 'The wrapper run did not end within 240 seconds.' }
            $Text = @($Run.Text | ForEach-Object { [string]$_ })
            $CalledNow = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile })
            $NewOuter = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | Where-Object { $OuterBefore -notcontains $_.FullName })
            $Reports = @()
            $Log = @()
            foreach ($Outer in $NewOuter)
            {
                $Zip = [System.IO.Compression.ZipFile]::OpenRead($Outer.FullName)
                try
                {
                    foreach ($Name in @($Zip.Entries | ForEach-Object { $_.FullName } | Where-Object { $_ -like 'ResourcesReport_*.zip' }))
                    {
                        $Id = @($script:LetterOf.Keys | Where-Object { $Name.EndsWith($_ + '.zip', [System.StringComparison]::Ordinal) })[0]
                        $Reports += $(if ($Id) { $script:LetterOf[$Id] } else { $Name })
                    }
                    $Entry = $Zip.GetEntry('RunSummary.log')
                    if ($null -ne $Entry)
                    {
                        $Reader = [System.IO.StreamReader]::new($Entry.Open())
                        try { $Log = @($Reader.ReadToEnd().TrimStart([char]0xFEFF) -split "`r?`n") } finally { $Reader.Dispose() }
                    }
                }
                finally { $Zip.Dispose() }
            }
            # The exit code lines of the log: the indented lines under 'Exit code:'.
            $At = [array]::IndexOf([string[]]$Log, 'Exit code:')
            $LogExit = @(if ($At -ge 0) { for ($i = $At + 1; $i -lt $Log.Count -and $Log[$i].StartsWith('  ', [System.StringComparison]::Ordinal); $i++) { $Log[$i].Trim() } })
            [pscustomobject]@{
                ExitCode    = $Run.ExitCode
                Text        = $Text
                Why         = ($Text -join "`n") + "`n" + [string]$Run.Error
                ExitLines   = @($Text | Where-Object { $_ -cmatch '^Exit code' })
                Collected   = @($CalledNow | Select-Object -Skip $CalledBefore | ForEach-Object { $script:LetterOf[[string]$_] } | Sort-Object)
                Zips        = $NewOuter.Count
                Reports     = @($Reports | Sort-Object)
                Log         = $Log
                LogExit     = $LogExit
                StateKept   = (Test-Path -LiteralPath (Get-ResumeStatePath -InventoryRoot $Root -Tenant $script:Tenant) -PathType Leaf)
                StreamFiles = @(Get-ChildItem -LiteralPath $Root -File -Force -Filter '.resume-state-*-stream-*.json' -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object)
            }
        }
    }

    It 'ends with exit code 2 on every run with two streams while a folder that appears after the first run blocks the save, and with exit code 0 again once the printed command has removed it' {
        $CaseHome = script:New-CaseHome
        # Run 1: Sub C and Sub D fail, so the resume state is kept with both on the retry list.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Scenario @{ FailIds = @('C', 'D') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.StateKept | Should -BeTrue -Because $R1.Why
        $Folder = script:New-SaveBlock $CaseHome

        # Run 2 collects both. Its end-of-run merge cannot save, and the file of run 1 is still there and kept:
        # the banner prints, and the exit line names it.
        $R2 = script:Invoke-Step -CaseHome $CaseHome
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Collected | Should -Be @('C', 'D') -Because $R2.Why
        $R2.Text | Should -Contain $script:Banner -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:BannerLine, $script:KeptLine) -Because $R2.Why
        $R2.StateKept | Should -BeTrue
        $R2.StreamFiles | Should -Be $script:StreamLeaves

        # Run 3 has nothing left to collect: it carries the four reports and clears the state it could not save.
        # No banner prints, so the exit line names the warning, on the console and in the log of the zip.
        $R3 = script:Invoke-Step -CaseHome $CaseHome
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.Collected | Should -BeNullOrEmpty -Because $R3.Why
        $R3.Reports | Should -Be @('A', 'B', 'C', 'D') -Because $R3.Why
        $R3.Text | Should -Not -Contain $script:Banner -Because 'the resume state file is gone by then'
        $R3.ExitLines | Should -Be @($script:SaveCarried) -Because $R3.Why
        $R3.LogExit | Should -Be @($script:SaveCarried) -Because 'the log in the zip holds the lines the console ends with'
        $R3.Text | Should -Contain $script:ClearedNotClean -Because $R3.Why
        @(script:Get-CleanWords $R3) | Should -BeNullOrEmpty -Because 'a run that ends 2 for a failed save does not call itself clean'
        $R3.StateKept | Should -BeFalse
        $R3.StreamFiles | Should -BeNullOrEmpty

        # Run 4 is a new run: it collects all four, cannot save, and keeps its per-stream files. No state file.
        $R4 = script:Invoke-Step -CaseHome $CaseHome
        $R4.ExitCode | Should -Be 2 -Because $R4.Why
        $R4.Collected | Should -Be @('A', 'B', 'C', 'D') -Because $R4.Why
        $R4.ExitLines | Should -Be @($script:SaveOwn, $script:KeptLine) -Because $R4.Why
        $R4.StateKept | Should -BeFalse
        $R4.StreamFiles | Should -Be $script:StreamLeaves

        # Runs 5 and 6 continue it from those files: they cannot save, collect nothing, carry the four reports
        # into a new zip and keep the files. Each ends with exit code 2 and says what its zip holds.
        $Last = $null
        foreach ($Round in 5, 6)
        {
            $Last = script:Invoke-Step -CaseHome $CaseHome
            $Last.ExitCode | Should -Be 2 -Because ('run {0}: {1}' -f $Round, $Last.Why)
            $Last.Collected | Should -BeNullOrEmpty -Because $Last.Why
            $Last.Reports | Should -Be @('A', 'B', 'C', 'D') -Because $Last.Why
            $Last.ExitLines | Should -Be @($script:SaveCarried) -Because $Last.Why
            $Last.LogExit | Should -Be @($script:SaveCarried) -Because $Last.Why
            @(script:Get-CleanWords $Last) | Should -BeNullOrEmpty -Because $Last.Why
            $Last.Text | Should -Not -Contain $script:Banner -Because 'no resume state file is there'
            # The next run does read the kept files, and the warning says so.
            @(script:Get-KeptWarning $Last) | Should -Be @(($script:KeptReadAgain -f $script:StateLeaf, ($script:StreamLeaves -join ', '))) -Because $Last.Why
            $Last.StateKept | Should -BeFalse
            $Last.StreamFiles | Should -Be $script:StreamLeaves
        }

        # The folder removed by the command the last run printed: the next run saves, carries the reports,
        # clears the state and ends clean, and the run after it is a new run that ends clean.
        script:Remove-ByPrintedCommand $Last $Folder
        $R7 = script:Invoke-Step -CaseHome $CaseHome
        $R7.ExitCode | Should -Be 0 -Because $R7.Why
        $R7.Collected | Should -BeNullOrEmpty -Because $R7.Why
        $R7.Reports | Should -Be @('A', 'B', 'C', 'D') -Because $R7.Why
        $R7.Text | Should -Contain $script:Cleared -Because $R7.Why
        $R7.ExitLines | Should -Be @($script:CleanLine) -Because $R7.Why
        $R7.StateKept | Should -BeFalse
        $R7.StreamFiles | Should -BeNullOrEmpty
        $R8 = script:Invoke-Step -CaseHome $CaseHome
        $R8.ExitCode | Should -Be 0 -Because $R8.Why
        $R8.Collected | Should -Be @('A', 'B', 'C', 'D') -Because $R8.Why
        $R8.ExitLines | Should -Be @($script:CleanLine) -Because $R8.Why
    }

    It 'a run with one stream whose last save fails clears the state, moves aside the per-stream state file another run wrote while it ran, and ends with exit code 2 without calling itself clean' {
        $CaseHome = script:New-CaseHome
        $Three = @('A', 'B', 'C')
        $Folder = (Get-ResumeStatePath -InventoryRoot (Join-Path $CaseHome 'InventoryReports') -Tenant $script:Tenant) + '.tmp'
        # Run 1 collects three, one after another. Another run writes its per-stream state file while Sub B is
        # collected. The folder appears while Sub C, the last one, is collected: the save of its result fails,
        # and no save follows. Nothing else went wrong, so the run clears the state it could not save, and
        # handles the files of the state as at a clean end: the file of the other run is moved aside, whole.
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Three -Streams 1 -Scenario @{ OtherRunFileIds = @('B'); BlockIds = @('C') }
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.Collected | Should -Be $Three -Because $R1.Why
        $R1.Reports | Should -Be $Three -Because $R1.Why
        $R1.Text | Should -Contain $script:ClearedNotClean -Because $R1.Why
        @(script:Get-CleanWords $R1) | Should -BeNullOrEmpty -Because 'a run that ends 2 for a failed save does not call itself clean'
        # The file of the other run is renamed in place to <name>.other-run-<UTC time>, and the run says so.
        $Aside = @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -File -Force | Where-Object { $_.Name -like ($script:OtherLeaf + '.other-run-*') })
        $Aside.Count | Should -Be 1 -Because $R1.Why
        $Aside[0].Name | Should -Match ('^' + [regex]::Escape($script:OtherLeaf) + '\.other-run-\d{8}-\d{6}(-\d+)?$')
        (Get-Content -LiteralPath $Aside[0].FullName -Raw | ConvertFrom-Json).RunId | Should -Be 'another-run' -Because 'the file is the other run''s, kept as that run wrote it'
        $R1.Text | Should -Contain 'Per-stream state files of another run were in this folder. This run does not use them: not their completed subscriptions, not their reports and not their retry counts.' -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like '* was moved aside to *' }) | Should -Be @(('  {0} was moved aside to {1}, kept for inspection; no run reads it again.' -f $script:OtherLeaf, $Aside[0].Name)) -Because $R1.Why
        @($R1.Text | Where-Object { $_ -like 'The per-stream state files * were written by another run*' }) | Should -BeNullOrEmpty -Because $R1.Why
        $R1.Text | Should -Not -Contain $script:Banner -Because 'the resume state file is gone by then'
        $R1.ExitLines | Should -Be @($script:SaveOwn) -Because $R1.Why
        $R1.LogExit | Should -Be @($script:SaveOwn) -Because 'the log in the zip holds the lines the console ends with'
        $R1.StateKept | Should -BeFalse
        $R1.StreamFiles | Should -BeNullOrEmpty

        # Run 2, with the folder still there, is a new run with one stream. It cannot save the record it writes
        # ahead of the first collection, so it collects nothing and stops with exit code 2.
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Three -Streams 1
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Collected | Should -BeNullOrEmpty -Because $R2.Why
        $R2.Zips | Should -Be 0 -Because $R2.Why
        @(script:Get-CleanWords $R2) | Should -BeNullOrEmpty -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'ERROR: The resume state file * could not be saved with one more failed run of Sub A before collecting it, so it is not collected and the run stops here (exit 2).*' }).Count | Should -Be 1 -Because $R2.Why

        # The folder removed by the command that run printed: the next run collects all three and ends clean.
        script:Remove-ByPrintedCommand $R2 $Folder
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names $Three -Streams 1
        $R3.ExitCode | Should -Be 0 -Because $R3.Why
        $R3.Collected | Should -Be $Three -Because $R3.Why
        $R3.Text | Should -Contain $script:Cleared -Because $R3.Why
        $R3.ExitLines | Should -Be @($script:CleanLine) -Because $R3.Why
        $R3.StateKept | Should -BeFalse
    }

    It 'ends with exit code 2 on every run when the folder is there from the first run (<Case>), and with exit code 0 once the printed command has removed it' -ForEach @(
        @{ Case = 'no switch'; Extra = @() }
        @{ Case = '-Resume'; Extra = @('-Resume') }
    ) {
        $CaseHome = script:New-CaseHome
        $Folder = script:New-SaveBlock $CaseHome
        # Run 1 is a new run with two streams: it collects all four and cannot save; its per-stream files stay.
        $R1 = script:Invoke-Step -CaseHome $CaseHome
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.Collected | Should -Be @('A', 'B', 'C', 'D') -Because $R1.Why
        $R1.ExitLines | Should -Be @($script:SaveOwn, $script:KeptLine) -Because $R1.Why
        $R1.StateKept | Should -BeFalse
        $R1.StreamFiles | Should -Be $script:StreamLeaves
        # Runs 2 and 3 continue it from those files and have nothing left to collect.
        $Last = $null
        foreach ($Round in 2, 3)
        {
            $Last = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Extra
            $Last.ExitCode | Should -Be 2 -Because ('run {0}: {1}' -f $Round, $Last.Why)
            $Last.Collected | Should -BeNullOrEmpty -Because $Last.Why
            $Last.Reports | Should -Be @('A', 'B', 'C', 'D') -Because $Last.Why
            $Last.ExitLines | Should -Be @($script:SaveCarried) -Because $Last.Why
            $Last.LogExit | Should -Be @($script:SaveCarried) -Because $Last.Why
            @(script:Get-CleanWords $Last) | Should -BeNullOrEmpty -Because $Last.Why
            @(script:Get-KeptWarning $Last) | Should -Be @(($script:KeptReadAgain -f $script:StateLeaf, ($script:StreamLeaves -join ', '))) -Because $Last.Why
            $Last.StateKept | Should -BeFalse
            $Last.StreamFiles | Should -Be $script:StreamLeaves
        }
        script:Remove-ByPrintedCommand $Last $Folder
        $R4 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments $Extra
        $R4.ExitCode | Should -Be 0 -Because $R4.Why
        $R4.Collected | Should -BeNullOrEmpty -Because $R4.Why
        $R4.Reports | Should -Be @('A', 'B', 'C', 'D') -Because $R4.Why
        $R4.Text | Should -Contain $script:Cleared -Because $R4.Why
        $R4.ExitLines | Should -Be @($script:CleanLine) -Because $R4.Why
        $R4.StateKept | Should -BeFalse
        $R4.StreamFiles | Should -BeNullOrEmpty
    }

    It 'says that the zip holds the reports this run collected and carried reports when it holds both, and the offline mask reads the log of each such zip' {
        $CaseHome = script:New-CaseHome
        $null = script:New-SaveBlock $CaseHome
        # Run 1 collects four with two streams and cannot save. No resume state file.
        $R1 = script:Invoke-Step -CaseHome $CaseHome
        $R1.ExitLines | Should -Be @($script:SaveOwn, $script:KeptLine) -Because $R1.Why
        # Run 2: the listing shows two more. The run continues from the kept files, collects the two with two
        # streams, carries the four, and cannot save.
        $Six = @('A', 'B', 'C', 'D', 'E', 'F')
        $R2 = script:Invoke-Step -CaseHome $CaseHome -Names $Six
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Collected | Should -Be @('E', 'F') -Because $R2.Why
        $R2.Reports | Should -Be $Six -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:SaveBoth, $script:KeptLine) -Because $R2.Why
        $R2.LogExit | Should -Be @($script:SaveBoth, $script:KeptLine) -Because ($R2.Log -join "`n")
        # Run 3 has nothing left to collect: its zip holds carried reports only.
        $R3 = script:Invoke-Step -CaseHome $CaseHome -Names $Six
        $R3.ExitCode | Should -Be 2 -Because $R3.Why
        $R3.ExitLines | Should -Be @($script:SaveCarried) -Because $R3.Why
        # The offline mask takes each of these lines for a line a run writes.
        foreach ($Run in $R1, $R2, $R3) { { ConvertFrom-RdaRunSummaryText -Lines $Run.Log } | Should -Not -Throw }
    }

    It 'a -ResumeFailedOnly run in that state ends with exit code 2, names the subscription no run has reached, and prints no line about a resume state file that is not there' {
        $CaseHome = script:New-CaseHome
        $Folder = script:New-SaveBlock $CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.StateKept | Should -BeFalse
        # The listing now shows a fifth subscription, Sub E, that no run has reached. Twice: nothing changes.
        $Five = @('A', 'B', 'C', 'D', 'E')
        $Last = $null
        foreach ($Round in 2, 3)
        {
            $Last = script:Invoke-Step -CaseHome $CaseHome -Names $Five -ExtraArguments '-ResumeFailedOnly'
            $Last.ExitCode | Should -Be 2 -Because ('run {0}: {1}' -f $Round, $Last.Why)
            $Last.Collected | Should -BeNullOrEmpty -Because $Last.Why
            $Last.Zips | Should -Be 0 -Because 'this end builds no consolidated zip'
            $Last.Text | Should -Contain 'ResumeFailedOnly: no failed subscriptions in resume state. Nothing to retry.' -Because $Last.Why
            @($Last.Text | Where-Object { $_ -like 'Note: resume state file exists at*' -or $_ -like 'If you expected failures here*' -or $_ -like 'Resume State:*(kept)' -or $_ -like 'Not finished:*' }) | Should -BeNullOrEmpty -Because 'no resume state file is there'
            $Last.Text | Should -Contain 'Not Collected:           1 (Sub E) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $Last.Why
            $Last.Text | Should -Contain 'Resume State:            not saved (see the WARNING above); fix its cause, then:' -Because $Last.Why
            $Last.ExitLines | Should -Contain $script:EarlyLine -Because $Last.Why
            @(script:Get-CleanWords $Last) | Should -BeNullOrEmpty -Because $Last.Why
            @(script:Get-KeptWarning $Last) | Should -Be @(($script:KeptReadAgain -f $script:StateLeaf, ($script:StreamLeaves -join ', '))) -Because $Last.Why
            $Last.StateKept | Should -BeFalse
            $Last.StreamFiles | Should -Be $script:StreamLeaves
        }
        # The folder removed: the same command saves the state, names Sub E against the kept file and ends 2 as
        # before, and the command it names collects Sub E and ends clean.
        script:Remove-ByPrintedCommand $Last $Folder
        $R4 = script:Invoke-Step -CaseHome $CaseHome -Names $Five -ExtraArguments '-ResumeFailedOnly'
        $R4.ExitCode | Should -Be 2 -Because $R4.Why
        $R4.Text | Should -Contain 'Not Collected:           1 (Sub E) - no run has completed these and -ResumeFailedOnly retries only the retry list' -Because $R4.Why
        @($R4.Text | Where-Object { $_ -like 'Resume State:*(kept)' }).Count | Should -Be 1 -Because $R4.Why
        $R4.ExitLines | Should -Not -Contain $script:EarlyLine -Because $R4.Why
        $R4.StateKept | Should -BeTrue
        $R5 = script:Invoke-Step -CaseHome $CaseHome -Names $Five -ExtraArguments '-Resume'
        $R5.ExitCode | Should -Be 0 -Because $R5.Why
        $R5.Collected | Should -Be @('E') -Because $R5.Why
        $R5.Reports | Should -Be $Five -Because $R5.Why
        $R5.ExitLines | Should -Be @($script:CleanLine) -Because $R5.Why
    }

    It 'a -ResumeFailedOnly run in that state with every subscription completed ends with exit code 2 too, and names no kept file' {
        $CaseHome = script:New-CaseHome
        $null = script:New-SaveBlock $CaseHome
        $R1 = script:Invoke-Step -CaseHome $CaseHome
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R2 = script:Invoke-Step -CaseHome $CaseHome -ExtraArguments '-ResumeFailedOnly'
        $R2.ExitCode | Should -Be 2 -Because $R2.Why
        $R2.Collected | Should -BeNullOrEmpty -Because $R2.Why
        @($R2.Text | Where-Object { $_ -like 'Not Collected:*' -or $_ -like 'Not finished:*' -or $_ -like 'Resume State:*' -or $_ -like 'Note: resume state file exists at*' -or $_ -like 'If you expected failures here*' }) | Should -BeNullOrEmpty -Because $R2.Why
        $R2.ExitLines | Should -Be @($script:EarlyLine) -Because $R2.Why
        $R2.StateKept | Should -BeFalse
        $R2.StreamFiles | Should -Be $script:StreamLeaves
    }

    It 'says nothing of what a consolidated zip holds when the zip is lost while the run summary is added to it (<Case>)' -ForEach @(
        # One stream: the folder appears while Sub C, the last one, is collected, so the save of its result fails
        # and the file holds the save before it. With the zip lost the run keeps the file, and the banner prints.
        @{ Case = 'the resume state file is there and kept'; Streams = 1; Ahead = $false; Scenario = @{ BlockIds = @('C') } }
        # Two streams with the folder there from the start: no resume state file is written.
        @{ Case = 'no resume state file is there'; Streams = 2; Ahead = $true; Scenario = @{} }
    ) {
        $Line = if ($Ahead) { $script:SaveNoZip } else { $script:BannerLine }
        $CaseHome = script:New-CaseHome
        if ($Ahead) { $null = script:New-SaveBlock $CaseHome }
        $Three = @('A', 'B', 'C')
        $R1 = script:Invoke-Step -CaseHome $CaseHome -Names $Three -Streams $Streams -Scenario $Scenario -LoseZip
        $R1.ExitCode | Should -Be 2 -Because $R1.Why
        $R1.Collected | Should -Be $Three -Because $R1.Why
        $R1.Zips | Should -Be 0 -Because $R1.Why
        $R1.Text | Should -Contain $script:LostZip -Because $R1.Why
        $R1.StateKept | Should -Be (-not $Ahead) -Because $R1.Why
        $R1.ExitLines | Should -Contain $Line -Because $R1.Why
        @($R1.ExitLines | Where-Object { $_ -like '*zip holds*' }) | Should -BeNullOrEmpty -Because 'no consolidated zip is on disk'
        @(script:Get-CleanWords $R1) | Should -BeNullOrEmpty -Because $R1.Why
        if ($Ahead) { $R1.Text | Should -Not -Contain $script:Banner -Because 'no resume state file is there' }
        else { $R1.Text | Should -Contain $script:Banner -Because $R1.Why }
    }
}

Describe 'The exit reason for a save of the resume state that failed' {
    BeforeAll {
        # The statement of the wrapper that gives the reason, found by its text and run as written with the
        # values it reads.
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Found = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Extent.Text.Contains('$ExitTwoReasons += ') -and $_.Extent.Text.Contains('a save of the resume state failed in this run and no later save worked') })
        $script:ReasonStatement = if ($Found.Count -eq 1) { $Found[0].Extent.Text } else { $null }
        $script:Lead = 'a save of the resume state failed in this run and no later save worked (see the WARNING above)'

        function script:Get-SaveReasons
        {
            param([bool]$Failed = $true, [bool]$FileThere, [bool]$ClearDue, [bool]$ZipMade, [int]$Own, [int]$Carried)
            $Dir = Join-Path $script:TestBase ('reason-' + [guid]::NewGuid().ToString().Substring(0, 8))
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            $ResumeStateFile = Join-Path $Dir 'state.json'
            if ($FileThere) { Set-Content -LiteralPath $ResumeStateFile -Value '{}' -Encoding utf8 }
            $OuterZipFile = $null
            if ($ZipMade) { $OuterZipFile = Join-Path $Dir 'out.zip'; Set-Content -LiteralPath $OuterZipFile -Value 'x' -Encoding utf8 }
            $ResumeStateSaveFailed = $Failed
            $ClearStateDue = { $ClearDue }
            # A list that held no row arrives as one $null.
            $SubResourceCounts = if ($Own -gt 0) { @(1..$Own | ForEach-Object { [pscustomobject]@{ Id = ('own-{0}' -f $_) } }) } else { @($null) }
            $CarriedReports = @(if ($Carried -gt 0) { 1..$Carried | ForEach-Object { [pscustomobject]@{ Id = ('carried-{0}' -f $_) } } })
            $ExitTwoReasons = @()
            $null = $ResumeStateFile, $OuterZipFile, $ResumeStateSaveFailed, $ClearStateDue, $SubResourceCounts, $CarriedReports
            . ([scriptblock]::Create($script:ReasonStatement))
            return , @($ExitTwoReasons)
        }
    }

    It 'is one statement of the wrapper' {
        $script:ReasonStatement | Should -Not -BeNullOrEmpty
    }

    It 'names the banner while the resume state file is there and the run keeps it' {
        script:Get-SaveReasons -FileThere $true -ClearDue $false -ZipMade $true -Own 2 -Carried 2 | Should -Be @('the resume state could not be saved (see the FAILED banner above)')
    }

    It 'names the warning and what the zip holds when no banner prints: <Kind>' -ForEach @(
        @{ Kind = 'the run clears the file, its zip holds the reports it collected'; FileThere = $true; ClearDue = $true; ZipMade = $true; Own = 3; Carried = 0; Tail = '; the consolidated zip holds the reports this run collected' }
        @{ Kind = 'no file, the zip holds the reports the run collected'; FileThere = $false; ClearDue = $false; ZipMade = $true; Own = 4; Carried = 0; Tail = '; the consolidated zip holds the reports this run collected' }
        @{ Kind = 'no file, the zip holds only carried reports'; FileThere = $false; ClearDue = $false; ZipMade = $true; Own = 0; Carried = 4; Tail = '; this run collected no subscription, and the consolidated zip holds only reports carried from an earlier run' }
        @{ Kind = 'the run clears the file, its zip holds only carried reports'; FileThere = $true; ClearDue = $true; ZipMade = $true; Own = 0; Carried = 1; Tail = '; this run collected no subscription, and the consolidated zip holds only reports carried from an earlier run' }
        @{ Kind = 'no file, the zip holds reports of both kinds'; FileThere = $false; ClearDue = $false; ZipMade = $true; Own = 2; Carried = 4; Tail = '; the consolidated zip holds the reports this run collected and reports carried from an earlier run' }
        @{ Kind = 'no file and no zip'; FileThere = $false; ClearDue = $false; ZipMade = $false; Own = 2; Carried = 4; Tail = '' }
    ) {
        script:Get-SaveReasons -FileThere $FileThere -ClearDue $ClearDue -ZipMade $ZipMade -Own $Own -Carried $Carried | Should -Be @(($script:Lead + $Tail))
    }

    It 'gives no reason when no save failed, or a later save worked: <Kind>' -ForEach @(
        @{ Kind = 'the file is there'; FileThere = $true }
        @{ Kind = 'no file is there'; FileThere = $false }
    ) {
        script:Get-SaveReasons -Failed $false -FileThere $FileThere -ClearDue $false -ZipMade $true -Own 1 -Carried 1 | Should -BeNullOrEmpty
    }

    It 'each of its lines is one the offline mask takes from a log' {
        $Known = Get-RdaExitCodeLineSet
        foreach ($Tail in '', '; the consolidated zip holds the reports this run collected', '; this run collected no subscription, and the consolidated zip holds only reports carried from an earlier run', '; the consolidated zip holds the reports this run collected and reports carried from an earlier run')
        {
            $Known.Contains(('Exit code 2: {0}{1}.' -f $script:Lead, $Tail)) | Should -BeTrue -Because $Tail
        }
    }
}

Describe 'A write of the resume state file that fails' {
    BeforeEach {
        $script:Dir = Join-Path $script:TestBase ('write-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
        $script:State = Join-Path $script:Dir '.resume-state-000000000000.json'
        Set-Content -LiteralPath $script:State -Value '{"TenantID":"t","CompletedSubscriptionIds":["sub-a"],"FailedAttempts":[{"Id":"sub-b","Name":"Sub B","LastFailedAt":"2026-01-01T00:00:00Z","Reason":"r","Attempts":1}]}' -Encoding utf8
        # An empty folder where the write puts its temporary file: the next write fails, and its clean-up takes
        # the folder away, so the write after it works.
        $script:Block = $script:State + '.tmp'
        $script:Record = [pscustomobject]@{ RunId = 'run-1'; Info = [ordered]@{ RunStartedAt = '2026-01-02T00:00:00.0000000Z' }; NewRun = $false }
    }

    It 'is remembered when the save of the retry list fails, and only a save of the whole state that works forgets it' {
        New-Item -ItemType Directory -Path $script:Block -Force | Out-Null
        $script:ResumeStateSaveFailed = $false
        $Said = @(Update-ResumeStateRetryList -Path $script:State -Tenant 't' -Ids @('sub-a') -FailedAttempts @() 6>&1 | ForEach-Object { [string]$_ })
        @($Said | Where-Object { $_ -like 'WARNING: Failed to persist resume state to *' }).Count | Should -Be 1
        $script:ResumeStateSaveFailed | Should -BeTrue
        Test-Path -LiteralPath $script:Block | Should -BeFalse -Because 'the failed write took the empty folder away'
        @((Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json).FailedAttempts).Count | Should -Be 1 -Because 'the file is as it was'
        # The same save works now. It writes the lists, not the whole state, so the failure stays remembered.
        $null = Update-ResumeStateRetryList -Path $script:State -Tenant 't' -Ids @('sub-a') -FailedAttempts @() 6>&1
        @((Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json).FailedAttempts | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $script:ResumeStateSaveFailed | Should -BeTrue
        Save-CompletedSubscriptionIds -Path $script:State -Tenant 't' -Ids @('sub-a') -FailedAttempts @()
        $script:ResumeStateSaveFailed | Should -BeFalse
    }

    It 'is remembered when the write of the run''s record at its start fails' {
        New-Item -ItemType Directory -Path $script:Block -Force | Out-Null
        $script:ResumeStateSaveFailed = $false
        $Said = @(Write-StartOfRunId -Path $script:State -Tenant 't' -Record $script:Record -Ids @('sub-a') 6>&1 | ForEach-Object { [string]$_ })
        @($Said | Where-Object { $_ -like 'WARNING: Could not record this run''s start time, settings and cost window in the resume state file *' }).Count | Should -Be 1
        $script:ResumeStateSaveFailed | Should -BeTrue
    }

    It 'is not marked by a write of the run''s record that works' {
        $script:ResumeStateSaveFailed = $false
        $Said = @(Write-StartOfRunId -Path $script:State -Tenant 't' -Record $script:Record -Ids @('sub-a') 6>&1 | ForEach-Object { [string]$_ })
        $Said | Should -BeNullOrEmpty
        $script:ResumeStateSaveFailed | Should -BeFalse
        (Get-Content -LiteralPath $script:State -Raw | ConvertFrom-Json).RunId | Should -Be 'run-1'
    }
}

Describe 'The README on a save of the resume state that failed' {
    It 'says in the exit code 2 row that such a run ends 2 with or without a resume state file, and what its lines name' {
        $Readme = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'README.md') -Raw
        # The row of the wrapper's exit code 2 (the direct run has a row of its own).
        $Row = @($Readme -split "`r?`n" | Where-Object { $_.StartsWith('| `2` | A subscription''s report is missing', [System.StringComparison]::Ordinal) })
        $Row.Count | Should -Be 1
        $Row[0] | Should -Match ([regex]::Escape('Also when a save of the resume state failed and no later save of that run worked: with the file still there and kept (see the "FAILED (resume state not saved)" banner:'))
        $Row[0] | Should -Match ([regex]::Escape('and with no state file there, or with one the run clears at its end, where no banner prints: the last lines name the `WARNING` of the failed save'))
        $Row[0] | Should -Match ([regex]::Escape('say whether the consolidated zip holds the reports the run collected, reports it carried from an earlier run, or both'))
        $Row[0] | Should -Match ([regex]::Escape('and, unless the run ends without a consolidated zip (see the "FAILED (consolidated zip)" banner), say whether the consolidated zip holds'))
        $Row[0] | Should -Match ([regex]::Escape('when it clears the state it says `Resume state cleared, but not a clean run`'))
        $Row[0] | Should -Match ([regex]::Escape('A run in which that happens never ends with exit `0`, with or without `-Fresh`, `-Resume` or `-ResumeFailedOnly`'))
        $Row[0] | Should -Not -Match ([regex]::Escape('failed and the file is still there (see'))
    }
}

Describe 'The warning for per-stream state files a run read at its start and keeps' {
    BeforeEach {
        $script:Dir = Join-Path $script:TestBase ('fold-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Dir -Force | Out-Null
        $script:State = Join-Path $script:Dir '.resume-state-000000000000.json'
        $StreamPath = Join-Path $script:Dir '.resume-state-000000000000-stream-0.json'
        Set-Content -LiteralPath $StreamPath -Value '{"Completed":["sub-a"]}' -Encoding utf8
        $script:StreamFile = Get-Item -LiteralPath $StreamPath -Force
        # What the function prints (the information stream) and what it returns, apart.
        function script:Invoke-Cleanup
        {
            $All = @(Invoke-FoldedStreamStateCleanup -Files @($script:StreamFile) -ResumeStateFile $script:State -Tenant 't' -Ids @('sub-a') -CompletedIds @('sub-a') -FailedAttempts @() -RunId 'run-1' 6>&1)
            [pscustomobject]@{
                Said = @($All | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { [string]$_ })
                Left = @($All | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
            }
        }
    }

    It 'says that a later -Resume reads them again when no resume state file is there: the next run starts from them' {
        $R = script:Invoke-Cleanup
        $R.Said | Should -Be @(($script:KeptReadAgain -f '.resume-state-000000000000.json', '.resume-state-000000000000-stream-0.json'))
        $R.Left | Should -Be @($script:StreamFile.FullName)
        Test-Path -LiteralPath $script:StreamFile.FullName -PathType Leaf | Should -BeTrue
    }

    It 'says that a later run that continues the run of that file does not use them and moves them aside when a resume state file is there that holds another run''s id' {
        Set-Content -LiteralPath $script:State -Value '{"TenantID":"t","CompletedSubscriptionIds":[],"FailedAttempts":[],"RunId":"run-0"}' -Encoding utf8
        $R = script:Invoke-Cleanup
        $R.Said | Should -Be @(($script:KeptNotRead -f '.resume-state-000000000000.json', '.resume-state-000000000000-stream-0.json'))
        $R.Left | Should -Be @($script:StreamFile.FullName)
    }

    It 'says that a later -Resume reads them again when the resume state file there holds this run''s id' {
        Set-Content -LiteralPath $script:State -Value '{"TenantID":"t","CompletedSubscriptionIds":[],"FailedAttempts":[],"RunId":"run-1"}' -Encoding utf8
        $R = script:Invoke-Cleanup
        $R.Said | Should -Be @(($script:KeptReadAgain -f '.resume-state-000000000000.json', '.resume-state-000000000000-stream-0.json'))
    }
}

Describe 'The Not Collected lines of a -ResumeFailedOnly run' {
    BeforeAll {
        # The three lines: the list, the state, and the command that collects them (not held here).
        function script:Get-NotCollectedLines([hashtable]$More)
        {
            @(Write-NotCollectedSummary -NotCollected @([pscustomobject]@{ Id = 'sub-e'; Name = 'Sub E' }) -ResumeStateFile '/x/.resume-state-000000000000.json' @More 6>&1 | ForEach-Object { [string]$_ })
        }
    }

    It 'name the kept resume state file' {
        $Lines = @(script:Get-NotCollectedLines @{})
        $Lines.Count | Should -Be 3
        $Lines[0] | Should -Be 'Not Collected:           1 (Sub E) - no run has completed these and -ResumeFailedOnly retries only the retry list'
        $Lines[1] | Should -Be 'Resume State:            /x/.resume-state-000000000000.json (kept)'
    }

    It 'say that the state is not saved, and name no file as kept, when a save of it failed and no file is there' {
        $Lines = @(script:Get-NotCollectedLines @{ StateNotSaved = $true })
        $Lines.Count | Should -Be 3
        $Lines[0] | Should -Be 'Not Collected:           1 (Sub E) - no run has completed these and -ResumeFailedOnly retries only the retry list'
        $Lines[1] | Should -Be 'Resume State:            not saved (see the WARNING above); fix its cause, then:'
        @($Lines | Where-Object { $_ -like '*(kept)*' }) | Should -BeNullOrEmpty
    }
}
