# The AVD user count tests make stand-ins for Az and tool commands that the host may not have.
# The test files run one after another in one session, so a stand-in left behind would hide the
# real command from a later file (a later context switch test then reads an empty Get-AzContext).
# This test runs each AVD user count test file that makes such stand-ins in a fresh session and
# checks that the commands there are the same before and after.
# Run with: Invoke-Pester ./Tests/AVDUsersStandIns.Tests.ps1 -Output Detailed

Describe 'The AVD user count tests leave no stand-in command behind' {
    It 'Get-AzContext, Invoke-AzRestMethod and Write-Log are the same commands after <TestFile> as before it' -ForEach @(
        # Tests/AVDUsers.Tests.ps1 loads the tool's own functions (Functions/Common.Functions.ps1), which stay in
        # the session as they do after every test file that loads them: there they are loaded first (PreloadCommon),
        # so the check shows only what the file leaves beyond them.
        @{ TestFile = 'Tests/AVDUsers.Tests.ps1'; PreloadCommon = $true }
        @{ TestFile = 'Tests/AVDUsersKql.Tests.ps1'; PreloadCommon = $false }
    ) {
        $Root = Split-Path $PSScriptRoot -Parent
        $Child = @'
param([string]$TestFile, [string]$PreloadCommon)
if ($PreloadCommon) { . $PreloadCommon }
$Names = 'Get-AzContext', 'Invoke-AzRestMethod', 'Write-Log'
$Show = { param($N) @(Get-Command -Name $N -ErrorAction SilentlyContinue | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.CommandType, $(if ($_.CommandType -eq 'Function') { ([string]$_.Definition).Length } else { '' }) }) -join ';' }
$Before = foreach ($N in $Names) { & $Show $N }
$Config = New-PesterConfiguration
$Config.Run.Path = @($TestFile)
$Config.Run.PassThru = $true
$Config.Output.Verbosity = 'None'
$Result = Invoke-Pester -Configuration $Config
$After = foreach ($N in $Names) { & $Show $N }
'RAN {0}' -f $Result.TotalCount
'BEFORE ' + ($Before -join ',')
'AFTER ' + ($After -join ',')
'@
        # The fresh session is started by process handle and has 10 minutes to end: one still open then is
        # stopped (that process and its children only) and fails this test, so it cannot hold the whole run.
        $File = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('AvdStandIns-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        try
        {
            Set-Content -LiteralPath $File -Value $Child -Encoding utf8
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $File, '-TestFile', (Join-Path $Root $TestFile), '-PreloadCommon', $(if ($PreloadCommon) { Join-Path $Root 'Functions/Common.Functions.ps1' } else { '' }))) { $Info.ArgumentList.Add([string]$Arg) }
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $Proc.StandardInput.Close()
            $StdOut = $Proc.StandardOutput.ReadToEndAsync()
            $StdErr = $Proc.StandardError.ReadToEndAsync()
            $Ended = $Proc.WaitForExit(600000)
            if (-not $Ended) { $Proc.Kill($true) }
            $Proc.WaitForExit()
            $Ended | Should -BeTrue -Because ('{0} in a fresh session did not end within 600 seconds and was stopped' -f $TestFile)
            $Out = @(([string]$StdOut.Result + "`n" + [string]$StdErr.Result) -split "`r?`n")
        }
        finally { Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue }
        $Ran = @($Out | Where-Object { $_ -like 'RAN *' })
        $Ran.Count | Should -Be 1 -Because 'the child session reports how many tests it ran'
        [int]($Ran[0] -replace '^RAN ', '') | Should -BeGreaterThan 0
        $Before = @($Out | Where-Object { $_ -like 'BEFORE *' })[0]
        $After = @($Out | Where-Object { $_ -like 'AFTER *' })[0]
        $After -replace '^AFTER ', '' | Should -Be ($Before -replace '^BEFORE ', '')
    }
}
