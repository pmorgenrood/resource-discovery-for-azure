# Requires -Modules Pester
# =============================================================================
# BoundedAzCallsSession.Tests.ps1
#
# The test files run one after another in one session. A test file that leaves
# a global function named like an Az cmdlet hides that cmdlet from every later
# file: Get-Command finds the function first. Tests/BoundedAzCalls.Tests.ps1
# builds compiled cmdlets with the Az names, so that its calls go through the
# bounded runspace; with an empty Invoke-AzRestMethod function left in the
# session, its role check call runs that function inline, gets no answer and
# reads it as 'HTTP 0'. Without the set-aside in that file's BeforeAll, whether
# that test passes depends on which files run ahead of it in the same session.
# Tests/BoundedAzCallForms.Tests.ps1 puts a Wait-RdaNetworkRecovery that throws
# in place of the real one for its own tests; left in the session, it would be
# the one a later file runs.
#
# These tests run each of those files in a fresh session that holds the
# function it changes, and check that every test there passes and that the
# function is the same one afterwards.
#
# No Azure. Run with:
#   Invoke-Pester ./Tests/BoundedAzCallsSession.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent

    # Runs $TestFile with Pester in a fresh pwsh, after $Setup, and returns the lines the child wrote: one
    # 'RAN <count> FAILED <count>' line, a 'NOT PASSED' line per failed test, and 'KEPT True' when
    # function $Name is the same one afterwards.
    function script:Invoke-RdaSessionChild
    {
        param([string]$Setup, [string]$Name, [string]$TestFile)
        $Child = @'
param([string]$TestFile, [string]$Name, [string]$Setup)
. ([scriptblock]::Create($Setup))
$Before = [string](Get-Command -Name $Name -CommandType Function).ScriptBlock
$Config = New-PesterConfiguration
$Config.Run.Path = @($TestFile)
$Config.Run.PassThru = $true
$Config.Output.Verbosity = 'None'
$Result = Invoke-Pester -Configuration $Config
'RAN {0} FAILED {1}' -f $Result.TotalCount, $Result.FailedCount
foreach ($Test in @($Result.Failed)) { 'NOT PASSED ' + $Test.ExpandedPath + ' | ' + (([string]$Test.ErrorRecord[0].Exception.Message) -replace '\s+', ' ') }
$Now = Get-Command -Name $Name -ErrorAction SilentlyContinue
'KEPT ' + [string]($null -ne $Now -and $Now.CommandType -eq 'Function' -and [string]$Now.ScriptBlock -ceq $Before)
'@
        # The fresh session is started by process handle and has 10 minutes to end: one still open then is
        # stopped (that process and its children only) and fails the test, so it cannot hold the whole run.
        $File = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('BoundedAzSession-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        try
        {
            Set-Content -LiteralPath $File -Value $Child -Encoding utf8
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $File, '-TestFile', $TestFile, '-Name', $Name, '-Setup', $Setup)) { $Info.ArgumentList.Add([string]$Arg) }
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
            @(([string]$StdOut.Result + "`n" + [string]$StdErr.Result) -split "`r?`n")
        }
        finally { Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'The bounded call tests in a session that holds an Az stand-in function' {
    It 'pass, and leave the stand-in function as it was' {
        $Out = script:Invoke-RdaSessionChild -Setup 'function global:Invoke-AzRestMethod { param($Uri, $ResourceId, $Path, $Method) }' -Name 'Invoke-AzRestMethod' -TestFile (Join-Path $script:Root 'Tests/BoundedAzCalls.Tests.ps1')
        $Ran = @($Out | Where-Object { $_ -like 'RAN *' })
        $Ran.Count | Should -Be 1 -Because 'the child session reports how many tests it ran'
        $Ran[0] | Should -Match '^RAN [1-9]\d* FAILED 0$' -Because (@($Out | Where-Object { $_ -like 'NOT PASSED *' }) -join '; ')
        $Out | Should -Contain 'KEPT True'
    }
}

Describe 'The bounded call form tests in a session that has loaded Functions/Common.Functions.ps1' {
    It 'pass, and leave the real Wait-RdaNetworkRecovery in the session' {
        $Setup = ". '{0}'" -f (Join-Path $script:Root 'Functions/Common.Functions.ps1').Replace("'", "''")
        $Out = script:Invoke-RdaSessionChild -Setup $Setup -Name 'Wait-RdaNetworkRecovery' -TestFile (Join-Path $script:Root 'Tests/BoundedAzCallForms.Tests.ps1')
        $Ran = @($Out | Where-Object { $_ -like 'RAN *' })
        $Ran.Count | Should -Be 1 -Because 'the child session reports how many tests it ran'
        $Ran[0] | Should -Match '^RAN [1-9]\d* FAILED 0$' -Because (@($Out | Where-Object { $_ -like 'NOT PASSED *' }) -join '; ')
        $Out | Should -Contain 'KEPT True'
    }
}
