# Requires -Modules Pester
# =============================================================================
# LostZipExitLines.Tests.ps1
#
# The last lines of a run whose consolidated zip is lost while the run summary
# is added to it (as on a full disk), or passes its last check but finds every
# name taken, so it is kept under its private name. Such a run ends with exit
# code 2, as a run whose zip could not be built. Its last lines say so: none
# says "clean run" or names exit code 3, 4 or 5, one says that no consolidated
# zip was made, and the line of a failed subscription, or of a stream whose
# summary is missing, says it too. A 3, 4 or 5 condition is named as one that
# exit code 2 takes priority over.
#
# The seam: Run-AllSubscriptions.ps1 as its own pwsh process against stand-in
# Azure and a stand-in ResourceInventory.ps1 (Tests/Helpers/WrapperProcessHarness.ps1).
# This file adds the key FailIds to the stand-in collector of its own tool copy
# (the collection of these subscriptions throws), uses the harness's own keys
# CollectorIncompleteIds and SummaryBlockedIds, and gives the runs a copy of
# the stand-in modules with the lost-zip seam of Tests/ParallelResume.Tests.ps1:
# its Az.Accounts defines a global Add-Type that, called from
# Add-ItemsToZipArchive, removes the zip and fails while the scenario says
# LoseZipOnFold, and takes every name the zip could ship under (empty files of
# those names) while the scenario says TakeNamesOnFold.
#
# Run with:
#   Invoke-Pester ./Tests/LostZipExitLines.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('LostZipExitLines_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    # Made-up subscription ids in the form Azure gives them, by letter.
    $script:IdOf = @{}
    $script:LetterOf = @{}
    foreach ($Letter in 'A', 'B', 'C')
    {
        $L = $Letter.ToLowerInvariant()
        $script:IdOf[$Letter] = ('{0}{0}{0}{0}{0}{0}{0}{0}-0000-4000-8000-00000000000{0}' -f $L)
        $script:LetterOf[$script:IdOf[$Letter]] = $Letter
    }
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')

    $script:NoZipLine = 'Exit code 2: no consolidated zip was made (see the FAILED banner above).'
    $script:LostZip = 'ERROR: The consolidated zip was lost while the run summary was added to it: the zip is not on disk.'
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'The last lines of a run whose consolidated zip is not the run''s after the run summary is added to it' -Skip:$IsWindows {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        $Inner = Join-Path (Split-Path -Parent $Tool.Wrapper) 'ResourceInventory.ps1'
        $Body = Get-Content -LiteralPath $Inner -Raw
        $Mark = '# One bounded call that never answers is given up and left behind in this process,'
        if ($Body.IndexOf($Mark, [System.StringComparison]::Ordinal) -lt 0) { throw 'The stand-in collector does not hold the line the key of this file goes before.' }
        $Key = "if (@(`$Scenario.FailIds) -contains `$SubscriptionID) { throw 'stand-in: the collection failed' }"
        Set-Content -LiteralPath $Inner -Value $Body.Replace($Mark, ($Key + "`n" + $Mark)) -Encoding utf8

        # The lost-zip seam (see the head of this file), in a copy of the tool's stand-in modules.
        $Modules = Join-Path $script:TestBase 'lose-zip-modules'
        Copy-Item -LiteralPath $Tool.Modules -Destination $Modules -Recurse -Force
        $Seam = @'

function global:Add-Type
{
    [CmdletBinding()]
    param([string[]]$AssemblyName, [string]$TypeDefinition, [string]$Namespace, [string]$Name, [string[]]$MemberDefinition, [string[]]$UsingNamespace, [string[]]$Path, [string[]]$LiteralPath, [string]$Language, [string[]]$ReferencedAssemblies, [switch]$PassThru, [switch]$IgnoreWarnings)
    $Frames = @(Get-PSCallStack)
    $Caller = $Frames[1]
    if ($Caller.FunctionName -eq 'Add-ItemsToZipArchive')
    {
        $Scenario = Get-Content -LiteralPath $env:RDA_STANDIN_AZURE -Raw | ConvertFrom-Json
        $ZipPath = [string]$Caller.GetFrameVariables()['ZipPath'].Value
        if ($Scenario.LoseZipOnFold)
        {
            Remove-Item -LiteralPath $ZipPath -Force
            throw 'stand-in: No space left on device'
        }
        if ($Scenario.TakeNamesOnFold)
        {
            # The name stem the wrapper gives the zip, read from the session state of the caller (the
            # wrapper's, whose script scope holds it). A stem not found ends the fold with an error.
            $Stem = [string]$PSCmdlet.SessionState.PSVariable.GetValue('OuterZipStem')
            if (-not $Stem) { Write-Host 'stand-in: TakeNamesOnFold found no zip name stem'; throw 'stand-in: no zip name stem' }
            $Dir = [System.IO.Path]::GetDirectoryName($ZipPath)
            foreach ($N in 1..100)
            {
                $Taken = if ($N -eq 1) { $Stem + '.zip' } else { '{0}-{1}.zip' -f $Stem, $N }
                [System.IO.File]::WriteAllBytes([System.IO.Path]::Combine($Dir, $Taken), [byte[]]@())
            }
        }
    }
    Microsoft.PowerShell.Utility\Add-Type @PSBoundParameters
}
'@
        Add-Content -LiteralPath (Join-Path $Modules 'Az.Accounts/99.0.0/Az.Accounts.psm1') -Value $Seam -Encoding utf8
        $script:Tool = [pscustomobject]@{ Wrapper = $Tool.Wrapper; Modules = $Modules; Bin = $Tool.Bin }

        # One run of the wrapper in a new home, for subscriptions A, B and C, with one stream unless -Streams
        # says more. -Ids: the scenario's lists of subscriptions by letter; -Flags: its switches. Returns the
        # exit code, the lines, the exit code lines, and the consolidated zips and private-name zips left in
        # the inventory folder.
        function script:Invoke-Run
        {
            param([hashtable]$Ids = @{}, [string[]]$Flags = @(), [int]$Streams = 1)
            $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
            $Root = Join-Path $CaseHome 'InventoryReports'
            New-Item -ItemType Directory -Path $Root -Force | Out-Null
            $File = Join-Path $CaseHome 'scenario.json'
            $Body = @{
                Tenant        = $script:Tenant
                Subscriptions = @('A', 'B', 'C' | ForEach-Object { [pscustomobject]@{ Id = $script:IdOf[$_]; Name = ('Sub ' + $_) } })
            }
            foreach ($K in $Ids.Keys) { $Body[$K] = @($Ids[$K] | ForEach-Object { $script:IdOf[[string]$_] }) }
            foreach ($F in $Flags) { $Body[$F] = $true }
            Set-Content -LiteralPath $File -Value ([string]([pscustomobject]$Body | ConvertTo-Json -Depth 4)) -Encoding utf8
            $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 240
            if (-not $Run.Ended) { throw 'The wrapper run did not end within 240 seconds.' }
            $Text = @($Run.Text | ForEach-Object { [string]$_ })
            [pscustomobject]@{
                ExitCode  = $Run.ExitCode
                Text      = $Text
                Why       = ($Text -join "`n") + "`n" + [string]$Run.Error
                ExitLines = @($Text | Where-Object { $_ -cmatch '^Exit code' })
                Zips      = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 0 })
                Kept      = @(Get-ChildItem -LiteralPath $Root -File -Filter 'rda-build-*.partial' -ErrorAction SilentlyContinue)
            }
        }
    }

    It 'a run with nothing else wrong prints no clean-run line and says that no consolidated zip was made' {
        $R = script:Invoke-Run -Flags 'LoseZipOnFold'
        $R.ExitCode | Should -Be 2 -Because $R.Why
        $R.Text | Should -Contain $script:LostZip -Because $R.Why
        $R.Zips | Should -BeNullOrEmpty -Because $R.Why
        $R.ExitLines | Should -Be @($script:NoZipLine) -Because $R.Why
        @($R.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R.Why
    }

    It 'the line of a failed subscription says that no consolidated zip was made' {
        $R = script:Invoke-Run -Ids @{ FailIds = @('B') } -Flags 'LoseZipOnFold'
        $R.ExitCode | Should -Be 2 -Because $R.Why
        $R.Text | Should -Contain $script:LostZip -Because $R.Why
        $R.ExitLines | Should -Be @('Exit code 2: one or more subscriptions failed (see Subscriptions Failed); no consolidated zip was made.', $script:NoZipLine) -Because $R.Why
    }

    It 'the line of a stream whose summary is missing says that no consolidated zip was made' {
        # Two streams: B is the only subscription of stream 1, whose summary cannot be written.
        $R = script:Invoke-Run -Ids @{ SummaryBlockedIds = @('B') } -Flags 'LoseZipOnFold' -Streams 2
        $R.ExitCode | Should -Be 2 -Because $R.Why
        $R.Text | Should -Contain $script:LostZip -Because $R.Why
        $R.ExitLines | Should -Contain 'Exit code 2: the summary of stream 1 is missing; its 1 subscription(s) are not confirmed; no consolidated zip was made.' -Because $R.Why
        $R.ExitLines | Should -Contain $script:NoZipLine -Because $R.Why
        @($R.ExitLines | Where-Object { $_ -like '*consolidated zip holds*' -or $_ -like '*check the consolidated zip*' }) | Should -BeNullOrEmpty -Because $R.Why
    }

    It 'a run with a collector failure names exit code 4 as one that exit code 2 takes priority over' {
        $R = script:Invoke-Run -Ids @{ CollectorIncompleteIds = @('A') } -Flags 'LoseZipOnFold'
        $R.ExitCode | Should -Be 2 -Because $R.Why
        $R.Text | Should -Contain $script:LostZip -Because $R.Why
        @($R.ExitLines | Where-Object { $_ -cmatch '^Exit code [345]:' }) | Should -BeNullOrEmpty -Because $R.Why
        $R.ExitLines | Should -Contain $script:NoZipLine -Because $R.Why
        $R.ExitLines[-1] | Should -Be 'Exit code 2 takes priority over exit code 4, which this run also has: one or more collectors failed.' -Because $R.Why
    }

    It 'a zip kept under its private name because every name is taken gives the same lines' {
        $R = script:Invoke-Run -Flags 'TakeNamesOnFold'
        $R.Text | Should -Not -Contain 'stand-in: TakeNamesOnFold found no zip name stem' -Because $R.Why
        $R.ExitCode | Should -Be 2 -Because $R.Why
        @($R.Text | Where-Object { $_ -like 'ERROR: The consolidated zip passed its check but could not take its name (every name from AllSubscriptions_ResourcesReport_* is taken). It is kept as *' }).Count | Should -Be 1 -Because $R.Why
        $R.Kept.Count | Should -Be 1 -Because $R.Why
        $R.ExitLines | Should -Be @($script:NoZipLine) -Because $R.Why
        @($R.Text | Where-Object { $_ -match 'clean run' }) | Should -BeNullOrEmpty -Because $R.Why
    }
}
