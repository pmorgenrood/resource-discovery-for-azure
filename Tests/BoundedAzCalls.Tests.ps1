# Requires -Modules Pester
# =============================================================================
# BoundedAzCalls.Tests.ps1
#
# The time limit of the Azure calls made outside collection: the up-front role
# check's REST calls and its token, the sign-in's token check, the switch of
# the process's context to a tenant, and the subscription list.
#
# WHY THIS TEST EXISTS
# --------------------
# A call in flight when the connection dies can block for hours: it neither
# answers nor throws. The failure shape: a run that hangs before it collects
# anything, on a call made outside collection, or that reads a subscription list
# it could not read as an empty one. These tests prove each such call ends
# within its time limit plus a margin when the cmdlet never answers: a REST call
# (Invoke-AzRestMethod, through Invoke-RoleCheckGet), a token (Get-AzAccessToken,
# through Get-RoleCheckCallerObjectId and Test-AzPsTokenSilent), a context switch
# (Set-AzContext, through Switch-RdaProcessTenant) and the subscription list
# (Get-AzSubscription, through Get-RdaTenantSubscriptions, which names its
# failure and keeps what was listed). The tenant lookup of a domain
# (Resolve-TenantId) goes through the same bounded call with a time limit of its
# own.
#
# The seam: a compiled module, built here, whose four cmdlets have the Az
# names and block until the test opens their gate (60 s at most, so a missing
# limit fails the test instead of hanging the run). Only a compiled cmdlet goes
# through the bounded runspace; a function or a Pester mock runs inline. The
# Graph time limit is mocked to 2 s, and the network wait to give up at once.
#
# No Azure. Run with:
#   Invoke-Pester ./Tests/BoundedAzCalls.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    # The kill switch would run the cmdlets inline, and they would then never end.
    $script:SavedBoundedCalls = $env:RDA_BOUNDED_CALLS
    $env:RDA_BOUNDED_CALLS = $null
    # A global function of one of the four names, left in the session by an earlier test file, is
    # found ahead of the compiled cmdlet of that name: the call then runs inline, and a stand-in with
    # no body answers nothing (the role check reads that as 'HTTP 0'). Each is set aside here and
    # put back in AfterAll.
    $script:SetAside = [ordered]@{}
    foreach ($Name in 'Invoke-AzRestMethod', 'Get-AzAccessToken', 'Set-AzContext', 'Get-AzSubscription')
    {
        $StandInPath = 'function:global:{0}' -f $Name
        if (Test-Path -LiteralPath $StandInPath)
        {
            # Read and removed by its plain path, which reaches the nearest function of that
            # name: with a scope word in the path, Get-Item reads nothing, and Remove-Item
            # removes nothing and reports no error (see Tests/TestStandIns.Tests.ps1). A
            # function that is still there fails this file here, not in a test that would
            # then run it inline.
            $script:SetAside[$Name] = (Get-Item -LiteralPath ('Function:\{0}' -f $Name)).ScriptBlock
            Remove-Item -LiteralPath ('Function:\{0}' -f $Name)
            if (Test-Path -LiteralPath $StandInPath) { throw ('The global function {0} could not be set aside.' -f $Name) }
        }
    }
    $Namespace = 'RdaTestStuckAz{0}' -f [string]([guid]::NewGuid().ToString('N'))
    $Source = @'
using System.Management.Automation;
using System.Threading;
namespace RDA_NAMESPACE
{
    public static class Gate
    {
        public static readonly ManualResetEventSlim Open = new ManualResetEventSlim(false);
        public static int Entered;
        public static void Block() { Interlocked.Increment(ref Entered); Open.Wait(60000); }
    }
    [Cmdlet(VerbsLifecycle.Invoke, "AzRestMethod")]
    public class InvokeAzRestMethodCommand : PSCmdlet
    {
        [Parameter] public string Method { get; set; }
        [Parameter] public string Path { get; set; }
        [Parameter] public string Payload { get; set; }
        [Parameter] public string Uri { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { Gate.Block(); var R = new PSObject(); R.Properties.Add(new PSNoteProperty("StatusCode", 200)); R.Properties.Add(new PSNoteProperty("Content", "{}")); WriteObject(R); }
    }
    [Cmdlet(VerbsCommon.Get, "AzAccessToken")]
    public class GetAzAccessTokenCommand : PSCmdlet
    {
        [Parameter] public string ResourceUrl { get; set; }
        [Parameter] public string TenantId { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { Gate.Block(); var R = new PSObject(); R.Properties.Add(new PSNoteProperty("Token", "e30.e30.c2ln")); R.Properties.Add(new PSNoteProperty("TenantId", "t")); WriteObject(R); }
    }
    [Cmdlet(VerbsCommon.Set, "AzContext")]
    public class SetAzContextCommand : PSCmdlet
    {
        [Parameter] public string Tenant { get; set; }
        [Parameter] public string Subscription { get; set; }
        [Parameter] public string Scope { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { Gate.Block(); WriteObject(new PSObject()); }
    }
    [Cmdlet(VerbsCommon.Get, "AzSubscription")]
    public class GetAzSubscriptionCommand : PSCmdlet
    {
        [Parameter] public string TenantId { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { Gate.Block(); }
    }
}
'@
    # A loaded assembly stays loaded for the life of the process, so each run gets a
    # new namespace; the DLL lives under this run's own temp folder.
    $script:ModuleDirectory = Join-Path ([IO.Path]::GetTempPath()) ('rda-stuck-az-{0}' -f [string]([guid]::NewGuid().ToString('N')))
    $null = New-Item -Path $script:ModuleDirectory -ItemType Directory
    $DllPath = Join-Path $script:ModuleDirectory ('{0}.dll' -f [string]($Namespace))
    Add-Type -TypeDefinition $Source.Replace('RDA_NAMESPACE', $Namespace) -OutputAssembly $DllPath -OutputType Library
    $script:StuckModule = Import-Module -Name $DllPath -PassThru -Force
    $script:GateType = (Get-Command -Name 'Get-AzAccessToken').ImplementingType.Assembly.GetType(('{0}.Gate' -f [string]($Namespace)))
    $script:Open = $script:GateType::Open
    # The context the helper hands a bounded cmdlet (-DefaultProfile), as in a run.
    function global:Get-AzContext { [pscustomobject]@{ Name = 'made-up context'; Environment = $null; Account = $null } }

    # Runs $Call, opens the gate after it returns, waits until the given-up call no
    # longer holds a runspace, and returns how long $Call took and what it returned.
    function script:Measure-StuckCall
    {
        param([scriptblock]$Call)
        $script:Open.Reset()
        $StuckBefore = Get-RdaStuckCallCount -Kind Runspace
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Value = $null
        $Thrown = $null
        try { $Value = & $Call } catch { $Thrown = $_.Exception }
        $Seconds = $Clock.Elapsed.TotalSeconds
        $Entered = [int]$script:GateType::Entered
        $script:Open.Set()
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        while ((Get-RdaStuckCallCount -Kind Runspace) -gt $StuckBefore -and [datetime]::UtcNow -lt $Deadline) { [System.Threading.Thread]::Sleep(100) }
        [pscustomobject]@{ Seconds = $Seconds; Value = $Value; Thrown = $Thrown; Entered = $Entered }
    }
}

AfterAll {
    if ($null -ne $script:Open) { $script:Open.Set() }
    if ($null -ne $script:StuckModule) { Remove-Module -ModuleInfo $script:StuckModule -Force -ErrorAction SilentlyContinue }
    Remove-Item -Path 'Function:\Get-AzContext' -ErrorAction SilentlyContinue
    if (-not $IsWindows -and $null -ne $script:ModuleDirectory) { Remove-Item -LiteralPath $script:ModuleDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    $env:RDA_BOUNDED_CALLS = $script:SavedBoundedCalls
    $Global:RdaNetworkDown = $false
    if ($null -ne $script:SetAside) { foreach ($Name in @($script:SetAside.Keys)) { Set-Item -Path ('function:global:{0}' -f $Name) -Value $script:SetAside[$Name] } }
}

Describe 'An Azure call outside collection whose cmdlet never answers' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        Mock Get-RdaCallTimeoutSeconds { 2 }
        Mock Wait-RdaNetworkRecovery { $false }
        Mock Start-Sleep { }
        Mock Write-Log { }
    }

    It 'a REST call of the up-front role check (Invoke-AzRestMethod) ends within its time limit' {
        $Run = Measure-StuckCall { Invoke-RoleCheckGet -Path '/subscriptions/aaaaaaaa-0000-0000-0000-000000000001/providers/Microsoft.Authorization/permissions?api-version=2022-04-01' -MaxRetries 0 }
        $Run.Seconds | Should -BeLessThan 30
        $Run.Value.Error | Should -MatchExactly 'did\ not\ answer\ within\ 2\ s'
        $Run.Entered | Should -BeGreaterThan 0
    }

    It 'the token of the up-front role check (Get-AzAccessToken) ends within its time limit' {
        $Run = Measure-StuckCall { Get-RoleCheckCallerObjectId -MaxRetries 0 }
        $Run.Seconds | Should -BeLessThan 30
        $Run.Value | Should -BeNullOrEmpty
    }

    It 'the sign-in''s token check (Get-AzAccessToken -TenantId) ends within its time limit and reads as no token' {
        $Run = Measure-StuckCall { Test-AzPsTokenSilent -Tenant 'aaaaaaaa-0000-0000-0000-000000000009' }
        $Run.Seconds | Should -BeLessThan 30
        $Run.Value | Should -BeFalse
    }

    It 'a switch of the process to a tenant (Set-AzContext -Tenant) ends within its time limit and the time it waits for the switch it gave up, and says that switch still runs' {
        $Run = Measure-StuckCall { Switch-RdaProcessTenant -Tenant 'aaaaaaaa-0000-0000-0000-000000000009' -SettleSeconds 1 }
        $Run.Seconds | Should -BeLessThan 30
        $Run.Thrown | Should -BeNullOrEmpty
        Should -Invoke Write-Log -Times 1 -ParameterFilter { ([string]$Message) -cmatch '^Could not switch this process to tenant.*did not answer within 2 s' }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { ([string]$Message).StartsWith('A switch to tenant aaaaaaaa-0000-0000-0000-000000000009 that was given up was still running 1 s later', [System.StringComparison]::Ordinal) }
    }

    It 'the subscription list (Get-AzSubscription -TenantId) ends within its time limit, reads as empty and names its failure' {
        $script:ListProblems = [System.Collections.Generic.List[string]]::new()
        $Run = Measure-StuckCall { Get-RdaTenantSubscriptions -Tenant 'aaaaaaaa-0000-0000-0000-000000000009' -Problems $script:ListProblems }
        $Run.Seconds | Should -BeLessThan 30
        @($Run.Value) | Should -HaveCount 0
        @($script:ListProblems) | Should -HaveCount 1
        $script:ListProblems[0] | Should -MatchExactly 'did not answer within 2 s'
        Should -Invoke Write-Log -Times 1 -ParameterFilter { ([string]$Message).StartsWith('Could not list the subscriptions of tenant', [System.StringComparison]::OrdinalIgnoreCase) }
    }

    # The real Invoke-RestMethod is never called here (it would ask the sign-in
    # service): the bounded call is mocked, and the case checks what it is given.
    It 'the tenant lookup of a domain (Invoke-RestMethod) goes through the bounded call with a time limit of its own, and stops with its reason' {
        . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
        Mock Write-Host { }
        # A direct call, with no time limit, meets this mock and is counted.
        Mock Invoke-RestMethod { throw 'stand-in: Invoke-RestMethod called directly' }
        Mock Invoke-RdaBoundedAzCall {
            $Timeout = [System.TimeoutException]::new('Invoke-RestMethod did not answer within 2 s')
            $Timeout.Data['RdaBoundedTimeout'] = $true
            throw $Timeout
        }
        $Message = ({ Resolve-TenantId -Value 'contoso.example' } | Should -Throw -PassThru).Exception.Message
        $Message.Contains('did not answer within 2 s', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Message
        Should -Invoke Invoke-RdaBoundedAzCall -Times 1 -Exactly -ParameterFilter { $CommandName -eq 'Invoke-RestMethod' -and $TimeoutSeconds -eq 2 -and [int]$Parameters['TimeoutSec'] -eq 2 -and [string]$Parameters['Uri'] -eq 'https://login.microsoftonline.com/contoso.example/v2.0/.well-known/openid-configuration' }
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
        # A GUID needs no lookup.
        Resolve-TenantId -Value 'aaaaaaaa-0000-0000-0000-000000000009' | Should -Be 'aaaaaaaa-0000-0000-0000-000000000009'
        Should -Invoke Invoke-RdaBoundedAzCall -Times 1 -Exactly
    }
}

Describe 'The subscription list when Get-AzSubscription goes on past an error' {

    BeforeAll {
        # A function, so it runs here (Invoke-RdaBoundedCommand runs functions inline)
        # and is found before the compiled cmdlet above.
        function global:Get-AzSubscription
        {
            [CmdletBinding()] param($TenantId)
            Write-Error 'stand-in: a page of the subscription list could not be read'
            [pscustomobject]@{ Id = 'aaaaaaaa-0000-0000-0000-000000000001'; Name = 'Listed'; TenantId = $TenantId; HomeTenantId = $TenantId; State = 'Enabled' }
        }
    }

    AfterAll {
        Remove-Item -Path 'Function:\Get-AzSubscription' -ErrorAction SilentlyContinue
    }

    It 'keeps the subscriptions it listed and names the error' {
        Mock Write-Log { }
        $Problems = [System.Collections.Generic.List[string]]::new()
        $Listed = @(Get-RdaTenantSubscriptions -Tenant 't' -Problems $Problems)
        @($Listed | ForEach-Object { $_.id }) | Should -Be @('aaaaaaaa-0000-0000-0000-000000000001')
        @($Problems) | Should -Be @('stand-in: a page of the subscription list could not be read')
    }
}

Describe 'Invoke-RdaBoundedAzCall waits for the network a bounded number of times' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        # Every wait ends well, so only the caps end the loop.
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Write-Log { }
    }

    It 'waits at most 5 times while each wait ends well and the call keeps failing for network loss (6 calls), then throws' {
        Mock Invoke-RdaBoundedCommand { throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) }
        ({ Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'connection lost'
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        Should -Invoke Invoke-RdaBoundedCommand -Times 6 -Exactly
    }

    It 'repeats a call that only ran out of its own time limit once (2 calls), then throws' {
        Mock Invoke-RdaBoundedCommand {
            $Timeout = [System.TimeoutException]::new('Get-AzSubscription did not answer within 2 s')
            $Timeout.Data['RdaBoundedTimeout'] = $true
            $Timeout.Data['RdaBoundedTimeoutSeconds'] = 2
            throw $Timeout
        }
        ({ Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'did not answer within 2 s'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Invoke-RdaBoundedCommand -Times 2 -Exactly
    }

    It 'counts the repeat after its own time limit as one of the 5 waits: try 1 runs out of time, tries 2 to 6 fail for network loss (6 calls, 5 waits)' {
        $script:Calls = 0
        Mock Invoke-RdaBoundedCommand {
            $script:Calls++
            if ($script:Calls -eq 1)
            {
                $Timeout = [System.TimeoutException]::new('Get-AzSubscription did not answer within 2 s')
                $Timeout.Data['RdaBoundedTimeout'] = $true
                $Timeout.Data['RdaBoundedTimeoutSeconds'] = 2
                throw $Timeout
            }
            throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset))
        }
        ({ Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'connection lost'
        Should -Invoke Invoke-RdaBoundedCommand -Times 6 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
    }
}

Describe 'The wrapper''s tenant lookup once the network wait gave up' {
    BeforeAll {
        # Both lookups, the run's and the -PreflightOnly one, run here as written in Run-AllSubscriptions.ps1.
        $WrapperAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $script:TenantTries = @($WrapperAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.TryStatementAst] -and $N.Body.Statements.Count -eq 1 -and $N.Body.Statements[0].Extent.Text -ceq '$TenantID = Resolve-TenantId -Value $TenantID' }, $true))
    }

    AfterEach {
        $Global:RdaNetworkDown = $false
    }

    It 'finds the two lookups, the run''s and the preflight''s' {
        $script:TenantTries | Should -HaveCount 2
    }

    It 'prints the network stop line and stops with exit 1 (<Where>)' -ForEach @(
        @{ Where = 'a run'; Preflight = $false; Stop = 'EXIT 1' }
        @{ Where = 'a -PreflightOnly run'; Preflight = $true; Stop = 'PREFLIGHT Azure could not be reached for the tenant lookup' }
    ) {
        $Try = @($script:TenantTries | Where-Object { $_.Extent.Text.Contains('$PreflightFailed', [System.StringComparison]::Ordinal) -eq $Preflight })
        $Try | Should -HaveCount 1
        # The lifted block reads $TenantID and $PreflightFailed from this scope.
        Set-Variable -Name 'TenantID' -Value 'contoso.example'
        # The lookup meets network loss and its wait gives up, leaving the mark.
        function Resolve-TenantId { param([string]$Value) $Global:RdaNetworkDown = $true; throw 'stand-in: the tenant lookup failed' }
        function Get-RdaUpFrontNetworkStopLine { 'stand-in: the network stop line' }
        function Exit-Wrapper { param([int]$Code) throw ('EXIT ' + [string]$Code) }
        Set-Variable -Name 'PreflightFailed' -Value { param([string]$Check) throw ('PREFLIGHT ' + $Check) }
        $Lines = [System.Collections.Generic.List[string]]::new()
        $Stopped = $null
        try { . ([scriptblock]::Create($Try[0].Extent.Text)) 6>&1 | ForEach-Object { $Lines.Add([string]$_) } }
        catch { $Stopped = $_.Exception.Message }
        $Stopped | Should -BeExactly $Stop
        $Lines | Should -Contain 'stand-in: the network stop line'
    }
}
