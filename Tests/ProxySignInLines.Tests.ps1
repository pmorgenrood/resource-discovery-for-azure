# The user and the password of a proxy address stay out of what a run of every
# subscription prints and writes.
#
# .NET writes the whole address of a proxy into the text of an error, with the
# user and password of HTTPS_PROXY in it. Here an Azure call fails with such a
# text at each place where the wrapper or a stream repeats the error: the
# tenant's subscription list (an error, and a warning), a subscription that
# fails one at a time, in a stream, and alone in a run with streams. Neither the
# screen nor any file of the run (transcript, failure logs, resume state, zip)
# holds the user or the password; the host of the proxy stays, so the cause can
# still be read. Plain and with -Obfuscate.
#
# Each run is a pwsh process of its own from a copy of the tool, with stand-in Az
# modules (Helpers/WrapperProcessHarness.ps1) and a stand-in ResourceInventory.ps1.
# Linux and macOS only, as the other tests that run the wrapper as a process.
#
# Run with: Invoke-Pester ./Tests/ProxySignInLines.Tests.ps1 -Output Detailed

BeforeDiscovery {
    $script:Plain = @(
        @{ Name = 'a subscription fails, one at a time'; Streams = 1; Subs = 'sub-a', 'sub-b'; Fail = 'sub-a'; Code = 2; Line = 'ERROR processing subscription Name sub-a: *' }
        @{ Name = 'a subscription fails in one of two streams'; Streams = 2; Subs = 'sub-a', 'sub-b'; Fail = 'sub-a'; Code = 2; Line = '*ERROR processing Name sub-a: *' }
        @{ Name = 'the only subscription of a run with streams fails'; Streams = 2; Subs = @('sub-a'); Fail = 'sub-a'; Code = 2; Line = 'ERROR processing subscription Name sub-a: *' }
        @{ Name = 'the subscription list fails'; Streams = 1; Subs = @('sub-a'); List = 'error'; Code = 1; Line = 'ERROR: Get-AzSubscription failed for tenant *' }
        @{ Name = 'the subscription list is empty, with a warning'; Streams = 1; Subs = @(); List = 'warning'; Code = 1; Line = '  - *' }
        @{ Name = 'the check of the subscription list alone fails'; Streams = 1; Subs = @('sub-a'); List = 'error'; Extra = @('-PreflightOnly'); Code = 1; Line = '*' }
    )
    $script:Cases = $script:Plain + @($script:Plain[0..2] | ForEach-Object { $Copy = $_.Clone(); $Copy.Name += ', masked'; $Copy.Extra = @('-Obfuscate'); $Copy.Line = '*'; $Copy })
}

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('ProxySignInLinesTest_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    # Made up, and put together here, so no address with a password stands in this file.
    $script:User = 'made-user'
    $script:Word = 'q1%40x7%2Fz3'
    $script:Proxy = 'http://' + $script:User + ':' + $script:Word + '@proxy.example.test:8080/'
    $script:EarlierProxy = $env:HTTPS_PROXY
    if ($IsWindows) { return }
    $env:HTTPS_PROXY = $script:Proxy

    $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
    # An advanced function, as an Az cmdlet is one: PowerShell writes the text of
    # an error that leaves it into the transcript, also when it is caught.
    $Refusal = @'
function Invoke-StandInRefusal
{
    [CmdletBinding()] param()
    $Text = "The proxy tunnel request to proxy '{0}' failed with status code '403'." -f $env:HTTPS_PROXY
    $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Text, [System.Net.Http.HttpRequestException]::new($Text)), 'StandIn', 'NotSpecified', $null))
}

'@
    $Inventory = Join-Path (Split-Path -Parent $script:Tool.Wrapper) 'ResourceInventory.ps1'
    $InventoryText = Get-Content -LiteralPath $Inventory -Raw
    $Mark = '$Stamp = (Get-Date -Format'
    if (-not $InventoryText.Contains($Mark)) { throw 'The stand-in ResourceInventory.ps1 has changed; this test adds its failure to it.' }
    Set-Content -LiteralPath $Inventory -Encoding utf8 -NoNewline -Value $InventoryText.Replace($Mark, $Refusal + "if (@(`$Scenario.RefusedIds) -contains `$SubscriptionID) { Invoke-StandInRefusal }`nif (@(`$Scenario.HoldIds) -contains `$SubscriptionID) { Set-Content -LiteralPath (Join-Path `$CaseHome 'held') -Value '1'; for (`$i = 0; `$i -lt 600; `$i++) { Start-Sleep -Milliseconds 200 } }`n" + $Mark)
    $Accounts = Join-Path $script:Tool.Modules 'Az.Accounts/99.0.0/Az.Accounts.psm1'
    $AccountsText = Get-Content -LiteralPath $Accounts -Raw
    $Mark = '    @($Scenario.Subscriptions | ForEach-Object {'
    if (-not $AccountsText.Contains($Mark)) { throw 'The stand-in Az.Accounts has changed; this test adds its failure to it.' }
    Set-Content -LiteralPath $Accounts -Encoding utf8 -NoNewline -Value ($Refusal + $AccountsText.Replace($Mark, "    if (`$Scenario.List -eq 'error') { Invoke-StandInRefusal }`n    if (`$Scenario.List -eq 'warning') { try { Invoke-StandInRefusal } catch { Write-Warning `$_.Exception.Message } }`n" + $Mark))

    $script:OneRun = {
        param([hashtable]$Case, [object]$Tool, [string]$TestBase, [string]$Tenant, [string]$Harness)
        . $Harness
        $CaseHome = Join-Path $TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $Root = Join-Path $CaseHome 'InventoryReports'
        $null = New-Item -ItemType Directory -Path $Root -Force
        $Scenario = Join-Path $CaseHome 'scenario.json'
        @{ Tenant = $Tenant; List = [string]$Case['List']; RefusedIds = @($Case['Fail'] | Where-Object { $_ }); Subscriptions = @($Case.Subs | ForEach-Object { @{ Id = $_; Name = ('Name ' + $_) } }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
        $R = Invoke-RdaWrapperProcess -Tool $Tool -CaseHome $CaseHome -Scenario $Scenario -Tenant $Tenant -Streams $Case.Streams -ExtraArguments @($Case['Extra'] | Where-Object { $_ })
        # Every file of the run, and every text entry of its zips, by name.
        $Files = @{}
        foreach ($File in @(Get-ChildItem -LiteralPath $CaseHome -Recurse -Force -File))
        {
            if ($File.Extension -ne '.zip') { $Files[$File.Name] = [System.IO.File]::ReadAllText($File.FullName); continue }
            $Archive = [System.IO.Compression.ZipFile]::OpenRead($File.FullName)
            try
            {
                foreach ($Entry in $Archive.Entries)
                {
                    if ($Entry.Name -like '*.zip') { continue }
                    $Reader = [System.IO.StreamReader]::new($Entry.Open())
                    try { $Files[$File.Name + ':' + $Entry.Name] = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
                }
            }
            finally { $Archive.Dispose() }
        }
        [pscustomobject]@{ Name = $Case.Name; ExitCode = $R.ExitCode; Text = $R.Text; Error = $R.Error; Files = $Files }
    }
}

AfterAll {
    $env:HTTPS_PROXY = $script:EarlierProxy
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A run whose Azure calls fail at a proxy with a user and password' -Skip:$IsWindows -ForEach @(@{ All = $script:Cases }) {
    BeforeAll {
        $Text = $script:OneRun.ToString()
        $Tool = $script:Tool; $Base = $script:TestBase; $Tenant = $script:Tenant; $Harness = Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1'
        $script:Results = @{}
        $All | ForEach-Object -ThrottleLimit 3 -Parallel { & ([scriptblock]::Create($using:Text)) $_ $using:Tool $using:Base $using:Tenant $using:Harness } | ForEach-Object { $script:Results[$_.Name] = $_ }
    }

    It 'shows the host of the proxy, and its user and password nowhere: <Name>' -ForEach $script:Cases {
        $R = $script:Results[$Name]
        $Shown = ($R.Text -join "`n") + "`n" + $R.Error
        $R.ExitCode | Should -Be $Code -Because $Shown
        @($R.Text | Where-Object { $_ -like $Line -and $_.Contains("proxy 'http://***@proxy.example.test:8080/'") }).Count | Should -BeGreaterThan 0 -Because $Shown
        foreach ($Secret in $script:User, $script:Word, [uri]::UnescapeDataString($script:Word))
        {
            $Shown.Contains($Secret) | Should -BeFalse -Because $Shown
            @($R.Files.Keys | Where-Object { $R.Files[$_].Contains($Secret) }) | Should -BeNullOrEmpty
        }
    }

    It 'cleans the transcript of a run stopped by Ctrl+C too, which still ends with 130' {
        $Perl = Get-Command -Name perl -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $Perl) { Set-ItResult -Skipped -Because 'perl is not there to start the run with Ctrl+C (SIGINT) at its default'; return }
        $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $Root = Join-Path $CaseHome 'InventoryReports'
        $null = New-Item -ItemType Directory -Path $Root -Force
        $Scenario = Join-Path $CaseHome 'scenario.json'
        @{ Tenant = $script:Tenant; RefusedIds = @('sub-a'); HoldIds = @('sub-b'); Subscriptions = @('sub-a', 'sub-b' | ForEach-Object { @{ Id = $_; Name = ('Name ' + $_) } }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Scenario -Encoding utf8
        $Info = [System.Diagnostics.ProcessStartInfo]::new($Perl.Source)
        foreach ($Arg in '-e', '$SIG{INT} = "DEFAULT"; exec { $ARGV[0] } @ARGV or die "exec: $!"', (Join-Path $PSHOME 'pwsh'), '-NoLogo', '-NoProfile', '-NonInteractive', '-File', $script:Tool.Wrapper, '-TenantID', $script:Tenant, '-ParallelStreams', '1') { $Info.ArgumentList.Add($Arg) }
        $Info.UseShellExecute = $false
        $Info.RedirectStandardInput = $true
        $Info.RedirectStandardOutput = $true
        $Info.RedirectStandardError = $true
        $Info.Environment['HOME'] = $CaseHome
        $Info.Environment['PSModulePath'] = $script:Tool.Modules
        $Info.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
        $Info.Environment['PATH'] = $script:Tool.Bin + [IO.Path]::PathSeparator + $env:PATH
        $Info.Environment['RDA_STANDIN_AZURE'] = $Scenario
        $Info.Environment['RDA_STANDIN_HOME'] = $CaseHome
        $Info.Environment['NO_COLOR'] = '1'
        $Proc = [System.Diagnostics.Process]::Start($Info)
        try
        {
            $Proc.StandardInput.Close()
            $Out = $Proc.StandardOutput.ReadToEndAsync()
            $Err = $Proc.StandardError.ReadToEndAsync()
            $Deadline = (Get-Date).AddSeconds(120)
            while (-not (Test-Path -LiteralPath (Join-Path $CaseHome 'held')) -and -not $Proc.HasExited -and (Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 200 }
            if (-not $Proc.HasExited) { Start-Sleep -Seconds 1; & kill -s INT $Proc.Id }
            $Proc.WaitForExit(60000) | Should -BeTrue
        }
        finally { if (-not $Proc.HasExited) { $Proc.Kill($true) } }
        $Shown = [string]$Out.Result + "`n" + [string]$Err.Result
        $Proc.ExitCode | Should -Be 130 -Because $Shown
        $Transcript = [System.IO.File]::ReadAllText(@(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter 'RunAllSubscriptions_transcript_*')[0].FullName)
        $Transcript.Contains("proxy 'http://***@proxy.example.test:8080/'") | Should -BeTrue -Because $Transcript
        foreach ($Secret in $script:User, $script:Word)
        {
            $Transcript.Contains($Secret) | Should -BeFalse -Because $Transcript
            $Shown.Contains($Secret) | Should -BeFalse -Because $Shown
        }
    }

    It 'keeps the cause in the transcript, the failure log and the resume state: <Name>' -ForEach @($script:Cases | Where-Object { $_['Fail'] }) {
        $R = $script:Results[$Name]
        foreach ($Wanted in 'RunAllSubscriptions_transcript_*', 'RunAllSubscriptions_failures_*', '.resume-state-*')
        {
            @($R.Files.Keys | Where-Object { $_ -like $Wanted -and $R.Files[$_].Contains('***@proxy.example.test') }).Count | Should -BeGreaterThan 0 -Because ('{0} of {1}' -f $Wanted, ($R.Files.Keys -join ', '))
        }
    }
}
