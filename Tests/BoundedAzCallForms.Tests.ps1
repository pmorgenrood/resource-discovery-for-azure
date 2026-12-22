# Requires -Modules Pester
# =============================================================================
# BoundedAzCallForms.Tests.ps1
#
# Invoke-RdaBoundedAzCall in Functions/Common.Functions.ps1: one Az cmdlet call
# with a time limit and the network wait.
#
# WHY THIS TEST EXISTS
# --------------------
# A call in flight when the connection dies can block for a long time, with no
# answer and no error. The failure shape: a run that hangs before it collects
# anything, on a call that has no retry loop of its own. These tests prove that
# each try of such a call ends at its time limit when the cmdlet never answers
# (the call takes one limit and the wait when the wait gives up, or two limits
# and the wait when it ends well), that a network failure waits for Azure and
# then repeats the same call, that a wait that gives up ends the call with the
# original error and no further request, and that the waits are capped: 5 for
# network failures, and one repeat for a call that only ran out of its own time
# limit.
# They also prove that what it throws is the error record the call threw, that a
# failure which is both a network failure and this tool's own time limit is
# repeated once, and that after a failed try and a wait the caller's lists hold
# what the caller gave and what the last try wrote.
# And that with -Errors an Az cmdlet's network failure, which it writes as an error
# and does not throw, is a failed try too: waited for, its output dropped, thrown as
# the form with no list throws it when the wait gives up or the 5 waits are used:
# the first one of a try, the same record with the same id and category, and only
# an error record is read; no record of the thrown failure stays in the list, also
# when the engine listed it more than once, and what the caller gave stays.
# And that in every form the caller's variable holds what a direct call of the
# command would give it, for each shape of output, from a cmdlet and from a function.
# And that, where the call is a statement of a script with no try around it, its
# throw ends the calling script, with no further call, under the preference
# SilentlyContinue or Ignore, which a run of ResourceInventory.ps1 without
# -Debug sets: there a plain throw that no try takes is skipped, and the helper
# would make the same call again and again.
#
# The seam: a compiled module, built here, whose Get-AzSubscription has the Az
# name and blocks until the test opens its gate (60 s at most, so a missing
# limit fails the test instead of hanging the run). Only a compiled cmdlet goes
# through the bounded runspace; a function or a Pester mock runs inline. The
# time limit is mocked to 2 s. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/BoundedAzCallForms.Tests.ps1 -Output Detailed
# =============================================================================

BeforeDiscovery {
    # Each shape of output a command can write, and what a direct call of the command hands back
    # to a variable: the full name of its type, its entries (each told the same way), a SkipToken
    # and a note property. {0} stands for the namespace the stand-in is compiled in.
    $script:Shapes = @(
        @{ Name = 'nothing'; Shape = 'Nothing'; Is = 'nothing' }
        @{ Name = 'one null'; Shape = 'Null'; Is = 'null' }
        @{ Name = 'one string'; Shape = 'One'; Is = 'System.String a' }
        @{ Name = 'three strings'; Shape = 'Three'; Is = 'System.Object[] of 3 (System.String a, System.String b, System.String c)' }
        @{ Name = 'a null among two strings'; Shape = 'NullAmong'; Is = 'System.Object[] of 3 (System.String a, null, System.String b)' }
        @{ Name = 'one array of two, written as one object'; Shape = 'Array'; Is = 'System.Object[] of 2 (System.String a, System.String b)' }
        @{ Name = 'one empty array, written as one object'; Shape = 'ArrayEmpty'; Is = 'System.Object[] of 0 ()' }
        @{ Name = 'one array that holds an array, written as one object'; Shape = 'ArrayNested'; Is = 'System.Object[] of 2 (System.Object[] of 2 (System.String a, System.String b), System.String c)' }
        @{ Name = 'one ArrayList of two, written as one object'; Shape = 'ArrayList'; Is = 'System.Collections.ArrayList of 2 (System.String a, System.String b)' }
        @{ Name = 'one empty List[object], written as one object'; Shape = 'ListEmpty'; Is = 'System.Collections.Generic.List`1[System.Object] of 0 ()' }
        @{ Name = 'one List[object] of one, written as one object'; Shape = 'ListOne'; Is = 'System.Collections.Generic.List`1[System.Object] of 1 (System.String a)' }
        @{ Name = 'one List[object] of two, written as one object'; Shape = 'ListTwo'; Is = 'System.Collections.Generic.List`1[System.Object] of 2 (System.String a, System.String b)' }
        @{ Name = 'one list object that carries a SkipToken'; Shape = 'Page'; Is = '{0}.RdaTestPage of 2 (System.String a, System.String b) SkipToken=next-page' }
        @{ Name = 'one hashtable'; Shape = 'Hashtable'; Is = 'System.Collections.Hashtable of 1 (k=System.String v)' }
        @{ Name = 'one string that carries a note property'; Shape = 'Noted'; Is = 'System.String a Note=n' }
        @{ Name = 'one List[string] of two, written as one object'; Shape = 'ListString'; Is = 'System.Collections.Generic.List`1[System.String] of 2 (System.String a, System.String b)' }
        @{ Name = 'one data table of one row, written as one object'; Shape = 'Table'; Is = 'System.Data.DataTable of 1 (c=System.String v)' }
    )
    $script:ShapeMatrix = foreach ($Command in 'Get-RdaAzShaped', 'Get-RdaAzShapedFn')
    {
        foreach ($Form in 'none', 'W', 'E', 'WE')
        {
            foreach ($S in $script:Shapes) { @{ Name = $S.Name; Shape = $S.Shape; Is = $S.Is; Command = $Command; Form = $Form } }
        }
    }
}

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    # No test runs the real wait: it asks Azure and takes up to 615 s. A test that reaches it with no stand-in of its
    # own (Mock Wait-RdaNetworkRecovery) fails at once with this error. The real one, read by its plain path, is put
    # back in AfterAll, so a later test file in the same session does not run this stand-in.
    $script:RealWait = (Get-Item -LiteralPath 'Function:\Wait-RdaNetworkRecovery').ScriptBlock
    function global:Wait-RdaNetworkRecovery { param([string]$Activity = 'an Azure call', [int[]]$ScheduleSeconds = @(15, 30, 60, 120), [int]$BudgetSeconds = 600, [object]$Exception) throw [System.InvalidOperationException]::new('stand-in: this test set no stand-in for Wait-RdaNetworkRecovery') }
    $Namespace = 'RdaTestStuckAz{0}' -f [string]([guid]::NewGuid().ToString('N'))
    $Source = @'
using System;
using System.Collections;
using System.Collections.Generic;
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
    [Cmdlet(VerbsCommon.Get, "AzSubscription")]
    public class GetAzSubscriptionCommand : PSCmdlet
    {
        [Parameter] public string TenantId { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { Gate.Block(); }
    }
    // As Azure's common base class does (AzurePSCmdlet.ProcessRecord): every exception of the work is caught and
    // written as a non-terminating error, WriteError(new ErrorRecord(ex, string.Empty, ErrorCategory.CloseError, null)).
    [Cmdlet(VerbsCommon.Get, "RdaAzLike")]
    public class GetRdaAzLikeCommand : PSCmdlet
    {
        public static int Calls;
        public static void Reset() { Calls = 0; }
        [Parameter] public string Mode { get; set; }
        static Exception Net() { return Net("stand-in: no such host is known"); }
        static Exception Net(string text) { return new System.Net.Http.HttpRequestException(text, new System.Net.Sockets.SocketException((int)System.Net.Sockets.SocketError.HostNotFound)); }
        // One exception object, the same in every call.
        public static readonly Exception Shared = Net("stand-in: the shared network failure");
        static ErrorRecord Rec(Exception ex) { return new ErrorRecord(ex, string.Empty, ErrorCategory.CloseError, null); }
        protected override void ProcessRecord()
        {
            int n = Interlocked.Increment(ref Calls);
            // A network failure written as an error, then another error that ends the cmdlet.
            if (Mode == "NetThenOther") { WriteError(Rec(Net())); throw new InvalidOperationException("stand-in: another error"); }
            // A network failure, a second one with the same text, and an error whose exception wraps the first, written as errors.
            if (Mode == "SameTextAndWrapper") { Exception First = Net(); WriteError(Rec(First)); WriteError(Rec(Net())); WriteError(Rec(new InvalidOperationException("stand-in: wraps the first", First))); WriteObject("whole answer"); return; }
            // Two network failures and another error between them, written as errors, and a whole answer.
            if (Mode == "TwoNet") { WriteError(Rec(Net("stand-in: the first network failure"))); WriteError(Rec(new InvalidOperationException("stand-in: another error"))); WriteError(Rec(Net("stand-in: the second network failure"))); WriteObject("whole answer"); return; }
            try
            {
                switch (Mode)
                {
                    case "FailThenOk": if (n == 1) { throw Net(); } WriteObject("whole answer"); break;
                    case "PartialThenOk": if (n == 1) { WriteObject("page 1 of try 1"); throw Net(); } WriteObject("page 1"); WriteObject("page 2"); break;
                    case "NetAlways": throw Net();
                    case "SharedNet": throw Shared;
                    // A network failure that the cmdlet catches in its own code, and then a whole answer.
                    case "CatchesOwn": try { throw Net(); } catch (System.Net.Http.HttpRequestException) { } WriteObject("whole answer"); break;
                    case "OtherThenNetThenOk": WriteError(Rec(new InvalidOperationException("stand-in: another error of try " + n))); if (n == 1) { throw Net(); } WriteObject("whole answer"); break;
                    case "OtherThenNetAlways": WriteError(Rec(new InvalidOperationException("stand-in: another error of try " + n))); throw Net();
                    case "OtherOnly": WriteError(Rec(new InvalidOperationException("stand-in: another error"))); WriteObject("whole answer"); break;
                }
            }
            catch (Exception ex) { WriteError(Rec(ex)); }
        }
    }
    // The shape of the response that Search-AzGraph writes: one object that is a list (IList<T> and no more)
    // and carries a SkipToken.
    public class RdaTestPage : IList<object>
    {
        public string SkipToken { get; set; }
        public IList<object> Data { get; set; }
        public object this[int index] { get { return Data[index]; } set { Data[index] = value; } }
        public IEnumerator<object> GetEnumerator() { return Data.GetEnumerator(); }
        IEnumerator IEnumerable.GetEnumerator() { return GetEnumerator(); }
        public bool IsReadOnly { get { return Data.IsReadOnly; } }
        public int Count { get { return Data.Count; } }
        public void Add(object value) { Data.Add(value); }
        public void Clear() { Data.Clear(); }
        public bool Contains(object value) { return Data.Contains(value); }
        public void CopyTo(object[] array, int index) { Data.CopyTo(array, index); }
        public int IndexOf(object value) { return Data.IndexOf(value); }
        public void Insert(int index, object value) { Data.Insert(index, value); }
        public bool Remove(object value) { return Data.Remove(value); }
        public void RemoveAt(int index) { Data.RemoveAt(index); }
    }
    // Writes each shape of output a cmdlet can write.
    [Cmdlet(VerbsCommon.Get, "RdaAzShaped")]
    public class GetRdaAzShapedCommand : PSCmdlet
    {
        [Parameter] public string Shape { get; set; }
        protected override void ProcessRecord()
        {
            switch (Shape)
            {
                case "Nothing": break;
                case "Null": WriteObject(null); break;
                case "One": WriteObject("a"); break;
                case "Three": WriteObject("a"); WriteObject("b"); WriteObject("c"); break;
                case "NullAmong": WriteObject("a"); WriteObject(null); WriteObject("b"); break;
                case "Array": WriteObject(new object[] { "a", "b" }, false); break;
                case "ArrayList": WriteObject(new ArrayList { "a", "b" }, false); break;
                case "ListEmpty": WriteObject(new List<object>(), false); break;
                case "ListOne": WriteObject(new List<object> { "a" }, false); break;
                case "ListTwo": WriteObject(new List<object> { "a", "b" }, false); break;
                case "Page": WriteObject(new RdaTestPage { SkipToken = "next-page", Data = new List<object> { "a", "b" } }, false); break;
                case "ArrayEmpty": WriteObject(new object[0], false); break;
                case "ArrayNested": WriteObject(new object[] { new object[] { "a", "b" }, "c" }, false); break;
                case "Hashtable": { var Table = new Hashtable(); Table["k"] = "v"; WriteObject(Table, false); break; }
                case "Noted": { var Noted = new PSObject("a"); Noted.Properties.Add(new PSNoteProperty("Note", "n")); WriteObject(Noted); break; }
                case "ListString": WriteObject(new List<string> { "a", "b" }, false); break;
                case "Table": { var Data = new System.Data.DataTable("t"); Data.Columns.Add("c", typeof(string)); Data.Rows.Add("v"); WriteObject(Data, false); break; }
            }
        }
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
    $script:GateType = (Get-Command -Name 'Get-AzSubscription').ImplementingType.Assembly.GetType(('{0}.Gate' -f [string]($Namespace)))
    $script:Open = $script:GateType::Open
    $script:AzLikeType = (Get-Command -Name 'Get-RdaAzLike').ImplementingType
    $script:ShapeNamespace = $Namespace
    # The context the helper hands a bounded cmdlet (-DefaultProfile), as in a run.
    function global:Get-AzContext { [pscustomobject]@{ Name = 'made-up context'; Environment = $null; Account = $null } }

    # The same shapes from a function, which runs in the caller's runspace. WriteObject with
    # $false writes a collection as one object, as a cmdlet does.
    function global:Get-RdaAzShapedFn
    {
        [CmdletBinding()]
        [OutputType([string])]
        param([string]$Shape)
        switch ($Shape)
        {
            'Null' { $null }
            'One' { 'a' }
            'Three' { 'a'; 'b'; 'c' }
            'NullAmong' { 'a'; $null; 'b' }
            'Array' { $PSCmdlet.WriteObject(@('a', 'b'), $false) }
            'ArrayList' { $PSCmdlet.WriteObject([System.Collections.ArrayList]@('a', 'b'), $false) }
            'ListEmpty' { $PSCmdlet.WriteObject([System.Collections.Generic.List[object]]::new(), $false) }
            'ListOne' { $PSCmdlet.WriteObject([System.Collections.Generic.List[object]]@('a'), $false) }
            'ListTwo' { $PSCmdlet.WriteObject([System.Collections.Generic.List[object]]@('a', 'b'), $false) }
            'Page' { $PSCmdlet.WriteObject((Get-RdaAzShaped -Shape 'Page'), $false) }
            'ArrayEmpty' { $PSCmdlet.WriteObject(@(), $false) }
            'ArrayNested' { $PSCmdlet.WriteObject(@(@('a', 'b'), 'c'), $false) }
            'Hashtable' { $PSCmdlet.WriteObject(@{ k = 'v' }, $false) }
            'Noted' { 'a' | Add-Member -NotePropertyName 'Note' -NotePropertyValue 'n' -PassThru }
            'ListString' { $PSCmdlet.WriteObject([System.Collections.Generic.List[string]]@('a', 'b'), $false) }
            'Table'
            {
                $Table = [System.Data.DataTable]::new('t')
                $null = $Table.Columns.Add('c', [string])
                $null = $Table.Rows.Add('v')
                $PSCmdlet.WriteObject($Table, $false)
            }
        }
    }

    # What a variable holds, said without the array operator and without the pipeline, which would
    # change it: the full name of the type, a note property, and for a collection its entries, each
    # told the same way, and its SkipToken. -Nothing: the variable holds nothing at all (a parameter
    # cannot carry that, so the caller says it).
    function Get-RdaTestShape
    {
        param([AllowNull()][object]$Value, [bool]$Nothing)
        if ($Nothing) { return 'nothing' }
        if ($null -eq $Value) { return 'null' }
        $Type = $Value.GetType().ToString()
        $Notes = ''
        foreach ($Property in $Value.PSObject.Properties)
        {
            if ($Property.MemberType -eq 'NoteProperty') { $Notes += ' ' + $Property.Name + '=' + [string]$Property.Value }
        }
        if ($Value -is [System.Data.DataTable])
        {
            # A data table is no IEnumerable: its rows are told, each cell as its column and its value.
            $Rows = [System.Collections.Generic.List[string]]::new()
            foreach ($Row in $Value.Rows) { $Rows.Add((@(foreach ($Column in $Value.Columns) { $Column.ColumnName + '=' + (Get-RdaTestShape -Value $Row[$Column]) }) -join ' ')) }
            return ('{0} of {1} ({2}){3}' -f $Type, $Value.Rows.Count, ($Rows -join ', '), $Notes)
        }
        if ($Value -is [string] -or $Value -isnot [System.Collections.IEnumerable]) { return ('{0} {1}{2}' -f $Type, [string]$Value, $Notes) }
        $Entries = [System.Collections.Generic.List[string]]::new()
        if ($Value -is [System.Collections.IDictionary])
        {
            foreach ($Key in $Value.Keys) { $Entries.Add(([string]$Key) + '=' + (Get-RdaTestShape -Value $Value[$Key])) }
        }
        else
        {
            foreach ($Entry in $Value) { $Entries.Add((Get-RdaTestShape -Value $Entry)) }
        }
        $Text = '{0} of {1} ({2}){3}' -f $Type, $Entries.Count, ($Entries -join ', '), $Notes
        if ($null -ne $Value.PSObject.Properties['SkipToken']) { $Text += ' SkipToken=' + [string]$Value.SkipToken }
        return $Text
    }
}

AfterAll {
    if ($null -ne $script:Open) { $script:Open.Set() }
    if ($null -ne $script:StuckModule) { Remove-Module -ModuleInfo $script:StuckModule -Force -ErrorAction SilentlyContinue }
    Remove-Item -Path 'Function:\Get-AzContext', 'Function:\Get-RdaAzShapedFn' -ErrorAction SilentlyContinue
    if (-not $IsWindows -and $null -ne $script:ModuleDirectory) { Remove-Item -LiteralPath $script:ModuleDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    if ($null -ne $script:RealWait) { Set-Item -Path 'function:global:Wait-RdaNetworkRecovery' -Value $script:RealWait }
    $Global:RdaNetworkDown = $false
}

Describe 'An Azure call whose cmdlet never answers' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        Mock Get-RdaCallTimeoutSeconds { 2 }
        Mock Wait-RdaNetworkRecovery { $false }
        Mock Write-Log { }
    }

    AfterEach {
        # Lets the given-up call end, so it holds no runspace after this test.
        $script:Open.Set()
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        while (@((Get-RdaAbandonedCallQueue -Kind Runspace) | Where-Object { @('Completed', 'Failed', 'Stopped') -notcontains [string]$_.InvocationStateInfo.State }).Count -gt 0 -and [datetime]::UtcNow -lt $Deadline) { [System.Threading.Thread]::Sleep(100) }
    }

    It 'ends its try at the time limit, asks the wait once, and throws the time limit error when the wait gives up' {
        $script:Open.Reset()
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Thrown = $null
        try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Parameters @{ TenantId = 'aaaaaaaa-0000-0000-0000-000000000009' } -Activity 'the subscription list' }
        catch { $Thrown = $_.Exception }
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 30
        $Thrown | Should -BeOfType ([System.TimeoutException])
        $Thrown.Message | Should -MatchExactly 'did not answer within 2 s'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $Activity -eq 'the subscription list' }
        [int]$script:GateType::Entered | Should -BeGreaterThan 0
    }
}

Describe 'Invoke-RdaBoundedAzCall after a network failure' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        Mock Write-Log { }
    }

    It 'makes the same call again once the wait ends well, and returns its answer' {
        $script:Calls = 0
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-RdaBoundedCommand {
            $script:Calls++
            if ($script:Calls -eq 1) { throw [System.Net.Http.HttpRequestException]::new('stand-in: no such host', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
            'the answer'
        }
        Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' | Should -Be 'the answer'
        $script:Calls | Should -Be 2
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
    }

    It 'throws an Azure answer at once, with no wait (HTTP 403)' {
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-RdaBoundedCommand {
            $Denied = [System.Net.Http.HttpRequestException]::new('Forbidden')
            $Denied | Add-Member -NotePropertyName StatusCode -NotePropertyValue 403 -Force
            throw $Denied
        }
        ({ Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' } | Should -Throw -PassThru).Exception.Message | Should -BeExactly 'Forbidden'
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        Should -Invoke Invoke-RdaBoundedCommand -Times 1 -Exactly
    }

    It 'throws the original error and sends no second request when the wait gives up' {
        Mock Wait-RdaNetworkRecovery { $Global:RdaNetworkDown = $true; $false }
        Mock Invoke-RdaBoundedCommand { throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) }
        ({ Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' } | Should -Throw -PassThru).Exception.Message | Should -MatchExactly 'connection lost'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Invoke-RdaBoundedCommand -Times 1 -Exactly
    }
}

Describe 'Invoke-RdaBoundedAzCall: what it throws and what the caller''s lists hold' {

    BeforeEach {
        $Global:RdaNetworkDown = $false
        Mock Write-Log { }
        $script:Calls = 0
    }

    It 'throws the error record the call threw: its id, category, target and details arrive' {
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-RdaBoundedCommand {
            $Record = [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('stand-in: the cmdlet failed'), 'StandInFailure', 'ResourceUnavailable', 'the target')
            $Record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new('details of StandInFailure')
            throw $Record
        }
        $Thrown = $null
        try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' }
        catch { $Thrown = $_ }
        $Thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $Thrown.FullyQualifiedErrorId | Should -BeLike 'StandInFailure*'
        $Thrown.CategoryInfo.Category | Should -Be 'ResourceUnavailable'
        [string]$Thrown.TargetObject | Should -Be 'the target'
        [string]$Thrown.ErrorDetails | Should -Be 'details of StandInFailure'
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'repeats once, and no more, a failure that is both a network failure and this tool''s own time limit: the time limit wins' {
        # The worst record for the two readers: an error record whose exception holds a refused
        # connection (a network failure by its socket code) beside the helper's own time limit.
        $Limit = [System.TimeoutException]::new('Get-AzSubscription did not answer within 2 s')
        $Limit.Data['RdaBoundedTimeout'] = $true
        $Limit.Data['RdaBoundedTimeoutSeconds'] = 2
        $Both = [System.AggregateException]::new('stand-in: both', [System.Exception[]]@([System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionRefused), $Limit))
        $script:Worst = [System.Management.Automation.ErrorRecord]::new($Both, 'StandInBoth', 'OperationTimeout', $null)
        Test-RdaNetworkFailure -Exception $script:Worst | Should -BeTrue
        Test-RdaBoundedTimeout -Exception $script:Worst | Should -BeTrue
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-RdaBoundedCommand { throw $script:Worst }
        ({ Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' } | Should -Throw -PassThru).FullyQualifiedErrorId | Should -BeLike 'StandInBoth*'
        Should -Invoke Invoke-RdaBoundedCommand -Times 2 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        # The wait is handed the record, and reads the time limit from it.
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $Exception -is [System.Management.Automation.ErrorRecord] }
    }

    It 'hands back, after two failed tries and their waits, what the caller gave and what the last try wrote (form <Form>)' -ForEach @(@{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-RdaBoundedCommand {
            $script:Calls++
            if ($null -ne $Warnings) { $Warnings.Add(('warning of try {0}' -f $script:Calls)) }
            if ($null -ne $Errors) { $Errors.Add(('error of try {0}' -f $script:Calls)) }
            if ($script:Calls -lt 3) { throw [System.Net.Http.HttpRequestException]::new('stand-in: no such host', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
            'the answer'
        }
        $W = [System.Collections.Generic.List[object]]::new()
        $E = [System.Collections.Generic.List[object]]::new()
        $W.Add('given by the caller')
        $E.Add('given by the caller')
        $Extra = @{}
        if ($Form -in 'W', 'WE') { $Extra['Warnings'] = $W }
        if ($Form -in 'E', 'WE') { $Extra['Errors'] = $E }
        Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' @Extra | Should -Be 'the answer'
        Should -Invoke Wait-RdaNetworkRecovery -Times 2 -Exactly
        $ExpectedW = if ($Form -in 'W', 'WE') { @('given by the caller', 'warning of try 3') } else { @('given by the caller') }
        $ExpectedE = if ($Form -in 'E', 'WE') { @('given by the caller', 'error of try 3') } else { @('given by the caller') }
        @($W) | Should -Be $ExpectedW
        @($E) | Should -Be $ExpectedE
    }

    It 'leaves in the lists what the caller gave and what the last try wrote when that try''s failure is thrown' {
        # Try 1 fails and the wait ends well; try 2 fails and the wait gives up.
        Mock Wait-RdaNetworkRecovery { $script:Calls -lt 2 }
        Mock Invoke-RdaBoundedCommand {
            $script:Calls++
            $Warnings.Add(('warning of try {0}' -f $script:Calls))
            $Errors.Add(('error of try {0}' -f $script:Calls))
            throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset))
        }
        $W = [System.Collections.Generic.List[object]]::new()
        $E = [System.Collections.Generic.List[object]]::new()
        $W.Add('given by the caller')
        { Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Activity 'the subscription list' -Warnings $W -Errors $E } | Should -Throw
        $script:Calls | Should -Be 2
        @($W) | Should -Be @('given by the caller', 'warning of try 2')
        @($E) | Should -Be @('error of try 2')
    }
}

Describe 'Invoke-RdaBoundedAzCall: what comes back, in each form of the call' {

    It 'hands back on the first try what a direct call hands back to a variable: <Name>, from <Command>, form <Form>' -ForEach $script:ShapeMatrix {
        $Extra = @{}
        if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
        if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
        $Direct = & $Command -Shape $Shape
        $Back = Invoke-RdaBoundedAzCall -CommandName $Command -Parameters @{ Shape = $Shape } -Activity 'a test call' -TimeoutSeconds 20 @Extra
        $DirectText = Get-RdaTestShape -Value $Direct -Nothing ($null -eq $Direct -and @($Direct).Count -eq 0)
        $BackText = Get-RdaTestShape -Value $Back -Nothing ($null -eq $Back -and @($Back).Count -eq 0)
        $DirectText | Should -BeExactly ($Is -f $script:ShapeNamespace)
        $BackText | Should -BeExactly $DirectText
    }
}

Describe 'Invoke-RdaBoundedAzCall: a function that leaves by break or continue outside a loop of its own' {

    BeforeAll {
        # Counts its calls and throws at the tenth, so a loop that calls it again and again ends.
        function global:Get-RdaTestLeaves
        {
            [CmdletBinding()]
            [OutputType([string])]
            param([string]$Leave)
            $Global:RdaTestLeaveCalls++
            if ($Global:RdaTestLeaveCalls -ge 10) { throw 'stand-in: called 10 times' }
            if ($Leave -eq 'OwnLoop')
            {
                foreach ($Item in 1..3) { if ($Item -eq 2) { break }; 'item ' + $Item }
                foreach ($Item in 1..2) { if ($Item -eq 1) { continue }; 'item ' + $Item }
                switch ('a') { 'a' { 'switch'; break } }
                return 'done'
            }
            if ($Leave -eq 'WroteThenBreak') { Write-Warning 'stand-in warning'; Write-Error 'stand-in: written before it left'; 'written before'; break }
            'written before'
            if ($Leave -eq 'break') { break }
            if ($Leave -eq 'continue') { continue }
            if ($Leave -eq 'break outer') { break outer }
            if ($Leave -eq 'continue outer') { continue outer }
            'not reached'
        }
        $script:LeaveSaid = 'The command was run, but no answer came back from it.'
        $script:CommonFile = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
        function Get-RdaTestLeaveForm
        {
            param([string]$Form)
            $Extra = @{}
            if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
            if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
            $Extra['Activity'] = 'a test call'
            return $Extra
        }
    }

    AfterAll {
        Remove-Item -Path 'Function:\Get-RdaTestLeaves' -ErrorAction SilentlyContinue
        Remove-Variable -Name 'RdaTestLeaveCalls' -Scope Global -ErrorAction SilentlyContinue
    }

    It 'throws, once a round, and the caller''s own loop runs all its rounds: a function that leaves by <Leave> (form <Form>)' -ForEach @(
        foreach ($Leave in 'break', 'continue') { foreach ($Form in 'none', 'W', 'E', 'WE') { @{ Leave = $Leave; Form = $Form } } }
    ) {
        $Extra = Get-RdaTestLeaveForm -Form $Form
        $Global:RdaTestLeaveCalls = 0
        $Begun = 0
        $After = 0
        $Said = [System.Collections.Generic.List[string]]::new()
        $Back = 'not set'
        foreach ($Round in 1..3)
        {
            $Begun++
            try { $Back = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = $Leave } -TimeoutSeconds 20 @Extra }
            catch { $Said.Add([string]$_.Exception.Message) }
            $After++
        }
        $Begun | Should -Be 3
        $After | Should -Be 3
        $Global:RdaTestLeaveCalls | Should -Be 3
        @($Said) | Should -Be @($script:LeaveSaid, $script:LeaveSaid, $script:LeaveSaid)
        # Nothing the function wrote before it left was handed back.
        $Back | Should -BeExactly 'not set'
    }

    It 'throws when it is called with no loop around it: the runspace goes on past the call (a function that leaves by <Leave>, form <Form>)' -ForEach @(
        foreach ($Leave in 'break', 'continue') { foreach ($Form in 'none', 'W', 'E', 'WE') { @{ Leave = $Leave; Form = $Form } } }
    ) {
        # A runspace of its own, so that a break or continue that finds no loop cannot reach this test file's own.
        $Shell = [powershell]::Create()
        try
        {
            $null = $Shell.AddScript(@'
param($Common, $Helper, $Leave, $Form)
. $Common
function global:Wait-RdaNetworkRecovery { param([string]$Activity = 'an Azure call', [int[]]$ScheduleSeconds = @(15, 30, 60, 120), [int]$BudgetSeconds = 600, [object]$Exception) throw [System.InvalidOperationException]::new('stand-in: this test set no stand-in for Wait-RdaNetworkRecovery') }
function global:Get-RdaTestLeaves { [CmdletBinding()] [OutputType([string])] param([string]$Leave) $Global:RdaTestLeaveCalls++; if ($Global:RdaTestLeaveCalls -ge 10) { throw 'stand-in: called 10 times' }; 'written before'; if ($Leave -eq 'break') { break }; if ($Leave -eq 'continue') { continue }; 'not reached' }
$Global:RdaTestLeaveCalls = 0
$Extra = @{}
if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
if ($Helper -eq 'Invoke-RdaBoundedAzCall') { $Extra['Activity'] = 'a test call' }
$Said = 'no throw'
try { $null = & $Helper -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = $Leave } -TimeoutSeconds 20 @Extra } catch { $Said = [string]$_.Exception.Message }
'after the call: ' + $Said + ' (calls ' + $Global:RdaTestLeaveCalls + ')'
'@).AddArgument($script:CommonFile).AddArgument('Invoke-RdaBoundedAzCall').AddArgument($Leave).AddArgument($Form)
            $Handle = $Shell.BeginInvoke()
            $Handle.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds(60)) | Should -BeTrue
            $Out = @(try { $Shell.EndInvoke($Handle) } catch { 'EndInvoke threw: ' + $_.Exception.Message })
        }
        finally
        {
            $Shell.Dispose()
        }
        @($Out | ForEach-Object { [string]$_ }) | Should -Be @('after the call: ' + $script:LeaveSaid + ' (calls 1)')
    }

    It 'lists the warning, and not the error, that a function wrote before it left by break (both lists)' {
        $Extra = Get-RdaTestLeaveForm -Form 'WE'
        $Global:RdaTestLeaveCalls = 0
        $Thrown = $null
        foreach ($Round in 1) { try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = 'WroteThenBreak' } -TimeoutSeconds 20 @Extra } catch { $Thrown = $_ } }
        $Thrown.Exception.Message | Should -BeExactly $script:LeaveSaid
        $Extra['Warnings'].Count | Should -Be 1
        $Extra['Errors'].Count | Should -Be 0
    }

    It 'holds no text of the command in the no-answer error, so a command whose name or folder holds a network phrase is called once and not waited for: <Name>' -ForEach @(
        @{ Name = 'a function with a usual name'; Kind = 'usual' }
        @{ Name = 'a function named "connection refused"'; Kind = 'function' }
        @{ Name = 'a script file in a folder named "no route to host"'; Kind = 'file' }
    ) {
        Mock Wait-RdaNetworkRecovery { $true }
        # Each stand-in writes, then leaves by break; it throws at its tenth call, so a helper that calls it again ends.
        $Body = '$Global:RdaTestLeaveCalls++; if ($Global:RdaTestLeaveCalls -ge 10) { throw "stand-in: called 10 times" }; "written before"; break'
        $Command = 'Get-RdaTestLeaves'
        $Parameters = @{ Leave = 'break' }
        if ($Kind -eq 'function')
        {
            Set-Item -Path 'Function:\global:connection refused' -Value ([scriptblock]::Create($Body))
            $Command = 'connection refused'
            $Parameters = @{}
        }
        if ($Kind -eq 'file')
        {
            $Folder = Join-Path $TestDrive 'no route to host'
            $null = New-Item -Path $Folder -ItemType Directory -Force
            $Command = Join-Path $Folder 'leaves.ps1'
            Set-Content -LiteralPath $Command -Value $Body
            $Parameters = @{}
        }
        $Global:RdaTestLeaveCalls = 0
        $Thrown = $null
        try { foreach ($Round in 1) { try { $null = Invoke-RdaBoundedAzCall -CommandName $Command -Parameters $Parameters -Activity 'a test call' -TimeoutSeconds 20 } catch { $Thrown = $_ } } }
        finally { Remove-Item -Path 'Function:\connection refused' -ErrorAction SilentlyContinue }
        $Thrown.Exception.GetType().FullName | Should -BeExactly 'System.InvalidOperationException'
        $Thrown.Exception.Message | Should -BeExactly $script:LeaveSaid
        Test-RdaNetworkFailure -Exception $Thrown | Should -BeFalse
        Test-RdaBoundedTimeout -Exception $Thrown | Should -BeFalse
        $Global:RdaTestLeaveCalls | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'lets a function <Name> of its caller on the first try, as from a direct call (form <Form>)' -ForEach @(
        foreach ($Case in @(
                @{ What = 'read'; Name = 'read the $foreach of a foreach loop' }
                @{ What = 'reset'; Name = 'reset the $foreach of a foreach loop' }
                @{ What = 'underscore'; Name = 'read the $_ of a ForEach-Object block' }
                @{ What = 'psitem'; Name = 'read the $PSItem of a ForEach-Object block' }
                @{ What = 'switch'; Name = 'read the $switch of a switch' }
                @{ What = 'args'; Name = 'read the $args of a script block' }
                @{ What = 'input'; Name = 'read its own $input, which is empty, as in a direct call' }
            )) { foreach ($Form in 'none', 'W', 'E', 'WE') { @{ What = $Case.What; Name = $Case.Name; Form = $Form } } }
    ) {
        # A runspace of its own, so that the caller's loop is a plain foreach of a script, with no test runner between it
        # and the function. The function counts its calls and throws at the twentieth, so a reset that repeats ends.
        $Shell = [powershell]::Create()
        try
        {
            $null = $Shell.AddScript(@'
param($Common, $Helper, $What, $Form)
. $Common
function global:Wait-RdaNetworkRecovery { param([string]$Activity = 'an Azure call', [int[]]$ScheduleSeconds = @(15, 30, 60, 120), [int]$BudgetSeconds = 600, [object]$Exception) throw [System.InvalidOperationException]::new('stand-in: this test set no stand-in for Wait-RdaNetworkRecovery') }
function global:Get-RdaTestEach { [CmdletBinding()] [OutputType([string])] param([string]$What) $Global:RdaTestEachCalls++; if ($Global:RdaTestEachCalls -ge 20) { throw 'stand-in: called 20 times' }; if ($What -eq 'read') { return [string]$foreach.Current }; if ($What -eq 'reset') { if ($Global:RdaTestEachCalls -eq 2) { $foreach.Reset() }; return 'call ' + $Global:RdaTestEachCalls }; if ($What -eq 'underscore') { return [string]$_ }; if ($What -eq 'psitem') { return [string]$PSItem }; if ($What -eq 'switch') { return [string]$switch.Current }; if ($What -eq 'args') { return (@($args) -join ',') }; return (@($input) -join ',') }
$Extra = @{}
if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
if ($Helper -eq 'Invoke-RdaBoundedAzCall') { $Extra['Activity'] = 'a test call' }
# The caller's construct, once with a direct call and once through the helper (CALL).
$Construct = @{
    read = "foreach (`$Item in 'x1', 'x2', 'x3') { `$Item + ': ' + (CALL) }"
    underscore = "'y1', 'y2' | ForEach-Object { `$_ + ': ' + (CALL) }"
    switch = "switch ('s1', 's2') { default { `$_ + ': ' + (CALL) } }"
    args = "& { 'a: ' + (CALL) } 'a1' 'a2'"
    input = "'i1', 'i2' | & { 'i: ' + (CALL) }"
}
$Construct['reset'] = $Construct['read']
$Construct['psitem'] = $Construct['underscore']
$Global:RdaTestEachCalls = 0
$Direct = & ([scriptblock]::Create($Construct[$What].Replace('CALL', 'Get-RdaTestEach -What $What')))
$Global:RdaTestEachCalls = 0
$Back = & ([scriptblock]::Create($Construct[$What].Replace('CALL', "& `$Helper -CommandName 'Get-RdaTestEach' -Parameters @{ What = `$What } -TimeoutSeconds 20 @Extra")))
'direct ' + ($Direct -join ', ')
'helper ' + ($Back -join ', ')
'@).AddArgument($script:CommonFile).AddArgument('Invoke-RdaBoundedAzCall').AddArgument($What).AddArgument($Form)
            $Handle = $Shell.BeginInvoke()
            $Handle.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds(60)) | Should -BeTrue
            $Out = @(try { $Shell.EndInvoke($Handle) } catch { 'EndInvoke threw: ' + $_.Exception.Message })
        }
        finally
        {
            $Shell.Dispose()
        }
        $Want = @{
            read = 'x1: x1, x2: x2, x3: x3'
            reset = 'x1: call 1, x2: call 2, x1: call 3, x2: call 4, x3: call 5'
            underscore = 'y1: y1, y2: y2'
            psitem = 'y1: y1, y2: y2'
            switch = 's1: s1, s2: s2'
            args = 'a: a1,a2'
            # The function's own $input: empty, also in a pipeline, as nothing is piped into the function.
            input = 'i: '
        }[$What]
        @($Out | ForEach-Object { [string]$_ }) | Should -Be @(('direct ' + $Want), ('helper ' + $Want))
    }

    It 'lets a script function read the $_ of its caller''s ForEach-Object block on the first try; on a repeat after a failure that the call threw it reads $_ as empty; on every try it reads the helper''s $NetworkWaits' {
        # A runspace of its own, as above. The function fails for network loss at its first <Fail> calls; the wait stands in
        # as ended well. It writes the $_ it reads and the helper's $NetworkWaits it sees.
        $Shell = [powershell]::Create()
        try
        {
            $null = $Shell.AddScript(@'
param($Common)
. $Common
function global:Write-Log { param($Message, $Severity) }
function global:Wait-RdaNetworkRecovery { param([string]$Activity = 'an Azure call', [int[]]$ScheduleSeconds = @(15, 30, 60, 120), [int]$BudgetSeconds = 600, [object]$Exception) return $true }
function global:Get-RdaTestUnder { [CmdletBinding()] [OutputType([string])] param([int]$Fail) $Global:RdaTestUnderCalls++; if ($Global:RdaTestUnderCalls -ge 10) { throw 'stand-in: called 10 times' }; if ($Global:RdaTestUnderCalls -le $Fail) { throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) }; '[' + [string]$_ + '] waits ' + [string]$NetworkWaits + ', call ' + $Global:RdaTestUnderCalls }
$Global:RdaTestUnderCalls = 5
'direct ' + ('y1' | ForEach-Object { Get-RdaTestUnder -Fail 0 })
foreach ($Fail in 0, 1, 2)
{
    $Global:RdaTestUnderCalls = 0
    ('fail {0}: ' -f $Fail) + ('y1' | ForEach-Object { Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestUnder' -Parameters @{ Fail = $Fail } -Activity 'a test call' -TimeoutSeconds 20 })
}
'@).AddArgument($script:CommonFile)
            $Handle = $Shell.BeginInvoke()
            $Handle.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds(60)) | Should -BeTrue
            $Out = @(try { $Shell.EndInvoke($Handle) } catch { 'EndInvoke threw: ' + $_.Exception.Message })
        }
        finally
        {
            $Shell.Dispose()
        }
        @($Out | ForEach-Object { [string]$_ }) | Should -Be @('direct [y1] waits , call 6', 'fail 0: [y1] waits 0, call 1', 'fail 1: [] waits 1, call 2', 'fail 2: [] waits 2, call 3')
    }

    It 'lets a script function read the $_ of its caller''s ForEach-Object block on a repeat after a failure that was only listed (with -Errors); once a try has thrown, the tries after it read $_ as empty' {
        # A runspace of its own, as above. The function fails at its first calls as its plan says: 'list' writes the network
        # failure as an error and goes on, 'throw' throws it. It notes the $_ each call reads.
        $Shell = [powershell]::Create()
        try
        {
            $null = $Shell.AddScript(@'
param($Common)
. $Common
function global:Write-Log { param($Message, $Severity) }
function global:Wait-RdaNetworkRecovery { param([string]$Activity = 'an Azure call', [int[]]$ScheduleSeconds = @(15, 30, 60, 120), [int]$BudgetSeconds = 600, [object]$Exception) return $true }
function global:Get-RdaTestUnderPlan { [CmdletBinding()] [OutputType([string])] param([string]$Plan) $Global:RdaTestUnderCalls++; if ($Global:RdaTestUnderCalls -ge 10) { throw 'stand-in: called 10 times' }; $Global:RdaTestUnderSeen += '[' + [string]$_ + ']'; $Step = ($Plan -split ',')[$Global:RdaTestUnderCalls - 1]; if ($Step -eq 'throw') { throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) }; if ($Step -eq 'list') { Write-Error -Exception ([System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset))); return 'half answer' }; 'answer' }
foreach ($Plan in 'list,ok', 'list,list,ok', 'throw,list,ok', 'list,throw,ok')
{
    $Global:RdaTestUnderCalls = 0
    $Global:RdaTestUnderSeen = ''
    $Errors = [System.Collections.Generic.List[object]]::new()
    $Back = 'y1' | ForEach-Object { Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestUnderPlan' -Parameters @{ Plan = $Plan } -Activity 'a test call' -TimeoutSeconds 20 -Errors $Errors }
    $Plan + ': ' + $Global:RdaTestUnderSeen + ' ' + $Back + ', listed ' + $Errors.Count
}
'@).AddArgument($script:CommonFile)
            $Handle = $Shell.BeginInvoke()
            $Handle.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds(60)) | Should -BeTrue
            $Out = @(try { $Shell.EndInvoke($Handle) } catch { 'EndInvoke threw: ' + $_.Exception.Message })
        }
        finally
        {
            $Shell.Dispose()
        }
        @($Out | ForEach-Object { [string]$_ }) | Should -Be @('list,ok: [y1][y1] answer, listed 0', 'list,list,ok: [y1][y1][y1] answer, listed 0', 'throw,list,ok: [y1][][] answer, listed 0', 'list,throw,ok: [y1][y1][] answer, listed 0')
    }

    It 'shows the helper''s variables to a script function and not to a function of a module' {
        # A runspace of its own, as above. Both functions write the helper's $NetworkWaits and $Activity as they read them.
        $Shell = [powershell]::Create()
        try
        {
            $null = $Shell.AddScript(@'
param($Common)
. $Common
function global:Write-Log { param($Message, $Severity) }
$Look = "'waits [' + [string]`$NetworkWaits + '], activity [' + [string]`$Activity + ']'"
Set-Item -Path 'Function:\global:Get-RdaTestSeesScript' -Value ([scriptblock]::Create('[CmdletBinding()] [OutputType([string])] param() ' + $Look))
$null = New-Module -Name 'RdaTestSeesModule' -ScriptBlock ([scriptblock]::Create('function Get-RdaTestSeesModule { [CmdletBinding()] [OutputType([string])] param() ' + $Look + ' }; Export-ModuleMember -Function Get-RdaTestSeesModule')) | Import-Module -PassThru
'script function: ' + (Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestSeesScript' -Activity 'a test call' -TimeoutSeconds 20)
'module function: ' + (Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestSeesModule' -Activity 'a test call' -TimeoutSeconds 20)
'@).AddArgument($script:CommonFile)
            $Handle = $Shell.BeginInvoke()
            $Handle.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds(60)) | Should -BeTrue
            $Out = @(try { $Shell.EndInvoke($Handle) } catch { 'EndInvoke threw: ' + $_.Exception.Message })
        }
        finally
        {
            $Shell.Dispose()
        }
        @($Out | ForEach-Object { [string]$_ }) | Should -Be @('script function: waits [0], activity [a test call]', 'module function: waits [], activity []')
    }

    It 'limit: a function that leaves by ''<Leave>'', the label of the caller''s loop, acts on that loop on the first try as from a direct call, and nothing is thrown (form <Form>)' -ForEach @(
        foreach ($Leave in 'break outer', 'continue outer') { foreach ($Form in 'none', 'W', 'E', 'WE') { @{ Leave = $Leave; Form = $Form } } }
    ) {
        $Extra = Get-RdaTestLeaveForm -Form $Form
        $Global:RdaTestLeaveCalls = 0
        $DirectBegun = 0
        $DirectAfter = 0
        :outer foreach ($Round in 1..3) { $DirectBegun++; $null = Get-RdaTestLeaves -Leave $Leave; $DirectAfter++ }
        $DirectCalls = $Global:RdaTestLeaveCalls
        $Global:RdaTestLeaveCalls = 0
        $Begun = 0
        $After = 0
        $Thrown = $null
        :outer foreach ($Round in 1..3)
        {
            $Begun++
            try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = $Leave } -TimeoutSeconds 20 @Extra }
            catch { $Thrown = $_ }
            $After++
        }
        @($Begun, $After, $Global:RdaTestLeaveCalls) | Should -Be @($DirectBegun, $DirectAfter, $DirectCalls)
        $Thrown | Should -BeNullOrEmpty
    }

    It 'hands back the answer of a function that uses break and continue in its own loops and switch (form <Form>)' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $Extra = Get-RdaTestLeaveForm -Form $Form
        $Global:RdaTestLeaveCalls = 0
        $Back = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = 'OwnLoop' } -TimeoutSeconds 20 @Extra
        @($Back) | Should -Be @('item 1', 'item 2', 'switch', 'done')
        $Global:RdaTestLeaveCalls | Should -Be 1
    }
}

Describe 'Invoke-RdaBoundedAzCall with -Errors: an Az cmdlet writes its network failure as an error' {

    BeforeAll {
        # One call in the form asked for (E: -Errors; WE: both lists), what it handed back and what the lists hold.
        function Invoke-RdaAzLikeCall
        {
            param([string]$Mode, [string]$Form, [System.Collections.Generic.List[object]]$Seed = $null)
            $W = [System.Collections.Generic.List[object]]::new()
            # Not an if expression: its output is a pipeline, which unrolls an empty list to $null.
            $E = $Seed
            if ($null -eq $E) { $E = [System.Collections.Generic.List[object]]::new() }
            $Extra = @{ Errors = $E }
            if ($Form -eq 'WE') { $Extra['Warnings'] = $W }
            $Thrown = $null
            $Out = @()
            try { $Out = @(Invoke-RdaBoundedAzCall -CommandName 'Get-RdaAzLike' -Parameters @{ Mode = $Mode } -Activity 'a test call' -TimeoutSeconds 30 @Extra) }
            catch { $Thrown = $_ }
            [pscustomobject]@{ Out = $Out; Thrown = $Thrown; Errors = $E; Warnings = $W; Calls = [int]$script:AzLikeType::Calls }
        }
    }

    BeforeEach {
        $Global:RdaNetworkDown = $false
        Mock Write-Log { }
        $script:AzLikeType::Reset()
    }

    It 'waits, makes the call again and hands back the whole answer: a failure, then a whole answer (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'FailThenOk' -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        @($R.Out) | Should -Be @('whole answer')
        $R.Calls | Should -Be 2
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        $R.Errors.Count | Should -Be 0
    }

    It 'drops the output of the failed try: a partial page, then the failure, then a whole answer (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'PartialThenOk' -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        @($R.Out) | Should -Be @('page 1', 'page 2')
        $R.Calls | Should -Be 2
        $R.Errors.Count | Should -Be 0
    }

    It 'throws the network failure when the wait gives up, as the form with no list does, and the list does not hold it (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $false }
        $R = Invoke-RdaAzLikeCall -Mode 'PartialThenOk' -Form $Form
        $R.Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $R.Out.Count | Should -Be 0
        $R.Calls | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        $R.Errors.Count | Should -Be 0
    }

    It 'makes 6 calls and 5 waits at most, then throws the network failure (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'NetAlways' -Form $Form
        $R.Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $R.Calls | Should -Be 6
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        $R.Errors.Count | Should -Be 0
    }

    It 'reads a cmdlet that writes the network failure and then throws another error by the network failure: 6 calls, 5 waits, the network failure thrown (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'NetThenOther' -Form $Form
        $R.Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $R.Calls | Should -Be 6
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        $R.Errors.Count | Should -Be 0
    }

    It 'throws the network failure at once when the wait gives up on a cmdlet that wrote it and then threw another error (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $false }
        $R = Invoke-RdaAzLikeCall -Mode 'NetThenOther' -Form $Form
        $R.Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $R.Calls | Should -Be 1
        $R.Errors.Count | Should -Be 0
    }

    It 'takes out of the lists, with the failed try, the other error it wrote, and hands back the list of the last try (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'OtherThenNetThenOk' -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        @($R.Out) | Should -Be @('whole answer')
        $R.Calls | Should -Be 2
        @($R.Errors | ForEach-Object { [string]$_.Exception.Message }) | Should -Be @('stand-in: another error of try 2')
    }

    It 'when the wait gives up, throws the network failure and leaves the other error in the list, and no output (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $false }
        $R = Invoke-RdaAzLikeCall -Mode 'OtherThenNetAlways' -Form $Form
        $R.Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $R.Out.Count | Should -Be 0
        $R.Calls | Should -Be 1
        @($R.Errors | ForEach-Object { [string]$_.Exception.Message }) | Should -Be @('stand-in: another error of try 1')
    }

    It 'when the 5 waits are used, throws the network failure and leaves the other error of the last try in the list, and no output (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'OtherThenNetAlways' -Form $Form
        $R.Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $R.Out.Count | Should -Be 0
        $R.Calls | Should -Be 6
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        @($R.Errors | ForEach-Object { [string]$_.Exception.Message }) | Should -Be @('stand-in: another error of try 6')
    }

    It 'leaves a good call that wrote an error that is not a network failure as it was: no wait, the answer, the error listed (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'OtherOnly' -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        @($R.Out) | Should -Be @('whole answer')
        $R.Calls | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        @($R.Errors | ForEach-Object { [string]$_.Exception.Message }) | Should -Be @('stand-in: another error')
    }

    It 'throws the first network failure a try listed, and leaves the later one and the other error in the list (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $false }
        $R = Invoke-RdaAzLikeCall -Mode 'TwoNet' -Form $Form
        $R.Thrown.Exception.Message | Should -Be 'stand-in: the first network failure'
        $R.Out.Count | Should -Be 0
        $R.Calls | Should -Be 1
        @($R.Errors | ForEach-Object { [string]$_.Exception.Message }) | Should -Be @('stand-in: another error', 'stand-in: the second network failure')
    }

    It 'throws, with a list, the record the form with no list throws: the same exception type, id and category (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $false }
        $Plain = $null
        try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaAzLike' -Parameters @{ Mode = 'NetAlways' } -Activity 'a test call' -TimeoutSeconds 30 }
        catch { $Plain = $_ }
        $R = Invoke-RdaAzLikeCall -Mode 'NetAlways' -Form $Form
        $Plain.FullyQualifiedErrorId | Should -Not -BeNullOrEmpty
        [string]$Plain.CategoryInfo.Category | Should -Be 'CloseError'
        $R.Thrown.FullyQualifiedErrorId | Should -Be $Plain.FullyQualifiedErrorId
        [string]$R.Thrown.CategoryInfo.Category | Should -Be ([string]$Plain.CategoryInfo.Category)
        $R.Thrown.Exception.GetType().FullName | Should -Be $Plain.Exception.GetType().FullName
    }

    It 'reads only an error record: of a network failure the command caught itself the engine lists an exception object and then the record, and the record is the one thrown' {
        function global:Get-RdaTestCaught
        {
            [CmdletBinding()] [OutputType([string])] param()
            try { Write-Error -Exception ([System.Net.Http.HttpRequestException]::new('stand-in: no such host is known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))) -ErrorAction Stop }
            catch { $null = $_ }
            'answer'
        }
        $Thrown = $null
        try
        {
            Mock Wait-RdaNetworkRecovery { $false }
            $E = [System.Collections.Generic.List[object]]::new()
            try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestCaught' -Activity 'a test call' -Errors $E } catch { $Thrown = $_ }
        }
        finally { Remove-Item -Path 'Function:\Get-RdaTestCaught' -ErrorAction SilentlyContinue }
        $Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $E.Count | Should -Be 1
        $E[0] | Should -BeOfType ([System.Management.Automation.ActionPreferenceStopException])
    }

    It 'leaves no record of the thrown failure in the list, also when the engine listed it more than once' {
        function global:Get-RdaTestCaughtTwice
        {
            [CmdletBinding()] [OutputType([string])] param()
            try
            {
                if ($true) { throw ([System.Net.Http.HttpRequestException]::new('stand-in: no such host is known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))) }
            }
            catch { $null = $_ }
            'answer'
        }
        $Thrown = $null
        $Direct = $null
        try
        {
            Mock Wait-RdaNetworkRecovery { $false }
            # A direct call shows the state: the engine lists more than one record of the one exception.
            $null = Get-RdaTestCaughtTwice -ErrorVariable Direct -ErrorAction SilentlyContinue
            $E = [System.Collections.Generic.List[object]]::new()
            try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestCaughtTwice' -Activity 'a test call' -Errors $E } catch { $Thrown = $_ }
        }
        finally { Remove-Item -Path 'Function:\Get-RdaTestCaughtTwice' -ErrorAction SilentlyContinue }
        $Records = @($Direct | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] })
        $Records.Count | Should -BeGreaterThan 1
        [object]::ReferenceEquals($Records[0].Exception, $Records[1].Exception) | Should -BeTrue
        $Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        @($E | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] -and [object]::ReferenceEquals($_.Exception, $Thrown.Exception) }).Count | Should -Be 0
    }

    It 'leaves what the caller gave in the list, also a record of the very exception that is thrown' {
        Mock Wait-RdaNetworkRecovery { $false }
        $Given = [System.Management.Automation.ErrorRecord]::new($script:AzLikeType::Shared, 'Given', 'CloseError', $null)
        $Seed = [System.Collections.Generic.List[object]]::new()
        $Seed.Add($Given)
        $R = Invoke-RdaAzLikeCall -Mode 'SharedNet' -Form 'E' -Seed $Seed
        [object]::ReferenceEquals($R.Thrown.Exception, $script:AzLikeType::Shared) | Should -BeTrue
        $R.Errors.Count | Should -Be 1
        [object]::ReferenceEquals($R.Errors[0], $Given) | Should -BeTrue
    }

    It 'takes the records out by the exception object, not by its text: a record of another exception with the same text stays, and so does a record of an exception that wraps the thrown one (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $false }
        $R = Invoke-RdaAzLikeCall -Mode 'SameTextAndWrapper' -Form $Form
        $R.Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $R.Errors.Count | Should -Be 2
        $R.Errors[0].Exception.Message | Should -BeExactly $R.Thrown.Exception.Message
        [object]::ReferenceEquals($R.Errors[0].Exception, $R.Thrown.Exception) | Should -BeFalse
        [object]::ReferenceEquals($R.Errors[1].Exception.InnerException, $R.Thrown.Exception) | Should -BeTrue
    }

    It 'hands back the answer of a compiled cmdlet that caught a network failure in its own code: the engine lists nothing, so nothing waits (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $R = Invoke-RdaAzLikeCall -Mode 'CatchesOwn' -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        $R.Out | Should -Be @('whole answer')
        $R.Errors | Should -HaveCount 0
        $R.Calls | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'does not hand back the answer of <Command> with a block that caught a network failure by itself and went on: the engine lists it, the wait is asked, and the failure is thrown' -ForEach @(
        @{ Command = 'ForEach-Object'; Key = 'Process'; More = @{ InputObject = 1 } }
        @{ Command = 'Invoke-Command'; Key = 'ScriptBlock'; More = @{} }
    ) {
        Mock Wait-RdaNetworkRecovery { $false }
        # The block is made from text, so it belongs to the runspace that runs it.
        $Block = [scriptblock]::Create('try { throw [System.Net.Http.HttpRequestException]::new("stand-in: no such host is known", [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) } catch { $null = $_ }; "answer"')
        $E = [System.Collections.Generic.List[object]]::new()
        $Thrown = $null
        $Out = $null
        try { $Out = Invoke-RdaBoundedAzCall -CommandName $Command -Parameters (@{ $Key = $Block } + $More) -Activity 'a test call' -TimeoutSeconds 30 -Errors $E } catch { $Thrown = $_ }
        $Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        $Out | Should -BeNullOrEmpty
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        @($E | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] -and [object]::ReferenceEquals($_.Exception, $Thrown.Exception) }).Count | Should -Be 0
    }

    It 'does not read what the caller gave: a network failure already in the list is no failed try' {
        Mock Wait-RdaNetworkRecovery { $true }
        $Seed = [System.Collections.Generic.List[object]]::new()
        $Seed.Add([System.Management.Automation.ErrorRecord]::new([System.Net.Http.HttpRequestException]::new('given by the caller', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)), 'Given', 'CloseError', $null))
        $R = Invoke-RdaAzLikeCall -Mode 'OtherOnly' -Form 'E' -Seed $Seed
        $R.Thrown | Should -BeNullOrEmpty
        $R.Calls | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        $R.Errors.Count | Should -Be 2
    }

    It 'waits for a function that writes its own network failure when a -Errors list is given: the helper reads the list' {
        function global:Get-RdaTestGoesOn { [CmdletBinding()] [OutputType([string])] param() Write-Error -Exception ([System.Net.Http.HttpRequestException]::new('stand-in: no such host is known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))) -ErrorAction Continue; 'after' }
        $Thrown = $null
        try
        {
            Mock Wait-RdaNetworkRecovery { $true }
            $E = [System.Collections.Generic.List[object]]::new()
            try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestGoesOn' -Activity 'a test call' -Errors $E } catch { $Thrown = $_ }
        }
        finally { Remove-Item -Path 'Function:\Get-RdaTestGoesOn' -ErrorAction SilentlyContinue }
        $Thrown.Exception | Should -BeOfType ([System.Net.Http.HttpRequestException])
        Should -Invoke Wait-RdaNetworkRecovery -Times 5 -Exactly
        $E.Count | Should -Be 0
    }

    It 'does not wait for it without -Errors (form <Form>): the function goes on past its own error, and the helper has no way to read it' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }) {
        function global:Get-RdaTestGoesOn { [CmdletBinding()] [OutputType([string])] param() Write-Error -Exception ([System.Net.Http.HttpRequestException]::new('stand-in: no such host is known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))) -ErrorAction Continue; 'after' }
        try
        {
            Mock Wait-RdaNetworkRecovery { $true }
            $Extra = @{}
            if ($Form -eq 'W') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
            $Out = @(Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestGoesOn' -Activity 'a test call' @Extra 2>$null)
        }
        finally { Remove-Item -Path 'Function:\Get-RdaTestGoesOn' -ErrorAction SilentlyContinue }
        @($Out) | Should -Be @('after')
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'does not wait for a network failure that a block of a cmdlet writes when no -Errors list is given (form <Form>): the call hands back what the block wrote' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }) {
        Mock Wait-RdaNetworkRecovery { $true }
        $Extra = @{}
        if ($Form -eq 'W') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
        # The block is made from text, so it belongs to the runspace that runs it.
        $Block = [scriptblock]::Create("Write-Error -Exception ([System.Net.Http.HttpRequestException]::new('stand-in: no such host is known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))); 'after'")
        $Out = @(Invoke-RdaBoundedAzCall -CommandName 'ForEach-Object' -Parameters @{ InputObject = 1; Process = $Block } -Activity 'a test call' -TimeoutSeconds 30 @Extra)
        @($Out) | Should -Be @('after')
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'throws that the command was not run, calls nothing and waits for nothing, when -Parameters is null' {
        function Get-RdaTestNullGuard { [CmdletBinding()] [OutputType([string])] param() $Global:RdaTestNullCalls++; 'ran' }
        Mock Wait-RdaNetworkRecovery { $true }
        $Global:RdaTestNullCalls = 0
        { Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestNullGuard' -Parameters $null -Activity 'a test call' -TimeoutSeconds 20 } | Should -Throw 'The command was not run: -Parameters is null.'
        $Global:RdaTestNullCalls | Should -Be 0
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'does not wait, under the preference Continue, for a network failure that a function with no [CmdletBinding()] and no [Parameter()] attribute writes, also when a -Errors list is given: such a function lists nothing' {
        function global:Get-RdaTestPlainGoesOn { Write-Error -Exception ([System.Net.Http.HttpRequestException]::new('stand-in: no such host is known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))); 'after' }
        try
        {
            Mock Wait-RdaNetworkRecovery { $true }
            $E = [System.Collections.Generic.List[object]]::new()
            # Under the preference Continue: under Stop the engine throws a written error of such a function.
            $Out = @(& { $ErrorActionPreference = 'Continue'; Invoke-RdaBoundedAzCall -CommandName 'Get-RdaTestPlainGoesOn' -Activity 'a test call' -Errors $E 2>$null })
        }
        finally { Remove-Item -Path 'Function:\Get-RdaTestPlainGoesOn' -ErrorAction SilentlyContinue }
        @($Out) | Should -Be @('after')
        $E.Count | Should -Be 0
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }
}

Describe 'Invoke-RdaBoundedAzCall in a pwsh of its own' {

    BeforeAll {
        $script:PrefRoot = Join-Path $TestDrive ('az-pref-{0}' -f [guid]::NewGuid().ToString('N'))
        $null = New-Item -Path $script:PrefRoot -ItemType Directory
        $Ns = 'RdaAzPref{0}' -f ([guid]::NewGuid().ToString('N'))
        $script:PrefDll = Join-Path $script:PrefRoot ($Ns + '.dll')
        # Each stand-in writes the line 'call' when it is called, and ends the process with exit code 25 at its 25th call,
        # so a call that is made again and again ends the run.
        Add-Type -OutputAssembly $script:PrefDll -OutputType Library -TypeDefinition ('using System; using System.Management.Automation; using System.Threading; namespace ' + $Ns + @'
 {
    public class StatusException : Exception { public int StatusCode { get; set; } public StatusException(string m, int s) : base(m) { StatusCode = s; } }
    public static class Calls { public static int Count; public static void One() { Count++; Console.Out.WriteLine("call"); Console.Out.Flush(); if (Count >= 25) { Environment.Exit(25); } } }
    [Cmdlet(VerbsCommon.Get, "RdaTestAzRefused")] public class Refused : PSCmdlet { protected override void ProcessRecord() { Calls.One(); ThrowTerminatingError(new ErrorRecord(new StatusException("stand-in: forbidden by the cmdlet", 403), "RdaTestAzRefused", ErrorCategory.PermissionDenied, null)); } }
    [Cmdlet(VerbsCommon.Get, "RdaTestAzWritesLost")] public class WritesLost : PSCmdlet { protected override void ProcessRecord() { Calls.One(); WriteError(new ErrorRecord(new System.Net.Http.HttpRequestException("stand-in: connection lost, written", new System.Net.Sockets.SocketException((int)System.Net.Sockets.SocketError.ConnectionReset)), "RdaTestAzLost", ErrorCategory.ConnectionError, null)); WriteObject("after"); } }
    [Cmdlet(VerbsCommon.Get, "RdaTestAzSlow")] public class Slow : PSCmdlet { protected override void ProcessRecord() { Calls.One(); Thread.Sleep(2000); WriteObject("late answer"); } }
}
'@)
        # NormalView: the error's message is written whole, before where it stands.
        $script:PrefText = @'
$ErrorActionPreference = '__PREF__'
$ErrorView = 'NormalView'
. '__COMMON__'
function Global:Write-Log { param($Message, $Severity) }
Import-Module -Name '__DLL__'
function Global:Get-RdaTestAzAnswer { [CmdletBinding()] param() [__NS__.Calls]::One(); throw [__NS__.StatusException]::new('stand-in: forbidden', 403) }
function Global:Get-RdaTestAzLost { [CmdletBinding()] param() [__NS__.Calls]::One(); throw [System.Net.Http.HttpRequestException]::new('stand-in: connection lost', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) }
# The wait for Azure writes the line 'wait' and answers as the case says, at once.
$Global:RdaTestWaitAnswer = $__WAIT__
function Global:Wait-RdaNetworkRecovery { param([string]$Activity = 'an Azure call', [int[]]$ScheduleSeconds = @(15, 30, 60, 120), [int]$BudgetSeconds = 600, [object]$Exception) [Console]::Out.WriteLine('wait'); return $Global:RdaTestWaitAnswer }
$E = [System.Collections.Generic.List[object]]::new()
[Console]::Out.WriteLine('before the call')
$Out = __CALL__
[Console]::Out.WriteLine('after the call')
'@
        function Invoke-RdaTestAzChild
        {
            param([string]$Text)
            $Script = Join-Path $script:PrefRoot ('child-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
            Set-Content -LiteralPath $Script -Value $Text -Encoding utf8
            $Start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Script)) { $Start.ArgumentList.Add($Arg) }
            $Start.RedirectStandardOutput = $true
            $Start.RedirectStandardError = $true
            $Start.UseShellExecute = $false
            $Child = [System.Diagnostics.Process]::Start($Start)
            try
            {
                $Out = $Child.StandardOutput.ReadToEndAsync()
                $Err = $Child.StandardError.ReadToEndAsync()
                $Ended = $Child.WaitForExit(60000)
                if (-not $Ended) { $Child.Kill($true); $Child.WaitForExit() }
                # A host that has no terminal to read can still colour a warning: the colour codes are taken out.
                $Text = $Out.GetAwaiter().GetResult() -creplace "\x1b\[[0-9;]*[A-Za-z]", ''
                [pscustomobject]@{ Ended = $Ended; ExitCode = $Child.ExitCode; Lines = @($Text -split "`r?`n" | Where-Object { $_ }); Error = $Err.GetAwaiter().GetResult() }
            }
            finally { $Child.Dispose() }
        }
        $script:PrefNs = $Ns
    }

    It 'ends the calling script with exit code 1 and the error "<Message>" after <Calls> call(s) and <Waits> wait(s), when <Case> (preference <Preference>, when no try is around the call)' -ForEach @(
        foreach ($Preference in 'SilentlyContinue', 'Ignore')
        {
            @{ Preference = $Preference; Case = 'a function sent as the command throws an Azure answer'; Call = 'Invoke-RdaBoundedAzCall -CommandName ''Get-RdaTestAzAnswer'' -Activity ''a test call'' -TimeoutSeconds 20'; Wait = '$true'; Calls = 1; Waits = 0; Message = 'stand-in: forbidden' }
            @{ Preference = $Preference; Case = 'a function sent as the command throws a network failure each time and each wait ends well'; Call = 'Invoke-RdaBoundedAzCall -CommandName ''Get-RdaTestAzLost'' -Activity ''a test call'' -TimeoutSeconds 20'; Wait = '$true'; Calls = 6; Waits = 5; Message = 'stand-in: connection lost' }
            @{ Preference = $Preference; Case = 'a function sent as the command throws a network failure and the wait gives up'; Call = 'Invoke-RdaBoundedAzCall -CommandName ''Get-RdaTestAzLost'' -Activity ''a test call'' -TimeoutSeconds 20'; Wait = '$false'; Calls = 1; Waits = 1; Message = 'stand-in: connection lost' }
            @{ Preference = $Preference; Case = 'a cmdlet throws an Azure answer'; Call = 'Invoke-RdaBoundedAzCall -CommandName ''Get-RdaTestAzRefused'' -Activity ''a test call'' -TimeoutSeconds 20'; Wait = '$true'; Calls = 1; Waits = 0; Message = 'stand-in: forbidden by the cmdlet' }
            @{ Preference = $Preference; Case = 'with -Errors, a cmdlet writes a network failure each time and each wait ends well'; Call = 'Invoke-RdaBoundedAzCall -CommandName ''Get-RdaTestAzWritesLost'' -Activity ''a test call'' -TimeoutSeconds 20 -Errors $E'; Wait = '$true'; Calls = 6; Waits = 5; Message = 'stand-in: connection lost, written' }
            @{ Preference = $Preference; Case = 'a cmdlet runs past its time limit each time and the wait ends well'; Call = 'Invoke-RdaBoundedAzCall -CommandName ''Get-RdaTestAzSlow'' -Activity ''a test call'' -TimeoutSeconds 0.5'; Wait = '$true'; Calls = 2; Waits = 1; Message = 'Get-RdaTestAzSlow did not answer within 0.5 s' }
        }
    ) {
        $Text = $script:PrefText.Replace('__PREF__', $Preference).Replace('__COMMON__', (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1').Replace("'", "''")).Replace('__DLL__', $script:PrefDll.Replace("'", "''")).Replace('__NS__', $script:PrefNs).Replace('$__WAIT__', $Wait).Replace('__CALL__', $Call)
        $Run = Invoke-RdaTestAzChild -Text $Text
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Contain 'before the call'
        $Run.Lines | Should -Not -Contain 'after the call'
        @($Run.Lines | Where-Object { $_ -eq 'call' }).Count | Should -Be $Calls
        @($Run.Lines | Where-Object { $_ -eq 'wait' }).Count | Should -Be $Waits
        $Run.ExitCode | Should -Be 1
        # The host can break a long message over lines: compared with its white space taken out.
        ($Run.Error -replace '\s', '') | Should -BeLike ('*' + ($Message -replace '\s', '') + '*')
    }

    It 'shows a cmdlet''s warning on the host and lists nothing when only a -Errors list is given' {
        $Text = @'
. '__COMMON__'
function Global:Write-Log { param($Message, $Severity) }
$E = [System.Collections.Generic.List[object]]::new()
[Console]::Out.WriteLine('before the call')
$Out = Invoke-RdaBoundedAzCall -CommandName 'Write-Warning' -Parameters @{ Message = 'stand-in az warning' } -Activity 'a test call' -TimeoutSeconds 20 -Errors $E
[Console]::Out.WriteLine('listed ' + $E.Count)
'@
        $Run = Invoke-RdaTestAzChild -Text $Text.Replace('__COMMON__', (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1').Replace("'", "''"))
        $Run.Ended | Should -BeTrue
        $Run.Lines | Should -Be @('before the call', 'WARNING: stand-in az warning', 'listed 0')
        $Run.ExitCode | Should -Be 0
    }
}
