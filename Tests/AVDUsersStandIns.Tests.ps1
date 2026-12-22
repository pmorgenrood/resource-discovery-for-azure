# The AVD user count tests and the Fabric capacity tests make stand-ins for Az and tool commands
# that the host may not have.
# The test files run one after another in one session, so a stand-in left behind would hide the
# real command from a later file (a later context switch test then reads an empty Get-AzContext).
# This test runs each of those test files that makes such stand-ins in a fresh session and
# checks that the commands there are the same before and after.
# Run with: Invoke-Pester ./Tests/AVDUsersStandIns.Tests.ps1 -Output Detailed

Describe 'The AVD user count and Fabric capacity tests leave no stand-in command behind' {
    It 'Get-AzContext, Invoke-AzRestMethod and Write-Log are the same commands after <TestFile> as before it' -ForEach @(
        # Tests/AVDUsers.Tests.ps1 loads the tool's own functions (Functions/Common.Functions.ps1), which stay in
        # the session as they do after every test file that loads them: there they are loaded first (PreloadCommon),
        # so the check shows only what the file leaves beyond them.
        @{ TestFile = 'Tests/AVDUsers.Tests.ps1'; PreloadCommon = $true; PreloadLog = $false }
        @{ TestFile = 'Tests/AVDUsersKql.Tests.ps1'; PreloadCommon = $false; PreloadLog = $false }
        # A Write-Log the session has before the file (as after a test file that defined its own): the file uses
        # it and must leave it as it was, not put another one of the same length in its place. (Tests/AVDUsers.Tests.ps1
        # loads the tool's own Write-Log, which takes that place by design, so this case is on the other file.)
        @{ TestFile = 'Tests/AVDUsersKql.Tests.ps1'; PreloadCommon = $false; PreloadLog = $true }
        # An empty Invoke-AzRestMethod left behind hides the real cmdlet, or a compiled one of that name
        # in a later test file, and answers nothing in its place.
        @{ TestFile = 'Tests/FabricCapacities.Tests.ps1'; PreloadCommon = $false; PreloadLog = $false }
    ) {
        $Root = Split-Path $PSScriptRoot -Parent
        $Child = @'
param([string]$TestFile, [string]$PreloadCommon, [string]$PreloadLog)
if ($PreloadCommon) { . $PreloadCommon }
if ($PreloadLog) { function global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) 'kept' } }
$Names = 'Get-AzContext', 'Invoke-AzRestMethod', 'Write-Log'
# A function is shown with a hash of its whole text: another text of the same length is another command.
$Sha = [System.Security.Cryptography.SHA256]::Create()
$Show = { param($N) @(Get-Command -Name $N -ErrorAction SilentlyContinue | ForEach-Object { '{0}|{1}|{2}' -f $_.Name, $_.CommandType, $(if ($_.CommandType -eq 'Function') { [System.BitConverter]::ToString($Sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes([string]$_.Definition))) } else { '' }) }) -join ';' }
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
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $File, '-TestFile', (Join-Path $Root $TestFile), '-PreloadCommon', $(if ($PreloadCommon) { Join-Path $Root 'Functions/Common.Functions.ps1' } else { '' }), '-PreloadLog', $(if ($PreloadLog) { '1' } else { '' }))) { $Info.ArgumentList.Add([string]$Arg) }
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
