# A run stopped by Ctrl+C at any moment, from its first lines to its last.
#
#   - The wrapper prints one line that fits how far the run is (nothing collected
#     yet, collecting, every subscription processed, the report finished) and
#     ends with exit code 130, sequential and with 2 streams. A second and a
#     third Ctrl+C add no line.
#   - A run that has come to its own exit code keeps it, with no line.
#   - A stop while the consolidated zip or the resume state file is written
#     leaves no half file the next run takes for a whole one: -Resume ends with
#     exit code 0 and one zip with both reports.
#   - A direct run of ResourceInventory.ps1 does the same, with its own line, from
#     the first line it prints on, plain and masked. One that stops by itself
#     before it starts ends with exit code 1 and without that line.
#   - In a PowerShell session $LASTEXITCODE reads 130 after each stop, and a
#     Ctrl+C after the run, in the session's own work, prints nothing of the run.
#   - The line is in the run's log once, also in a masked run before anything is
#     collected. There it passes the filter of the screen, which writes the log;
#     when that fails or hangs, the line is on the screen only and names no folder.
#   - When the compiled part cannot be loaded, one line says so and the run goes on.
#   - In a terminal Ctrl+C reaches the stream processes too: the run ends at once
#     all the same, not after the minute PowerShell waits for a job whose process
#     is gone.
#   - With an Azure call that never answers (a dead line) the process ends all the
#     same, within seconds of its last clean-up, with that exit code: the lock,
#     the stream processes and their sign-in copies are gone, and the next run is
#     whole. A session stays open and works on; it closes within seconds, with
#     its own exit code, when the person leaves it.
#
# InterruptedRun.Tests.ps1 has the stop while a subscription is collected in
# every way a run can be started.
#
# Each run is a pwsh process of its own from a copy of the tool, with stand-in Az
# modules (Helpers/WrapperProcessHarness.ps1); the wrapper's copy has a stand-in
# ResourceInventory.ps1. In both copies Write-Host is a stand-in too: it prints
# the line, and at the line named in RDA_STANDIN_HOLDLINE it holds the run until
# the test has sent SIGINT (what a terminal sends for Ctrl+C). Linux and macOS
# only, as InterruptedRun.Tests.ps1.
#
# Run with: Invoke-Pester ./Tests/InterruptedAnyMoment.Tests.ps1 -Output Detailed

BeforeDiscovery {
    $Start = 'Interrupted (Ctrl+C) before anything was collected. To go on, run the same command again.'
    $Collecting = 'Interrupted (Ctrl+C) before all subscriptions were processed. The resume state is kept in {0}; to continue, run the same command without -Fresh or -ResumeFailedOnly, with -Resume. A run with none of -Resume, -ResumeFailedOnly or -Fresh continues it only within 7 day(s) of when the unfinished run first started (-ResumeMaxAgeDays); after that it starts a new run, which collects everything this run covers again.'
    $Collected = 'Interrupted (Ctrl+C) after all subscriptions were processed, before the report was finished. The resume state is kept in {0}; to finish, run the same command without -Fresh or -ResumeFailedOnly, with -Resume. It collects no finished subscription again.'
    $Finished = 'Interrupted (Ctrl+C) after the report was finished. The lines above say what is left to do, if anything.'
    # Next: what the -Resume run after it collects.
    $script:Moments = @(
        @{ Name = 'before collecting'; Hold = 'Subscriptions to process:*'; Code = 130; Line = $Start; Next = 'sub-a', 'sub-b' }
        @{ Name = 'before collecting, 3 times'; Hold = 'Subscriptions to process:*'; Signals = 3; Code = 130; Line = $Start; Next = 'sub-a', 'sub-b' }
        @{ Name = 'while a failed subscription is recorded'; Hold = 'ERROR processing subscription*'; Fail = 'sub-b'; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'between two subscriptions'; Hold = 'Processing subscriptions: Sub B*'; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'before collecting, masked'; Hold = 'Subscriptions to process:*'; Extra = @('-Obfuscate'); Code = 130; Line = $Start; Next = 'sub-a', 'sub-b' }
        @{ Name = 'while the second subscription collects, masked'; HoldSub = 'sub-b'; Extra = @('-Obfuscate'); Code = 130; Line = $Collecting; Folder = '~/InventoryReports'; Next = @('sub-b') }
        @{ Name = 'while the second subscription collects, masked, and the filter fails'; HoldSub = 'sub-b'; Extra = @('-Obfuscate'); Screen = 'fails'; Code = 130; Line = $Collecting; Folder = 'the inventory folder'; Next = @('sub-b') }
        @{ Name = 'while the second subscription collects, masked, and the filter hangs'; HoldSub = 'sub-b'; Extra = @('-Obfuscate'); Screen = 'hangs'; Code = 130; Line = $Collecting; Folder = 'the inventory folder'; Next = @('sub-b') }
        @{ Name = 'as the streams start, 3 times'; Hold = 'All streams launched*'; Streams = 2; Signals = 3; Code = 130; Line = $Collecting }
        @{ Name = 'while one of two streams still collects'; HoldSub = 'sub-b'; Streams = 2; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'while one of two streams still collects, in a terminal'; HoldSub = 'sub-b'; Streams = 2; Group = $true; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'while the resume state is written'; HoldState = 'sub-b'; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'after the last subscription'; Hold = 'All subscriptions processed!*'; Code = 130; Line = $Collected; Next = @() }
        @{ Name = 'after the streams'; Hold = 'All subscriptions processed!*'; Streams = 2; Code = 130; Line = $Collected; Next = @() }
        @{ Name = 'while the consolidated zip is written'; Hold = 'Main summary written:*'; Code = 130; Line = $Collected; Next = @() }
        @{ Name = 'after the report'; Hold = 'Resume state cleared*'; Code = 130; Line = $Finished; Next = 'sub-a', 'sub-b' }
        @{ Name = 'on the last line of a clean run'; Hold = 'Exit code 0:*'; Code = 0; Line = $null; Next = 'sub-a', 'sub-b' }
        @{ Name = 'on the last line of a run with a failed subscription'; Hold = 'Exit code 2:*'; Fail = 'sub-b'; Code = 2; Line = $null; Next = @('sub-b') }
        @{ Name = 'while a call before collecting never answers'; Hold = 'Subscriptions to process:*'; Stuck = $true; Code = 130; Line = $Start; Next = 'sub-a', 'sub-b' }
        @{ Name = 'while a call before collecting never answers, pwsh -Command'; Hold = 'Subscriptions to process:*'; Stuck = $true; Launch = 'Command'; Code = 1; Line = $Start; Next = 'sub-a', 'sub-b' }
        @{ Name = 'while a call of a subscription never answers'; HoldSub = 'sub-b'; Stuck = $true; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'while a call of one of two streams never answers'; HoldSub = 'sub-b'; Streams = 2; Stuck = $true; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'while a call of one of two streams never answers, in a terminal'; HoldSub = 'sub-b'; Streams = 2; Stuck = $true; Group = $true; Code = 130; Line = $Collecting; Next = @('sub-b') }
        @{ Name = 'in a run that stops by itself'; Hold = 'Run lock released by the exit*'; Extra = @('-Resume', '-Fresh'); HoldExit = $true; Code = 1; Line = $null }
    )
    $script:DirectMoments = @(
        @{ Name = 'at its first line'; Hold = '*'; Code = 130; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'at its first line, masked'; Hold = '*'; Extra = @('-Obfuscate'); First = 'Masked run (-Obfuscate): *'; Code = 130; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'at its first line, masked, started with pwsh -Command'; Hold = '*'; Extra = @('-Obfuscate'); First = 'Masked run (-Obfuscate): *'; Launch = 'Command'; Code = 1; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'before the report, masked'; Hold = '*Checking Version'; Extra = @('-Obfuscate'); First = 'Masked run (-Obfuscate): *'; Code = 130; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'before the report'; Hold = '*Checking Version'; Code = 130; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'before the report, started with pwsh -Command'; Hold = '*Checking Version'; Launch = 'Command'; Code = 1; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'while a call never answers'; Hold = '*Checking Version'; Stuck = $true; Code = 130; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'while a call never answers, started with pwsh -Command'; Hold = '*Checking Version'; Stuck = $true; Launch = 'Command'; Code = 1; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
        @{ Name = 'before the report, 3 times'; Hold = '*Checking Version'; Signals = 3; Code = 130; Line = 'Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.' }
    )
}

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('InterruptedAnyMomentTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    $script:Python = Get-Command -Name python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($IsWindows) { return }

    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    $script:Direct = Join-Path $script:TestBase 'direct'
    New-Item -ItemType Directory -Path $script:Direct -Force | Out-Null
    foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services')) { Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $script:Direct -Recurse -Force }
    Set-Content -LiteralPath (Join-Path (Split-Path -Parent $script:Tool.Wrapper) 'ResourceInventory.ps1') -Encoding utf8 -Value @'
param([string]$TenantID, [string]$SubscriptionID, [switch]$RunAllSubs, [switch]$Obfuscate, [switch]$SkipMetrics, [switch]$SkipConsumption, [switch]$DeviceLogin, [switch]$UseBatchMetrics, [int]$ConcurrencyLimit)
if (@($env:RDA_STANDIN_FAIL -split ',') -contains $SubscriptionID) { throw 'stand-in: the inventory failed' }
# Held, in a stream once the other stream has ended, and so has written its summary file.
if ($env:RDA_STANDIN_HOLDSUB -eq $SubscriptionID)
{
    while ($StreamSummaryPath -and @(Get-ChildItem -LiteralPath (Join-Path $HOME 'InventoryReports') -Force -Filter '.rda-stream-*-summary.json').Count -eq 0) { [System.Threading.Thread]::Sleep(100) }
    Hold-StandIn
}
$Stamp = (Get-Date -Format 'yyyyMMddHHmmssfff') + $SubscriptionID
$Folder = Join-Path $HOME ('InventoryReports/ResourcesReport' + $Stamp)
New-Item -ItemType Directory -Path $Folder -Force | Out-Null
Set-Content -LiteralPath (Join-Path $Folder ('Inventory_ResourcesReport_{0}.json' -f $Stamp)) -Value ('{"VirtualMachines":[{"Name":"vm","Subscription":"' + $SubscriptionID + '"}]}') -Encoding utf8
Set-Content -LiteralPath (Join-Path $Folder ('ResourcesReport_{0}.html' -f $Stamp)) -Value '<html></html>' -Encoding utf8
$Global:ZipOutputFile = Join-Path $Folder ('ResourcesReport_{0}.zip' -f $Stamp)
Compress-Archive -Path (Join-Path $Folder '*') -DestinationPath $Global:ZipOutputFile -Force
Set-Content -LiteralPath (Join-Path $HOME ('collected-{0}' -f $SubscriptionID)) -Value $PID
$Global:Resources = @(1)
$Global:ResourceCount = 1
'@
    # Loaded by both scripts before their first step. Hold-StandIn waits, one
    # time in a home, until the process is stopped, or (RDA_STANDIN_STUCK) for a
    # call to Azure that never answers and takes no stop.
    $Holds = @'

function Global:Hold-StandIn
{
    $Mark = Join-Path $HOME 'holding'
    if (Test-Path -LiteralPath $Mark) { return }
    if ($env:RDA_STANDIN_STUCK) { Import-Module Rda.StuckStandIn }
    [System.IO.File]::WriteAllText($Mark, [string]$PID)
    if ($env:RDA_STANDIN_STUCK) { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaStuckAnswer' -TimeoutSeconds 600 }
    for ($I = 0; $I -lt 600; $I++) { [System.Threading.Thread]::Sleep(100) }
}
function Global:Write-Host
{
    [CmdletBinding()] param([Parameter(Position = 0, ValueFromPipeline = $true)][object]$Object, [switch]$NoNewline, [object]$Separator = ' ', [ConsoleColor]$ForegroundColor, [ConsoleColor]$BackgroundColor)
    process
    {
        Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters
        if ($env:RDA_STANDIN_HOLDLINE -and [string]$Object -like $env:RDA_STANDIN_HOLDLINE) { Hold-StandIn }
    }
}
if ($env:RDA_STANDIN_HOLDSTATE)
{
    # The save of the resume state that follows the start of this subscription is
    # stopped with half of its text on disk.
    function Global:Write-RdaTextFile
    {
        param([string]$Path, [string[]]$Text)
        $All = $Text -join "`n"
        if ($Path -like '*.resume-state-*' -and $All.Contains($env:RDA_STANDIN_HOLDSTATE))
        {
            [System.IO.File]::WriteAllText($Path, $All.Substring(0, [int]($All.Length / 2)))
            Hold-StandIn
        }
        [System.IO.File]::WriteAllText($Path, $All + "`n")
    }
}
if ($env:RDA_STANDIN_NOCOMPILE)
{
    # Only what has to be compiled is refused; a library that is there loads.
    function Global:Add-Type { if ($args -contains '-TypeDefinition') { throw 'stand-in: no compiler here' } Microsoft.PowerShell.Utility\Add-Type @args }
}
if ($env:RDA_STANDIN_SCREEN)
{
    # The filter the line of a stop passes in a masked run: fails or hangs.
    if (-not ('RdaStandInScreen' -as [type])) { Add-Type -TypeDefinition 'public static class RdaStandInScreen { public static string Fails(string text) { throw new System.InvalidOperationException("stand-in"); } public static string Hangs(string text) { System.Threading.Thread.Sleep(20000); return text; } }' }
    function Global:Get-RdaStopNoticeScreen { [System.Delegate]::CreateDelegate([System.Func[string, string]], [RdaStandInScreen], $env:RDA_STANDIN_SCREEN, $true) }
}
if ($env:RDA_STANDIN_HOLDEXIT)
{
    function Global:Exit-RdaProcess { param([int]$Code, [bool]$OwnsProcess) Hold-StandIn; exit $Code }
}
'@
    foreach ($Root in (Split-Path -Parent $script:Tool.Wrapper), $script:Direct) { Add-Content -LiteralPath (Join-Path $Root 'Functions/Common.Functions.ps1') -Value $Holds -Encoding utf8 }
    # A masked run prints through a command of its own, so the hold at a line is added there.
    foreach ($Root in (Split-Path -Parent $script:Tool.Wrapper), $script:Direct)
    {
        $MaskedPrint = Join-Path $Root 'Functions/MaskedScreen.Functions.ps1'
        $PrintLine = 'Microsoft.PowerShell.Utility\Write-Host @PSBoundParameters'
        $MaskedText = Get-Content -LiteralPath $MaskedPrint -Raw
        if (-not $MaskedText.Contains($PrintLine)) { throw 'The print command of a masked run has another form.' }
        Set-Content -LiteralPath $MaskedPrint -Encoding utf8 -NoNewline -Value $MaskedText.Replace($PrintLine, $PrintLine + '; if ($env:RDA_STANDIN_HOLDLINE -and [string]$Object -like $env:RDA_STANDIN_HOLDLINE) { Hold-StandIn }')
    }

    # One run held at its moment and stopped, then (for the wrapper) the same
    # command with -Resume. Runs in a thread of its own, so it uses only what it is given.
    $script:OneMoment = {
        param([hashtable]$Case, [object]$Tool, [string]$DirectScript, [string]$TestBase, [string]$Tenant, [string]$Pwsh)
        $CaseHome = Join-Path $TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $Root = Join-Path $CaseHome 'InventoryReports'
        # The temporary folder of the run: a stream's copy of the sign-in is written there.
        $Temp = Join-Path $CaseHome 'temp'
        $null = New-Item -ItemType Directory -Path $Root, $Temp -Force
        $IsDirect = [bool]$Case['Direct']
        $Subs = if ($IsDirect) { @(@{ Id = $Tenant; Name = 'Sub A' }) } else { @(@{ Id = 'sub-a'; Name = 'Sub A' }, @{ Id = 'sub-b'; Name = 'Sub B' }) }
        $Scenario = Join-Path $CaseHome 'scenario.json'
        @{ Tenant = $Tenant; Subscriptions = $Subs } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
        $Command = if ($Case['Launch'] -eq 'Command' -and $IsDirect) { @('-Command', ("& '{0}' -TenantID '{1}' -SubscriptionID '{1}' -OutputDirectory '{2}' -Service 'VMDisk'" -f $DirectScript, $Tenant, $Root)) } elseif ($Case['Launch'] -eq 'Command') { @('-Command', ("& '{0}' -TenantID '{1}' -ParallelStreams 1 -SkipMetrics -SkipConsumption" -f $Tool.Wrapper, $Tenant)) } elseif ($IsDirect) { @('-File', $DirectScript, '-TenantID', $Tenant, '-SubscriptionID', $Tenant, '-OutputDirectory', $Root, '-Service', 'VMDisk') } else { @('-File', $Tool.Wrapper, '-TenantID', $Tenant, '-ParallelStreams', [string]$(if ($Case['Streams']) { $Case['Streams'] } else { 1 }), '-SkipMetrics', '-SkipConsumption') }
        $Run = {
            param([string[]]$Extra, [hashtable]$Set)
            # Through perl, which sets SIGINT back to its default: a test process started in the background ignores it.
            $Info = [System.Diagnostics.ProcessStartInfo]::new('/usr/bin/env')
            # setpgrp: a group of its own, which a terminal's Ctrl+C reaches as a whole.
            foreach ($Arg in @('perl', '-e', '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec { $ARGV[0] } @ARGV or die "exec: $!"', $Pwsh, '-NoLogo', '-NoProfile', '-NonInteractive') + $(if ($Case['Launch'] -eq 'Command') { $Command[0]; (@($Command[1]) + $Extra) -join ' ' } else { $Command + $Extra })) { $Info.ArgumentList.Add($Arg) }
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            $Values = @{ HOME = $CaseHome; PSModulePath = $Tool.Modules; PATH = $Tool.Bin + ':' + $env:PATH; RDA_STANDIN_AZURE = $Scenario; RDA_STANDIN_HOME = $CaseHome; TMPDIR = $Temp; NO_COLOR = '1'; POWERSHELL_TELEMETRY_OPTOUT = '1' } + $Set
            foreach ($Key in $Values.Keys) { $Info.Environment[$Key] = [string]$Values[$Key] }
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $Proc.StandardInput.Close()
            $Out = $Proc.StandardOutput.ReadToEndAsync()
            $Err = $Proc.StandardError.ReadToEndAsync()
            $Held = $null
            if ($Set.Count -gt 0)
            {
                $Until = (Get-Date).AddSeconds(90)
                while (-not $Held -and (Get-Date) -lt $Until -and -not $Proc.HasExited)
                {
                    Start-Sleep -Milliseconds 100
                    $Held = Get-Content -LiteralPath (Join-Path $CaseHome 'holding') -Raw -ErrorAction SilentlyContinue
                }
                # The mark is written just before the call that never answers starts.
                if ($Held -and $Case['Stuck']) { Start-Sleep -Seconds 2 }
                for ($I = 0; $Held -and $I -lt [int]$(if ($Case['Signals']) { $Case['Signals'] } else { 1 }); $I++)
                {
                    if ($I -gt 0) { Start-Sleep -Milliseconds 300 }
                    if (-not $Proc.HasExited) { & kill -s INT -- $(if ($Case['Group']) { '-' + $Proc.Id } else { $Proc.Id }) 2>&1 | Out-Null }
                }
            }
            $Ended = $Proc.WaitForExit($(if (($Case['Stuck'] -or $Case['Group']) -and $Held) { 40000 } else { 120000 }))
            # The process that was held: this one, or one of its streams.
            $HeldLeft = $Held -and $null -ne (Get-Process -Id ([int]$Held) -ErrorAction SilentlyContinue)
            if (-not $Ended) { $Proc.Kill($true) }
            $Proc.WaitForExit()
            [pscustomobject]@{ ExitCode = $Proc.ExitCode; Ended = $Ended; HeldLeft = $HeldLeft; Copies = @(Get-ChildItem -LiteralPath $Temp, $Root -Force -Filter '.rda-stream-azcontext-*' | ForEach-Object { $_.Name }); Held = [bool]$Held; Text = @(([string]$Out.Result -replace "`e\[[0-9;?]*[A-Za-z]", '') -split "`r?`n"); Error = [string]$Err.Result }
        }
        $Set = @{}
        if ($Case['HoldState']) { $Set['RDA_STANDIN_HOLDSTATE'] = $Case['HoldState'] } elseif ($Case['HoldSub']) { $Set['RDA_STANDIN_HOLDSUB'] = $Case['HoldSub'] } elseif ($Case['HoldExit']) { $Set['RDA_STANDIN_HOLDEXIT'] = '1' } elseif ($Case['Hold']) { $Set['RDA_STANDIN_HOLDLINE'] = $Case['Hold'] }
        if ($Case['Stuck']) { $Set['RDA_STANDIN_STUCK'] = '1' }
        if ($Case['Fail']) { $Set['RDA_STANDIN_FAIL'] = $Case['Fail'] }
        if ($Case['Screen']) { $Set['RDA_STANDIN_SCREEN'] = $Case['Screen'] }
        $Extra = @($Case['Extra'] | Where-Object { $_ })
        $First = & $Run $Extra $Set
        $Result = @{ Case = $Case; Root = $Root; First = $First; Left = @(Get-ChildItem -LiteralPath $Root -Force -File | ForEach-Object { $_.Name }); Log = @(Get-ChildItem -LiteralPath $Root -Force -File -Filter 'RunAllSubscriptions_transcript_*' | Get-Content); Next = $null; NextCollected = @(); ZipReports = @() }
        if (-not $IsDirect -and -not $Case['HoldExit'])
        {
            Get-ChildItem -LiteralPath $CaseHome -File -Filter 'collected-*' | Remove-Item -Force
            $Before = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_*.zip' | ForEach-Object { $_.FullName })
            $Result.Next = & $Run ($Extra + '-Resume') @{}
            $Result.NextCollected = @(Get-ChildItem -LiteralPath $CaseHome -File -Filter 'collected-*' | ForEach-Object { $_.Name -replace '^collected-', '' } | Sort-Object)
            foreach ($Zip in @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_*.zip' | Where-Object { $_.FullName -notin $Before }))
            {
                $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip.FullName)
                try { $Result.ZipReports += @($Archive.Entries | Where-Object { $_.Name -like 'ResourcesReport*.zip' } | ForEach-Object { $_.Name -replace '^.*(sub-[ab])\.zip$', '$1' } | Sort-Object) }
                finally { $Archive.Dispose() }
            }
        }
        [pscustomobject]$Result
    }

    # Every case of one Describe, at most 3 at once; the result by the name of the case.
    function script:Invoke-Moments
    {
        param([object[]]$Cases)
        $Text = $script:OneMoment.ToString()
        $Tool = $script:Tool; $DirectScript = Join-Path $script:Direct 'ResourceInventory.ps1'; $Base = $script:TestBase; $Tenant = $script:Tenant; $Pwsh = Join-Path $PSHOME 'pwsh'
        $Results = @{}
        $Cases | ForEach-Object -ThrottleLimit 3 -Parallel { & ([scriptblock]::Create($using:Text)) $_ $using:Tool $using:DirectScript $using:Base $using:Tenant $using:Pwsh } | ForEach-Object { $Results[$_.Case.Name] = $_ }
        return $Results
    }
    function script:Get-StopLine { param([string[]]$Text) $Text | Where-Object { $_ -like '*Interrupted (Ctrl+C)*' } }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A wrapper run stopped by Ctrl+C at any moment' -Skip:$IsWindows -ForEach @(@{ Cases = $script:Moments }) {
    BeforeAll { $script:Results = script:Invoke-Moments -Cases $Cases }

    It 'ends with its line and its exit code: <Name>' -ForEach $script:Moments {
        $R = $script:Results[$Name]
        $Why = ($R.First.Text -join ' | ') + ' ' + $R.First.Error
        $R.First.Held | Should -BeTrue -Because $Why
        $R.First.Ended | Should -BeTrue -Because $Why
        $R.First.HeldLeft | Should -BeFalse -Because $Why
        $R.First.Copies | Should -BeNullOrEmpty
        $R.First.ExitCode | Should -Be $Code -Because $Why
        $Expected = @(if ($Line) { $Line -f $(if ($Folder) { $Folder } else { $R.Root }) })
        script:Get-StopLine $R.First.Text | Should -Be $Expected -Because $Why
        script:Get-StopLine $R.Log | Should -Be @(if (-not $Screen) { $Expected }) -Because ($R.Log -join ' | ')
        @($R.Left | Where-Object { $_ -like '.run-lock-*' -or $_ -like '.rda-stream-*' }) | Should -BeNullOrEmpty
        @($R.Left | Where-Object { $_ -like 'AllSubscriptions_*.zip' }).Count | Should -Be $(if ($Hold -like 'Resume state cleared*' -or $Hold -like 'Exit code *') { 1 } else { 0 })
    }

    It 'the next -Resume run ends clean with both reports in one zip: <Name>' -ForEach @($script:Moments | Where-Object { -not $_['HoldExit'] }) {
        $R = $script:Results[$Name]
        $Why = $R.Next.Text -join ' | '
        $R.Next.ExitCode | Should -Be 0 -Because $Why
        $R.ZipReports | Should -Be @('sub-a', 'sub-b') -Because $Why
        # With streams a stop as they start can come before or after a subscription is collected.
        if ($null -ne $Next) { $R.NextCollected | Should -Be @($Next) -Because $Why }
    }
}

Describe 'A direct run stopped by Ctrl+C' -Skip:$IsWindows -ForEach @(@{ Cases = $script:DirectMoments }) {
    BeforeAll {
        $script:DirectResults = script:Invoke-Moments -Cases @($Cases | ForEach-Object { $Copy = $_.Clone(); $Copy.Direct = $true; $Copy })
    }

    It 'ends with its line and its exit code: <Name>' -ForEach $script:DirectMoments {
        $R = $script:DirectResults[$Name]
        $Why = ($R.First.Text -join ' | ') + ' ' + $R.First.Error
        $R.First.Held | Should -BeTrue -Because $Why
        $R.First.Ended | Should -BeTrue -Because $Why
        $R.First.ExitCode | Should -Be $Code -Because $Why
        script:Get-StopLine $R.First.Text | Should -Be @($Line) -Because $Why
        # Held at the first line: nothing else came before the line of the stop.
        if ($Hold -eq '*') { @($R.First.Text | Where-Object { $_ }).Count | Should -Be 2 -Because $Why }
        if ($First) { @($R.First.Text | Where-Object { $_ })[0] | Should -BeLike ([WildcardPattern]::Escape($First.TrimEnd('*')) + '*') }
    }
}

Describe 'A direct run that stops by itself before it starts' -Skip:$IsWindows {
    BeforeAll {
        # Two more copies: one without a file the script needs, one whose masked screen does not start.
        foreach ($Copy in 'direct-nofile', 'direct-noscreen') { Copy-Item -LiteralPath $script:Direct -Destination (Join-Path $script:TestBase $Copy) -Recurse -Force }
        Remove-Item -LiteralPath (Join-Path $script:TestBase 'direct-nofile/Functions/AzModules.Functions.ps1') -Force
        Add-Content -LiteralPath (Join-Path $script:TestBase 'direct-noscreen/Functions/MaskedScreen.Functions.ps1') -Encoding utf8 -Value "`nfunction Start-RdaMaskedScreen { throw 'stand-in: it does not load' }"
    }

    It '<Name>: exit code 1, its error and no line of a stop, started with <Launch>' -ForEach @(
        foreach ($Launch in '-File', '-Command', '-Command with more after it')
        {
            @{ Name = 'a typed token that no names file holds'; Copy = 'direct'; Extra = '-SubscriptionID prod_11111111-2222-3333-4444-555555555555'; Expect = "ERROR: -SubscriptionID '*' cannot be used: it is a token of a masked run*"; Launch = $Launch }
            @{ Name = 'a typed token that no names file holds, masked'; Copy = 'direct'; Extra = '-SubscriptionID prod_11111111-2222-3333-4444-555555555555 -Obfuscate'; Expect = "ERROR: -SubscriptionID '*' cannot be used: it is a token of a masked run*"; Launch = $Launch }
            @{ Name = 'a masked screen that does not load'; Copy = 'direct-noscreen'; Extra = '-Obfuscate'; Expect = 'ERROR: -Obfuscate cannot be used: *stand-in: it does not load*'; Launch = $Launch }
            @{ Name = 'a file of the tool that is not there'; Copy = 'direct-nofile'; Extra = ''; Expect = 'ERROR: Required functions file not found: *AzModules.Functions.ps1'; Launch = $Launch }
        }
    ) {
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $Script = Join-Path $script:TestBase "$Copy/ResourceInventory.ps1"
        $Words = @('-TenantID', $script:Tenant, '-OutputDirectory', (Join-Path $CaseHome 'InventoryReports')) + @($Extra -split ' ' | Where-Object { $_ })
        $Arguments = if ($Launch -eq '-File') { @('-File', $Script) + $Words } else { @('-Command', ("& '{0}' {1}{2}" -f $Script, ($Words -join ' '), $(if ($Launch -ne '-Command') { '; "after: $LASTEXITCODE"' }))) }
        $Saved = @{}
        $Set = @{ HOME = $CaseHome; PSModulePath = $script:Tool.Modules; NO_COLOR = '1' }
        foreach ($Key in $Set.Keys) { $Saved[$Key] = [Environment]::GetEnvironmentVariable($Key); [Environment]::SetEnvironmentVariable($Key, $Set[$Key]) }
        try { $Text = @(& (Join-Path $PSHOME 'pwsh') -NoLogo -NoProfile -NonInteractive @Arguments 2>&1 | ForEach-Object { [string]$_ }); $Code = $LASTEXITCODE }
        finally { foreach ($Key in $Saved.Keys) { [Environment]::SetEnvironmentVariable($Key, $Saved[$Key]) } }
        $Why = $Text -join ' | '
        @($Text | Where-Object { $_ -like $Expect }).Count | Should -Be 1 -Because $Why
        script:Get-StopLine $Text | Should -BeNullOrEmpty -Because $Why
        if ($Launch -eq '-Command with more after it') { $Text[-1] | Should -Be 'after: 1' -Because $Why } else { $Code | Should -Be 1 -Because $Why }
    }
}

Describe 'A run stopped by Ctrl+C in a PowerShell session' -Skip:$IsWindows {
    BeforeAll {
        # An interactive pwsh in a pseudo-terminal. Each step is a line to type,
        # HELD (wait until something is held), CTRL+C (press it, then wait for the prompt),
        # or, as the last step, LEAVE (type exit 7, then wait for the end of the process).
        $script:Driver = Join-Path $script:TestBase 'session-driver.py'
        Set-Content -LiteralPath $script:Driver -Encoding utf8 -Value @'
import fcntl, json, os, pty, re, select, signal, struct, sys, termios, time
home, pwsh, steps = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
mark = os.path.join(home, 'holding')
pid, fd = pty.fork()
if pid == 0:
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    os.environ['TERM'] = 'dumb'
    os.execv(pwsh, [pwsh, '-NoProfile', '-NoLogo'])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack('HHHH', 50, 900, 0, 0))
buf = b''
def text():
    return re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', buf.decode('utf-8', 'replace')).replace('\r', '')
def pump(seconds, until):
    global buf
    end = time.time() + seconds
    while time.time() < end and not until():
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            try:
                d = os.read(fd, 65536)
            except OSError:
                return
            buf += d
            if b'\x1b[6n' in d:
                os.write(fd, b'\x1b[1;1R')
pump(60, lambda: 'PS ' in text())
os.write(fd, b"function prompt { 'REA' + 'DY> ' }\r")
pump(20, lambda: 'READY> ' in text())
for i, step in enumerate(steps):
    if step == 'HELD':
        pump(90, lambda: os.path.exists(mark))
        if os.path.exists(mark):
            os.remove(mark)
        else:
            sys.stdout.write('NOT HELD at step %d\n' % i)
        pump(2, lambda: False)
        continue
    if step == 'LEAVE':
        os.write(fd, b'exit 7\r')
        start, ended = time.time(), []
        def over():
            if not ended:
                done, status = os.waitpid(pid, os.WNOHANG)
                if done:
                    ended.append(status >> 8 if status & 127 == 0 else 'signal %d' % (status & 127))
            return bool(ended)
        while time.time() - start < 40 and not over():
            pump(0.2, lambda: False)
        if not over():
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        sys.stdout.write(text() + '\nleft: %s\n' % (ended[0] if ended else 'still open'))
        sys.exit(0)
    seen = text().count('READY> ')
    os.write(fd, b'\x03' if step == 'CTRL+C' else (step + '\r').encode())
    if i + 1 < len(steps) and steps[i + 1] == 'HELD':
        continue
    pump(60, lambda: text().count('READY> ') > seen)
os.kill(pid, signal.SIGKILL)
os.waitpid(pid, 0)
sys.stdout.write(text())
'@
        function script:Invoke-Session
        {
            param([string]$HoldLine, [string]$Run, [switch]$Stuck, [string]$Refused)
            $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
            New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
            $Scenario = Join-Path $CaseHome 'scenario.json'
            @{ Tenant = $script:Tenant; Subscriptions = @(@{ Id = $script:Tenant; Name = 'Sub A' }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
            $Own = '[System.IO.File]::WriteAllText("$HOME/holding", "x"); Start-Sleep -Seconds 60'
            # Two runs stopped; the session's own work stopped; a run that ends by itself with more work after it on its line, stopped in that work.
            $Steps = @($Run, 'HELD', 'CTRL+C', '"after: $LASTEXITCODE"', $Run, 'HELD', 'CTRL+C', '"after: $LASTEXITCODE"', $Own, 'HELD', 'CTRL+C', '"after: $LASTEXITCODE"', '$env:RDA_STANDIN_HOLDLINE = ""', ($Run + '; ' + $Own), 'HELD', 'CTRL+C', '"after: $LASTEXITCODE"')
            # Two runs stopped while a call never answers; the session works on for longer than such a process gets to end, and is then left.
            if ($Stuck) { $Steps = @($Run, 'HELD', 'CTRL+C', '"after: $LASTEXITCODE"', $Run, 'HELD', 'CTRL+C', 'Start-Sleep -Seconds 9; "after: $LASTEXITCODE"', 'LEAVE') }
            # A run that is refused and one that is stopped, in turn; then the session's own work is stopped.
            if ($Refused) { $Steps = @($Refused, '"after: $LASTEXITCODE"', $Run, 'HELD', 'CTRL+C', '"after: $LASTEXITCODE"', $Refused, '"after: $LASTEXITCODE"', $Own, 'HELD', 'CTRL+C', '"after: $LASTEXITCODE"') }
            $Saved = @{}
            $Set = @{ RDA_STANDIN_STUCK = $(if ($Stuck) { '1' } else { '' }); HOME = $CaseHome; PSModulePath = $script:Tool.Modules; PATH = $script:Tool.Bin + ':' + $env:PATH; RDA_STANDIN_AZURE = $Scenario; RDA_STANDIN_HOME = $CaseHome; NO_COLOR = '1'; RDA_STANDIN_HOLDLINE = $HoldLine }
            foreach ($Key in $Set.Keys) { $Saved[$Key] = [Environment]::GetEnvironmentVariable($Key); [Environment]::SetEnvironmentVariable($Key, $Set[$Key]) }
            try { $Text = @(& $script:Python.Source $script:Driver $CaseHome (Join-Path $PSHOME 'pwsh') (ConvertTo-Json -InputObject $Steps -Compress) 2>&1 | ForEach-Object { [string]$_ }) }
            finally { foreach ($Key in $Saved.Keys) { [Environment]::SetEnvironmentVariable($Key, $Saved[$Key]) } }
            [pscustomobject]@{ Text = $Text; Stops = @($Text | Where-Object { $_ -like 'Interrupted (Ctrl+C)*' }); After = @($Text | Where-Object { $_ -match '^after: \S*$' } | ForEach-Object { $_ -replace '^after: ', '' }); Left = @($Text | Where-Object { $_ -like 'left: *' }) }
        }
    }
    BeforeEach { if (-not $script:Python) { Set-ItResult -Skipped -Because 'the pseudo-terminal needs python3' } }

    It 'the wrapper: 130 and one line for each stop, and nothing once the run is over' {
        $R = script:Invoke-Session -HoldLine 'Subscriptions to process:*' -Run ("& '{0}' -TenantID {1} -ParallelStreams 1 -SkipMetrics -SkipConsumption" -f $script:Tool.Wrapper, $script:Tenant)
        $Why = $R.Text -join ' | '
        $R.Stops | Should -Be @(@('Interrupted (Ctrl+C) before anything was collected. To go on, run the same command again.') * 2) -Because $Why
        $R.After | Should -Be @('130', '130', '130', '0') -Because $Why
        @($R.Text | Where-Object { $_ -like 'Exit code 0:*' }).Count | Should -Be 1 -Because $Why
    }

    It 'a masked direct run: 130 and one line for a stop at its first line, 1 and no line when it is refused' {
        $Command = "& '{0}' -TenantID {1} -OutputDirectory `"`$HOME/InventoryReports`" -Service 'VMDisk' -Obfuscate" -f (Join-Path $script:Direct 'ResourceInventory.ps1'), $script:Tenant
        $R = script:Invoke-Session -HoldLine 'Masked run (-Obfuscate)*' -Run ($Command + ' -SubscriptionID ' + $script:Tenant) -Refused ($Command + ' -SubscriptionID prod_11111111-2222-3333-4444-555555555555')
        $Why = $R.Text -join ' | '
        $R.Stops | Should -Be @('Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.') -Because $Why
        $R.After | Should -Be @('1', '130', '1', '1') -Because $Why
    }

    It '<Name>, stopped while a call never answers: the session works on, and closes when it is left' -ForEach @(@{ Name = 'the wrapper' }, @{ Name = 'a direct run' }) {
        $R = if ($Name -eq 'the wrapper') { script:Invoke-Session -Stuck -HoldLine 'Subscriptions to process:*' -Run ("& '{0}' -TenantID {1} -ParallelStreams 1 -SkipMetrics -SkipConsumption" -f $script:Tool.Wrapper, $script:Tenant) }
        else { script:Invoke-Session -Stuck -HoldLine '*Checking Version' -Run ("& '{0}' -TenantID {1} -SubscriptionID {1} -OutputDirectory `"`$HOME/InventoryReports`" -Service 'VMDisk'" -f (Join-Path $script:Direct 'ResourceInventory.ps1'), $script:Tenant) }
        $Why = $R.Text -join ' | '
        $R.Stops.Count | Should -Be 2 -Because $Why
        $R.After | Should -Be @('130', '130') -Because $Why
        $R.Left | Should -Be @('left: 7') -Because $Why
    }

    It 'a direct run: 130 and one line for each stop, and nothing once the run is over' {
        # The run that ends by itself: stopped by its own check of -Service, exit code 1.
        $R = script:Invoke-Session -HoldLine '*Checking Version' -Run ("& '{0}' -TenantID {1} -SubscriptionID {1} -OutputDirectory `"`$HOME/InventoryReports`" -Service `$(if (`$env:RDA_STANDIN_HOLDLINE) {{ 'VMDisk' }} else {{ 'NoSuchName' }})" -f (Join-Path $script:Direct 'ResourceInventory.ps1'), $script:Tenant)
        $Why = $R.Text -join ' | '
        $R.Stops | Should -Be @(@('Interrupted (Ctrl+C) before the report was finished. A direct run keeps no state: run the same command again.') * 2) -Because $Why
        $R.After | Should -Be @('130', '130', '130', '1') -Because $Why
    }
}

Describe 'When the part that sees a Ctrl+C cannot be loaded' -Skip:$IsWindows {
    It 'one line says so at the start and the run goes on to its end' {
        $CaseHome = Join-Path $script:TestBase 'nocompile'
        New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
        $Scenario = Join-Path $CaseHome 'scenario.json'
        @{ Tenant = $script:Tenant; Subscriptions = @(@{ Id = 'sub-a'; Name = 'Sub A' }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
        $env:RDA_STANDIN_NOCOMPILE = '1'
        try { $R = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $Scenario -Tenant $script:Tenant -Streams 1 -ExtraArguments '-SkipMetrics', '-SkipConsumption' }
        finally { Remove-Item -Path 'Env:RDA_STANDIN_NOCOMPILE' }
        $Why = $R.Text -join ' | '
        $R.ExitCode | Should -Be 0 -Because $Why
        $Lines = @($R.Text | Where-Object { $_ })
        $Lines[0] | Should -Be 'WARNING: Could not set up the line this run prints when it is stopped by Ctrl+C: stand-in: no compiler here. The run goes on. A Ctrl+C can then end it with no line and with exit code 0.' -Because $Why
        @($Lines | Where-Object { $_ -like '*is stopped by Ctrl+C*' }).Count | Should -Be 1 -Because $Why
    }
}
