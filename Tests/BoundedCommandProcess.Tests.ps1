# Requires -Modules Pester
# =============================================================================
# BoundedCommandProcess.Tests.ps1
#
# Invoke-RdaBoundedCommand in a PowerShell process of its own: what a call given
# up at its limit does to the process that ends its script, and how a module is
# loaded in the pool of runspaces that runs a bounded cmdlet.
#
# WHY THIS TEST EXISTS
# --------------------
# 1. A call given up at its time limit is told to stop and left running. A cmdlet
#    that does not react to the request goes on, and its thread keeps the process
#    open after the script ends, with or without `exit`, until the call returns.
#    Only Exit-RdaProcess, which a top-level run calls at its end, ends such a
#    process: a caller that can leave a call behind must end it itself. These
#    tests state that fact, and that
#    [Environment]::Exit(n) does end the process at once with its code.
# 2. The pool of runspaces imports the command's module. The failure shape: a module
#    imported by its script file alone has no manifest and reads as version 0.0, so
#    a module whose script checks the version of Az.Accounts fails to load in the
#    pool, and its cmdlet is not found there. These tests prove that a module with
#    a manifest beside it is imported by the manifest when the version is the one
#    the session loaded, that the session's Az.Accounts version is the one in the
#    pool when a newer one is also installed, and that a manifest that cannot be
#    read, or names no version, leaves the import as it was and does not throw.
#    A module whose import throws in the pool would fail every call of its cmdlet:
#    the pool is then made with no module, kept, and one line says so, once. A
#    module whose import only writes an error is not in the pool either: one line
#    names it, once. The opening of a pool has its own time limit, equal to that
#    of the call that asks for it: a module whose import hangs would otherwise
#    hold that call, and every time-limited call of the process behind it, with
#    no limit.
# 3. A run of ResourceInventory.ps1 without -Debug sets $ErrorActionPreference to
#    SilentlyContinue, and under it (or Ignore) a plain throw that no try takes is
#    skipped. These tests prove that, where the call is a statement of a script
#    with no try around it, each way the helper ends by a throw ends the calling
#    script there, with that error and exit code 1, under both; and that a
#    -Parameters table which the helper cannot copy, or cannot hand to the
#    cmdlet, ends the script the same way, also under Continue: the command is
#    not run. A call that cannot be started, because the pool of runspaces was
#    closed, ends the script with the error of the start and not with the time
#    limit error, under all three. A variable of the
#    caller under the name of one of the helper's variables, and not made with
#    the option AllScope, changes nothing, and with module autoloading off the
#    helper still finds the cmdlet and keeps its limit.
#
# The seam: child pwsh processes, stand-in modules built here (the first carries
# the name Az.Accounts, which the helper looks up, and holds none of Azure's code).
# No Azure, no network.
#
# Run with:
#   Invoke-Pester ./Tests/BoundedCommandProcess.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
    $script:Pwsh = (Get-Process -Id $PID).Path
    $script:Root = Join-Path ([IO.Path]::GetTempPath()) ('rda-process-{0}' -f [string]([guid]::NewGuid().ToString('N')))
    $null = New-Item -Path $script:Root -ItemType Directory

    # Runs a script text in a child pwsh and returns its output lines, its exit code and its seconds.
    function Invoke-RdaTestChild
    {
        param([string]$Text, [int]$TimeoutSeconds = 60, [hashtable]$Environment = @{})
        $Script = Join-Path $script:Root ('child-{0}.ps1' -f [string]([guid]::NewGuid().ToString('N')))
        Set-Content -LiteralPath $Script -Value $Text -Encoding utf8
        $Start = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Script)) { $Start.ArgumentList.Add($Arg) }
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        foreach ($Key in $Environment.Keys) { $Start.Environment[$Key] = [string]$Environment[$Key] }
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Child = [System.Diagnostics.Process]::Start($Start)
        $Out = $Child.StandardOutput.ReadToEndAsync()
        $Err = $Child.StandardError.ReadToEndAsync()
        $Ended = $Child.WaitForExit($TimeoutSeconds * 1000)
        if (-not $Ended) { $Child.Kill($true); $Child.WaitForExit() }
        [pscustomobject]@{ Ended = $Ended; ExitCode = $Child.ExitCode; Seconds = $Clock.Elapsed.TotalSeconds; Lines = @($Out.GetAwaiter().GetResult() -split "`r?`n" | Where-Object { $_ }); Error = $Err.GetAwaiter().GetResult() }
    }

    # A stand-in module folder: <root>/<name>/<version> with a script root file that loads a compiled cmdlet.
    function New-RdaTestModule
    {
        param([string]$Base, [string]$Name, [string]$Version, [string]$Noun, [string]$ScriptHead = '', [string]$Manifest = 'normal')
        $Dir = Join-Path (Join-Path $Base $Name) $Version
        $null = New-Item -Path $Dir -ItemType Directory -Force
        $Ns = 'RdaProc{0}' -f ([guid]::NewGuid().ToString('N'))
        $Source = 'using System.Management.Automation; namespace ' + $Ns + ' { [Cmdlet(VerbsCommon.Get, "' + $Noun + '")] public class C : PSCmdlet { protected override void ProcessRecord() { WriteWarning("stand-in warning"); WriteObject("' + $Noun + ' answered"); } } }'
        $DllName = 'StandIn.{0}.{1}.dll' -f $Name, $Version
        Add-Type -TypeDefinition $Source -OutputAssembly (Join-Path $Dir $DllName) -OutputType Library
        Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psm1')) -Value ($ScriptHead + "`nImport-Module (Join-Path -Path `$PSScriptRoot -ChildPath '$DllName')`n")
        switch ($Manifest)
        {
            'normal' { Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psd1')) -Value ("@{ RootModule = '$Name.psm1'; ModuleVersion = '$Version'; GUID = '$([guid]::NewGuid())'; FunctionsToExport = @(); CmdletsToExport = @('Get-$Noun'); AliasesToExport = @(); VariablesToExport = @() }") }
            'unreadable' { Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psd1')) -Value '@{ RootModule = this is not a data file' }
            'noversion' { Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psd1')) -Value ("@{ RootModule = '$Name.psm1'; GUID = '$([guid]::NewGuid())'; FunctionsToExport = @(); CmdletsToExport = @('Get-$Noun'); AliasesToExport = @(); VariablesToExport = @() }") }
            'otherversion' { Set-Content -LiteralPath (Join-Path $Dir ($Name + '.psd1')) -Value ("@{ RootModule = '$Name.psm1'; ModuleVersion = '9.9.9'; GUID = '$([guid]::NewGuid())'; FunctionsToExport = @(); CmdletsToExport = @('Get-$Noun'); AliasesToExport = @(); VariablesToExport = @() }") }
        }
    }
}

AfterAll {
    if (-not $IsWindows -and $null -ne $script:Root) { Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A call given up at its limit and the process that ends its script' {

    BeforeAll {
        $script:StuckScript = @'
. '__COMMON__'
$How = '__HOW__'
$Clock = [System.Diagnostics.Stopwatch]::StartNew()
$Ns = 'RdaStuck' + [guid]::NewGuid().ToString('N')
$Source = 'using System.Management.Automation; using System.Threading; namespace ' + $Ns + ' { [Cmdlet(VerbsCommon.Get, "RdaStuckCall")] public class C : PSCmdlet { [Parameter] public int Seconds { get; set; } protected override void ProcessRecord() { Thread.Sleep(Seconds * 1000); WriteObject("woke"); } } }'
$Dir = Join-Path ([IO.Path]::GetTempPath()) ('rda-stuck-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -Path $Dir -ItemType Directory
Add-Type -TypeDefinition $Source -OutputAssembly (Join-Path $Dir ($Ns + '.dll')) -OutputType Library
$null = Import-Module (Join-Path $Dir ($Ns + '.dll'))
try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaStuckCall' -Parameters @{ Seconds = 7 } -TimeoutSeconds 1 }
catch { [Console]::Out.WriteLine('caught ' + $_.Exception.GetType().Name) }
[Console]::Out.WriteLine(('script-end {0:N2}' -f $Clock.Elapsed.TotalSeconds))
[Console]::Out.Flush()
if ($How -eq 'envexit') { [Environment]::Exit(3) }
if ($How -eq 'exit') { exit 3 }
'@
    }

    It 'keeps the process open after the script ends, until the given-up call returns (<How>)' -ForEach @(@{ How = 'end' }, @{ How = 'exit' }) {
        $Run = Invoke-RdaTestChild -Text $script:StuckScript.Replace('__COMMON__', $script:Common).Replace('__HOW__', $How) -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'caught TimeoutException'
        $EndAt = [double](@($Run.Lines | Where-Object { $_ -like 'script-end *' })[0].Substring(11))
        $EndAt | Should -BeLessThan 8
        # The process ran on for the seconds the call had left (7 s of sleep, a limit of 1 s): at least 3 s past the last line of the script.
        ($Run.Seconds - $EndAt) | Should -BeGreaterThan 3
    }

    It 'ends at once, with its code, when the script ends the process itself with [Environment]::Exit' {
        $Run = Invoke-RdaTestChild -Text $script:StuckScript.Replace('__COMMON__', $script:Common).Replace('__HOW__', 'envexit') -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.ExitCode | Should -Be 3
        $EndAt = [double](@($Run.Lines | Where-Object { $_ -like 'script-end *' })[0].Substring(11))
        ($Run.Seconds - $EndAt) | Should -BeLessThan 3
    }
}

Describe 'The modules of a bounded cmdlet in the pool of runspaces' {

    BeforeAll {
        $script:Check = @'
if ($null -ne $Module -and $Module.Version -lt [System.Version]"5.5.0")
{
    Write-Error "This module requires Az.Accounts version 5.5.0." -ErrorAction Stop
}
'@
        $script:Check = '$Module = Get-Module Az.Accounts' + "`n" + $script:Check + "`n" + 'if ($null -eq $Module) { Import-Module Az.Accounts -MinimumVersion 5.5.0 -Scope Global }'
        $script:Mods = Join-Path $script:Root 'mods'
        # Two versions of the first module are installed; the session loads the older.
        New-RdaTestModule -Base $script:Mods -Name 'Az.Accounts' -Version '5.5.3' -Noun 'RdaStandInToken'
        New-RdaTestModule -Base $script:Mods -Name 'Az.Accounts' -Version '5.5.4' -Noun 'RdaStandInTokenNewer'
        # A module that checks the version of Az.Accounts in its script, as the real ones do.
        New-RdaTestModule -Base $script:Mods -Name 'Az.RdaStandInExtra' -Version '1.3.0' -Noun 'RdaStandInExtra' -ScriptHead $script:Check
        # Manifests that cannot be used, beside a script that does not need Az.Accounts.
        New-RdaTestModule -Base $script:Mods -Name 'Rda.StandInUnreadable' -Version '1.0.0' -Noun 'RdaStandInUnreadable' -Manifest 'unreadable'
        New-RdaTestModule -Base $script:Mods -Name 'Rda.StandInNoVersion' -Version '1.0.0' -Noun 'RdaStandInNoVersion' -Manifest 'noversion'
        # A module that does not load in the pool (its script needs a module that only the session holds), so that
        # the cmdlet can only be found there by its object.
        New-RdaTestModule -Base $script:Mods -Name 'Rda.StandInSessionOnly' -Version '1.0.0' -Noun 'RdaStandInSessionOnly'
        New-RdaTestModule -Base $script:Mods -Name 'Rda.StandInNeedsSession' -Version '1.0.0' -Noun 'RdaStandInNeedsSession' -ScriptHead "if (-not (Get-Module -Name 'Rda.StandInSessionOnly')) { Write-Error 'needs a module of the session' -ErrorAction Stop }"
        # A module whose import throws in the pool (it loads in the session, before the child sets the variable its
        # script reads). Its script adds a line to a file each time it runs, so the imports can be counted.
        New-RdaTestModule -Base $script:Mods -Name 'Rda.StandInThrows' -Version '1.0.0' -Noun 'RdaStandInThrows' -ScriptHead "Add-Content -LiteralPath `$env:RDA_TEST_IMPORTS -Value 'import'`nif (`$env:RDA_TEST_THROW) { throw 'stand-in: this module does not load here' }"
        # A script module loaded by the path of its script file, with a manifest of another version beside it.
        New-RdaTestModule -Base $script:Mods -Name 'Rda.StandInPath' -Version '2.0.0' -Noun 'RdaStandInPath' -Manifest 'otherversion'
        $Text = @'
param()
$ErrorActionPreference = 'Continue'
. '__COMMON__'
# Every line the helpers log is written out, so the test can count them.
function Global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) [Console]::Out.WriteLine(('log {0}: {1}' -f $Severity, $Message)) }
$env:PSModulePath = '__MODS__' + [IO.Path]::PathSeparator + $env:PSModulePath
$env:RDA_TEST_IMPORTS = Join-Path '__MODS__' 'imports.txt'
Import-Module Az.Accounts -RequiredVersion 5.5.3
Import-Module Az.RdaStandInExtra
Import-Module (Join-Path '__MODS__' 'Rda.StandInUnreadable/1.0.0/Rda.StandInUnreadable.psm1')
Import-Module (Join-Path '__MODS__' 'Rda.StandInNoVersion/1.0.0/Rda.StandInNoVersion.psm1')
Import-Module Rda.StandInSessionOnly
Import-Module Rda.StandInNeedsSession
Import-Module (Join-Path '__MODS__' 'Rda.StandInPath/2.0.0/Rda.StandInPath.psm1')
Import-Module Rda.StandInThrows
function Say([string]$Text) { [Console]::Out.WriteLine($Text) }
foreach ($M in @(Get-Module Az.Accounts, Az.RdaStandInExtra, Rda.StandInPath)) { Say ('session {0} {1}' -f $M.Name, $M.Version) }
function Try-Call([string]$Name, [string]$Form)
{
    $W = [System.Collections.Generic.List[object]]::new(); $E = [System.Collections.Generic.List[object]]::new(); $Extra = @{}
    if ($Form -in 'W', 'WE') { $Extra['Warnings'] = $W }
    if ($Form -in 'E', 'WE') { $Extra['Errors'] = $E }
    try { $Out = Invoke-RdaBoundedCommand -CommandName $Name -TimeoutSeconds 30 @Extra; Say ('call {0} {1} answered [{2}] warnings={3}' -f $Name, $Form, (@($Out) -join ','), $W.Count) }
    catch { Say ('call {0} {1} THROWS {2}' -f $Name, $Form, $_.Exception.GetType().Name) }
}
foreach ($Name in 'Get-RdaStandInToken', 'Get-RdaStandInExtra', 'Get-RdaStandInUnreadable', 'Get-RdaStandInNoVersion', 'Get-RdaStandInNeedsSession', 'Get-RdaStandInPath') { foreach ($Form in 'none', 'W') { Try-Call $Name $Form } }
# From here the import of Rda.StandInThrows throws, as it then does in a runspace of the pool.
$env:RDA_TEST_THROW = '1'
Say ('imports before the calls: {0}' -f @(Get-Content -LiteralPath $env:RDA_TEST_IMPORTS).Count)
Try-Call 'Get-RdaStandInThrows' 'none'
Say ('imports after call 1: {0}' -f @(Get-Content -LiteralPath $env:RDA_TEST_IMPORTS).Count)
Try-Call 'Get-RdaStandInThrows' 'W'
Say ('imports after call 2: {0}' -f @(Get-Content -LiteralPath $env:RDA_TEST_IMPORTS).Count)
Try-Call 'Get-RdaStandInThrows' 'E'
Try-Call 'Get-RdaStandInThrows' 'WE'
Say ('imports after call 4: {0}' -f @(Get-Content -LiteralPath $env:RDA_TEST_IMPORTS).Count)
$State = Get-RdaBoundedCallState
foreach ($Key in @($State.Pools.Keys | Sort-Object))
{
    $Ps = [powershell]::Create(); $Ps.RunspacePool = $State.Pools[$Key]
    $null = $Ps.AddScript('@(Get-Module | Where-Object { $_.Name -like "Az.*" -or $_.Name -like "Rda.*" } | Sort-Object Name | ForEach-Object { "{0} {1}" -f $_.Name, $_.Version }) -join "; "')
    Say ('pool {0} holds: {1}' -f $Key, (@($Ps.Invoke()) -join ' '))
    $Ps.Dispose()
}
Say 'done'
[Console]::Out.Flush()
[Environment]::Exit(0)
'@
        $script:ModText = $Text.Replace('__COMMON__', $script:Common).Replace('__MODS__', $script:Mods)
        $script:Mod = Invoke-RdaTestChild -Text $script:ModText -TimeoutSeconds 90
    }

    It 'ran the child to its end' {
        $script:Mod.Ended | Should -BeTrue
        $script:Mod.Lines | Should -Contain 'done'
    }

    It 'holds the session''s Az.Accounts 5.5.3 in the pool, and only that, although 5.5.4 is installed' {
        $Line = @($script:Mod.Lines | Where-Object { $_ -like 'pool Az.RdaStandInExtra holds:*' })[0]
        $Line | Should -Match 'Az\.Accounts 5\.5\.3'
        $Line | Should -Not -Match '5\.5\.4'
        @([regex]::Matches($Line, 'Az\.Accounts')).Count | Should -Be 1
    }

    It 'loads a module that checks the version of Az.Accounts, by its manifest, with its version' {
        $Line = @($script:Mod.Lines | Where-Object { $_ -like 'pool Az.RdaStandInExtra holds:*' })[0]
        $Line | Should -Match 'Az\.RdaStandInExtra 1\.3\.0'
    }

    It 'answers a call to a cmdlet of that module, with no list and with -Warnings' {
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInExtra none answered [RdaStandInExtra answered] warnings=0'
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInExtra W answered [RdaStandInExtra answered] warnings=1'
    }

    It 'imports a module by its script file when its manifest cannot be read, and does not throw' {
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInUnreadable none answered [RdaStandInUnreadable answered] warnings=0'
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInUnreadable W answered [RdaStandInUnreadable answered] warnings=1'
    }

    It 'imports a module by its script file when its manifest names no version, and does not throw' {
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInNoVersion W answered [RdaStandInNoVersion answered] warnings=1'
    }

    It 'answers a call to a cmdlet of a module that does not load in the pool, with no list and with -Warnings, because the cmdlet is given by its object' {
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInNeedsSession none answered [RdaStandInNeedsSession answered] warnings=0'
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInNeedsSession W answered [RdaStandInNeedsSession answered] warnings=1'
    }

    It 'says once, with the module''s name, when a module''s import only writes an error in the pool' {
        $Said = @($script:Mod.Lines | Where-Object { $_ -like 'log *' -and $_ -like '*Rda.StandInNeedsSession*' })
        $Said | Should -HaveCount 1
        $Said[0] | Should -BeExactly 'log Warning: The module Rda.StandInNeedsSession did not load in the runspaces that run the time-limited calls of Rda.StandInNeedsSession; those calls run there without it.'
    }

    It 'names no module that did load in its pool' {
        @($script:Mod.Lines | Where-Object { $_ -like 'log *The module * did not load*' -and $_ -notlike '*Rda.StandInNeedsSession*' }) | Should -HaveCount 0
    }

    It 'makes the pool with no module when a module''s import throws there, and the call answers, in each form of the call' {
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInThrows none answered [RdaStandInThrows answered] warnings=0'
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInThrows W answered [RdaStandInThrows answered] warnings=1'
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInThrows E answered [RdaStandInThrows answered] warnings=0'
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInThrows WE answered [RdaStandInThrows answered] warnings=1'
        $script:Mod.Lines | Should -Contain 'pool Rda.StandInThrows holds: '
    }

    It 'keeps that pool: the second call does not try the import again' {
        $script:Mod.Lines | Should -Contain 'imports before the calls: 1'
        $script:Mod.Lines | Should -Contain 'imports after call 1: 2'
        $script:Mod.Lines | Should -Contain 'imports after call 2: 2'
        $script:Mod.Lines | Should -Contain 'imports after call 4: 2'
    }

    It 'says so once over the four calls, with the module''s name and the type of the error, and with no part of its message' {
        $Said = @($script:Mod.Lines | Where-Object { $_ -like 'log *' -and $_ -like '*did not load*' -and $_ -like '*Rda.StandInThrows*' })
        $Said | Should -HaveCount 1
        $Said[0] | Should -BeExactly 'log Warning: The modules of Rda.StandInThrows did not load in the runspaces that run its time-limited calls (RuntimeException); those calls run there without them.'
        @($script:Mod.Lines | Where-Object { $_ -like '*this module does not load here*' }) | Should -HaveCount 0
    }

    It 'leaves a script module loaded by the path of its file as the session has it, whatever version a manifest beside it names' {
        $Session = @($script:Mod.Lines | Where-Object { $_ -like 'session Rda.StandInPath *' })[0]
        $Pool = @($script:Mod.Lines | Where-Object { $_ -like 'pool Rda.StandInPath holds:*' })[0]
        $Session | Should -Be 'session Rda.StandInPath 0.0'
        $Pool | Should -Match 'Rda\.StandInPath 0\.0'
        $script:Mod.Lines | Should -Contain 'call Get-RdaStandInPath W answered [RdaStandInPath answered] warnings=1'
    }
}

Describe 'The opening of the pool of runspaces of a bounded cmdlet, within the time limit of the call' {

    BeforeAll {
        $script:SlowMods = Join-Path $script:Root 'slow-mods'
        # A module whose import takes 20 s once the variable its script reads is set (it loads in the session first).
        New-RdaTestModule -Base $script:SlowMods -Name 'Rda.StandInSlowOpen' -Version '1.0.0' -Noun 'RdaStandInSlowOpen' -ScriptHead "if (`$env:RDA_TEST_SLOW) { Start-Sleep -Seconds 20 }"
        $Text = @'
param()
$ErrorActionPreference = 'Continue'
. '__COMMON__'
function Global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) [Console]::Out.WriteLine(('log {0}: {1}' -f $Severity, $Message)) }
$env:PSModulePath = '__MODS__' + [IO.Path]::PathSeparator + $env:PSModulePath
Import-Module Rda.StandInSlowOpen
function Say([string]$Text) { [Console]::Out.WriteLine($Text) }
$State = Get-RdaBoundedCallState
$Before = $State.Abandoned
$env:RDA_TEST_SLOW = '1'
$Clock = [System.Diagnostics.Stopwatch]::StartNew()
try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaStandInSlowOpen' -TimeoutSeconds 2 -Warnings ([System.Collections.Generic.List[object]]::new()); Say 'first answered' }
catch { Say ('first THROWS {0} own {1}' -f $_.Exception.GetType().Name, (Test-RdaBoundedTimeout -Exception $_.Exception)) }
Say ('first took {0}' -f $Clock.Elapsed.TotalSeconds.ToString('0.0', [cultureinfo]::InvariantCulture))
Say ('kept {0}, given up {1}' -f $State.Pools.ContainsKey('Rda.StandInSlowOpen'), ($State.Abandoned - $Before))
$env:RDA_TEST_SLOW = ''
$Clock.Restart()
try { $Out = Invoke-RdaBoundedCommand -CommandName 'Get-RdaStandInSlowOpen' -TimeoutSeconds 20 -Warnings ([System.Collections.Generic.List[object]]::new()); Say ('second answered [{0}]' -f (@($Out) -join ',')) }
catch { Say ('second THROWS {0}' -f $_.Exception.GetType().Name) }
Say ('second took {0}' -f $Clock.Elapsed.TotalSeconds.ToString('0.0', [cultureinfo]::InvariantCulture))
Say ('kept {0}' -f $State.Pools.ContainsKey('Rda.StandInSlowOpen'))
Say 'done'
[Console]::Out.Flush()
[Environment]::Exit(0)
'@
        $script:Slow = Invoke-RdaTestChild -Text $Text.Replace('__COMMON__', $script:Common).Replace('__MODS__', $script:SlowMods) -TimeoutSeconds 90
    }

    It 'ran the child to its end' {
        $script:Slow.Ended | Should -BeTrue
        $script:Slow.Lines | Should -Contain 'done'
    }

    It 'fails the call with its own time limit error when the pool does not open within the limit, and does not wait for the opening' {
        $script:Slow.Lines | Should -Contain 'first THROWS TimeoutException own True'
        $Took = [double](@($script:Slow.Lines | Where-Object { $_ -like 'first took *' })[0].Substring(11))
        # A limit of 2 s, an import of 20 s: the call ends within a few slices of its limit.
        $Took | Should -BeLessThan 8
    }

    It 'keeps no pool that did not open, and counts the opening it left running as a given-up call' {
        $script:Slow.Lines | Should -Contain 'kept False, given up 1'
    }

    It 'opens a new pool on the next call, which answers' {
        $script:Slow.Lines | Should -Contain 'second answered [RdaStandInSlowOpen answered]'
        $script:Slow.Lines | Should -Contain 'kept True'
    }
}

Describe 'Invoke-RdaBoundedCommand ends the calling script with its error under the preference SilentlyContinue or Ignore, when no try is around the call' {

    BeforeAll {
        $Ns = 'RdaPref{0}' -f ([guid]::NewGuid().ToString('N'))
        $script:PrefDll = Join-Path $script:Root ($Ns + '.dll')
        Add-Type -OutputAssembly $script:PrefDll -OutputType Library -TypeDefinition ('using System; using System.Management.Automation; using System.Threading; namespace ' + $Ns + @'
 {
    [Cmdlet(VerbsCommon.Get, "RdaTestSlow")] public class Slow : PSCmdlet { [Parameter] public int Seconds { get; set; } protected override void ProcessRecord() { Thread.Sleep(Seconds * 1000); WriteObject("late answer"); } }
    [Cmdlet(VerbsCommon.Get, "RdaTestRefused")] public class Refused : PSCmdlet { protected override void ProcessRecord() { WriteObject("written before"); ThrowTerminatingError(new ErrorRecord(new InvalidOperationException("stand-in: refused by the cmdlet"), "RdaTestRefused", ErrorCategory.PermissionDenied, null)); } }
    [Cmdlet(VerbsCommon.Get, "RdaTestNeedsContext")] public class NeedsContext : PSCmdlet { [Parameter] public object DefaultProfile { get; set; } protected override void ProcessRecord() { Console.Out.WriteLine("the cmdlet ran"); Console.Out.Flush(); WriteObject("the cmdlet ran"); } }
    [Cmdlet(VerbsCommon.Get, "RdaTestTakesFirst")] public class TakesFirst : PSCmdlet { [Parameter(Position = 0)] public object First { get; set; } [Parameter] public object DefaultProfile { get; set; } protected override void ProcessRecord() { Console.Out.WriteLine("the cmdlet ran"); Console.Out.Flush(); WriteObject("the cmdlet ran"); } }
}
'@)
        # NormalView: the error's message is written whole, before where it stands.
        $script:PrefText = @'
$ErrorActionPreference = '__PREF__'
$ErrorView = 'NormalView'
. '__COMMON__'
function Global:Write-Log { param($Message, $Severity) }
Import-Module -Name '__DLL__'
function Global:Get-RdaTestLeaves { [CmdletBinding()] param() 'written before'; break }
function Global:Get-RdaTestThrows { [CmdletBinding()] param() 'written before'; throw 'stand-in: thrown by the function' }
function Global:Get-RdaTestRuns { [CmdletBinding()] param([string]$Name) [Console]::Out.WriteLine('the function ran'); 'the function ran' }
# No Azure context can be read.
function Global:Get-AzContext { [CmdletBinding()] param() }
$Leaves = [scriptblock]::Create('''written before''; break')
# Two keys that differ only in case; and a key that is no string.
$TwoKeys = [hashtable]::new(); $TwoKeys['Name'] = 'a'; $TwoKeys['name'] = 'b'
$NoStringKey = @{ 1 = 'a'; DefaultProfile = 'a stand-in' }
$E = [System.Collections.Generic.List[object]]::new()
[Console]::Out.WriteLine('before the call')
$Out = __CALL__
[Console]::Out.WriteLine('after the call')
'@
    }

    It 'ends the calling script at the call, with exit code 1 and the error "<Message>", when <Case> (preference <Preference>)' -ForEach @(
        foreach ($Preference in 'SilentlyContinue', 'Ignore')
        {
            @{ Preference = $Preference; Case = 'a function sent as the command leaves by break, so no answer came back'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestLeaves'' -TimeoutSeconds 20'; Message = 'The command was run, but no answer came back from it.' }
            @{ Preference = $Preference; Case = 'a function sent as the command throws'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestThrows'' -TimeoutSeconds 20'; Message = 'stand-in: thrown by the function' }
            @{ Preference = $Preference; Case = 'no Azure context can be read for a cmdlet that takes -DefaultProfile'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestNeedsContext'' -TimeoutSeconds 20'; Message = 'Get-RdaTestNeedsContext was not run: no Azure context to pass to it.' }
            @{ Preference = $Preference; Case = 'the cmdlet runs past its time limit'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestSlow'' -Parameters @{ Seconds = 3 } -TimeoutSeconds 0.5'; Message = 'Get-RdaTestSlow did not answer within 0.5 s' }
            @{ Preference = $Preference; Case = 'with -Errors, a block that the cmdlet runs leaves by break, so no answer came back'; Call = 'Invoke-RdaBoundedCommand -CommandName ''ForEach-Object'' -Parameters @{ InputObject = 1; Process = $Leaves } -TimeoutSeconds 20 -Errors $E'; Message = 'The command was run, but no answer came back from it.' }
            @{ Preference = $Preference; Case = 'the cmdlet throws a terminating error'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestRefused'' -TimeoutSeconds 20'; Message = 'stand-in: refused by the cmdlet' }
            @{ Preference = $Preference; Case = '-Parameters is null'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestThrows'' -Parameters $null -TimeoutSeconds 20'; Message = 'The command was not run: -Parameters is null.' }
        }
    ) {
        $Text = $script:PrefText.Replace('__PREF__', $Preference).Replace('__COMMON__', $script:Common.Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('__CALL__', $Call)
        $Run = Invoke-RdaTestChild -Text $Text -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'after the call'
        $Run.ExitCode | Should -Be 1
        # The host can break a long message over lines: compared with its white space taken out.
        ($Run.Error -replace '\s', '') | Should -BeLike ('*' + ($Message -replace '\s', '') + '*')
    }

    It 'does not run a cmdlet that takes -DefaultProfile when no Azure context can be read (preference <Preference>)' -ForEach @(@{ Preference = 'SilentlyContinue' }, @{ Preference = 'Ignore' }, @{ Preference = 'Continue' }) {
        $Text = $script:PrefText.Replace('__PREF__', $Preference).Replace('__COMMON__', $script:Common.Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('__CALL__', 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestNeedsContext'' -TimeoutSeconds 20')
        $Run = Invoke-RdaTestChild -Text $Text -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'the cmdlet ran'
        $Run.Lines | Should -Not -Contain 'after the call'
    }

    It 'does not run a cmdlet when -Parameters is null (preference <Preference>)' -ForEach @(@{ Preference = 'SilentlyContinue' }, @{ Preference = 'Ignore' }, @{ Preference = 'Continue' }) {
        $Text = $script:PrefText.Replace('__PREF__', $Preference).Replace('__COMMON__', $script:Common.Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('__CALL__', 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestNeedsContext'' -Parameters $null -TimeoutSeconds 20')
        $Run = Invoke-RdaTestChild -Text $Text -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'the cmdlet ran'
        $Run.Lines | Should -Not -Contain 'after the call'
    }

    It 'does not run the command, and ends the calling script with exit code 1, when the -Parameters table <Case> (preference <Preference>)' -ForEach @(
        foreach ($Preference in 'SilentlyContinue', 'Ignore', 'Continue')
        {
            @{ Preference = $Preference; Case = 'cannot be copied (two keys that differ only in case), for a function'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestRuns'' -Parameters $TwoKeys -TimeoutSeconds 20' }
            @{ Preference = $Preference; Case = 'cannot be copied, for a cmdlet'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestNeedsContext'' -Parameters $TwoKeys -TimeoutSeconds 20' }
            @{ Preference = $Preference; Case = 'cannot be copied, for a cmdlet that takes a value by its place, with -Errors'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestTakesFirst'' -Parameters $TwoKeys -TimeoutSeconds 20 -Errors $E' }
            @{ Preference = $Preference; Case = 'cannot be handed to a cmdlet (a key that is no string)'; Call = 'Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestNeedsContext'' -Parameters $NoStringKey -TimeoutSeconds 20' }
        }
    ) {
        $Text = $script:PrefText.Replace('__PREF__', $Preference).Replace('__COMMON__', $script:Common.Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('__CALL__', $Call)
        $Run = Invoke-RdaTestChild -Text $Text -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'the function ran'
        $Run.Lines | Should -Not -Contain 'the cmdlet ran'
        $Run.Lines | Should -Not -Contain 'after the call'
        $Run.ExitCode | Should -Be 1
        # The error is the table's own: of the copy, or of the hand-over to the cmdlet.
        ($Run.Error -replace '\s', '') | Should -Match 'Itemhasalreadybeenadded|Thekeysinthedictionarymustbestrings'
    }

    It 'throws the error of the start, and not the time limit error, when the call cannot be started because the pool of runspaces was closed (preference <Preference>)' -ForEach @(@{ Preference = 'SilentlyContinue' }, @{ Preference = 'Ignore' }, @{ Preference = 'Continue' }) {
        # The pool of the stand-in cmdlets is opened and then closed, before the call.
        $Call = "(Get-RdaBoundedCallPool -Command (Get-Command -Name 'Get-RdaTestSlow')).Close()`n" + '$Out = Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestSlow'' -Parameters @{ Seconds = 0 } -TimeoutSeconds 3'
        $Text = $script:PrefText.Replace('__PREF__', $Preference).Replace('__COMMON__', $script:Common.Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('$Out = __CALL__', $Call)
        $Run = Invoke-RdaTestChild -Text $Text -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'after the call'
        $Run.ExitCode | Should -Be 1
        ($Run.Error -replace '\s', '') | Should -Match 'therunspacepoolisnotinthe''Opened''state'
        $Run.Error | Should -Not -Match 'did not answer within'
    }

    It 'keeps its time limit when the caller holds a variable $Ended that is not AllScope (<Case>)' -ForEach @(
        @{ Case = 'typed [string], in the calling scope'; Set = '[string]$Ended = ''a text of the caller''' }
        @{ Case = 'typed [string], global'; Set = '[string]$Global:Ended = ''a text of the caller''' }
        @{ Case = 'read-only, in the calling scope'; Set = 'Set-Variable -Name ''Ended'' -Value ''a text of the caller'' -Option ReadOnly' }
    ) {
        # As with no such variable: the limit of 0.5 s ends the call of 3 s.
        $Call = $Set + "`n" + '$Out = Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestSlow'' -Parameters @{ Seconds = 3 } -TimeoutSeconds 0.5'
        $Text = $script:PrefText.Replace('__PREF__', 'SilentlyContinue').Replace('__COMMON__', $script:Common.Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('$Out = __CALL__', $Call)
        $Run = Invoke-RdaTestChild -Text $Text -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'after the call'
        $Run.ExitCode | Should -Be 1
        ($Run.Error -replace '\s', '') | Should -BeLike ('*' + ('Get-RdaTestSlow did not answer within 0.5 s' -replace '\s', '') + '*')
    }

    It 'keeps its time limit with module autoloading off, where Select-Object is not loaded' {
        # $PSModuleAutoLoadingPreference = 'None': a module is not imported when one of
        # its commands is called, so Select-Object cannot run
        # (https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_preference_variables).
        # A call made in the caller's runspace, with no limit, would take the cmdlet's 20 s.
        $Call = '$Out = Invoke-RdaBoundedCommand -CommandName ''Get-RdaTestSlow'' -Parameters @{ Seconds = 20 } -TimeoutSeconds 0.5'
        $Text = "`$PSModuleAutoLoadingPreference = 'None'`n" + $script:PrefText.Replace('__PREF__', 'SilentlyContinue').Replace('__COMMON__', $script:Common.Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('$Out = __CALL__', $Call)
        $Run = Invoke-RdaTestChild -Text $Text -TimeoutSeconds 60
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'after the call' -Because $Run.Error
        $Run.ExitCode | Should -Be 1
        $Run.Seconds | Should -BeLessThan 15
    }
}
