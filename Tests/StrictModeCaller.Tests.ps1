# A run started from a script or a session with Set-StrictMode on ends as any other.
#
# Under strict mode a list with nothing in it, or a value that is not there, is an
# error where PowerShell otherwise reads nothing. The caller's setting holds in every
# script it calls, unless that script sets its own.
#
# Each run is a pwsh process: a calling script that sets Set-StrictMode -Version Latest
# and runs the tool with &. Run-AllSubscriptions.ps1 runs whole, with stand-in Az
# modules (Helpers/WrapperProcessHarness.ps1) and a stand-in ResourceInventory.ps1.
#
# Run with: Invoke-Pester ./Tests/StrictModeCaller.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('StrictCallerTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    if ($IsWindows) { return }
    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    Set-Content -LiteralPath (Join-Path (Split-Path -Parent $script:Tool.Wrapper) 'ResourceInventory.ps1') -Encoding utf8 -Value @'
param([string]$TenantID, [string]$SubscriptionID, [switch]$RunAllSubs, [switch]$SkipMetrics, [switch]$SkipConsumption, [int]$ConcurrencyLimit)
if ($env:RDA_STANDIN_FAIL -eq $SubscriptionID) { throw 'stand-in: the inventory failed' }
$Stamp = (Get-Date -Format 'yyyyMMddHHmmssfff') + $SubscriptionID
$Folder = Join-Path $HOME ('InventoryReports/ResourcesReport' + $Stamp)
New-Item -ItemType Directory -Path $Folder -Force | Out-Null
Set-Content -LiteralPath (Join-Path $Folder ('Inventory_ResourcesReport_{0}.json' -f $Stamp)) -Value ('{"VirtualMachines":[{"Name":"vm","Subscription":"' + $SubscriptionID + '"}]}') -Encoding utf8
Set-Content -LiteralPath (Join-Path $Folder ('ResourcesReport_{0}.html' -f $Stamp)) -Value '<html></html>' -Encoding utf8
$Global:ZipOutputFile = Join-Path $Folder ('ResourcesReport_{0}.zip' -f $Stamp)
Compress-Archive -Path (Join-Path $Folder '*') -DestinationPath $Global:ZipOutputFile -Force
$Global:Resources = @(1)
$Global:ResourceCount = 1
'@

    function script:Invoke-FromCaller
    {
        param([int]$Streams, [string]$Fail, [string]$FirstLine)
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        $Scenario = Join-Path $CaseHome 'scenario.json'
        @{ Tenant = $script:Tenant; Subscriptions = @(@{ Id = 'sub-a'; Name = 'Sub A' }, @{ Id = 'sub-b'; Name = 'Sub B' }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
        $Caller = Join-Path $CaseHome 'caller.ps1'
        # The last lines read a variable that is not there: an error only while the caller's own setting still holds.
        Set-Content -LiteralPath $Caller -Encoding utf8 -Value @(
            $FirstLine
            ("& '{0}' -TenantID {1} -ParallelStreams {2} -SkipMetrics -SkipConsumption" -f $script:Tool.Wrapper, $script:Tenant, $Streams)
            '$Code = $LASTEXITCODE'
            'try { $null = $NotThere; $Strict = $false } catch { $Strict = $true }'
            '"caller strict: $Strict"'
            'exit $Code'
        )
        $Info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
        foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Caller)) { $Info.ArgumentList.Add($Arg) }
        $Info.UseShellExecute = $false
        $Info.RedirectStandardInput = $true
        $Info.RedirectStandardOutput = $true
        $Info.RedirectStandardError = $true
        $Values = @{ HOME = $CaseHome; TMPDIR = $CaseHome; PSModulePath = $script:Tool.Modules; PATH = $script:Tool.Bin + ':' + $env:PATH; RDA_STANDIN_AZURE = $Scenario; RDA_STANDIN_HOME = $CaseHome; RDA_STANDIN_FAIL = $Fail; NO_COLOR = '1'; POWERSHELL_TELEMETRY_OPTOUT = '1' }
        foreach ($Key in $Values.Keys) { $Info.Environment[$Key] = [string]$Values[$Key] }
        $Proc = [System.Diagnostics.Process]::Start($Info)
        $Proc.StandardInput.Close()
        $Out = $Proc.StandardOutput.ReadToEndAsync()
        $Err = $Proc.StandardError.ReadToEndAsync()
        if (-not $Proc.WaitForExit(120000)) { $Proc.Kill($true) }
        $Proc.WaitForExit()
        $Text = @(([string]$Out.Result -replace "`e\[[0-9;?]*[A-Za-z]", '') -split "`r?`n")
        [pscustomobject]@{
            ExitCode = $Proc.ExitCode
            Text     = $Text
            Error    = ([string]$Err.Result).Trim()
            Zips     = @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -File -Filter 'AllSubscriptions_*.zip')
            Why      = ($Text -join "`n") + "`n" + [string]$Err.Result
        }
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Run-AllSubscriptions.ps1 run by a caller with Set-StrictMode on' -Skip:$IsWindows {
    It '<Case> with <Streams> stream(s): no error is shown, the last lines and the exit code are those of a caller without it, and the caller keeps its setting' -ForEach @(
        @{ Case = 'a clean run'; Streams = 1; Fail = ''; Code = 0 }
        @{ Case = 'a clean run'; Streams = 2; Fail = ''; Code = 0 }
        @{ Case = 'a run with a failed subscription'; Streams = 1; Fail = 'sub-b'; Code = 2 }
        @{ Case = 'a run with a failed subscription'; Streams = 2; Fail = 'sub-b'; Code = 2 }
    ) {
        $Plain = script:Invoke-FromCaller -Streams $Streams -Fail $Fail -FirstLine ''
        $Plain.ExitCode | Should -Be $Code -Because $Plain.Why
        $Run = script:Invoke-FromCaller -Streams $Streams -Fail $Fail -FirstLine 'Set-StrictMode -Version Latest'
        $Run.ExitCode | Should -Be $Code -Because $Run.Why
        $Run.Error | Should -Be $Plain.Error -Because $Run.Why
        $Run.Text | Should -Contain 'caller strict: True'
        $Run.Zips.Count | Should -Be 1 -Because $Run.Why
        @($Run.Text | Where-Object { $_ -match 'cannot be found on this object|has not been set|Unreadable' }) | Should -BeNullOrEmpty -Because $Run.Why
        @($Run.Text | Where-Object { $_ -like 'Exit code *' }) | Should -Be @($Plain.Text | Where-Object { $_ -like 'Exit code *' })
    }
}
