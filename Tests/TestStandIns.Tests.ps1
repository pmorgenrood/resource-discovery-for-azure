# Test files that make a stand-in function in the global scope must take it away again.
# The test files can run one after another in one session, and a stand-in that stays hides
# the real command from every file after it: a context switch test reads a made-up
# Get-AzContext, and a collector test calls a Write-Log that belongs to another file.
#
# Remove-Item removes nothing, and reports no error, when the function path holds a scope
# word between 'Function:' and the name. The plain path (Function:\Name) removes the function.
#
#   - The first test reads every test file and finds no Remove-Item with such a path.
#   - The others run a test file in a fresh session and check that the commands it makes
#     stand-ins for are the same at the end of the file as at its start. One of them puts a
#     Write-Log in the session first: a stand-in that takes the place of a function that is
#     there already must put that function back, not only take itself away. One runs in a
#     session with no Az module, where a test file makes the stand-ins a host with Az never needs.
#   - Every test file that runs a collector that reads VM sizes (Services/Compute/VirtualMachines.ps1,
#     Services/Containers/VMSS.ps1) runs after BoundedAzCalls in one session with an empty home (no
#     saved sign-in): it must bring the Azure context it needs.
#   - Tests/AVDUsers.Tests.ps1 runs in a fresh session with no Az module, once holding only the network stop
#     flag and once only the direct run flag: at the end of the file the flags are as at its start, and the three variables
#     the tests keep their own state in and the two stand-in commands the file made are gone again.
#
# Each fresh session is started by process handle with a deadline (Invoke-ChildSession): one
# that does not end is stopped and fails its test, so it cannot hold the whole run.
#
# Run with: Invoke-Pester ./Tests/TestStandIns.Tests.ps1 -Output Detailed

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:PesterPath = (Get-Module -Name Pester | Sort-Object -Property Version -Descending | Select-Object -First 1).Path

    # Runs $Script in a fresh pwsh and returns its output lines. The session is started by process handle
    # and has $TimeoutSeconds to end: one still open then is stopped (that process and its children only)
    # and the call throws, naming $What. -Environment sets variables for that session only.
    function script:Invoke-ChildSession
    {
        param([string]$Script, [string[]]$Arguments = @(), [int]$TimeoutSeconds = 600, [hashtable]$Environment = @{}, [string]$What = 'The fresh session')
        $File = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('TestStandIns-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
        Set-Content -LiteralPath $File -Value $Script -Encoding utf8
        try
        {
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $File) + @($Arguments)) { $Info.ArgumentList.Add([string]$Arg) }
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            foreach ($Key in $Environment.Keys) { $Info.Environment[[string]$Key] = [string]$Environment[$Key] }
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $script:LastChildId = $Proc.Id
            $Proc.StandardInput.Close()
            $Out = $Proc.StandardOutput.ReadToEndAsync()
            $Err = $Proc.StandardError.ReadToEndAsync()
            if (-not $Proc.WaitForExit($TimeoutSeconds * 1000))
            {
                $Proc.Kill($true)
                $Proc.WaitForExit()
                throw ('{0} did not end within {1} seconds and was stopped.' -f $What, $TimeoutSeconds)
            }
            $Proc.WaitForExit()
            return @(([string]$Out.Result + "`n" + [string]$Err.Result) -split "`r?`n")
        }
        finally { Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue }
    }

    # Runs one test file in a fresh session. Returns how many tests ran there and, for each
    # named command, what the session finds under that name at the start and at the end
    # (its kind and, for a function, a hash of its text). -Preload names functions that the
    # session holds in its global scope before the file runs. -NoAzModules: the session finds
    # only PowerShell's own modules and Pester, as a host with no Az module installed.
    function script:Get-CommandsAroundTestFile
    {
        param([string]$TestFile, [string[]]$Names, [string[]]$Preload = @(), [switch]$NoAzModules)
        $Child = @'
param([string]$TestFile, [string]$NameList, [string]$PreloadList, [string]$PesterPath)
if ($PesterPath)
{
    Import-Module $PesterPath
    $env:PSModulePath = Join-Path $PSHOME 'Modules'
}
$Names = $NameList -split ','
foreach ($N in @($PreloadList -split ',' | Where-Object { $_ }))
{
    Set-Item -Path ('Function:\global:' + $N) -Value ([scriptblock]::Create('param([string]$Message, [string]$Severity) "in the session at the start: $Message"'))
}
$Show = {
    param($N)
    @(Get-Command -Name $N -ErrorAction SilentlyContinue | ForEach-Object {
            $Text = if ($_.CommandType -eq 'Function') { [BitConverter]::ToString([System.Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes([string]$_.Definition))).Substring(0, 11) } else { '' }
            '{0}|{1}|{2}' -f $_.Name, $_.CommandType, $Text
        }) -join ';'
}
$AtStart = foreach ($N in $Names) { '{0}={1}' -f $N, (& $Show $N) }
$Config = New-PesterConfiguration
$Config.Run.Path = @($TestFile)
$Config.Run.PassThru = $true
$Config.Output.Verbosity = 'None'
$Result = Invoke-Pester -Configuration $Config
$AtEnd = foreach ($N in $Names) { '{0}={1}' -f $N, (& $Show $N) }
'RAN {0}' -f $Result.TotalCount
'START ' + ($AtStart -join ',')
'END ' + ($AtEnd -join ',')
'@
        $Arguments = @('-TestFile', (Join-Path $script:RepoRoot $TestFile), '-NameList', ($Names -join ','), '-PreloadList', ($Preload -join ','), '-PesterPath', $(if ($NoAzModules) { $script:PesterPath } else { '' }))
        $Out = @(script:Invoke-ChildSession -Script $Child -Arguments $Arguments -What ('{0} in a fresh session' -f $TestFile))
        $Ran = @($Out | Where-Object { $_ -like 'RAN *' })
        [pscustomobject]@{
            Ran     = if ($Ran.Count -eq 1) { [int]($Ran[0] -replace '^RAN ', '') } else { -1 }
            AtStart = [string](@($Out | Where-Object { $_ -like 'START *' })[0] -replace '^START ', '')
            AtEnd   = [string](@($Out | Where-Object { $_ -like 'END *' })[0] -replace '^END ', '')
        }
    }
}

Describe 'Test files take their stand-in functions away' {

    It 'no test file removes a function through a path with a scope word, which removes nothing' {
        $Hits = foreach ($File in @(Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'Tests') -Filter '*.ps1' -File -Recurse))
        {
            $Number = 0
            foreach ($Line in @(Get-Content -LiteralPath $File.FullName))
            {
                $Number++
                if ($Line -match '(?i)Remove-Item[^\r\n]*\bfunction:(global|script|local|private):') { '{0}:{1}' -f $File.Name, $Number }
            }
        }
        @($Hits) -join ', ' | Should -BeNullOrEmpty
    }

    It 'the commands <Names> are the same at the end of <TestFile> as at its start' -ForEach @(
        @{ TestFile = 'Tests/BoundedAzCalls.Tests.ps1'; Names = @('Get-AzContext', 'Get-AzSubscription') }
        @{ TestFile = 'Tests/CollectorRowObfuscation.Tests.ps1'; Names = @('Write-Log') }
        @{ TestFile = 'Tests/Invoke-RdaPreflight.Tests.ps1'; Names = @('az', 'Get-AzRoleAssignment', 'Get-AzRoleDefinition') }
        @{ TestFile = 'Tests/StrictModeArmPages.Tests.ps1'; Names = @('Invoke-AzRestMethod') }
        @{ TestFile = 'Tests/PreCollectionNetwork.Tests.ps1'; Names = @('Invoke-AzRestMethod') }
    ) {
        $Seen = Get-CommandsAroundTestFile -TestFile $TestFile -Names $Names
        $Seen.Ran | Should -BeGreaterThan 0 -Because 'the fresh session reports how many tests it ran'
        $Seen.AtStart | Should -Not -BeNullOrEmpty
        $Seen.AtEnd | Should -Be $Seen.AtStart
    }

    It 'in a session with no Az module, Invoke-AzRestMethod is as absent at the end of Tests/PreCollectionNetwork.Tests.ps1 as at its start' {
        # There the file makes its own stand-in, twice, and must take away what it made.
        $Seen = Get-CommandsAroundTestFile -TestFile 'Tests/PreCollectionNetwork.Tests.ps1' -Names @('Invoke-AzRestMethod') -NoAzModules
        $Seen.Ran | Should -BeGreaterThan 0 -Because 'the fresh session reports how many tests it ran'
        $Seen.AtStart | Should -Be 'Invoke-AzRestMethod=' -Because 'the session has no Az module'
        $Seen.AtEnd | Should -Be $Seen.AtStart
    }

    It 'a fresh session that does not end is stopped at its deadline, with the process it started, and the call fails naming it' {
        # The session starts a process of its own that would outlive it, and writes that process's id to a file.
        # It has 8 seconds for that: a host that needs longer to start one pwsh and launch another fails this test.
        $IdFile = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('TestStandIns-child-{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $Script = "`$P = Start-Process -FilePath '$((Get-Process -Id $PID).Path -replace "'", "''")' -ArgumentList '-NoLogo', '-NoProfile', '-NonInteractive', '-Command', 'Start-Sleep -Seconds 90' -PassThru; Set-Content -LiteralPath '$($IdFile -replace "'", "''")' -Value `$P.Id; Start-Sleep -Seconds 90"
        try
        {
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            { script:Invoke-ChildSession -Script $Script -TimeoutSeconds 8 -What 'Tests/Example.Tests.ps1 in a fresh session' } | Should -Throw 'Tests/Example.Tests.ps1 in a fresh session did not end within 8 seconds and was stopped.'
            $Clock.Elapsed.TotalSeconds | Should -BeLessThan 60
            Get-Process -Id $script:LastChildId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the session that did not end is not left behind'
            Test-Path -LiteralPath $IdFile | Should -BeTrue -Because 'the session started its own process before its deadline'
            $Started = [int](Get-Content -LiteralPath $IdFile -Raw).Trim()
            $Deadline = [datetime]::UtcNow.AddSeconds(10)
            while ((Get-Process -Id $Started -ErrorAction SilentlyContinue) -and [datetime]::UtcNow -lt $Deadline) { [System.Threading.Thread]::Sleep(200) }
            Get-Process -Id $Started -ErrorAction SilentlyContinue | Should -BeNullOrEmpty -Because 'the process the session started is stopped with it'
        }
        finally
        {
            if (Test-Path -LiteralPath $IdFile)
            {
                $Left = Get-Process -Id ([int](Get-Content -LiteralPath $IdFile -Raw).Trim()) -ErrorAction SilentlyContinue
                if ($Left) { $Left.Kill() }
                Remove-Item -LiteralPath $IdFile -Force -ErrorAction SilentlyContinue
            }
        }
    }

    It 'the collector tests that read VM sizes pass after BoundedAzCalls in one session with an empty home, and leave Get-AzContext as it was: <TestFile>' -ForEach @(
        @{ TestFile = 'Tests/CollectorSpeed.Tests.ps1' }
        @{ TestFile = 'Tests/LinkFieldForm.Tests.ps1' }
        @{ TestFile = 'Tests/VMCreationTime.Tests.ps1' }
        @{ TestFile = 'Tests/VMSSCreationTime.Tests.ps1' }
        @{ TestFile = 'Tests/VMSSImageVersion.Tests.ps1' }
        @{ TestFile = 'Tests/VmSizeSubscriptionKey.Tests.ps1' }
    ) {
        # BoundedAzCalls loads the size lookup into the session and leaves no Get-AzContext stand-in behind,
        # so the collector tests that follow supply the context they need themselves. The home is empty, so
        # no saved sign-in gives them one either.
        $Child = @'
param([string]$Root, [string]$TestFile)
$Show = { @(Get-Command -Name Get-AzContext -ErrorAction SilentlyContinue | ForEach-Object { '{0}|{1}' -f $_.CommandType, $_.Source }) -join ';' }
$Config = New-PesterConfiguration
$Config.Run.Path = @((Join-Path $Root 'Tests/BoundedAzCalls.Tests.ps1'))
$Config.Run.PassThru = $true
$Config.Output.Verbosity = 'None'
$null = Invoke-Pester -Configuration $Config
$Start = & $Show
$Config = New-PesterConfiguration
$Config.Run.Path = @((Join-Path $Root $TestFile))
$Config.Run.PassThru = $true
$Config.Output.Verbosity = 'None'
$Result = Invoke-Pester -Configuration $Config
'RAN {0} FAILED {1}' -f $Result.TotalCount, ($Result.FailedCount + $Result.FailedContainersCount)
'START ' + $Start
'END ' + (& $Show)
'@
        $EmptyHome = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('TestStandIns-home-{0}' -f [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $EmptyHome -Force | Out-Null
        try { $Out = @(script:Invoke-ChildSession -Script $Child -Arguments @('-Root', $script:RepoRoot, '-TestFile', $TestFile) -Environment @{ HOME = $EmptyHome; USERPROFILE = $EmptyHome } -What ('BoundedAzCalls then {0} in a fresh session' -f $TestFile)) }
        finally { Remove-Item -LiteralPath $EmptyHome -Recurse -Force -ErrorAction SilentlyContinue }
        $Ran = @($Out | Where-Object { $_ -like 'RAN *' })
        $Ran.Count | Should -Be 1 -Because 'the fresh session reports how many tests ran'
        $Ran[0] | Should -Match '^RAN [1-9][0-9]* FAILED 0$'
        (@($Out | Where-Object { $_ -like 'END *' })[0] -replace '^END ', '') | Should -Be (@($Out | Where-Object { $_ -like 'START *' })[0] -replace '^START ', '')
    }

    It 'an Invoke-AzRestMethod that is in the session at the start of Tests/PreCollectionNetwork.Tests.ps1 is the same function at its end' {
        $Seen = Get-CommandsAroundTestFile -TestFile 'Tests/PreCollectionNetwork.Tests.ps1' -Names @('Invoke-AzRestMethod') -Preload @('Invoke-AzRestMethod') -NoAzModules
        $Seen.Ran | Should -BeGreaterThan 0 -Because 'the fresh session reports how many tests it ran'
        $Seen.AtStart | Should -Match '^Invoke-AzRestMethod=Invoke-AzRestMethod\|Function\|[0-9A-F-]{11}$'
        $Seen.AtEnd | Should -Be $Seen.AtStart
    }

    It 'Tests/CollectorSpeed.Tests.ps1 leaves the VM size lookup''s cache, the list of incomplete subscriptions and Get-AzComputeResourceSku as they were: <Name>' -ForEach @(
        @{ Name = 'a session that holds the cache and not the list'; Held = 'cache' }
        @{ Name = 'a session that holds the list and not the cache'; Held = 'list' }
    ) {
        # With the size lookup loaded, the file's mock answers no size: the lookup keeps that answer for the
        # made-up subscription and region and files the subscription as incomplete. The VM collector tests after
        # it use the same subscription and region, so what it leaves is what they read.
        $Child = @'
param([string]$Root, [string]$Held)
. (Join-Path $Root 'Functions/Common.Functions.ps1')
if ($Held -eq 'cache') { $Global:RdaVmSizeSkuCache = @{ 'other|westeurope' = @('kept') } }
if ($Held -eq 'list') { $Global:MetricsFailedSubs = @([pscustomobject]@{ Id = 'other'; Source = 'kept' }) }
$Show = {
    $Cache = if (Get-Variable -Name 'RdaVmSizeSkuCache' -Scope Global -ErrorAction SilentlyContinue) { 'holds ' + (@($Global:RdaVmSizeSkuCache.Keys | Sort-Object) -join ',') } else { 'none' }
    $Failed = if (Get-Variable -Name 'MetricsFailedSubs' -Scope Global -ErrorAction SilentlyContinue) { 'holds ' + (@($Global:MetricsFailedSubs | ForEach-Object { '{0}/{1}' -f $_.Id, $_.Source }) -join ',') } else { 'none' }
    'CACHE {0} | FAILED {1} | SKU {2}' -f $Cache, $Failed, (@(Get-Command -Name Get-AzComputeResourceSku -ErrorAction SilentlyContinue | ForEach-Object CommandType) -join ',')
}
$Start = & $Show
$Config = New-PesterConfiguration
$Config.Run.Path = @((Join-Path $Root 'Tests/CollectorSpeed.Tests.ps1'))
$Config.Run.PassThru = $true
$Config.Output.Verbosity = 'None'
$Result = Invoke-Pester -Configuration $Config
'RAN {0} FAILED {1}' -f $Result.TotalCount, ($Result.FailedCount + $Result.FailedContainersCount)
'START ' + $Start
'END ' + (& $Show)
'@
        $Out = @(script:Invoke-ChildSession -Script $Child -Arguments @('-Root', $script:RepoRoot, '-Held', $Held) -What 'Tests/CollectorSpeed.Tests.ps1 in a fresh session')
        @($Out | Where-Object { $_ -like 'RAN *' })[0] | Should -Match '^RAN [1-9][0-9]* FAILED 0$' -Because ($Out -join "`n")
        $Start = [string](@($Out | Where-Object { $_ -like 'START *' })[0] -replace '^START ', '')
        # Get-AzComputeResourceSku is the Az.Compute cmdlet on a host that has the module, else absent.
        $Start | Should -Match $(if ($Held -eq 'cache') { '^CACHE holds other\|westeurope \| FAILED none \| SKU (Cmdlet)?$' } else { '^CACHE none \| FAILED holds other/kept \| SKU (Cmdlet)?$' })
        [string](@($Out | Where-Object { $_ -like 'END *' })[0] -replace '^END ', '') | Should -Be $Start
    }

    It 'at the end of Tests/AVDUsers.Tests.ps1 the flags RdaNetworkDown and RdaDirectRun are as at its start, and the variables AvdUsersTest, AvdUsersLog and AvdUsersLimits and the commands Invoke-AzRestMethod and Get-AzContext, none of which the session had, are gone again: <Name>' -ForEach @(
        @{ Name = 'a session that holds the network stop flag and not the direct run flag'; Held = 'RdaNetworkDown' }
        @{ Name = 'a session that holds the direct run flag and not the network stop flag'; Held = 'RdaDirectRun' }
    ) {
        # The AfterAll of that file puts the two flags back, or takes them away when the session had none, and
        # takes away the three variables the tests keep their own state in and the stand-ins the file made. The session finds no
        # Az module, so the file makes a stand-in for each of the two commands. A flag the session holds is a
        # text of its own, which no test of the file sets.
        $Child = @'
param([string]$Root, [string]$Held, [string]$PesterPath)
Import-Module $PesterPath
$env:PSModulePath = Join-Path $PSHOME 'Modules'
Set-Variable -Name $Held -Scope Global -Value 'kept'
$Show = {
    $Seen = @(foreach ($N in 'RdaNetworkDown', 'RdaDirectRun', 'AvdUsersTest', 'AvdUsersLog', 'AvdUsersLimits')
        {
            $Variable = Get-Variable -Name $N -Scope Global -ErrorAction SilentlyContinue
            '{0}={1}' -f $N, $(if ($null -eq $Variable) { 'none' } else { 'holds ' + [string]$Variable.Value })
        })
    $Seen += @(foreach ($N in 'Invoke-AzRestMethod', 'Get-AzContext')
        {
            '{0}={1}' -f $N, $(if (Get-Command -Name $N -ErrorAction SilentlyContinue) { 'there' } else { 'none' })
        })
    $Seen -join '; '
}
$Start = & $Show
$Config = New-PesterConfiguration
$Config.Run.Path = @((Join-Path $Root 'Tests/AVDUsers.Tests.ps1'))
$Config.Run.PassThru = $true
$Config.Output.Verbosity = 'None'
$Result = Invoke-Pester -Configuration $Config
'RAN {0} FAILED {1}' -f $Result.TotalCount, ($Result.FailedCount + $Result.FailedContainersCount)
'START ' + $Start
'END ' + (& $Show)
'@
        $Out = @(script:Invoke-ChildSession -Script $Child -Arguments @('-Root', $script:RepoRoot, '-Held', $Held, '-PesterPath', $script:PesterPath) -What 'Tests/AVDUsers.Tests.ps1 in a fresh session')
        @($Out | Where-Object { $_ -like 'RAN *' })[0] | Should -Match '^RAN [1-9][0-9]* FAILED 0$' -Because ($Out -join "`n")
        $Flags = if ($Held -eq 'RdaNetworkDown') { 'holds kept', 'none' } else { 'none', 'holds kept' }
        $Start = [string](@($Out | Where-Object { $_ -like 'START *' })[0] -replace '^START ', '')
        $Start | Should -Be ('RdaNetworkDown={0}; RdaDirectRun={1}; AvdUsersTest=none; AvdUsersLog=none; AvdUsersLimits=none; Invoke-AzRestMethod=none; Get-AzContext=none' -f $Flags)
        [string](@($Out | Where-Object { $_ -like 'END *' })[0] -replace '^END ', '') | Should -Be $Start
    }

    It 'a Write-Log that is in the session at the start of Tests/CollectorRowObfuscation.Tests.ps1 is the same function at its end' {
        $Seen = Get-CommandsAroundTestFile -TestFile 'Tests/CollectorRowObfuscation.Tests.ps1' -Names @('Write-Log') -Preload @('Write-Log')
        $Seen.Ran | Should -BeGreaterThan 0 -Because 'the fresh session reports how many tests it ran'
        $Seen.AtStart | Should -Match '^Write-Log=Write-Log\|Function\|[0-9A-F-]{11}$'
        $Seen.AtEnd | Should -Be $Seen.AtStart
    }
}
