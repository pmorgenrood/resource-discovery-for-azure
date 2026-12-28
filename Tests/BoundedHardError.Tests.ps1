# Requires -Modules Pester
# =============================================================================
# BoundedHardError.Tests.ps1
#
# An Azure cmdlet that ends with an error that ends its statement (a
# terminating error, a thrown exception, a parameter that does not bind) while
# Invoke-RdaBoundedCommand runs it with a list (-Warnings, -Errors or both).
#
# WHY THIS TEST EXISTS
# --------------------
# The call runs in another runspace, in a script. An error that ends the
# cmdlet's statement does not end that script, and the runspace keeps its
# variables for its next call. The failure shape: the call returns, and its
# answer is the answer of the last call of that runspace (or nothing), with no
# error. The sign-in's token check then reads a token the failed call never
# gave, and the subscription list of Run-AllSubscriptions.ps1 reads as the
# answer of the call before it: the run prints "Subscriptions to process: 0"
# and "All subscriptions processed!" and ends with exit code 0.
# These tests prove that the error reaches the caller as a throw in every form,
# that nothing of an earlier call comes back, that a call that fails keeps in
# the lists what it wrote before it failed and not the error it throws
# (Invoke-RdaBoundedAzCall takes a failed try's entries out before it makes the
# call again after a network wait), that an error the cmdlet only writes (the
# common Azure failures) and a good call keep their answers,
# and what the callers do with the throw: the token check reads no token, the
# tenant's subscription list names the cause, and Run-AllSubscriptions.ps1,
# started as a process, stops with exit code 1 (a run and -PreflightOnly) and
# runs again once the cause is gone.
#
# The seam: a compiled module with the Az names Get-AzAccessToken and
# Get-AzSubscription (only a compiled cmdlet runs in the other runspace); each
# answers as the scenario file says. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/BoundedHardError.Tests.ps1 -Output Detailed
# =============================================================================
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '', Justification = 'Test state is read by the Describe blocks that follow.')]
param()

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    # A function of the same name wins over a cmdlet and would run inline, in this runspace, in place of the compiled cmdlets below.
    foreach ($Name in 'Get-AzAccessToken', 'Get-AzSubscription')
    {
        if (Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue) { throw ('A function named {0} exists in this process: it would run in place of the compiled cmdlet this file tests.' -f $Name) }
    }
    # The kill switch would run the cmdlets inline, in this runspace.
    $script:SavedBoundedCalls = $env:RDA_BOUNDED_CALLS
    $env:RDA_BOUNDED_CALLS = $null
    $script:SavedProbe = $env:RDA_BOUNDED_PROBE
    $Namespace = 'RdaTestHardError{0}' -f [string]([guid]::NewGuid().ToString('N'))
    $Source = @'
using System;
using System.IO;
using System.Management.Automation;
using System.Text.Json;
namespace RDA_NAMESPACE
{
    public static class Probe
    {
        // The scenario file: { Token: <mode>, List: <mode>, Tenant: <id>, Subscriptions: [{ Id, Name }] }.
        public static JsonElement Read() { return JsonDocument.Parse(File.ReadAllText(Environment.GetEnvironmentVariable("RDA_BOUNDED_PROBE"))).RootElement.Clone(); }
        // The last part of the token a good call answers with: a test sets it to tell one good answer from another.
        public static string Serial() { var V = Text(Read(), "Serial"); return V == "" ? "c2ln" : V; }
        public static string Text(JsonElement S, string K) { JsonElement V; return S.TryGetProperty(K, out V) && V.ValueKind == JsonValueKind.String ? V.GetString() : ""; }
        // Modes: good, warn, write, writeout, warnwrite, hard, throw, writehard, warnhard, netonce, nethard, stuck, stuckonce. Returns true when the call is over.
        public static bool Mode(PSCmdlet C, string Mode)
        {
            // stuck: never answers and ignores a stop, as an Az cmdlet blocked on a dead connection does.
            // stuckonce: the first call is stuck (it leaves the marker file), a call after it answers.
            if (Mode == "stuck") { System.Threading.Thread.Sleep(System.Threading.Timeout.Infinite); return true; }
            if (Mode == "stuckonce")
            {
                string Once = Environment.GetEnvironmentVariable("RDA_BOUNDED_PROBE") + ".stuckonce";
                if (File.Exists(Once)) return false;
                File.WriteAllText(Once, "x");
                System.Threading.Thread.Sleep(System.Threading.Timeout.Infinite);
                return true;
            }
            // nethard: a network failure that ends the cmdlet's statement (a hard error), not one it only writes.
            if (Mode == "nethard") { C.ThrowTerminatingError(new ErrorRecord(new System.Net.Http.HttpRequestException("probe-connection-lost", new System.Net.Sockets.SocketException((int)System.Net.Sockets.SocketError.ConnectionReset)), "ProbeNetworkHard", ErrorCategory.ConnectionError, null)); return true; }
            if (Mode == "netonce")
            {
                // The first call writes a warning and a network failure (and leaves the marker file); a call after it answers.
                string Marker = Environment.GetEnvironmentVariable("RDA_BOUNDED_PROBE") + ".netonce";
                if (File.Exists(Marker)) return false;
                File.WriteAllText(Marker, "x");
                C.WriteWarning("probe-warning");
                C.WriteError(new ErrorRecord(new System.Net.Http.HttpRequestException("probe-connection-lost", new System.Net.Sockets.SocketException((int)System.Net.Sockets.SocketError.ConnectionReset)), "ProbeNetwork", ErrorCategory.ConnectionError, null));
                return true;
            }
            if (Mode == "warn" || Mode == "warnwrite" || Mode == "warnhard") C.WriteWarning("probe-warning");
            if (Mode == "write" || Mode == "writeout" || Mode == "warnwrite" || Mode == "writehard") C.WriteError(new ErrorRecord(new InvalidOperationException("probe-written-error"), "ProbeWritten", ErrorCategory.InvalidOperation, null));
            if (Mode == "hard" || Mode == "writehard" || Mode == "warnhard") { C.ThrowTerminatingError(new ErrorRecord(new InvalidOperationException("probe-hard-error"), "ProbeHard", ErrorCategory.InvalidOperation, null)); return true; }
            if (Mode == "throw") throw new InvalidOperationException("probe-thrown-exception");
            return Mode == "write" || Mode == "warnwrite";
        }
    }
    [Cmdlet(VerbsCommon.Get, "AzAccessToken")]
    public class GetAzAccessTokenCommand : PSCmdlet
    {
        [Parameter] public string TenantId { get; set; }
        [Parameter] public string ResourceUrl { get; set; }
        protected override void ProcessRecord()
        {
            if (Probe.Mode(this, Probe.Text(Probe.Read(), "Token"))) return;
            var R = new PSObject();
            // The role check reads the caller's object id from the token's claims.
            R.Properties.Add(new PSNoteProperty("Token", "e30." + Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes("{\"oid\":\"stand-in-caller\"}")).TrimEnd('=').Replace('+', '-').Replace('/', '_') + "." + Probe.Serial()));
            WriteObject(R);
        }
    }
    [Cmdlet(VerbsCommon.Get, "AzSubscription")]
    public class GetAzSubscriptionCommand : PSCmdlet
    {
        [Parameter] public string TenantId { get; set; }
        protected override void ProcessRecord()
        {
            var S = Probe.Read();
            if (Probe.Mode(this, Probe.Text(S, "List"))) return;
            foreach (var D in S.GetProperty("Subscriptions").EnumerateArray())
            {
                var R = new PSObject();
                R.Properties.Add(new PSNoteProperty("Id", Probe.Text(D, "Id")));
                R.Properties.Add(new PSNoteProperty("SubscriptionId", Probe.Text(D, "Id")));
                R.Properties.Add(new PSNoteProperty("Name", Probe.Text(D, "Name")));
                R.Properties.Add(new PSNoteProperty("State", "Enabled"));
                R.Properties.Add(new PSNoteProperty("TenantId", Probe.Text(S, "Tenant")));
                R.Properties.Add(new PSNoteProperty("HomeTenantId", Probe.Text(S, "Tenant")));
                WriteObject(R);
            }
        }
    }
}
'@
    # A loaded assembly stays loaded for the life of the process, so each run gets a new namespace.
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:Directory = Join-Path $TmpBase ('rda-hard-error-{0}' -f [string]([guid]::NewGuid().ToString('N')))
    $null = New-Item -Path $script:Directory -ItemType Directory
    $script:DllPath = Join-Path $script:Directory ('{0}.dll' -f [string]($Namespace))
    Add-Type -TypeDefinition $Source.Replace('RDA_NAMESPACE', $Namespace) -OutputAssembly $script:DllPath -OutputType Library
    $script:ProbeModule = Import-Module -Name $script:DllPath -PassThru -Force
    $script:ScenarioFile = Join-Path $script:Directory 'scenario.json'
    $env:RDA_BOUNDED_PROBE = $script:ScenarioFile
    $script:Tenant = '12345678-1234-1234-1234-123456789012'

    # Sets the mode each cmdlet answers in (good, warn, write, writeout, warnwrite, hard, throw, writehard, warnhard, netonce).
    function script:Set-Probe
    {
        param([string]$Token = 'good', [string]$List = 'good', [string]$Serial = '', [string[]]$Subscriptions = @('sub-a', 'sub-b'))
        $Listed = @($Subscriptions | ForEach-Object { [pscustomobject]@{ Id = $_; Name = ('Sub ' + $_.Substring(4).ToUpperInvariant()) } })
        [pscustomobject]@{ Token = $Token; List = $List; Serial = $Serial; Tenant = $script:Tenant; Subscriptions = $Listed } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:ScenarioFile -Encoding utf8
        Remove-Item -LiteralPath ($script:ScenarioFile + '.netonce') -ErrorAction Ignore
        Remove-Item -LiteralPath ($script:ScenarioFile + '.stuckonce') -ErrorAction Ignore
    }

    # One bounded call of Get-AzAccessToken in the given form, after a good call in the same pool.
    function script:Invoke-Probe
    {
        param([string]$Form, [string]$Mode, [hashtable]$Parameters = @{})
        Set-Probe -Token 'good'
        $null = Invoke-RdaBoundedCommand -CommandName 'Get-AzAccessToken' -Parameters @{ TenantId = 't' } -TimeoutSeconds 30 -Warnings ([System.Collections.Generic.List[object]]::new()) -Errors ([System.Collections.Generic.List[object]]::new())
        Set-Probe -Token $Mode
        $Arguments = @{ CommandName = 'Get-AzAccessToken'; Parameters = (@{ TenantId = 't' } + $Parameters); TimeoutSeconds = 30 }
        $Warnings = [System.Collections.Generic.List[object]]::new()
        $Errors = [System.Collections.Generic.List[object]]::new()
        if ($Form -in 'Warnings', 'both') { $Arguments['Warnings'] = $Warnings }
        if ($Form -in 'Errors', 'both') { $Arguments['Errors'] = $Errors }
        $Value = $null
        $Thrown = $null
        try { $Value = Invoke-RdaBoundedCommand @Arguments } catch { $Thrown = $_ }
        [pscustomobject]@{ Value = $Value; Thrown = $Thrown; Warnings = @($Warnings); Errors = @($Errors) }
    }

    # One bounded call of Get-AzAccessToken in the given form, as the scenario says, in the same pool as the calls before it.
    function script:Invoke-Call
    {
        param([string]$Form = 'none')
        $Arguments = @{ CommandName = 'Get-AzAccessToken'; Parameters = @{ TenantId = 't' }; TimeoutSeconds = 30 }
        $Warnings = [System.Collections.Generic.List[object]]::new()
        $Errors = [System.Collections.Generic.List[object]]::new()
        if ($Form -in 'Warnings', 'both') { $Arguments['Warnings'] = $Warnings }
        if ($Form -in 'Errors', 'both') { $Arguments['Errors'] = $Errors }
        $Value = $null
        $Thrown = $null
        try { $Value = Invoke-RdaBoundedCommand @Arguments } catch { $Thrown = $_ }
        [pscustomobject]@{ Value = $Value; Thrown = $Thrown; Warnings = @($Warnings); Errors = @($Errors) }
    }
}

AfterAll {
    if ($null -ne $script:ProbeModule) { Remove-Module -ModuleInfo $script:ProbeModule -Force -ErrorAction SilentlyContinue }
    $env:RDA_BOUNDED_CALLS = $script:SavedBoundedCalls
    $env:RDA_BOUNDED_PROBE = $script:SavedProbe
    $Global:RdaNetworkDown = $false
    # On Windows a loaded DLL cannot be removed while this process holds it: that file is left, and nothing fails.
    if ($null -ne $script:Directory) { Remove-Item -LiteralPath $script:Directory -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Invoke-RdaBoundedCommand when the cmdlet ends with an error that ends its statement' {

    It 'throws the cmdlet''s own error and returns nothing, in every form (<Form>), after a good call' -ForEach @(
        @{ Form = 'none' }
        @{ Form = 'Warnings' }
        @{ Form = 'Errors' }
        @{ Form = 'both' }
    ) {
        $Run = Invoke-Probe -Form $Form -Mode 'hard'
        $Run.Thrown | Should -Not -BeNullOrEmpty
        $Run.Thrown.Exception.GetType().Name | Should -BeExactly 'InvalidOperationException'
        $Run.Thrown.Exception.Message | Should -BeExactly 'probe-hard-error'
        $Run.Value | Should -BeNullOrEmpty
    }

    It 'throws what the cmdlet throws: <Mode>, with both lists' -ForEach @(
        @{ Mode = 'hard'; Type = 'InvalidOperationException'; Message = 'probe-hard-error' }
        @{ Mode = 'throw'; Type = 'InvalidOperationException'; Message = 'probe-thrown-exception' }
        @{ Mode = 'writehard'; Type = 'InvalidOperationException'; Message = 'probe-hard-error' }
    ) {
        $Run = Invoke-Probe -Form 'both' -Mode $Mode
        $Run.Thrown.Exception.GetType().Name | Should -BeExactly $Type
        $Run.Thrown.Exception.Message | Should -BeExactly $Message
        $Run.Value | Should -BeNullOrEmpty
    }

    It 'throws a parameter that does not bind, in every form (<Form>)' -ForEach @(
        @{ Form = 'none' }
        @{ Form = 'Warnings' }
        @{ Form = 'Errors' }
        @{ Form = 'both' }
    ) {
        $Run = Invoke-Probe -Form $Form -Mode 'good' -Parameters @{ NoSuchParameter = 1 }
        $Run.Thrown.Exception.GetType().Name | Should -BeExactly 'ParameterBindingException'
        $Run.Value | Should -BeNullOrEmpty
    }

    It 'keeps in the lists what the call wrote before it failed, and not the error it throws: <Mode>, form <Form>' -ForEach @(
        @{ Mode = 'writehard'; Form = 'both'; Message = 'probe-hard-error'; Warned = @(); Listed = @('probe-written-error') }
        @{ Mode = 'warnhard'; Form = 'both'; Message = 'probe-hard-error'; Warned = @('probe-warning'); Listed = @() }
        @{ Mode = 'warnhard'; Form = 'Warnings'; Message = 'probe-hard-error'; Warned = @('probe-warning'); Listed = @() }
        @{ Mode = 'hard'; Form = 'Errors'; Message = 'probe-hard-error'; Warned = @(); Listed = @() }
        @{ Mode = 'warnwrite'; Form = 'Warnings'; Message = 'probe-written-error'; Warned = @('probe-warning'); Listed = @() }
    ) {
        $Run = Invoke-Probe -Form $Form -Mode $Mode
        $Run.Thrown.Exception.Message | Should -BeExactly $Message
        @($Run.Warnings | ForEach-Object { [string]$_.Message }) | Should -Be $Warned
        @($Run.Errors | ForEach-Object { [string]$_.Exception.Message }) | Should -Be $Listed
    }

    # That the token is the one of this call and not of an earlier call is held by the next test, which gives each call its own serial.
    It 'answers the call after a failed call with a token (<Form>)' -ForEach @(
        @{ Form = 'Warnings' }
        @{ Form = 'both' }
    ) {
        $null = Invoke-Probe -Form $Form -Mode 'hard'
        Set-Probe -Token 'good'
        $Warnings = [System.Collections.Generic.List[object]]::new()
        $Value = Invoke-RdaBoundedCommand -CommandName 'Get-AzAccessToken' -Parameters @{ TenantId = 't' } -TimeoutSeconds 30 -Warnings $Warnings
        $Value.Token | Should -Match '^e30\.'
    }

    It 'hands each good call its own token and never the token of an earlier good call, with a failed call between them (<Form>)' -ForEach @(
        @{ Form = 'Warnings' }
        @{ Form = 'Errors' }
        @{ Form = 'both' }
    ) {
        Set-Probe -Token 'good' -Serial 'first'
        $First = Invoke-Call -Form $Form
        $First.Value.Token | Should -BeLike '*.first'
        Set-Probe -Token 'hard' -Serial 'first'
        $Failed = Invoke-Call -Form $Form
        $Failed.Thrown | Should -Not -BeNullOrEmpty
        $Failed.Value | Should -BeNullOrEmpty
        Set-Probe -Token 'good' -Serial 'second'
        $Second = Invoke-Call -Form $Form
        $Second.Value.Token | Should -BeLike '*.second'
        $Second.Value.Token | Should -Not -BeLike '*.first'
    }

    It 'returns nothing and lists the error for a call that writes an error and answers nothing, after a good call (<Form>)' -ForEach @(
        @{ Form = 'Errors' }
        @{ Form = 'both' }
    ) {
        Set-Probe -Token 'good' -Serial 'first'
        $null = Invoke-Call -Form $Form
        Set-Probe -Token 'write' -Serial 'first'
        $Run = Invoke-Call -Form $Form
        $Run.Thrown | Should -BeNullOrEmpty
        $Run.Value | Should -BeNullOrEmpty
        $Run.Errors | Should -HaveCount 1
    }

    It 'throws the cmdlet''s own error to the caller''s catch under the preference ResourceInventory.ps1 runs with (<Form>)' -ForEach @(
        @{ Form = 'none' }
        @{ Form = 'Warnings' }
        @{ Form = 'Errors' }
        @{ Form = 'both' }
    ) {
        (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Raw) | Should -Match '(?i)else\s*\{\s*\$ErrorActionPreference\s*=\s*"silentlycontinue"\s*\}' -Because 'the test stands for how the tool runs'
        $Saved = $ErrorActionPreference
        try
        {
            $ErrorActionPreference = 'SilentlyContinue'
            $Run = Invoke-Probe -Form $Form -Mode 'hard'
        }
        finally { $ErrorActionPreference = $Saved }
        $Run.Thrown | Should -Not -BeNullOrEmpty
        $Run.Thrown.Exception.Message | Should -BeExactly 'probe-hard-error'
        $Run.Value | Should -BeNullOrEmpty
    }

    It 'runs the compiled cmdlets of this file, not functions of the same names' {
        (Get-Command -Name 'Get-AzAccessToken').CommandType | Should -Be 'Cmdlet'
        (Get-Command -Name 'Get-AzSubscription').CommandType | Should -Be 'Cmdlet'
    }

    It 'gives a good call its output and its warnings, in every form (<Form>)' -ForEach @(
        @{ Form = 'none'; Warned = 0 }
        @{ Form = 'Warnings'; Warned = 1 }
        @{ Form = 'Errors'; Warned = 0 }
        @{ Form = 'both'; Warned = 1 }
    ) {
        $Run = Invoke-Probe -Form $Form -Mode 'warn'
        $Run.Thrown | Should -BeNullOrEmpty
        $Run.Value.Token | Should -Match '^e30\.'
        $Run.Warnings | Should -HaveCount $Warned
    }

    It 'goes on past an error the cmdlet only writes, with a list of errors (<Form>): it lists the record and returns the output' -ForEach @(
        @{ Form = 'Errors' }
        @{ Form = 'both' }
    ) {
        $Run = Invoke-Probe -Form $Form -Mode 'writeout'
        $Run.Thrown | Should -BeNullOrEmpty
        $Run.Value.Token | Should -Match '^e30\.'
        $Run.Errors | Should -HaveCount 1
        $Run.Errors[0] | Should -BeOfType [System.Management.Automation.ErrorRecord]
        $Run.Errors[0].Exception.Message | Should -BeExactly 'probe-written-error'
        $Run = Invoke-Probe -Form $Form -Mode 'write'
        $Run.Thrown | Should -BeNullOrEmpty
        $Run.Value | Should -BeNullOrEmpty
        $Run.Errors | Should -HaveCount 1
    }

    It 'throws an error the cmdlet only writes when no list of errors is given (<Form>)' -ForEach @(
        @{ Form = 'none' }
        @{ Form = 'Warnings' }
    ) {
        $Run = Invoke-Probe -Form $Form -Mode 'write'
        $Run.Thrown.Exception.Message | Should -BeExactly 'probe-written-error'
        $Run.Value | Should -BeNullOrEmpty
    }
}

Describe 'The calls that pass a list, when the cmdlet ends with an error that ends its statement' {

    BeforeEach {
        Mock Write-Log { }
        Mock Wait-RdaNetworkRecovery { $false }
        $Global:RdaNetworkDown = $false
    }

    AfterAll {
        $Global:RdaNetworkDown = $false
    }

    It 'the sign-in''s token check reads no token after a good token check' {
        Set-Probe -Token 'good'
        Test-AzPsTokenSilent -Tenant $script:Tenant | Should -BeTrue
        Set-Probe -Token 'hard'
        Test-AzPsTokenSilent -Tenant $script:Tenant | Should -BeFalse
    }

    It 'a call made again after a network wait hands back only what its last try wrote' {
        Mock Wait-RdaNetworkRecovery { $true }
        Set-Probe -Token 'netonce'
        $Warnings = [System.Collections.Generic.List[object]]::new()
        $Token = Invoke-RdaBoundedAzCall -CommandName 'Get-AzAccessToken' -Parameters @{ TenantId = $script:Tenant } -Warnings $Warnings -Activity 'a token check'
        $Token.Token | Should -Match '^e30\.'
        $Warnings | Should -HaveCount 0
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
    }

    It 'a hard error that is a network failure waits for the network once and is then thrown, with nothing in the lists, when the wait gives up' {
        Set-Probe -Token 'nethard'
        $Warnings = [System.Collections.Generic.List[object]]::new()
        $Errors = [System.Collections.Generic.List[object]]::new()
        $Thrown = $null
        try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-AzAccessToken' -Parameters @{ TenantId = $script:Tenant } -Warnings $Warnings -Errors $Errors -Activity 'a token check' } catch { $Thrown = $_ }
        $Thrown.Exception.GetType().Name | Should -BeExactly 'HttpRequestException'
        $Thrown.Exception.Message | Should -BeExactly 'probe-connection-lost'
        $Warnings | Should -HaveCount 0
        $Errors | Should -HaveCount 0
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
    }

    It 'a hard error that is a network failure stops waiting after 5 waits, however often the wait says Azure answers' {
        Mock Wait-RdaNetworkRecovery { $true }
        Set-Probe -Token 'nethard'
        $Errors = [System.Collections.Generic.List[object]]::new()
        $Thrown = $null
        try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-AzAccessToken' -Parameters @{ TenantId = $script:Tenant } -Errors $Errors -Activity 'a token check' } catch { $Thrown = $_ }
        $Thrown.Exception.GetType().Name | Should -BeExactly 'HttpRequestException'
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
    }

    It 'the sign-in''s token check reads a token when the call fails once for the network after a warning and then answers' {
        Mock Wait-RdaNetworkRecovery { $true }
        Set-Probe -Token 'netonce'
        Test-AzPsTokenSilent -Tenant $script:Tenant | Should -BeTrue
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
    }

    It 'the tenant''s subscription list is empty and names the cause, after a good token check' {
        Set-Probe -Token 'good' -List 'hard'
        Test-AzPsTokenSilent -Tenant $script:Tenant | Should -BeTrue
        $Problems = [System.Collections.Generic.List[string]]::new()
        $Listed = @(Get-RdaTenantSubscriptions -Tenant $script:Tenant -Problems $Problems)
        $Listed | Should -HaveCount 0
        @($Problems) | Should -Be @('probe-hard-error')
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message) -ceq ('Could not list the subscriptions of tenant {0}: probe-hard-error' -f $script:Tenant) }
    }

    It 'the tenant''s subscription list keeps what it listed when the cmdlet only writes an error' {
        Set-Probe -Token 'good' -List 'writeout'
        $null = Test-AzPsTokenSilent -Tenant $script:Tenant
        $Problems = [System.Collections.Generic.List[string]]::new()
        $Listed = @(Get-RdaTenantSubscriptions -Tenant $script:Tenant -Problems $Problems)
        @($Listed | ForEach-Object { $_.id }) | Should -Be @('sub-a', 'sub-b')
        @($Problems) | Should -Be @('probe-written-error')
    }
}

Describe 'Run-AllSubscriptions.ps1 when the subscription list ends with an error that ends its statement' -Skip:$IsWindows {

    BeforeAll {
        $script:TestBase = Join-Path $script:Directory 'wrapper'

        # A copy of the tool whose stand-in Az.Accounts keeps its functions, except the two calls under test, which are the compiled cmdlets.
        function script:New-ProbeTool
        {
            param([string]$Base)
            $null = New-Item -ItemType Directory -Path $Base
            $Tool = New-RdaWrapperProcessTool -TestBase $Base
            $AccountsDirectory = Join-Path $Tool.Modules 'Az.Accounts/99.0.0'
            $Psm1 = Join-Path $AccountsDirectory 'Az.Accounts.psm1'
            $Text = Get-Content -LiteralPath $Psm1 -Raw
            $From = $Text.IndexOf('function Get-AzAccessToken')
            $To = $Text.IndexOf('function Invoke-AzRestMethod')
            if ($From -lt 0 -or $To -lt $From) { throw 'The stand-in Az.Accounts module is not as the test expects.' }
            Copy-Item -LiteralPath $script:DllPath -Destination (Join-Path $AccountsDirectory 'RdaProbe.dll')
            Set-Content -LiteralPath $Psm1 -Value ($Text.Substring(0, $From) + $Text.Substring($To) + "`nImport-Module -Name (Join-Path `$PSScriptRoot 'RdaProbe.dll') -Global`n") -Encoding utf8
            return $Tool
        }
        $script:Tool = New-ProbeTool -Base $script:TestBase

        # A second copy for the runs that give a call up. In its copy of the tool (these overrides stand last in their files, so they win) the
        # time limit of a list or token call is 3 s, the network wait answers "Azure is there" at once, and the path of a stream's Az context
        # snapshot can throw (below). Those three functions, and what every copy has (the stand-in ResourceInventory.ps1, the stand-in Az modules and
        # the stand-in az), are all that differs from the tool.
        # What the wrapper does after a call is given up and the wait is over is the tool's own.
        $script:FastTool = New-ProbeTool -Base (Join-Path $script:Directory 'wrapper-fast')
        $FastCommon = Join-Path (Split-Path -Parent $script:FastTool.Wrapper) 'Functions/Common.Functions.ps1'
        Add-Content -LiteralPath $FastCommon -Encoding utf8 -Value @'

function Global:Get-RdaCallTimeoutSeconds
{
    param([Parameter(Mandatory = $true)][ValidateSet('Graph', 'Consumption', 'Collector', 'Probe')][string]$Kind)
    switch ($Kind) { 'Graph' { return 3 } 'Consumption' { return 180 } 'Collector' { return 300 } 'Probe' { return 15 } }
}
function Global:Wait-RdaNetworkRecovery
{
    param([string]$Activity = 'an Azure call', [int[]]$ScheduleSeconds, [int]$BudgetSeconds, [object]$Exception)
    Write-Log -Message ('[network] stand-in wait for {0}: Azure answers' -f $Activity) -Severity 'Info'
    return $true
}
'@
        # And, for a parallel run, an error of the orchestration that nothing inside it catches: while RDA_TEST_ORCHESTRATION_ERROR is 1 the
        # path of a stream's Az context snapshot throws; the orchestration's try holds that call.
        $FastFunctions = Join-Path (Split-Path -Parent $script:FastTool.Wrapper) 'Functions/RunAllSubscriptions.Functions.ps1'
        Add-Content -LiteralPath $FastFunctions -Encoding utf8 -Value @'

$script:RdaTestSnapshotPath = ${function:New-AzContextSnapshotPath}
function New-AzContextSnapshotPath
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot)
    if ($env:RDA_TEST_ORCHESTRATION_ERROR -eq '1') { throw 'stand-in: orchestration error' }
    & $script:RdaTestSnapshotPath -InventoryRoot $InventoryRoot
}
'@

        # A third copy, for the tests of the per-stream state files. Three stand-ins, last in its functions file, so they win:
        #   - while RDA_TEST_ORCHESTRATION_ERROR is 'after-streams', the read of the per-stream state files throws once the streams of a parallel run have
        #     finished (the wrapper's $StreamsFinished), once in a process: an error of the orchestration after the streams wrote their state;
        #   - while RDA_TEST_STATE_FILE_IN_USE is 1, the wrapper cannot remove a per-stream state file before its streams start (its $StreamsStarted), as
        #     when another program holds the file: a function named Remove-Item, which hands every other call on to the cmdlet as it came;
        #   - while RDA_TEST_ORCHESTRATION_ERROR is 'while-a-stream-runs', the path of the second stream's Az context snapshot throws: an error of the
        #     orchestration while the first stream runs and before the second starts. It first waits, for 60 s at most, until a stream's state file names
        #     the subscription in RDA_TEST_FIRST_STREAM_COLLECTS as completed, so the first stream has written what it collected. When that wait
        #     runs out it throws an error of its own, which names the wait: the test then fails on that error, not as a late pass.
        $script:FoldTool = New-ProbeTool -Base (Join-Path $script:Directory 'wrapper-fold')
        Add-Content -LiteralPath (Join-Path (Split-Path -Parent $script:FoldTool.Wrapper) 'Functions/RunAllSubscriptions.Functions.ps1') -Encoding utf8 -Value @'

$script:RdaTestStreamStateFiles = ${function:Get-StreamResumeStateFiles}
$script:RdaTestAfterStreamsThrown = $false
function Get-StreamResumeStateFiles
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot, [Parameter(Mandatory = $true)][string]$Tenant)
    if ($env:RDA_TEST_ORCHESTRATION_ERROR -eq 'after-streams' -and -not $script:RdaTestAfterStreamsThrown -and (Get-Variable -Name 'StreamsFinished' -ValueOnly -ErrorAction Ignore))
    {
        $script:RdaTestAfterStreamsThrown = $true
        throw 'stand-in: orchestration error after the streams'
    }
    & $script:RdaTestStreamStateFiles -InventoryRoot $InventoryRoot -Tenant $Tenant
}
function Remove-Item
{
    $StateFile = @($args | Where-Object { $_ -is [string] -and $_ -match '-stream-\d+\.json$' }).Count -gt 0
    if ($env:RDA_TEST_STATE_FILE_IN_USE -eq '1' -and $StateFile -and $null -ne (Get-Variable -Name 'FoldedStreamFiles' -ErrorAction Ignore) -and -not (Get-Variable -Name 'StreamsStarted' -ValueOnly -ErrorAction Ignore))
    {
        throw 'stand-in: the file is in use by another program'
    }
    if ($MyInvocation.ExpectingInput) { $input | Microsoft.PowerShell.Management\Remove-Item @args } else { Microsoft.PowerShell.Management\Remove-Item @args }
}
$script:RdaTestSnapshotPath = ${function:New-AzContextSnapshotPath}
$script:RdaTestSnapshotPaths = 0
function New-AzContextSnapshotPath
{
    param([Parameter(Mandatory = $true)][string]$InventoryRoot)
    $script:RdaTestSnapshotPaths++
    if ($env:RDA_TEST_ORCHESTRATION_ERROR -eq 'while-a-stream-runs' -and $script:RdaTestSnapshotPaths -eq 2)
    {
        $Written = $false
        $Deadline = (Get-Date).AddSeconds(60)
        while (-not $Written -and (Get-Date) -lt $Deadline)
        {
            # The inventory folder of the run: this function is given the folder of the snapshot.
            foreach ($StateFile in @(Get-ChildItem -LiteralPath $script:InventoryRoot -Force -File -Filter '.resume-state-*-stream-*.json'))
            {
                try { if (@((Get-Content -LiteralPath $StateFile.FullName -Raw | ConvertFrom-Json).Completed) -contains $env:RDA_TEST_FIRST_STREAM_COLLECTS) { $Written = $true } }
                catch { $null = $_ }
            }
            if (-not $Written) { Start-Sleep -Milliseconds 100 }
        }
        if (-not $Written) { throw ('stand-in: no stream state file named {0} as completed within the 60 s wait' -f $env:RDA_TEST_FIRST_STREAM_COLLECTS) }
        throw 'stand-in: orchestration error while a stream runs'
    }
    & $script:RdaTestSnapshotPath -InventoryRoot $InventoryRoot
}
'@

        # One run of the wrapper in $CaseHome; the stand-in's own scenario file names the tenant and subscriptions.
        function script:Invoke-Wrapper
        {
            # -Bound: the seconds the run may take; a run still going then is killed and comes back with Ended false (a run that never ends is a failed test, not a hung one).
            # -SessionSetting: the pwsh of the run reads a profile, in the case's home, that runs this line (it sets the session's error preference, or a
            # default of the session for a parameter) and leaves a marker file: the session's preference, then the keys of its table of defaults.
            # -Subscriptions: the ids the stand-in's scenario file names (Set-Probe names the ones the list call answers).
            param([string]$CaseHome, [string[]]$ExtraArguments = @(), [object]$Tool = $script:Tool, [int]$Streams = 1, [int]$Bound = 180, [string]$SessionSetting = '', [string[]]$Subscriptions = @('sub-a', 'sub-b'))
            $File = Join-Path $CaseHome 'standin.json'
            [pscustomobject]@{ Tenant = $script:Tenant; Subscriptions = @($Subscriptions | ForEach-Object { [pscustomobject]@{ Id = $_; Name = ('Sub ' + $_.Substring(4).ToUpperInvariant()) } }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $File -Encoding utf8
            if ($SessionSetting)
            {
                $ProfileDirectory = Join-Path $CaseHome '.config/powershell'
                $null = New-Item -ItemType Directory -Path $ProfileDirectory -Force
                Set-Content -LiteralPath (Join-Path $ProfileDirectory 'profile.ps1') -Encoding utf8 -Value ($SessionSetting + "`nSet-Content -LiteralPath (Join-Path `$HOME 'profile-ran') -Value ([string]`$ErrorActionPreference + ' ' + ((`$PSDefaultParameterValues.Keys | Sort-Object) -join ','))")
            }
            $Run = Invoke-RdaWrapperProcess -Tool $Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds $Bound -ExtraArguments $ExtraArguments -WithProfile:([bool]$SessionSetting)
            $Root = Join-Path $CaseHome 'InventoryReports'
            $Called = Join-Path $CaseHome 'called.txt'
            $ProfileRan = Join-Path $CaseHome 'profile-ran'
            [pscustomobject]@{
                Ended    = $Run.Ended
                Lines    = @($Run.Text | Where-Object { ([string]$_).Trim() })
                ProfileRan = $(if (Test-Path -LiteralPath $ProfileRan) { (Get-Content -LiteralPath $ProfileRan -Raw).Trim() } else { '' })
                Transcript = @(Get-ChildItem -LiteralPath $Root -File -Filter 'RunAllSubscriptions_transcript_*.txt' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })
                Error    = [string]$Run.Error
                # The line that names the run's exit code, and what the run wrote as errors without colour codes and spacing, to hold one run against another.
                ExitLine = @($Run.Text | Where-Object { $_ -match '^Exit code \d+:' })
                ErrorText = (([string]$Run.Error -replace "`e\[[0-9;]*m", '') -replace '\s+', ' ').Trim()
                ExitCode = $Run.ExitCode
                Why      = (@($Run.Text) -join "`n") + "`n" + [string]$Run.Error
                Zips     = @(Get-ChildItem -LiteralPath $Root -File -Filter 'AllSubscriptions_ResourcesReport_*.zip' -ErrorAction SilentlyContinue)
                Locks    = @(Get-ChildItem -LiteralPath $Root -Force -File -Filter '.run-lock-*' -ErrorAction SilentlyContinue)
                Called   = @(if (Test-Path -LiteralPath $Called) { Get-Content -LiteralPath $Called })
            }
        }

        function script:New-CaseHome
        {
            $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
            $null = New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force
            return $CaseHome
        }

        # One pwsh (no profile) that sets the session's default for -ErrorAction to Stop itself, runs the wrapper with &, then prints the keys of its own
        # table of defaults and ends with the run's exit code: as a calling script (-How File) or as the text of -Command (-How Command); these two
        # also print the exit code the run handed back to them. -How Block: a calling script whose table is its own ordered dictionary, a variable of
        # a script block's scope and not the session's table; that caller also sets its own information and progress preferences to Stop and prints
        # them after the run.
        function script:Invoke-Caller
        {
            param([string]$CaseHome, [ValidateSet('File', 'Command', 'Block')][string]$How, [object]$Tool = $script:Tool, [int]$Bound = 120)
            $File = Join-Path $CaseHome 'standin.json'
            [pscustomobject]@{ Tenant = $script:Tenant; Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }, [pscustomobject]@{ Id = 'sub-b'; Name = 'Sub B' }) } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $File -Encoding utf8
            $Steps = @(
                "`$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'"
                ("& '{0}' -TenantID {1} -ParallelStreams 1" -f $Tool.Wrapper, $script:Tenant)
                "'CALLER DEFAULTS ' + ((`$PSDefaultParameterValues.Keys | Sort-Object) -join ',')"
                "'CALLER EXIT ' + [string]`$LASTEXITCODE"
                'exit $LASTEXITCODE'
            )
            if ($How -eq 'Block')
            {
                $Steps = @(
                    '& {'
                    "    `$PSDefaultParameterValues = [ordered]@{ '*:ErrorAction' = 'Stop' }"
                    "    `$InformationPreference = 'Stop'"
                    "    `$ProgressPreference = 'Stop'"
                    ("    & '{0}' -TenantID {1} -ParallelStreams 1" -f $Tool.Wrapper, $script:Tenant)
                    "    'CALLER DEFAULTS ' + ((`$PSDefaultParameterValues.Keys | Sort-Object) -join ',') + ' in its ' + `$PSDefaultParameterValues.GetType().Name + ', information ' + `$InformationPreference + ', progress ' + `$ProgressPreference"
                    '}'
                    'exit $LASTEXITCODE'
                )
            }
            if ($How -ne 'Command')
            {
                $Caller = Join-Path $CaseHome 'caller.ps1'
                Set-Content -LiteralPath $Caller -Value $Steps -Encoding utf8
                $Start = @('-File', $Caller)
            }
            else { $Start = @('-Command', ($Steps -join '; ')) }
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
            foreach ($Argument in @(@('-NoLogo', '-NoProfile', '-NonInteractive') + $Start)) { $Info.ArgumentList.Add($Argument) }
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            $Info.Environment['HOME'] = $CaseHome
            $Info.Environment['PSModulePath'] = $Tool.Modules
            $Info.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
            $Info.Environment['PATH'] = $Tool.Bin + [IO.Path]::PathSeparator + $env:PATH
            $Info.Environment['RDA_STANDIN_AZURE'] = $File
            $Info.Environment['RDA_STANDIN_HOME'] = $CaseHome
            $Info.Environment['NO_COLOR'] = '1'
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $Proc.StandardInput.Close()
            $Out = $Proc.StandardOutput.ReadToEndAsync()
            $Err = $Proc.StandardError.ReadToEndAsync()
            $Ended = $Proc.WaitForExit($Bound * 1000)
            if (-not $Ended) { $Proc.Kill($true) }
            $Proc.WaitForExit()
            $Called = Join-Path $CaseHome 'called.txt'
            $Lines = @(([string]$Out.Result -replace "`e\[[0-9;]*m", '') -split "`r?`n" | Where-Object { $_.Trim() })
            [pscustomobject]@{
                Ended    = $Ended
                ExitCode = $Proc.ExitCode
                Lines    = $Lines
                Called   = @(if (Test-Path -LiteralPath $Called) { Get-Content -LiteralPath $Called })
                Why      = ($Lines -join "`n") + "`n" + [string]$Err.Result
            }
        }
    }

    It 'stops with exit code 1 and names the cause, collects nothing and leaves no lock; the next run, with the cause gone, collects both subscriptions' {
        $CaseHome = New-CaseHome
        Set-Probe -Token 'good' -List 'hard'
        $Run = Invoke-Wrapper -CaseHome $CaseHome
        $Run.ExitCode | Should -Be 1
        $Run.Why | Should -Not -Match 'All subscriptions processed!'
        $Run.Why | Should -Not -Match 'Subscriptions to process: 0'
        $Run.Why | Should -Not -Match 'Exit code 0'
        $Run.Why | Should -Match 'probe-hard-error'
        $Run.Zips | Should -HaveCount 0
        $Run.Called | Should -HaveCount 0
        $Run.Locks | Should -HaveCount 0
        Set-Probe -Token 'good' -List 'good'
        $Next = Invoke-Wrapper -CaseHome $CaseHome
        $Next.ExitCode | Should -Be 0 -Because $Next.Why
        $Next.Why | Should -Match 'All subscriptions processed!'
        @($Next.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
    }

    It 'with -PreflightOnly stops with exit code 1, names the cause beside the empty list, and the next check passes' {
        $CaseHome = New-CaseHome
        Set-Probe -Token 'good' -List 'hard'
        $Run = Invoke-Wrapper -CaseHome $CaseHome -ExtraArguments @('-PreflightOnly')
        $Run.ExitCode | Should -Be 1
        $Run.Why | Should -Match 'ERROR: Get-AzSubscription failed for tenant'
        $Run.Why | Should -Not -Match 'returned no subscriptions'
        $Run.Why | Should -Match '- probe-hard-error'
        $Run.Why | Should -Not -Match 'Every check passed'
        Set-Probe -Token 'good' -List 'good'
        $Next = Invoke-Wrapper -CaseHome $CaseHome -ExtraArguments @('-PreflightOnly')
        $Next.ExitCode | Should -Be 0 -Because $Next.Why
        $Next.Why | Should -Match 'Every check passed'
    }

    It 'ends with exit code 1 and one line with the cause when the subscription list call is given up twice; no raw error block, the transcript closed, nothing collected; the next run collects both subscriptions' {
        $CaseHome = New-CaseHome
        Set-Probe -Token 'good' -List 'stuck'
        $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 90
        $Run.Ended | Should -BeTrue -Because ('a call given up keeps its thread; a run that ends only by the error left to end its script never ends. ' + $Run.Why)
        $Run.ExitCode | Should -Be 1
        $Run.Why | Should -Match 'ERROR: Get-AzSubscription failed for tenant .*did not answer within 3 s'
        $Run.Error | Should -Not -Match 'OperationStopped|throw '
        $Run.Why | Should -Not -Match 'All subscriptions processed!'
        $Run.Transcript | Should -Match 'PowerShell transcript end'
        $Run.Zips | Should -HaveCount 0
        $Run.Called | Should -HaveCount 0
        $Run.Locks | Should -HaveCount 0
        Set-Probe -Token 'good' -List 'good'
        $Next = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 90
        $Next.ExitCode | Should -Be 0 -Because $Next.Why
        @($Next.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
    }

    It 'ends with exit code 1 and one line with the cause when a call given up earlier still waits and the subscription list then ends with a hard error; the next run collects both subscriptions' {
        $CaseHome = New-CaseHome
        Set-Probe -Token 'stuckonce' -List 'hard'
        $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 90
        $Run.Ended | Should -BeTrue -Because ('a call given up keeps its thread; a run that ends only by the error left to end its script never ends. ' + $Run.Why)
        $Run.ExitCode | Should -Be 1
        $Run.Why | Should -Match 'ERROR: Get-AzSubscription failed for tenant .*: probe-hard-error'
        $Run.Error | Should -Not -Match 'OperationStopped|throw '
        $Run.Transcript | Should -Match 'PowerShell transcript end'
        $Run.Zips | Should -HaveCount 0
        $Run.Called | Should -HaveCount 0
        $Run.Locks | Should -HaveCount 0
        Set-Probe -Token 'good' -List 'good'
        $Next = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 90
        $Next.ExitCode | Should -Be 0 -Because $Next.Why
        @($Next.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
    }

    # A session whose error preference is Stop (here a profile sets it; a calling script can too). The wrapper runs with its own preference, so the error the list
    # call went on past, which the wrapper only shows, does not end the script before its own exit. The control is the same run from a default session, and
    # the test holds the one against the other: what a default session's run ends with is not this test's to say.
    It 'ends as a default session''s run ends (the same exit code, exit line and last lines as a control run) when the session''s error preference is Stop, a call given up earlier still waits and the subscription list goes on past an error' {
        $ControlHome = New-CaseHome
        Set-Probe -Token 'stuckonce' -List 'writeout'
        $Control = Invoke-Wrapper -CaseHome $ControlHome -Tool $script:FastTool -Bound 90
        $Control.Ended | Should -BeTrue -Because $Control.Why
        $Control.ExitLine | Should -HaveCount 1 -Because $Control.Why
        $Control.ProfileRan | Should -Be '' -Because 'the control reads no profile'
        $CaseHome = New-CaseHome
        Set-Probe -Token 'stuckonce' -List 'writeout'
        $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 90 -SessionSetting "`$ErrorActionPreference = 'Stop'"
        $Run.ProfileRan | Should -Be 'Stop' -Because 'the profile of the case sets the preference of the session'
        $Run.Ended | Should -BeTrue -Because ('an error that ends the script before its own exit leaves the process open while the call given up waits. ' + $Run.Why)
        $Run.ExitCode | Should -Be $Control.ExitCode
        $Run.ExitLine | Should -Be $Control.ExitLine
        @($Run.Lines | Select-Object -Last 3) | Should -Be @($Control.Lines | Select-Object -Last 3)
        $Run.Lines[-1] | Should -Match 'were given up while still waiting; ending this process directly' -Because 'the run ends through the tool''s own exit'
        $Run.ErrorText | Should -Match 'probe-written-error' -Because 'the error the list call went on past is shown'
        $Run.ErrorText | Should -Be $Control.ErrorText
        $Run.Transcript | Should -Match 'PowerShell transcript end'
        @($Run.Zips).Count | Should -Be @($Control.Zips).Count
        @($Run.Called | Sort-Object) | Should -Be @($Control.Called | Sort-Object)
        @($Run.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
        $Run.Locks | Should -HaveCount 0
    }

    # A session's default for a parameter ($PSDefaultParameterValues, here set by a profile) is not the preference. A default for -ErrorAction reaches every
    # command that is not given -ErrorAction itself, and ForEach-Object -Parallel, which the access check of a run uses, refuses a default for -ErrorAction,
    # -WarningAction, -InformationAction or -PipelineVariable with an error. The wrapper runs with its own copy of the session's defaults, without the
    # entries for those four. The control is the same run from a default session.
    It 'ends as a default session''s run ends when the session''s default for -ErrorAction is Stop and the subscription list goes on past an error (<Case>)' -ForEach @(
        @{ Token = 'good'; Case = 'no call given up' }
        @{ Token = 'stuckonce'; Case = 'a call given up earlier still waits' }
    ) {
        $ControlHome = New-CaseHome
        Set-Probe -Token $Token -List 'writeout'
        $Control = Invoke-Wrapper -CaseHome $ControlHome -Tool $script:FastTool -Bound 90
        $Control.Ended | Should -BeTrue -Because $Control.Why
        $Control.ExitLine | Should -HaveCount 1 -Because $Control.Why
        $CaseHome = New-CaseHome
        Set-Probe -Token $Token -List 'writeout'
        $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 90 -SessionSetting "`$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'"
        $Run.ProfileRan | Should -Be 'Continue *:ErrorAction' -Because 'the profile of the case sets the session''s default for -ErrorAction and leaves the preference as it is'
        $Run.Ended | Should -BeTrue -Because ('an error that ends the script before its own exit leaves the process open while a call given up waits. ' + $Run.Why)
        $Run.ExitCode | Should -Be $Control.ExitCode -Because $Run.Why
        $Run.ExitLine | Should -Be $Control.ExitLine
        # The last two lines; a run with no call given up prints the path of its consolidated report, which holds the time, on the line before them.
        @($Run.Lines | Select-Object -Last 2) | Should -Be @($Control.Lines | Select-Object -Last 2)
        if ($Token -eq 'stuckonce') { $Run.Lines[-1] | Should -Match 'were given up while still waiting; ending this process directly' -Because 'the run ends through the tool''s own exit' }
        $Run.ErrorText | Should -Match 'probe-written-error' -Because 'the error the list call went on past is shown'
        $Run.ErrorText | Should -Be $Control.ErrorText -Because 'the error is shown as a default session shows it, not as the error that ended the script'
        $Run.Transcript | Should -Match 'PowerShell transcript end'
        @($Run.Zips).Count | Should -Be @($Control.Zips).Count
        @($Run.Called | Sort-Object) | Should -Be @($Control.Called | Sort-Object)
        @($Run.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
        $Run.Locks | Should -HaveCount 0
    }

    # PowerShell reads the parameter part of a key as a pattern for a parameter's name or short name. Each of the four parameters by its name and by its
    # short name (the name of -ErrorAction is in the test above), a pattern, a key in other letters, a key for one command, a value that is a script
    # block, and a key with quote marks and spaces (the plain ones, and the typographic ones PowerShell takes too): a good run each, held against one
    # control run.
    Context 'a session default for one of the four common parameters ForEach-Object -Parallel refuses' {
        BeforeAll {
            Set-Probe -Token 'good' -List 'good'
            $script:DefaultControl = Invoke-Wrapper -CaseHome (New-CaseHome) -Bound 120
        }

        It 'ends as a default session''s run ends: <Case>' -ForEach @(
            @{ Case = 'WarningAction'; Setting = "`$PSDefaultParameterValues['*:WarningAction'] = 'SilentlyContinue'"; Key = '*:WarningAction' }
            @{ Case = 'InformationAction'; Setting = "`$PSDefaultParameterValues['*:InformationAction'] = 'Continue'"; Key = '*:InformationAction' }
            @{ Case = 'PipelineVariable'; Setting = "`$PSDefaultParameterValues['*:PipelineVariable'] = 'Item'"; Key = '*:PipelineVariable' }
            @{ Case = 'the short name of ErrorAction (ea)'; Setting = "`$PSDefaultParameterValues['*:ea'] = 'Stop'"; Key = '*:ea' }
            @{ Case = 'the short name of ErrorAction in capitals (EA)'; Setting = "`$PSDefaultParameterValues['*:EA'] = 'Stop'"; Key = '*:EA' }
            @{ Case = 'the short name of WarningAction (wa)'; Setting = "`$PSDefaultParameterValues['*:wa'] = 'SilentlyContinue'"; Key = '*:wa' }
            @{ Case = 'the short name of InformationAction (infa)'; Setting = "`$PSDefaultParameterValues['*:infa'] = 'Continue'"; Key = '*:infa' }
            @{ Case = 'the short name of PipelineVariable (pv)'; Setting = "`$PSDefaultParameterValues['*:pv'] = 'Item'"; Key = '*:pv' }
            @{ Case = 'ErrorAction as a pattern (ErrorA*)'; Setting = "`$PSDefaultParameterValues['*:ErrorA*'] = 'Stop'"; Key = '*:ErrorA*' }
            @{ Case = 'ErrorAction inside quote marks, with spaces'; Setting = "`$PSDefaultParameterValues['* : `"ErrorAction`"'] = 'Stop'"; Key = '* : "ErrorAction"' }
            @{ Case = 'ErrorAction inside typographic quote marks'; Setting = "`$PSDefaultParameterValues[('*:' + [char]0x201C + 'ErrorAction' + [char]0x201D)] = 'Stop'"; Key = ('*:' + [char]0x201C + 'ErrorAction' + [char]0x201D) }
            @{ Case = 'ErrorAction in other letters'; Setting = "`$PSDefaultParameterValues['*:ERRORaction'] = 'Stop'"; Key = '*:ERRORaction' }
            @{ Case = 'ErrorAction for one command'; Setting = "`$PSDefaultParameterValues['ForEach-Object:ErrorAction'] = 'Stop'"; Key = 'ForEach-Object:ErrorAction' }
            @{ Case = 'ErrorAction with a script block as its value'; Setting = "`$PSDefaultParameterValues['*:ErrorAction'] = { 'Stop' }"; Key = '*:ErrorAction' }
        ) {
            $script:DefaultControl.ExitCode | Should -Be 0 -Because $script:DefaultControl.Why
            $script:DefaultControl.ExitLine | Should -HaveCount 1
            Set-Probe -Token 'good' -List 'good'
            $Run = Invoke-Wrapper -CaseHome (New-CaseHome) -Bound 120 -SessionSetting $Setting
            $Run.ProfileRan | Should -Be ('Continue ' + $Key) -Because 'the profile of the case sets that default'
            $Run.Ended | Should -BeTrue -Because $Run.Why
            $Run.ExitCode | Should -Be $script:DefaultControl.ExitCode -Because $Run.Why
            $Run.ExitLine | Should -Be $script:DefaultControl.ExitLine
            $Run.ErrorText | Should -Be $script:DefaultControl.ErrorText
            @($Run.Zips).Count | Should -Be @($script:DefaultControl.Zips).Count
            @($Run.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
            $Run.Locks | Should -HaveCount 0
        }
    }

    # A session whose $InformationPreference is Stop or Inquire. Each line the wrapper prints is an information record (Write-Host), so under that
    # preference its first line ends the script, or the session asks before each line (and one that cannot ask ends the script). The wrapper runs with
    # Continue in place of those two values. The control is the same run from a default session.
    It 'ends as a default session''s run ends when the session''s $InformationPreference is <Value> and a call given up earlier still waits' -ForEach @(
        @{ Value = 'Stop' }
        @{ Value = 'Inquire' }
    ) {
        $ControlHome = New-CaseHome
        Set-Probe -Token 'stuckonce' -List 'good'
        $Control = Invoke-Wrapper -CaseHome $ControlHome -Tool $script:FastTool -Bound 90
        $Control.Ended | Should -BeTrue -Because $Control.Why
        $Control.ExitLine | Should -HaveCount 1 -Because $Control.Why
        $CaseHome = New-CaseHome
        Set-Probe -Token 'stuckonce' -List 'good'
        $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 90 -SessionSetting ("`$InformationPreference = '{0}'" -f $Value)
        $Run.ProfileRan | Should -Be 'Continue' -Because 'the profile of the case ran; it sets the information preference of the session and no default'
        $Run.Ended | Should -BeTrue -Because $Run.Why
        $Run.ExitCode | Should -Be $Control.ExitCode -Because $Run.Why
        $Run.ExitLine | Should -Be $Control.ExitLine
        @($Run.Lines | Select-Object -Last 3) | Should -Be @($Control.Lines | Select-Object -Last 3)
        $Run.Lines[-1] | Should -Match 'were given up while still waiting; ending this process directly' -Because 'the run ends through the tool''s own exit'
        $Run.ErrorText | Should -Be $Control.ErrorText
        $Run.Transcript | Should -Match 'PowerShell transcript end'
        @($Run.Zips).Count | Should -Be @($Control.Zips).Count
        @($Run.Called | Sort-Object) | Should -Be @($Control.Called | Sort-Object)
        @($Run.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
        $Run.Locks | Should -HaveCount 0
    }

    # The wrapper shows a progress bar for each subscription (Write-Progress). Under a session whose $ProgressPreference is Stop the first bar ended the
    # script before its own exit, and with a call given up earlier still waiting the process stayed open. The wrapper runs with Continue in place of Stop
    # and Inquire. The control is the same run from a default session.
    It 'ends as a default session''s run ends when the session''s $ProgressPreference is <Value> and <When>' -ForEach @(
        @{ Value = 'Stop'; When = 'a call given up earlier still waits'; Token = 'stuckonce' }
        @{ Value = 'Inquire'; When = 'a call given up earlier still waits'; Token = 'stuckonce' }
        @{ Value = 'Stop'; When = 'no call was given up'; Token = 'good' }
        @{ Value = 'Inquire'; When = 'no call was given up'; Token = 'good' }
    ) {
        $ControlHome = New-CaseHome
        Set-Probe -Token $Token -List 'good'
        $Control = Invoke-Wrapper -CaseHome $ControlHome -Tool $script:FastTool -Bound 60
        $Control.Ended | Should -BeTrue -Because $Control.Why
        $Control.ExitLine | Should -HaveCount 1 -Because $Control.Why
        $CaseHome = New-CaseHome
        Set-Probe -Token $Token -List 'good'
        $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Bound 60 -SessionSetting ("`$ProgressPreference = '{0}'" -f $Value)
        $Run.ProfileRan | Should -Be 'Continue' -Because 'the profile of the case ran; it sets the progress preference of the session and no default'
        $Run.Ended | Should -BeTrue -Because ('a run that does not end by itself is killed at its time limit. ' + $Run.Why)
        $Run.ExitCode | Should -Be $Control.ExitCode -Because $Run.Why
        $Run.ExitLine | Should -Be $Control.ExitLine
        $Run.ErrorText | Should -Be $Control.ErrorText
        $Run.Transcript | Should -Match 'PowerShell transcript end'
        @($Run.Zips).Count | Should -Be @($Control.Zips).Count
        @($Run.Called | Sort-Object) | Should -Be @($Control.Called | Sort-Object)
        @($Run.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
        $Run.Locks | Should -HaveCount 0
    }

    It 'another default of the session still works inside the run' {
        # A copy of the tool whose stand-in for ResourceInventory.ps1 also records what one function of its own gets for a parameter it is not given.
        $Tool = New-ProbeTool -Base (Join-Path $script:Directory 'wrapper-default')
        Add-Content -LiteralPath (Join-Path (Split-Path -Parent $Tool.Wrapper) 'ResourceInventory.ps1') -Encoding utf8 -Value @'

function Get-RdaTestSessionDefault { [CmdletBinding()] param([string]$Value = 'none', [string]$Err = 'none', [string]$Warn = 'none', [string]$Info = 'none', [string]$P = 'none') "$Value $Err $Warn $Info $P" }
Add-Content -LiteralPath (Join-Path $CaseHome 'session-default.txt') -Value (Get-RdaTestSessionDefault)
'@
        Set-Probe -Token 'good' -List 'good'
        $ControlHome = New-CaseHome
        $Control = Invoke-Wrapper -CaseHome $ControlHome -Tool $Tool -Bound 120
        $Control.ExitCode | Should -Be 0 -Because $Control.Why
        @(Get-Content -LiteralPath (Join-Path $ControlHome 'session-default.txt')) | Should -Be @('none none none none none', 'none none none none none')
        # The session's defaults: -ErrorAction for every command, and five parameters of that one function. Four of the five are named with first letters
        # of the four parameters (Err, Warn, Info, P): they are that function's own parameters and no pattern for the four, so their defaults stay. The
        # default for Value is a script block, which PowerShell runs for the value at each call: the copy must hold the block itself, not its text.
        $Setting = "`$PSDefaultParameterValues['*:ErrorAction'] = 'Stop'; `$PSDefaultParameterValues['Get-RdaTestSessionDefault:Value'] = { 'kept' }; foreach (`$Name in 'Err', 'Warn', 'Info', 'P') { `$PSDefaultParameterValues['Get-RdaTestSessionDefault:' + `$Name] = 'kept' }"
        $CaseHome = New-CaseHome
        $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $Tool -Bound 120 -SessionSetting $Setting
        $Run.ProfileRan | Should -Match '^Continue .*\*:ErrorAction(,|$)' -Because 'the profile of the case sets the defaults'
        foreach ($Name in 'Value', 'Err', 'Warn', 'Info', 'P') { $Run.ProfileRan | Should -Match ('[ ,]Get-RdaTestSessionDefault:' + $Name + '(,|$)') }
        $Run.ExitCode | Should -Be $Control.ExitCode -Because $Run.Why
        @(Get-Content -LiteralPath (Join-Path $CaseHome 'session-default.txt')) | Should -Be @('kept kept kept kept kept', 'kept kept kept kept kept') -Because 'the run keeps the session''s other defaults'
    }

    # Which entries the copy leaves out, seen from inside a run: a copy of the tool whose stand-in for ResourceInventory.ps1 also writes down the keys
    # of the table of defaults it runs under. The profile of each case sets the entry under test and one entry that must stay.
    #   - What follows the last colon of a key is taken as the parameter part, so a key with more than one colon whose last part names one of the four
    #     is left out.
    #   - The low double quote mark (U+201E) is one of the quote marks taken off the parameter part, with the high ones (U+201C, U+201D).
    #   - So are the single typographic quote marks (U+2018, U+2019).
    Context 'the keys the wrapper leaves out of its copy of the session''s defaults' {
        BeforeAll {
            $script:KeysTool = New-ProbeTool -Base (Join-Path $script:Directory 'wrapper-keys')
            Add-Content -LiteralPath (Join-Path (Split-Path -Parent $script:KeysTool.Wrapper) 'ResourceInventory.ps1') -Encoding utf8 -Value @'

Add-Content -LiteralPath (Join-Path $CaseHome 'session-default-keys.txt') -Value ((@($PSDefaultParameterValues.Keys) | Sort-Object) -join ' | ')
'@
        }

        It 'leaves out <Case>' -ForEach @(
            @{ Case = 'a key with more than one colon when what follows its last colon names one of the four'; Key = "'Get-RdaTestKept:Other:ErrorAction'" }
            @{ Case = 'a key whose parameter part stands between a low and a high typographic double quote mark'; Key = "('*:' + [char]0x201E + 'ErrorAction' + [char]0x201C)" }
            @{ Case = 'a key whose parameter part stands between single typographic quote marks'; Key = "('*:' + [char]0x2018 + 'ErrorAction' + [char]0x2019)" }
        ) {
            Set-Probe -Token 'good' -List 'good'
            $CaseHome = New-CaseHome
            $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:KeysTool -Bound 120 -SessionSetting ("`$PSDefaultParameterValues[{0}] = 'Stop'; `$PSDefaultParameterValues['Get-RdaTestKept:Value'] = 'kept'" -f $Key)
            $Run.ProfileRan | Should -Match '^Continue \S+ErrorAction\S*,Get-RdaTestKept:Value$' -Because 'the profile of the case sets both entries in the session''s table'
            $Run.ExitCode | Should -Be 0 -Because $Run.Why
            @(Get-Content -LiteralPath (Join-Path $CaseHome 'session-default-keys.txt')) | Should -Be @('Get-RdaTestKept:Value', 'Get-RdaTestKept:Value') -Because 'the table each subscription''s run uses holds the entry that must stay and not the entry under test'
        }
    }

    It 'a caller that sets that default and runs the wrapper with & keeps its own table of defaults, and the run ends as from a default session (<How>)' -ForEach @(
        @{ How = 'File'; Printed = 'CALLER DEFAULTS *:ErrorAction' }
        @{ How = 'Command'; Printed = 'CALLER DEFAULTS *:ErrorAction' }
        @{ How = 'Block'; Printed = 'CALLER DEFAULTS *:ErrorAction in its OrderedDictionary, information Stop, progress Stop' }
    ) {
        Set-Probe -Token 'good' -List 'good'
        $Run = Invoke-Caller -CaseHome (New-CaseHome) -How $How
        $Run.Ended | Should -BeTrue -Because $Run.Why
        $Run.ExitCode | Should -Be 0 -Because $Run.Why
        $Run.Lines | Should -Contain 'Exit code 0: clean run, no failures of any kind.'
        @($Run.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
        $Run.Lines | Should -Contain $Printed -Because 'the wrapper changes its own copy only'
    }

    # Exit-Wrapper ends the process only when the process is the wrapper's own. Here a calling script runs the wrapper with & while a call given up
    # earlier still waits, and the subscription list ends with a hard error: the wrapper hands exit code 1 back to its caller, which goes on, and the
    # tool leaves the process to the caller and says so. That process ends once the caller is done, though the given-up call still waits.
    It 'run with & by a calling script, hands exit code 1 back to the caller and does not end the caller''s process when the subscription list ends with a hard error and a call given up earlier still waits' {
        Set-Probe -Token 'stuckonce' -List 'hard'
        $Run = Invoke-Caller -CaseHome (New-CaseHome) -How 'File' -Tool $script:FastTool -Bound 30
        $Run.Why | Should -Match 'ERROR: Get-AzSubscription failed for tenant .*: probe-hard-error'
        $Run.Lines | Should -Contain 'CALLER EXIT 1' -Because ('the wrapper ended with exit code 1 and its caller went on. ' + $Run.Why)
        $Run.Lines | Should -Contain 'CALLER DEFAULTS *:ErrorAction' -Because 'the caller keeps its own table of defaults'
        $Run.Why | Should -Not -Match 'ending this process directly' -Because 'the process is the caller''s, not the tool''s'
        $Run.Why | Should -Match 'were given up while still waiting; this pwsh process ends within about 5 seconds once its command is done' -Because 'the tool leaves the process to its caller'
        $Run.Ended | Should -BeTrue -Because 'the given-up call does not keep the process open once the caller is done'
        $Run.ExitCode | Should -Be 1 -Because 'the caller ends with the code the wrapper handed to it'
        $Run.Called | Should -HaveCount 0
    }

    It 'a parallel run ends with exit code 1 and one line with the cause when a call given up earlier still waits and the orchestration ends with an error; the next run (-Resume, 2 streams) collects both subscriptions' {
        $CaseHome = New-CaseHome
        Set-Probe -Token 'stuckonce' -List 'good'
        $env:RDA_TEST_ORCHESTRATION_ERROR = '1'
        try { $Run = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Streams 2 -Bound 90 }
        finally { $env:RDA_TEST_ORCHESTRATION_ERROR = $null }
        $Run.Ended | Should -BeTrue -Because ('a call given up keeps its thread; a run that ends only by the error left to end its script never ends. ' + $Run.Why)
        $Run.ExitCode | Should -Be 1
        $Run.Why | Should -Match 'ERROR: The run stopped: stand-in: orchestration error'
        $Run.Error | Should -Not -Match 'OperationStopped|throw '
        $Run.Transcript | Should -Match 'PowerShell transcript end'
        $Run.Zips | Should -HaveCount 0
        $Run.Locks | Should -HaveCount 0
        Set-Probe -Token 'good' -List 'good'
        $Next = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FastTool -Streams 2 -Bound 90 -ExtraArguments @('-Resume')
        $Next.ExitCode | Should -Be 0 -Because $Next.Why
        @($Next.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
    }

    # The per-stream state files a run reads at its start and cannot remove then stay on its list, to be removed on its way out. Once its streams have
    # started they write what they collect into those same files, so a run that stops on an error after that must leave them, as a run stopped by Ctrl+C
    # does. Three runs in one home, from a copy of the tool with two stand-ins (BeforeAll): run 1 leaves the state files of two streams; run 2 continues it,
    # cannot remove them at its start (the stand-in for a file another program holds), collects two more subscriptions and stops on an error after its
    # streams; run 3 must find all four collected.
    It 'a parallel run that stops on an error after its streams ran leaves the stream state files it could not remove at its start; the next run finds what the streams collected and collects nothing twice' {
        $CaseHome = New-CaseHome
        $Four = @('sub-a', 'sub-b', 'sub-c', 'sub-d')
        $StateFiles = { @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Force -File -Filter '.resume-state-*-stream-*.json' | ForEach-Object { $_.Name } | Sort-Object) }
        Set-Probe -Token 'good' -List 'good'
        $env:RDA_TEST_ORCHESTRATION_ERROR = 'after-streams'
        try { $First = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FoldTool -Streams 2 -Bound 120 }
        finally { $env:RDA_TEST_ORCHESTRATION_ERROR = $null }
        $First.ExitCode | Should -Be 1 -Because $First.Why
        $First.Why | Should -Match 'ERROR: The run stopped: stand-in: orchestration error after the streams'
        @($First.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
        (& $StateFiles) | Should -HaveCount 2 -Because 'run 1 stopped before it merged what its two streams wrote'

        Set-Probe -Token 'good' -List 'good' -Subscriptions $Four
        $env:RDA_TEST_ORCHESTRATION_ERROR = 'after-streams'
        $env:RDA_TEST_STATE_FILE_IN_USE = '1'
        try { $Second = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FoldTool -Streams 2 -Bound 120 -Subscriptions $Four -ExtraArguments @('-Resume') }
        finally { $env:RDA_TEST_ORCHESTRATION_ERROR = $null; $env:RDA_TEST_STATE_FILE_IN_USE = $null }
        $Second.ExitCode | Should -Be 1 -Because $Second.Why
        $Second.Why | Should -Match 'WARNING: Could not remove the per-stream state file .*stand-in: the file is in use by another program'
        $Second.Why | Should -Match 'ERROR: The run stopped: stand-in: orchestration error after the streams'
        @($Second.Called | Sort-Object) | Should -Be $Four -Because 'run 2 collects the two subscriptions run 1 did not have'
        (& $StateFiles) | Should -HaveCount 2 -Because 'the streams of run 2 wrote sub-c and sub-d into those files, and the resume state does not hold them yet'

        $Third = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FoldTool -Streams 2 -Bound 120 -Subscriptions $Four -ExtraArguments @('-Resume')
        $Third.ExitCode | Should -Be 0 -Because $Third.Why
        @($Third.Called | Sort-Object) | Should -Be $Four -Because 'run 3 finds all four collected and collects none of them again'
        (& $StateFiles) | Should -HaveCount 0
        $Third.Locks | Should -HaveCount 0
    }

    # The same for the time between the streams' start and their end. Run 2 stops on an error of the orchestration while its first stream runs and
    # before its second starts; by then the first stream has written the subscription it collected into its state file (the third stand-in, BeforeAll).
    # The stop must leave the state files run 2 could not remove at its start, so that run 3 collects the one subscription that is left and none again.
    It 'a parallel run that stops on an error while a stream runs leaves the stream state files it could not remove at its start; the next run collects what is left and nothing twice' {
        $CaseHome = New-CaseHome
        $Four = @('sub-a', 'sub-b', 'sub-c', 'sub-d')
        $StateFiles = { @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Force -File -Filter '.resume-state-*-stream-*.json' | ForEach-Object { $_.Name } | Sort-Object) }
        Set-Probe -Token 'good' -List 'good'
        $env:RDA_TEST_ORCHESTRATION_ERROR = 'after-streams'
        try { $First = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FoldTool -Streams 2 -Bound 120 }
        finally { $env:RDA_TEST_ORCHESTRATION_ERROR = $null }
        $First.ExitCode | Should -Be 1 -Because $First.Why
        @($First.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b')
        (& $StateFiles) | Should -HaveCount 2 -Because 'run 1 stopped before it merged what its two streams wrote'

        Set-Probe -Token 'good' -List 'good' -Subscriptions $Four
        $env:RDA_TEST_ORCHESTRATION_ERROR = 'while-a-stream-runs'
        $env:RDA_TEST_FIRST_STREAM_COLLECTS = 'sub-c'
        $env:RDA_TEST_STATE_FILE_IN_USE = '1'
        try { $Second = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FoldTool -Streams 2 -Bound 180 -Subscriptions $Four -ExtraArguments @('-Resume') }
        finally { $env:RDA_TEST_ORCHESTRATION_ERROR = $null; $env:RDA_TEST_FIRST_STREAM_COLLECTS = $null; $env:RDA_TEST_STATE_FILE_IN_USE = $null }
        $Second.ExitCode | Should -Be 1 -Because $Second.Why
        $Second.Why | Should -Match 'WARNING: Could not remove the per-stream state file .*stand-in: the file is in use by another program'
        $Second.Why | Should -Match 'ERROR: The run stopped: stand-in: orchestration error while a stream runs'
        @($Second.Called | Sort-Object) | Should -Be @('sub-a', 'sub-b', 'sub-c') -Because 'the first stream of run 2 collected sub-c, and its second stream never started'
        (& $StateFiles) | Should -HaveCount 2 -Because 'the first stream of run 2 wrote sub-c into one of those files, and the resume state does not hold it yet'

        $Third = Invoke-Wrapper -CaseHome $CaseHome -Tool $script:FoldTool -Streams 2 -Bound 120 -Subscriptions $Four -ExtraArguments @('-Resume')
        $Third.ExitCode | Should -Be 0 -Because $Third.Why
        @($Third.Called | Sort-Object) | Should -Be $Four -Because 'run 3 collects sub-d, the one that is left, and none of the other three again'
        (& $StateFiles) | Should -HaveCount 0
        $Third.Locks | Should -HaveCount 0
    }
}

Describe 'ResourceInventory.ps1 run directly, for one subscription of a run of every subscription (-RunAllSubs)' -Skip:$IsWindows {

    BeforeAll {
        # The tests' own harness for a direct run (Tests/Helpers/InnerRunHarness.ps1), with a few lines added in a copy: the two calls under test are the
        # compiled cmdlets of this file, and before the run it can make one good subscription list call (as
        # Run-AllSubscriptions.ps1 does before it starts this script for a subscription) and give one call up. The scenario file says what each answers.
        # It can also give itself, the caller of the script, an information or a progress preference, and it then prints what that preference is after the run.
        # And it can ask for another -Service than the one collector it names, and then prints the exit code the run handed back to it.
        # The copy can also end once its stand-ins are set up: a profile then loads them, and ResourceInventory.ps1 is started as the process's own script.
        $script:TreeDirectory = Join-Path $script:Directory 'direct-tree'
        $null = New-Item -ItemType Directory -Path $script:TreeDirectory
        foreach ($Item in @('ResourceInventory.ps1', 'Version.json', 'Functions', 'Extension', 'Services'))
        {
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot $Item) -Destination $script:TreeDirectory -Recurse -Force
        }
        $HarnessDirectory = Join-Path $script:Directory 'direct-harness'
        $null = New-Item -ItemType Directory -Path $HarnessDirectory
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Helpers/AzPsStandIns.ps1') -Destination $HarnessDirectory
        $Text = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Helpers/InnerRunHarness.ps1') -Raw
        $Edit = {
            param([string]$Anchor, [string]$New)
            $Count = ([regex]::Matches($Text, [regex]::Escape($Anchor))).Count
            if ($Count -ne 1) { throw ('The test harness is not as this test expects: {0} place(s) for: {1}' -f $Count, $Anchor) }
            $script:HarnessText = $Text.Replace($Anchor, $New)
        }
        & $Edit ". (Join-Path `$PSScriptRoot 'AzPsStandIns.ps1')" (". (Join-Path `$PSScriptRoot 'AzPsStandIns.ps1')" + @'

Remove-Item -Path 'Function:\Get-AzAccessToken', 'Function:\Get-AzSubscription' -ErrorAction Stop
Import-Module -Name $env:RDA_TEST_PROBE_DLL -Global -ErrorAction Stop
'@)
        $Text = $script:HarnessText
        & $Edit "`nSet-Location -LiteralPath `$Tree`n`$RunExit = 0" (@'

function Write-Scenario([string]$Json) { Set-Content -LiteralPath $env:RDA_BOUNDED_PROBE -Value $Json -Encoding utf8 }
if ($env:RDA_TEST_RUN_JSON)
{
    . (Join-Path $Tree 'Functions/Common.Functions.ps1')
    if ($env:RDA_TEST_PRELIST -eq '1')
    {
        Write-Scenario $env:RDA_TEST_GOOD_JSON
        $PreWarnings = [System.Collections.Generic.List[object]]::new(); $PreErrors = [System.Collections.Generic.List[object]]::new()
        $PreList = @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Parameters @{ TenantId = $Global:StandInTenant } -Warnings $PreWarnings -Errors $PreErrors -Activity 'the subscription list')
        Write-Host ('pre-run list call (good): {0} subscription(s)' -f $PreList.Count)
    }
    if ($env:RDA_TEST_GIVE_UP -eq '1')
    {
        Write-Scenario $env:RDA_TEST_STUCK_JSON
        try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-AzAccessToken' -Parameters @{ TenantId = $Global:StandInTenant } -TimeoutSeconds 2 }
        catch { Write-Host ('given up on purpose: {0}' -f $_.Exception.Message) }
    }
    Write-Scenario $env:RDA_TEST_RUN_JSON
}
if ($env:RDA_TEST_STANDINS_ONLY -eq '1') { return }
# The harness is the caller of ResourceInventory.ps1 (it runs it with &): a test can give this caller its own information preference.
if ($env:RDA_TEST_CALLER_INFORMATION) { $InformationPreference = $env:RDA_TEST_CALLER_INFORMATION }
Set-Location -LiteralPath $Tree
$RunExit = 0
'@)
        $Text = $script:HarnessText
        & $Edit "    `$RunExit = `$LASTEXITCODE`n" ("    `$RunExit = `$LASTEXITCODE`n    if (`$env:RDA_TEST_CALLER_INFORMATION) { [Console]::Out.WriteLine('caller information preference after the run: ' + [string]`$InformationPreference) }`n")
        $Text = $script:HarnessText
        & $Edit "Set-Location -LiteralPath `$Tree`n`$RunExit = 0" ("if (`$env:RDA_TEST_CALLER_PROGRESS) { `$ProgressPreference = `$env:RDA_TEST_CALLER_PROGRESS }`nSet-Location -LiteralPath `$Tree`n`$RunExit = 0")
        $Text = $script:HarnessText
        & $Edit "    `$RunExit = `$LASTEXITCODE`n    if (`$env:RDA_TEST_CALLER_INFORMATION)" ("    `$RunExit = `$LASTEXITCODE`n    if (`$env:RDA_TEST_CALLER_PROGRESS) { [Console]::Out.WriteLine('caller progress preference after the run: ' + [string]`$ProgressPreference) }`n    if (`$env:RDA_TEST_CALLER_INFORMATION)")
        $Text = $script:HarnessText
        & $Edit "`$Params = @{ Service = @('VMDisk') }" "`$Params = @{ Service = @(`$(if (`$env:RDA_TEST_CALLER_SERVICE) { `$env:RDA_TEST_CALLER_SERVICE } else { 'VMDisk' })) }"
        $Text = $script:HarnessText
        & $Edit "    `$RunExit = `$LASTEXITCODE`n" ("    `$RunExit = `$LASTEXITCODE`n    if (`$env:RDA_TEST_CALLER_SERVICE) { [Console]::Out.WriteLine('caller after the run: exit code ' + [string]`$RunExit) }`n")
        # And strict mode, set by the caller right before it runs the script.
        $Text = $script:HarnessText
        & $Edit "Set-Location -LiteralPath `$Tree`n`$RunExit = 0" "if (`$env:RDA_TEST_CALLER_STRICT) { Set-StrictMode -Version Latest }`nSet-Location -LiteralPath `$Tree`n`$RunExit = 0"
        $script:Harness = Join-Path $HarnessDirectory 'InnerRunHarness.ps1'
        Set-Content -LiteralPath $script:Harness -Value $script:HarnessText -Encoding utf8
        $script:SubscriptionId = '12345678-1234-1234-1234-123456789012'

        function script:Get-Scenario
        {
            param([string]$Token = 'good', [string]$List = 'good')
            [pscustomobject]@{ Token = $Token; List = $List; Tenant = $script:Tenant; Subscriptions = @([pscustomobject]@{ Id = $script:SubscriptionId; Name = 'Demo Subscription 1' }) } | ConvertTo-Json -Depth 4 -Compress
        }

        # One child pwsh; -Bound seconds, then it is killed and comes back with Ended false.
        # -OwnProcess: ResourceInventory.ps1 is the script the process was started with (pwsh -File), for one subscription of a run of every subscription and the
        # collector -Service names; the harness copy only sets up its stand-ins, from the profile of the run's own home.
        function script:Invoke-Direct
        {
            # -SessionSetting: with -OwnProcess, a line the profile runs after it has loaded the stand-ins (it sets a preference of the session).
            # Files: the names of the files the run left, without the run's own stamp, to hold one run against another.
            # -WithoutRunAllSubs: the script is started for one subscription without -RunAllSubs (with -RunAllSubs and a call given up earlier, a run does not end by itself).
            param([hashtable]$Environment, [string[]]$Arguments = @(), [int]$Bound = 120, [switch]$OwnProcess, [string]$Service = 'VMDisk', [string]$SessionSetting = '', [switch]$WithoutRunAllSubs)
            $Out = Join-Path $script:Directory ('direct-out-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            $null = New-Item -ItemType Directory -Path $Out
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh'))
            $Start = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $script:Harness, '-Tree', $script:TreeDirectory, '-Out', ($Out + '/'), '-ListsOut', (Join-Path $Out 'lists')) + $Arguments
            if ($OwnProcess)
            {
                $ProfileDirectory = Join-Path $Out '.config/powershell'
                $null = New-Item -ItemType Directory -Path $ProfileDirectory -Force
                Set-Content -LiteralPath (Join-Path $ProfileDirectory 'profile.ps1') -Encoding utf8 -Value @((". '{0}' -Tree '{1}' -Out '{2}/' -RunAllSubs" -f $script:Harness, $script:TreeDirectory, $Out), $SessionSetting)
                $Start = @('-NoLogo', '-NonInteractive', '-File', (Join-Path $script:TreeDirectory 'ResourceInventory.ps1'), '-TenantID', $script:Tenant, '-SubscriptionID', $script:SubscriptionId, '-Service', $Service, '-OutputDirectory', ($Out + '/')) + $(if ($WithoutRunAllSubs) { @() } else { @('-RunAllSubs') })
                $Info.Environment['RDA_TEST_STANDINS_ONLY'] = '1'
                $null = $Info.Environment.Remove('XDG_CONFIG_HOME')
            }
            foreach ($Argument in $Start) { $Info.ArgumentList.Add($Argument) }
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            $Info.Environment['HOME'] = $Out
            $Info.Environment['NO_COLOR'] = '1'
            $Info.Environment['RDA_TEST_PROBE_DLL'] = $script:DllPath
            foreach ($Key in $Environment.Keys) { $Info.Environment[$Key] = [string]$Environment[$Key] }
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $Proc.StandardInput.Close()
            $Stdout = $Proc.StandardOutput.ReadToEndAsync()
            $Stderr = $Proc.StandardError.ReadToEndAsync()
            $Ended = $Proc.WaitForExit($Bound * 1000)
            if (-not $Ended) { $Proc.Kill($true) }
            $Proc.WaitForExit()
            $Lists = Join-Path $Out 'lists-1.json'
            $Files = @(Get-ChildItem -LiteralPath $Out -Recurse -File | Where-Object { $_.FullName -notmatch '[\\/]\.(config|cache)[\\/]' } | ForEach-Object { $_.Name -replace 'ResourcesReport_\w+', 'ResourcesReport_X' } | Sort-Object)
            [pscustomobject]@{ Ended = $Ended; ExitCode = $Proc.ExitCode; Text = ([string]$Stdout.Result + "`n" + [string]$Stderr.Result); Files = $Files; Lists = $(if (Test-Path -LiteralPath $Lists) { Get-Content -LiteralPath $Lists -Raw | ConvertFrom-Json }) }
        }
    }

    It 'records the subscription''s consumption as not collected, with the cause, when the tenant''s list call ends with a hard error after a good list call; the next run, the cause gone, records none' {
        $Run = Invoke-Direct -Arguments @('-RunAllSubs') -Environment @{ RDA_TEST_PRELIST = '1'; RDA_TEST_GOOD_JSON = (Get-Scenario); RDA_TEST_RUN_JSON = (Get-Scenario -List 'hard') }
        $Run.Ended | Should -BeTrue
        $Run.Text | Should -Match 'pre-run list call \(good\): 1 subscription'
        $Run.ExitCode | Should -Be 0 -Because $Run.Text
        $Gaps = @($Run.Lists.ConsumptionFailedSubs | Where-Object { [string]$_.Id -eq $script:SubscriptionId })
        $Gaps | Should -HaveCount 1 -Because $Run.Text
        [string]$Gaps[0].Message | Should -Match 'Consumption not collected: the subscription list could not be read: probe-hard-error'
        $Next = Invoke-Direct -Arguments @('-RunAllSubs') -Environment @{ RDA_TEST_PRELIST = '1'; RDA_TEST_GOOD_JSON = (Get-Scenario); RDA_TEST_RUN_JSON = (Get-Scenario) }
        $Next.ExitCode | Should -Be 0 -Because $Next.Text
        @($Next.Lists.ConsumptionFailedSubs | Where-Object { [string]$_.Id -eq $script:SubscriptionId }) | Should -HaveCount 0 -Because $Next.Text
    }

    It 'ends the process with exit code 1 when -Service matches no collector and a call given up earlier still waits (the script as the process''s own, pwsh -File); the next run collects' {
        $Env = @{ RDA_TEST_GIVE_UP = '1'; RDA_TEST_STUCK_JSON = (Get-Scenario -Token 'stuck'); RDA_TEST_RUN_JSON = (Get-Scenario) }
        $Run = Invoke-Direct -OwnProcess -Service 'NoSuchCollector' -Environment $Env -Bound 60
        $Run.Text | Should -Match 'given up on purpose:' -Because 'the call was given up before the run'
        $Run.Text | Should -Match 'matched no collectors'
        $Run.Ended | Should -BeTrue -Because ('a plain exit leaves the process open while the call given up waits. ' + $Run.Text)
        $Run.ExitCode | Should -Be 1
        $Run.Text | Should -Match '(?s)matched no collectors.*were given up while still waiting; ending this process directly' -Because 'the end of the run is Exit-RdaProcess, which knows of the given-up call'
        $Next = Invoke-Direct -Arguments @('-RunAllSubs') -Environment @{ RDA_TEST_RUN_JSON = (Get-Scenario) }
        $Next.ExitCode | Should -Be 0 -Because $Next.Text
    }

    # That stop ends the process only when the process is the tool's own. Here the harness is the caller (it runs the script with &) and gave a call up
    # before the run: the script hands exit code 1 back to its caller, which goes on, and the tool leaves the process to the caller and says so. That
    # process then stays open while the given-up call waits, so the test ends it at its time limit.
    It 'run with & by a caller, hands exit code 1 back to the caller and does not end the caller''s process when -Service matches no collector and a call given up earlier still waits' {
        $Env = @{ RDA_TEST_GIVE_UP = '1'; RDA_TEST_STUCK_JSON = (Get-Scenario -Token 'stuck'); RDA_TEST_RUN_JSON = (Get-Scenario); RDA_TEST_CALLER_SERVICE = 'NoSuchCollector' }
        $Run = Invoke-Direct -Arguments @('-RunAllSubs') -Environment $Env -Bound 30
        $Run.Text | Should -Match 'given up on purpose:' -Because 'the call was given up before the run'
        $Run.Text | Should -Match 'matched no collectors'
        $Run.Text | Should -Match 'caller after the run: exit code 1' -Because 'the script ended with exit code 1 and its caller went on'
        $Run.Text | Should -Not -Match 'ending this process directly' -Because 'the process is the caller''s, not the tool''s'
        $Run.Text | Should -Match 'were given up while still waiting; this (pwsh process|PowerShell session) may not' -Because 'the tool says that the process may stay open and leaves it to its caller'
    }

    # Each line the script prints is an information record (Write-Host). Started by hand from a session whose $InformationPreference is Stop, its
    # first printed line ended the script with a raw error and exit code 1; under Inquire the session asks before each line. The script runs with
    # Continue in place of those two values, as the wrapper does. The control is the same run from a default session.
    It 'started as the process''s own script from a session whose $InformationPreference is <Value>, it ends as from a default session: the exit code, the report zip, the files (pwsh -File)' -ForEach @(
        @{ Value = 'Stop' }
        @{ Value = 'Inquire' }
    ) {
        $Control = Invoke-Direct -OwnProcess -Environment @{ RDA_TEST_RUN_JSON = (Get-Scenario) } -Bound 90
        $Control.Ended | Should -BeTrue -Because $Control.Text
        $Control.ExitCode | Should -Be 0 -Because $Control.Text
        $Control.Files | Should -Contain 'ResourcesReport_X.zip' -Because $Control.Text
        $Run = Invoke-Direct -OwnProcess -Environment @{ RDA_TEST_RUN_JSON = (Get-Scenario) } -Bound 90 -SessionSetting ("`$InformationPreference = '{0}'" -f $Value)
        $Run.Ended | Should -BeTrue -Because $Run.Text
        $Run.ExitCode | Should -Be $Control.ExitCode -Because $Run.Text
        $Run.Files | Should -Be $Control.Files -Because $Run.Text
        $Run.Text | Should -Not -Match 'InformationPreference|NonInteractive mode' -Because 'no printed line ends the script or asks'
    }

    # The line is the script's own. The harness is the caller here: it sets its own preference to Stop, runs the script with &, and prints its
    # preference after the run.
    It 'run with & by a caller whose $InformationPreference is Stop, it runs as from a default session and the caller keeps its preference' {
        $Run = Invoke-Direct -Environment @{ RDA_TEST_RUN_JSON = (Get-Scenario); RDA_TEST_CALLER_INFORMATION = 'Stop' } -Bound 90
        $Run.Ended | Should -BeTrue -Because $Run.Text
        $Run.ExitCode | Should -Be 0 -Because $Run.Text
        $Run.Files | Should -Contain 'ResourcesReport_X.zip' -Because $Run.Text
        $Run.Text | Should -Match 'caller information preference after the run: Stop' -Because 'the script changes its own preference only'
    }

    # Each progress bar of the script is a Write-Progress call. Started by hand from a session whose $ProgressPreference is Stop, the first bar ended the
    # script with a raw error and exit code 1; under Inquire the session asks. The script runs with Continue in place of those two values. The control is
    # the same run from a default session, with a call given up earlier or none.
    It 'started as the process''s own script from a session whose $ProgressPreference is <Value>, <When>, it ends as from a default session: the exit code, the report zip, the files (pwsh -File)' -ForEach @(
        @{ Value = 'Stop'; When = 'no call given up'; GiveUp = $false }
        @{ Value = 'Inquire'; When = 'no call given up'; GiveUp = $false }
        @{ Value = 'Stop'; When = 'a call given up earlier'; GiveUp = $true }
        @{ Value = 'Inquire'; When = 'a call given up earlier'; GiveUp = $true }
    ) {
        $Env = @{ RDA_TEST_RUN_JSON = (Get-Scenario) }
        if ($GiveUp) { $Env = @{ RDA_TEST_GIVE_UP = '1'; RDA_TEST_STUCK_JSON = (Get-Scenario -Token 'stuck'); RDA_TEST_RUN_JSON = (Get-Scenario) } }
        $Control = Invoke-Direct -OwnProcess -Environment $Env -Bound 90 -WithoutRunAllSubs:$GiveUp
        $Control.Ended | Should -BeTrue -Because $Control.Text
        $Control.ExitCode | Should -Be 0 -Because $Control.Text
        $Control.Files | Should -Contain 'ResourcesReport_X.zip' -Because $Control.Text
        if ($GiveUp) { $Control.Text | Should -Match 'were given up while still waiting; ending this process directly' -Because 'the run ends through the tool''s own exit' }
        $Run = Invoke-Direct -OwnProcess -Environment $Env -Bound 90 -WithoutRunAllSubs:$GiveUp -SessionSetting ("`$ProgressPreference = '{0}'" -f $Value)
        $Run.Ended | Should -BeTrue -Because ('a run that does not end by itself is killed at its time limit. ' + $Run.Text)
        $Run.ExitCode | Should -Be $Control.ExitCode -Because $Run.Text
        $Run.Files | Should -Be $Control.Files -Because $Run.Text
        $Run.Text | Should -Not -Match 'ProgressPreference|NonInteractive mode' -Because 'no progress bar ends the script or asks'
    }

    It 'run with & by a caller with Set-StrictMode on, it ends as from a default session: the exit code, the files and no error on the screen' {
        $Control = Invoke-Direct -Environment @{ RDA_TEST_RUN_JSON = (Get-Scenario) } -Bound 90
        $Run = Invoke-Direct -Environment @{ RDA_TEST_RUN_JSON = (Get-Scenario); RDA_TEST_CALLER_STRICT = '1' } -Bound 90
        $Run.Ended | Should -BeTrue -Because $Run.Text
        $Run.ExitCode | Should -Be $Control.ExitCode -Because $Run.Text
        $Run.Files | Should -Be $Control.Files -Because $Run.Text
        @($Run.Text -split "`r?`n").Count | Should -Be @($Control.Text -split "`r?`n").Count -Because $Run.Text
        $Run.Text | Should -Not -Match 'cannot be found on this object|has not been set' -Because 'the script sets strict mode off for itself'
    }

    It 'run with & by a caller whose $ProgressPreference is Stop, it runs as from a default session and the caller keeps its preference' {
        $Run = Invoke-Direct -Environment @{ RDA_TEST_RUN_JSON = (Get-Scenario); RDA_TEST_CALLER_PROGRESS = 'Stop' } -Bound 90
        $Run.Ended | Should -BeTrue -Because $Run.Text
        $Run.ExitCode | Should -Be 0 -Because $Run.Text
        $Run.Files | Should -Contain 'ResourcesReport_X.zip' -Because $Run.Text
        $Run.Text | Should -Match 'caller progress preference after the run: Stop' -Because 'the script changes its own preference only'
    }
}

Describe 'The ends of the wrapper, the stream script and the tool run directly, read by the parser' {

    # A call that was given up still waits, and keeps the process open after an uncaught error, after the script's last line and after a plain exit: only
    # Exit-RdaProcess (through Exit-Wrapper or by itself) ends the process. So after the first time-limited call of a script no throw may end it unseen and no
    # plain exit may be left. The scripts are parsed, not run: every throw statement, every exit statement and every command given -ErrorAction Stop, the
    # functions that hold it, whether it stands in the body of a try that has a catch, and the statement before it.
    # What these tests cannot see, since they read the three scripts only and only these statements: a throw inside a function that is called at script
    # level, a catch that takes one kind of error only, what the functions in Functions/ do, and an error a session's settings turn into the end of the script.
    # Process tests hold some of that: each test below names them.
    BeforeAll {
        $script:TimeLimited = @('Invoke-RdaBoundedAzCall', 'Invoke-RdaBoundedCommand', 'Resolve-TenantId', 'Connect-RdaWrapperSession', 'Get-RdaTenantSubscriptions', 'Test-AzPsTokenSilent')
        function script:Get-Ends
        {
            param([string]$Name)
            $Parse = $null
            $Tokens = $null
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $Name), [ref]$Tokens, [ref]$Parse)
            if (@($Parse).Count -gt 0) { throw ('{0} does not parse: {1}' -f $Name, $Parse[0].Message) }
            $InFunction = { param($Node) $Parent = $Node.Parent; while ($null -ne $Parent) { if ($Parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $true }; $Parent = $Parent.Parent }; return $false }
            # A command given -ErrorAction Stop (or -EA Stop) itself: its error ends the script when nothing catches it.
            $GivenStop = {
                param($Node)
                if ($Node -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
                $Elements = @($Node.CommandElements)
                for ($I = 0; $I -lt $Elements.Count; $I++)
                {
                    if ($Elements[$I] -isnot [System.Management.Automation.Language.CommandParameterAst] -or $Elements[$I].ParameterName -notmatch '^(ea$|errora)') { continue }
                    $Value = if ($null -ne $Elements[$I].Argument) { $Elements[$I].Argument.Extent.Text } elseif ($I + 1 -lt $Elements.Count) { $Elements[$I + 1].Extent.Text } else { '' }
                    if ($Value -match '^[''"]?stop[''"]?$') { return $true }
                }
                return $false
            }
            $Ends = foreach ($Node in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.ThrowStatementAst] -or $N -is [System.Management.Automation.Language.ExitStatementAst] -or (& $GivenStop $N) }, $true))
            {
                # The script's own param block: a check there refuses a value before the first line runs, so no call was given up yet.
                if ($null -ne $Ast.ParamBlock -and $Node.Extent.EndOffset -le $Ast.ParamBlock.Extent.EndOffset) { continue }
                $Functions = [System.Collections.Generic.List[string]]::new()
                $InTry = $false
                for ($Parent = $Node.Parent; $null -ne $Parent; $Parent = $Parent.Parent)
                {
                    if ($Parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $Functions.Add($Parent.Name) }
                    if ($Parent -is [System.Management.Automation.Language.TryStatementAst] -and $Parent.CatchClauses.Count -gt 0 -and $Parent.Body.Extent.StartOffset -le $Node.Extent.StartOffset -and $Node.Extent.EndOffset -le $Parent.Body.Extent.EndOffset) { $InTry = $true }
                }
                $Previous = ''
                if ($Node.Parent -is [System.Management.Automation.Language.StatementBlockAst] -or $Node.Parent -is [System.Management.Automation.Language.NamedBlockAst])
                {
                    $Siblings = @($Node.Parent.Statements)
                    $Index = [array]::IndexOf($Siblings, $Node)
                    if ($Index -gt 0) { $Previous = ($Siblings[$Index - 1].Extent.Text -replace '\s+', ' ') }
                }
                [pscustomobject]@{ Kind = $(if ($Node -is [System.Management.Automation.Language.ThrowStatementAst]) { 'throw' } elseif ($Node -is [System.Management.Automation.Language.CommandAst]) { 'stop' } else { 'exit' }); Line = $Node.Extent.StartLineNumber; Functions = @($Functions); InTry = $InTry; Previous = $Previous }
            }
            $Calls = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $script:TimeLimited -contains $N.GetCommandName() -and -not (& $InFunction $N) }, $true))
            [pscustomobject]@{ Ends = @($Ends); FirstCall = $(if ($Calls.Count -gt 0) { ($Calls | ForEach-Object { $_.Extent.StartLineNumber } | Measure-Object -Minimum).Minimum }) }
        }
        function script:Format-Ends([object[]]$Ends) { (@($Ends | ForEach-Object { '{0} line {1} in [{2}] after: {3}' -f $_.Kind, $_.Line, ($_.Functions -join ' < '), $_.Previous.Substring(0, [math]::Min(60, $_.Previous.Length)) }) -join "`n") }
    }

    # Held by a process and not here: that the catch around a parallel run takes every error (the test of a parallel run that ends with exit code 1 when its
    # orchestration ends with an error), and that the wrapper's own error preference stands (the test of a session whose error preference is Stop).
    It '<File> has no throw statement at script level outside the body of a try that has a catch, and after its first time-limited call at script level no command there that is given -ErrorAction Stop' -ForEach @(
        @{ File = 'Run-AllSubscriptions.ps1' }
        @{ File = 'Run-AllSubscriptions.Stream.ps1' }
        @{ File = 'ResourceInventory.ps1' }
    ) {
        $Read = Get-Ends -Name $File
        @($Read.Ends | Where-Object { $_.Kind -eq 'throw' }).Count | Should -BeGreaterThan 0 -Because 'the parser reads the file'
        $Loose = @($Read.Ends | Where-Object { $_.Kind -eq 'throw' -and $_.Functions.Count -eq 0 -and -not $_.InTry })
        $Loose | Should -HaveCount 0 -Because ((Format-Ends $Loose) + "`nA throw there ends the script, and a call given up earlier keeps the process open.")
        # Of the three scripts only the wrapper makes a time-limited call at script level; the other two have no line to count from.
        if ($File -eq 'Run-AllSubscriptions.ps1') { $Read.FirstCall | Should -BeGreaterThan 0 }
        if ($Read.FirstCall)
        {
            @($Read.Ends | Where-Object { $_.Kind -eq 'stop' }).Count | Should -BeGreaterThan 0 -Because 'the parser finds the commands given -ErrorAction Stop'
            $LooseStop = @($Read.Ends | Where-Object { $_.Kind -eq 'stop' -and $_.Functions.Count -eq 0 -and -not $_.InTry -and $_.Line -ge $Read.FirstCall })
            $LooseStop | Should -HaveCount 0 -Because ((Format-Ends $LooseStop) + "`nIts error there ends the script, and a call given up earlier keeps the process open.")
        }
    }

    # Held by a process and not here: that Exit-Wrapper itself, a function in another file, ends through Exit-RdaProcess (the test of a subscription list call
    # that is given up twice: with a plain exit there its process never ends).
    It 'Run-AllSubscriptions.ps1 has a plain exit statement only before its first time-limited call, or right behind the line that sends the end through Exit-RdaProcess' {
        $Read = Get-Ends -Name 'Run-AllSubscriptions.ps1'
        $Read.FirstCall | Should -BeGreaterThan 0 -Because 'the wrapper makes a time-limited call'
        $Exits = @($Read.Ends | Where-Object { $_.Kind -eq 'exit' })
        @($Exits | Where-Object { $_.Line -lt $Read.FirstCall }).Count | Should -BeGreaterThan 10 -Because 'the checks before the first call are plain exits'
        $Late = @($Exits | Where-Object { $_.Line -ge $Read.FirstCall })
        @($Late | Where-Object { $_.Previous -like 'if ($EndThroughExitRdaProcess)*' }).Count | Should -BeGreaterThan 2 -Because 'the last ends stand behind the guard'
        $Loose = @($Late | Where-Object { $_.Previous -notlike 'if ($EndThroughExitRdaProcess)*' })
        $Loose | Should -HaveCount 0 -Because ((Format-Ends $Loose) + "`nA plain exit there leaves the process open when a call given up earlier still waits.")
    }

    # No test starts a stream's process with a call given up: that a stream then ends through Exit-RdaProcess is read from these lines only.
    It 'Run-AllSubscriptions.Stream.ps1 makes no time-limited call at script level, and every plain exit statement of it stands before the line that starts ResourceInventory.ps1' {
        $Read = Get-Ends -Name 'Run-AllSubscriptions.Stream.ps1'
        $Read.FirstCall | Should -BeNullOrEmpty -Because 'it calls ResourceInventory.ps1, whose own ends are held below'
        $Exits = @($Read.Ends | Where-Object { $_.Kind -eq 'exit' })
        $Exits.Count | Should -BeGreaterThan 0
        $Parse = $null; $Tokens = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.Stream.ps1'), [ref]$Tokens, [ref]$Parse)
        $Starts = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.Extent.Text -match "'ResourceInventory\.ps1'" }, $true) | ForEach-Object { $_.Extent.StartLineNumber } | Sort-Object -Unique)
        $Starts | Should -HaveCount 1 -Because 'the stream script starts ResourceInventory.ps1 at one line'
        $Late = @($Exits | Where-Object { $_.Line -ge $Starts[0] })
        $Late | Should -HaveCount 0 -Because ((Format-Ends $Late) + "`nA plain exit after that line leaves the stream's process open when a call given up in it still waits.")
    }

    It 'ResourceInventory.ps1 has a plain exit statement only in its checks before RunInventorySetup, in CheckCliRequirements and CheckPowerShell, and at the one stop of LoginSession for a service principal without its secret' {
        $Read = Get-Ends -Name 'ResourceInventory.ps1'
        $Exits = @($Read.Ends | Where-Object { $_.Kind -eq 'exit' })
        $Exits.Count | Should -BeGreaterThan 0 -Because 'the parser reads the file'
        # Allowed: the exits of the script's own checks before RunInventorySetup is called at script level (the pre-flight and the parameter checks), every exit
        # of CheckCliRequirements and CheckPowerShell (the module and version checks that run first inside it; that they make no time-limited call is read,
        # not held here), and in LoginSession the one exit that follows the line naming -appid, -secret and -tenant (a service principal given without its
        # secret, before any sign-in). The functions in Functions/ are not read.
        $Parse = $null; $Tokens = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$Tokens, [ref]$Parse)
        $Setup = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'RunInventorySetup' }, $true) | Where-Object { $_.Extent.StartLineNumber -gt 3000 })
        $Setup | Should -HaveCount 1 -Because 'the script calls RunInventorySetup once at script level, after the pre-flight'
        $SetupLine = $Setup[0].Extent.StartLineNumber
        $Loose = @($Exits | Where-Object {
                -not (($_.Functions.Count -eq 0 -and $_.Line -lt $SetupLine) -or
                    ($_.Functions.Count -gt 0 -and @('CheckCliRequirements', 'CheckPowerShell') -contains $_.Functions[0]) -or
                    ($_.Functions.Count -gt 0 -and $_.Functions[0] -eq 'LoginSession' -and $_.Previous -like '*-appid <SP AppID> -secret <SP Secret> -tenant <TenantID>*'))
            })
        @($Exits | Where-Object { $_.Functions.Count -gt 0 -and $_.Functions[0] -eq 'LoginSession' }) | Should -HaveCount 1 -Because 'LoginSession has that one plain exit'
        $Loose | Should -HaveCount 0 -Because ((Format-Ends $Loose) + "`nA plain exit there leaves the process open when a call given up earlier still waits.")
    }

    # Exit-RdaProcess ends the process only when the process is the tool's own, and each stop of the script tells it so with $DirectRunOwnsProcess. A
    # stop that said "the tool's own" itself would end the PowerShell process of a caller that runs the script with &, once a call was given up. A
    # process test holds that for the stop of a -Service that matches no collector. The stop for no subscription in scope after the sign-in cannot be
    # reached by a run today (the sign-in itself stops when the tenant lists no subscription to collect), so no process test can hold its line: the
    # parser reads every one of these calls.
    It 'ResourceInventory.ps1 hands $DirectRunOwnsProcess to Exit-RdaProcess at each of its stops, never a fixed value' {
        $Parse = $null; $Tokens = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$Tokens, [ref]$Parse)
        $Stops = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -eq 'Exit-RdaProcess' }, $true))
        $Stops.Count | Should -BeGreaterThan 10 -Because 'the parser reads the file'
        $Other = @($Stops | Where-Object { ($_.Extent.Text -replace '\s+', ' ') -notmatch ' -OwnsProcess \(\[bool\]\$DirectRunOwnsProcess\)$' })
        $Other | Should -HaveCount 0 -Because (($Other | ForEach-Object { 'line {0}: {1}' -f $_.Extent.StartLineNumber, $_.Extent.Text }) -join "`n")
    }
}

Describe 'The lines that set the information and the progress preference of the wrapper and of the tool run directly, run on every value' {

    # Each of the two scripts has one line for each of the two preferences: Stop and Inquire become Continue, and any other value stays as the session
    # has it (a session that switched the lines or the bars off keeps them off, and one set to Break keeps its break). The process tests above hold Stop
    # and Inquire in a run. Here the line is taken from the script as it is written (by the parser: the one if statement at script level whose
    # condition starts with the preference) and run on every value PowerShell takes for a preference variable.
    # What this test cannot see: where the line stands in its script, and what the script does with the value afterwards.
    It 'the $<Preference> line of <File> turns Stop and Inquire into Continue and leaves every other value as it is' -ForEach @(
        @{ File = 'Run-AllSubscriptions.ps1'; Preference = 'InformationPreference' }
        @{ File = 'Run-AllSubscriptions.ps1'; Preference = 'ProgressPreference' }
        @{ File = 'ResourceInventory.ps1'; Preference = 'InformationPreference' }
        @{ File = 'ResourceInventory.ps1'; Preference = 'ProgressPreference' }
    ) {
        $Parse = $null; $Tokens = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot $File), [ref]$Tokens, [ref]$Parse)
        $Lines = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.IfStatementAst] -and $N.Clauses[0].Item1.Extent.Text -match ('^\$' + $Preference + '\b') }, $false))
        $Lines | Should -HaveCount 1 -Because 'the script sets that preference at one line of its own level'
        # Suspend is left out: PowerShell refuses it as the value of a preference variable.
        $Values = @([enum]::GetNames([System.Management.Automation.ActionPreference]) | Where-Object { $_ -ne 'Suspend' })
        $Values.Count | Should -BeGreaterThan 5 -Because 'Stop, Inquire, Continue, SilentlyContinue, Ignore and Break are values of a preference'
        foreach ($Value in $Values)
        {
            $After = & ([scriptblock]::Create(('param($Value) ${0} = [System.Management.Automation.ActionPreference]$Value; {1}; [string]${0}' -f $Preference, $Lines[0].Extent.Text))) $Value
            $After | Should -Be $(if ($Value -in 'Stop', 'Inquire') { 'Continue' } else { $Value }) -Because ('the value before the line was ' + $Value)
        }
    }
}
