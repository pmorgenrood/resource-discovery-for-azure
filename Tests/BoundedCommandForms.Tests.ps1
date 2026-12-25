# Requires -Modules Pester
# =============================================================================
# BoundedCommandForms.Tests.ps1
#
# Invoke-RdaBoundedCommand in each form of the call (no list, -Warnings, -Errors,
# both) against each way a command can fail, and what the wait does with a stop
# request and with the list of calls given up.
#
# WHY THIS TEST EXISTS
# --------------------
# With a list, the command runs inside a script in another runspace. The failure
# shape: a terminating error of the command ends only its own statement there, so
# the call comes back with no error, and with the answer of the call before it,
# which the runspace still holds. A caller that reads the list and goes on then
# files an empty or old answer under the wrong subscription. These tests prove
# that every way to fail throws the command's own error record in every form, that
# nothing old comes back, that warnings and non-terminating errors written before
# a failure are in the lists, and that the terminating error is not listed as well.
# They also prove the same for a function (which runs in the caller's runspace),
# that an alias of a cmdlet is bounded and a function is not, that a stop request
# is read within a slice of the wait and puts the call on the list of calls given
# up, that a call whose caller is ended at the line after its start, where the
# wait has not begun, is put on that list too, and not left running with no one
# to end it, that the limit is kept to within a slice, that a call that has ended is an
# answer also when the caller was held past the limit, that the lists are empty
# after the time limit, that the list of calls given up is made under a lock, and
# facts of the pool (16 runspaces), of the chain of an exception and of the time
# limit read from an error record.
# And that in every form the caller's variable holds what a direct call of the
# command would give it, for each shape of output (nothing, a null, one object,
# several, a collection written as one object, a list object with a SkipToken),
# from a cmdlet and from a function; and that an error of the script that runs
# the cmdlet with a list, after the cmdlet returned, is thrown and is no empty
# answer: the cmdlet's own failure when it had failed too; that a list call whose
# script hands back no object at all throws and says so; that nothing of a call
# stays in the runspace of the pool that ran it; that a variable of one of the
# script's names, left in that runspace's top scope, is not read; and that a
# function that leaves by a plain break or continue outside a loop of its own
# throws and ends no loop of the caller.
#
# The seam: a compiled cmdlet built here (it fails in each way, or blocks until the
# test opens its gate) and made-up functions. No Azure, no network.
#
# Run with:
#   Invoke-Pester ./Tests/BoundedCommandForms.Tests.ps1 -Output Detailed
# =============================================================================

BeforeDiscovery {
    $script:Forms = @('none', 'W', 'E', 'WE')
    # Each way a command fails. Id: the start of the FullyQualifiedErrorId that must arrive.
    # NonTerminatingFirst: the command writes a non-terminating error before it fails, which
    # -ErrorAction Stop (the forms with no -Errors list) turns into the failure itself.
    $script:Ways = @(
        @{ Name = 'ThrowTerminatingError'; P = @{ Mode = 'Terminate' }; Id = 'ProbeTerminating'; Warned = 0; Listed = 0 }
        @{ Name = 'an exception in ProcessRecord'; P = @{ Mode = 'Throw' }; Id = 'System.InvalidOperationException'; Warned = 0; Listed = 0 }
        @{ Name = 'an exception in BeginProcessing'; P = @{ Mode = 'BeginThrow' }; Id = 'InvalidOperation'; Warned = 0; Listed = 0 }
        @{ Name = 'a parameter value that does not validate'; P = @{ Mode = 'Two'; Id = '' }; Id = 'ParameterArgumentValidationError'; Warned = 0; Listed = 0 }
        @{ Name = 'a parameter that does not exist'; P = @{ NoSuchParameter = 1 }; Id = 'NamedParameterNotFound'; Warned = 0; Listed = 0 }
        @{ Name = 'one object, a warning, then ThrowTerminatingError'; P = @{ Mode = 'Partial' }; Id = 'ProbeTerminating'; Warned = 1; Listed = 0 }
        @{ Name = 'a non-terminating error, then ThrowTerminatingError'; P = @{ Mode = 'ErrorThenTerminate' }; Id = 'ProbeTerminating'; NonTerminatingFirst = $true; Warned = 1; Listed = 1 }
    )
    $script:Matrix = foreach ($Form in $script:Forms)
    {
        foreach ($Way in $script:Ways)
        {
            $Id = if ($Way.NonTerminatingFirst -and $Form -in 'none', 'W') { 'ProbeNonTerminating' } else { $Way.Id }
            @{ Name = $Way.Name; P = $Way.P; Form = $Form; Id = $Id; Warned = $(if ($Form -in 'W', 'WE') { $Way.Warned } else { 0 }); Listed = $(if ($Form -in 'E', 'WE' -and $Id -eq $Way.Id) { $Way.Listed } else { 0 }) }
        }
    }
    $script:FnWays = @(
        @{ Name = 'ThrowTerminatingError'; P = @{ Mode = 'Terminate' }; Id = 'FnTerminating' }
        @{ Name = 'a throw'; P = @{ Mode = 'Throw' }; Id = 'stand-in: function throw' }
        @{ Name = 'a parameter value that does not validate'; P = @{ Mode = 'Two'; TenantId = '' }; Id = 'ParameterArgumentValidationError' }
    )
    $script:FnMatrix = foreach ($Form in 'none', 'W', 'E') { foreach ($Way in $script:FnWays) { @{ Name = $Way.Name; P = $Way.P; Form = $Form; Id = $Way.Id } } }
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
    $script:ShapeMatrix = foreach ($Command in 'Get-RdaTestShaped', 'Get-RdaTestShapedFn')
    {
        foreach ($Form in 'none', 'W', 'E', 'WE')
        {
            foreach ($S in $script:Shapes) { @{ Name = $S.Name; Shape = $S.Shape; Is = $S.Is; Command = $Command; Form = $Form } }
        }
    }
}

BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $Namespace = 'RdaTestForms{0}' -f [string]([guid]::NewGuid().ToString('N'))
    $Source = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Management.Automation;
using System.Threading;
namespace RDA_NAMESPACE
{
    public class ProbeException : Exception { public ProbeException(string m) : base(m) { } }
    [Cmdlet(VerbsCommon.Get, "RdaTestProbe")]
    public class GetRdaTestProbeCommand : PSCmdlet
    {
        public static readonly ManualResetEventSlim Gate = new ManualResetEventSlim(false);
        public static readonly ManualResetEventSlim Entered = new ManualResetEventSlim(false);
        // The runspace the last call that writes and then blocks ran in.
        public static string RanIn;
        [Parameter] public string Mode { get; set; }
        [Parameter] [ValidateNotNullOrEmpty] public string Id { get; set; }
        [Parameter] public int HoldMs { get; set; } = 30000;
        ErrorRecord Rec(string id, string text)
        {
            var R = new ErrorRecord(new ProbeException(text), id, ErrorCategory.ResourceUnavailable, "the target");
            R.ErrorDetails = new ErrorDetails("details of " + id);
            return R;
        }
        protected override void BeginProcessing()
        {
            if (Mode == "BeginThrow") { throw new PSInvalidOperationException("stand-in: thrown in BeginProcessing"); }
        }
        protected override void ProcessRecord()
        {
            switch (Mode)
            {
                case "Two": WriteWarning("stand-in warning"); WriteObject("one"); WriteObject("two"); break;
                case "Terminate": ThrowTerminatingError(Rec("ProbeTerminating", "stand-in: ThrowTerminatingError")); break;
                case "Throw": throw new InvalidOperationException("stand-in: thrown in ProcessRecord");
                case "Partial": WriteWarning("stand-in warning"); WriteObject("first"); ThrowTerminatingError(Rec("ProbeTerminating", "stand-in: terminating after one object")); break;
                case "ErrorThenTerminate": WriteWarning("stand-in warning"); WriteError(Rec("ProbeNonTerminating", "stand-in: non-terminating error")); ThrowTerminatingError(Rec("ProbeTerminating", "stand-in: terminating after an error")); break;
                case "WriteError": WriteError(Rec("ProbeNonTerminating", "stand-in: non-terminating error")); WriteObject("after-error"); break;
                case "Block": Entered.Set(); Gate.Wait(HoldMs); WriteObject("late"); break;
                case "WriteThenBlock": RanIn = System.Management.Automation.Runspaces.Runspace.DefaultRunspace.InstanceId.ToString(); WriteWarning("stand-in warning"); WriteError(Rec("ProbeNonTerminating", "stand-in: non-terminating error")); Gate.Wait(HoldMs); WriteObject("late"); break;
            }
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
    // A value that cannot be read: its enumeration throws.
    public class RdaTestUnreadable : IEnumerable
    {
        public IEnumerator GetEnumerator() { throw new InvalidOperationException("stand-in: this value cannot be read"); }
    }
    // Writes each shape of output a cmdlet can write.
    [Cmdlet(VerbsCommon.Get, "RdaTestShaped")]
    public class GetRdaTestShapedCommand : PSCmdlet
    {
        [Parameter] public string Shape { get; set; }
        // The runspace the last call ran in.
        public static string RanIn;
        protected override void ProcessRecord()
        {
            RanIn = System.Management.Automation.Runspaces.Runspace.DefaultRunspace.InstanceId.ToString();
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
                // Breaks the script that runs the cmdlet with a list, after the cmdlet returned: the variable
                // that script reads the warnings from is given a value that cannot be read.
                case "BreaksTheScript": SessionState.PSVariable.Set("RdaWarnings", new RdaTestUnreadable()); WriteObject("a"); break;
                // The same, and then the cmdlet fails by itself.
                case "BreaksTheScriptAndFails": SessionState.PSVariable.Set("RdaWarnings", new RdaTestUnreadable()); throw new InvalidOperationException("stand-in: the cmdlet's own failure");
                case "Fails": throw new InvalidOperationException("stand-in: the cmdlet's own failure");
                case "WritesAnError": WriteError(new ErrorRecord(new InvalidOperationException("stand-in: written by the cmdlet"), "ShapedWritten", ErrorCategory.NotSpecified, null)); WriteObject("a"); break;
                // Leaves, in the top scope of the runspace it runs in, a variable of each name that the script
                // of a call with a list uses.
                case "LeavesOld":
                    SessionState.PSVariable.Set("global:RdaOutput", "old output");
                    SessionState.PSVariable.Set("global:RdaWarnings", "old warning");
                    SessionState.PSVariable.Set("global:RdaErrors", new ErrorRecord(new InvalidOperationException("stand-in: an old error"), "ShapedOldError", ErrorCategory.NotSpecified, null));
                    SessionState.PSVariable.Set("global:RdaFailure", new ErrorRecord(new InvalidOperationException("stand-in: an old failure"), "ShapedOldFailure", ErrorCategory.NotSpecified, null));
                    WriteObject("a"); break;
            }
        }
    }
}
'@
    $script:Dir = Join-Path ([IO.Path]::GetTempPath()) ('rda-forms-{0}' -f [string]([guid]::NewGuid().ToString('N')))
    $null = New-Item -Path $script:Dir -ItemType Directory
    $script:Dll = Join-Path $script:Dir ('{0}.dll' -f [string]($Namespace))
    Add-Type -TypeDefinition $Source.Replace('RDA_NAMESPACE', $Namespace) -OutputAssembly $script:Dll -OutputType Library
    $script:Module = Import-Module -Name $script:Dll -PassThru -Force
    $script:Gate = (Get-Command -Name 'Get-RdaTestProbe').ImplementingType::Gate
    $script:Entered = (Get-Command -Name 'Get-RdaTestProbe').ImplementingType::Entered
    $script:ShapeNamespace = $Namespace
    $script:ShapedType = (Get-Command -Name 'Get-RdaTestShaped').ImplementingType

    # A function, which runs in the caller's runspace, with the same ways to fail.
    function global:Get-RdaTestFn
    {
        [CmdletBinding()]
        [OutputType([string])]
        param([string]$Mode, [ValidateNotNullOrEmpty()][string]$TenantId)
        switch ($Mode)
        {
            'Two' { Write-Warning 'stand-in warning'; 'one'; 'two' }
            'Terminate' { $PSCmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new([System.InvalidTimeZoneException]::new('stand-in: function ThrowTerminatingError'), 'FnTerminating', 'ResourceUnavailable', 'the target')) }
            'Throw' { throw 'stand-in: function throw' }
            'WriteError' { Write-Error 'stand-in: function Write-Error'; 'after-error' }
            'WarnErrorThenThrow' { Write-Warning 'stand-in warning'; Write-Error 'stand-in: function Write-Error'; throw 'stand-in: function throw after a warning and an error' }
        }
    }

    # The same shapes from a function, which runs in the caller's runspace. WriteObject with
    # $false writes a collection as one object, as a cmdlet does.
    function global:Get-RdaTestShapedFn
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
            'Page' { $PSCmdlet.WriteObject((Get-RdaTestShaped -Shape 'Page'), $false) }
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

    # One call in the form asked for; what it threw and what the lists hold.
    function Invoke-RdaTestCall
    {
        param([string]$CommandName = 'Get-RdaTestProbe', [hashtable]$P, [string]$Form, [double]$Limit = 20)
        $W = [System.Collections.Generic.List[object]]::new()
        $E = [System.Collections.Generic.List[object]]::new()
        $Extra = @{}
        if ($Form -in 'W', 'WE') { $Extra['Warnings'] = $W }
        if ($Form -in 'E', 'WE') { $Extra['Errors'] = $E }
        $Thrown = $null
        $Out = $null
        try { $Out = Invoke-RdaBoundedCommand -CommandName $CommandName -Parameters $P -TimeoutSeconds $Limit @Extra }
        catch { $Thrown = $_ }
        [pscustomobject]@{ Out = @($Out | Where-Object { $null -ne $_ }); Thrown = $Thrown; Warnings = $W; Errors = $E }
    }
}

AfterAll {
    if ($null -ne $script:Gate) { $script:Gate.Set() }
    if ($null -ne $script:Module) { Remove-Module -ModuleInfo $script:Module -Force -ErrorAction SilentlyContinue }
    Remove-Item -Path 'Function:\Get-RdaTestFn', 'Function:\Get-RdaTestShapedFn' -ErrorAction SilentlyContinue
    if (-not $IsWindows -and $null -ne $script:Dir) { Remove-Item -LiteralPath $script:Dir -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Invoke-RdaBoundedCommand: a cmdlet that fails, in each form of the call' {

    It 'throws its own error record and hands back nothing old: <Name>, form <Form>' -ForEach $script:Matrix {
        # A good call first, in the same pool: its answer is what a runspace would keep.
        $Good = Invoke-RdaTestCall -P @{ Mode = 'Two' } -Form $Form
        $Good.Thrown | Should -BeNullOrEmpty
        $Good.Out | Should -Be @('one', 'two')

        $Failed = Invoke-RdaTestCall -P $P -Form $Form
        $Failed.Thrown | Should -Not -BeNullOrEmpty
        $Failed.Thrown.FullyQualifiedErrorId | Should -BeLike ('{0}*' -f [string]$Id)
        $Failed.Out | Should -HaveCount 0
        # The terminating error is thrown, not listed too.
        @($Failed.Errors | Where-Object { $_ -is [System.Management.Automation.CmdletInvocationException] }) | Should -HaveCount 0
        $Failed.Errors.Count | Should -Be $Listed
        $Failed.Warnings.Count | Should -Be $Warned

        $Again = Invoke-RdaTestCall -P @{ Mode = 'Two' } -Form 'none'
        $Again.Thrown | Should -BeNullOrEmpty
        $Again.Out | Should -Be @('one', 'two')
    }

    # PowerShell writes each error that leaves a function into a running transcript, caught or not.
    It 'hands the error over with -Failed, and throws nothing: <Name>' -ForEach @(
        @{ Name = 'a cmdlet that throws'; Command = 'Get-RdaTestProbe'; P = @{ Mode = 'Terminate' }; Text = 'stand-in: ThrowTerminatingError'; Lines = $true }
        @{ Name = 'a cmdlet that writes an error, as the Az cmdlets do'; Command = 'Get-RdaTestProbe'; P = @{ Mode = 'WriteError' }; Text = 'stand-in: non-terminating error'; Lines = $true }
        @{ Name = 'a function that throws'; Command = 'Get-RdaTestFn'; P = @{ Mode = 'Throw' }; Text = 'stand-in: function throw'; Lines = $false }
    ) {
        $Call = @{ CommandName = $Command; Parameters = $P; TimeoutSeconds = 20 }
        $Log = @(foreach ($Handed in $true, $false)
            {
                $Transcript = Join-Path $TestDrive ('transcript-{0}.txt' -f [guid]::NewGuid().ToString('N'))
                $null = Start-Transcript -LiteralPath $Transcript -UseMinimalHeader
                try
                {
                    if ($Handed) { $Failed = @{}; $Out = Invoke-RdaBoundedCommand @Call -Failed $Failed }
                    else { try { $null = Invoke-RdaBoundedCommand @Call } catch { $Thrown = $_ } }
                }
                finally { $null = Stop-Transcript }
                [System.IO.File]::ReadAllText($Transcript)
            })
        $Out | Should -BeNullOrEmpty
        $Failed['Error'] | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $Failed['Error'].Exception.Message | Should -BeExactly $Text
        $Failed['Error'].Exception.GetType() | Should -Be $Thrown.Exception.GetType()
        $Failed['Error'].FullyQualifiedErrorId | Should -BeExactly $Thrown.FullyQualifiedErrorId
        # The function's own throw is in the transcript in both forms.
        if ($Lines) { $Log[0] | Should -Not -Match 'TerminatingError' }
        $Log[1] | Should -Match 'TerminatingError'
        $Failed = @{}
        Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestProbe' -Parameters @{ Mode = 'Two' } -TimeoutSeconds 20 -Failed $Failed | Should -Be @('one', 'two')
        $Failed.Count | Should -Be 0
    }

    It 'keeps the error record of a terminating error: type, category, target and details' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $Failed = Invoke-RdaTestCall -P @{ Mode = 'Terminate' } -Form $Form
        $Failed.Thrown.Exception.GetType().Name | Should -Be 'ProbeException'
        $Failed.Thrown.CategoryInfo.Category | Should -Be 'ResourceUnavailable'
        [string]$Failed.Thrown.TargetObject | Should -Be 'the target'
        [string]$Failed.Thrown.ErrorDetails | Should -Be 'details of ProbeTerminating'
    }

    It 'lets a typed catch in the caller read the cmdlet''s own exception type, form <Form>' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }, @{ Form = 'E' }) {
        $Extra = @{}
        if ($Form -eq 'W') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
        if ($Form -eq 'E') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
        $Caught = 'nothing'
        try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestProbe' -Parameters @{ Mode = 'Throw' } -TimeoutSeconds 20 @Extra }
        catch [System.InvalidOperationException] { $Caught = 'InvalidOperationException' }
        catch { $Caught = 'another type: ' + $_.Exception.GetType().Name }
        $Caught | Should -Be 'InvalidOperationException'
    }

    It 'goes on past a non-terminating error with -Errors: its output is kept and its record is in the list (form <Form>)' -ForEach @(@{ Form = 'E' }, @{ Form = 'WE' }) {
        $R = Invoke-RdaTestCall -P @{ Mode = 'WriteError' } -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        $R.Out | Should -Be @('after-error')
        $R.Errors | Should -HaveCount 1
        $R.Errors[0] | Should -BeOfType ([System.Management.Automation.ErrorRecord])
        $R.Errors[0].FullyQualifiedErrorId | Should -BeLike 'ProbeNonTerminating*'
    }

    It 'throws a non-terminating error as -ErrorAction Stop would when no -Errors list is given (form <Form>)' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }) {
        $R = Invoke-RdaTestCall -P @{ Mode = 'WriteError' } -Form $Form
        $R.Thrown | Should -Not -BeNullOrEmpty
        $R.Thrown.FullyQualifiedErrorId | Should -BeLike 'ProbeNonTerminating*'
        $R.Out | Should -HaveCount 0
    }

    It 'hands back the warnings of a good call in the list, form <Form>' -ForEach @(@{ Form = 'W' }, @{ Form = 'WE' }) {
        $R = Invoke-RdaTestCall -P @{ Mode = 'Two' } -Form $Form
        @($R.Warnings | ForEach-Object { [string]$_ }) | Should -Be @('stand-in warning')
    }

    It 'gives up a call that blocks, in each form, with the helper''s own time limit error: form <Form>' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $script:Gate.Reset()
        try
        {
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            $R = Invoke-RdaTestCall -P @{ Mode = 'Block' } -Form $Form -Limit 1
            $Clock.Stop()
            $R.Thrown.Exception | Should -BeOfType ([System.TimeoutException])
            Test-RdaBoundedTimeout -Exception $R.Thrown.Exception | Should -BeTrue
            # The same from the error record, which is what a catch block holds.
            Test-RdaBoundedTimeout -Exception $R.Thrown | Should -BeTrue
            $R.Out | Should -HaveCount 0
        }
        finally
        {
            $script:Gate.Set()
        }
        # The limit stays the limit: given up no later than the limit plus one slice of the wait (0.2 s), and a margin for a slow host.
        $Clock.Elapsed.TotalSeconds | Should -BeGreaterThan 0.9
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 1.8
    }
}

Describe 'Invoke-RdaBoundedCommand: the lists after the time limit' {

    It 'hold nothing of a call given up at its limit, although the cmdlet wrote a warning and an error before it blocked' {
        $script:Gate.Reset()
        try
        {
            $R = Invoke-RdaTestCall -P @{ Mode = 'WriteThenBlock' } -Form 'WE' -Limit 1
        }
        finally
        {
            $script:Gate.Set()
        }
        $R.Thrown.Exception | Should -BeOfType ([System.TimeoutException])
        $R.Warnings.Count | Should -Be 0
        $R.Errors.Count | Should -Be 0
    }
}

Describe 'Invoke-RdaBoundedCommand: a function, in each form of the call' {

    It 'throws the failure out of the helper with no try around it, and nothing old comes back: <Name>, form <Form>' -ForEach $script:FnMatrix {
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestFn' -P $P -Form $Form
        $R.Thrown | Should -Not -BeNullOrEmpty
        if ($Id -eq 'stand-in: function throw') { $R.Thrown.Exception.Message | Should -Be $Id }
        else { $R.Thrown.FullyQualifiedErrorId | Should -BeLike ('{0}*' -f $Id) }
        $R.Out | Should -HaveCount 0
        @($R.Errors | Where-Object { $_ -is [System.Management.Automation.CmdletInvocationException] }) | Should -HaveCount 0
    }

    It 'goes on past Write-Error with -Errors and lists it (form <Form>)' -ForEach @(@{ Form = 'E' }) {
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestFn' -P @{ Mode = 'WriteError' } -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        $R.Out | Should -Be @('after-error')
        $R.Errors | Should -HaveCount 1
    }

    It 'throws a Write-Error of a function as -ErrorAction Stop would when no -Errors list is given (form <Form>)' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }) {
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestFn' -P @{ Mode = 'WriteError' } -Form $Form
        $R.Thrown | Should -Not -BeNullOrEmpty
        $R.Thrown.Exception.Message | Should -Be 'stand-in: function Write-Error'
        $R.Out | Should -HaveCount 0
    }

    It 'throws a Write-Error of a function although the caller''s own preference is Continue, when no -Errors list is given (form <Form>)' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }) {
        # The helper's own -ErrorAction Stop, under the preference Continue.
        $R = & { $ErrorActionPreference = 'Continue'; Invoke-RdaTestCall -CommandName 'Get-RdaTestFn' -P @{ Mode = 'WriteError' } -Form $Form } 2>$null
        $R.Thrown | Should -Not -BeNullOrEmpty
        $R.Thrown.Exception.Message | Should -Be 'stand-in: function Write-Error'
        $R.Out | Should -HaveCount 0
    }

    It 'fills the lists with what a function wrote before it failed, and then throws (form <Form>)' -ForEach @(@{ Form = 'WE' }) {
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestFn' -P @{ Mode = 'WarnErrorThenThrow' } -Form $Form
        $R.Thrown.Exception.Message | Should -Be 'stand-in: function throw after a warning and an error'
        @($R.Warnings | ForEach-Object { [string]$_ }) | Should -Be @('stand-in warning')
        $R.Errors | Should -HaveCount 1
        [string]$R.Errors[0].Exception.Message | Should -Be 'stand-in: function Write-Error'
    }

    It 'hands back the warning of a good call in the list' {
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestFn' -P @{ Mode = 'Two' } -Form 'W'
        $R.Out | Should -Be @('one', 'two')
        @($R.Warnings | ForEach-Object { [string]$_ }) | Should -Be @('stand-in warning')
    }

    It 'shows the warning of a function to the caller when no -Warnings list is given, and lists it without showing it when one is (form <Form>)' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $W = [System.Collections.Generic.List[object]]::new()
        $E = [System.Collections.Generic.List[object]]::new()
        $Extra = @{}
        if ($Form -in 'W', 'WE') { $Extra['Warnings'] = $W }
        if ($Form -in 'E', 'WE') { $Extra['Errors'] = $E }
        # The warning stream of the call is read with its output: a warning in it is one the caller is shown.
        $All = @(Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestFn' -Parameters @{ Mode = 'Two' } -TimeoutSeconds 20 @Extra 3>&1)
        $Shown = @($All | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object { [string]$_ })
        @($All | Where-Object { $_ -is [string] }) | Should -Be @('one', 'two')
        if ($Form -in 'W', 'WE')
        {
            $Shown | Should -HaveCount 0
            @($W | ForEach-Object { [string]$_ }) | Should -Be @('stand-in warning')
        }
        else
        {
            $Shown | Should -Be @('stand-in warning')
            $W | Should -HaveCount 0
        }
        $E | Should -HaveCount 0
    }

    It 'gives the lists nothing for a command that takes no common parameters (a function with no [CmdletBinding()] and no [Parameter()] attribute): its warning and its error go to the caller''s streams' {
        function Get-RdaTestPlainFn { Write-Warning 'stand-in warning'; Write-Error 'stand-in: written by a plain function'; 'answer' }
        $W = [System.Collections.Generic.List[object]]::new()
        $E = [System.Collections.Generic.List[object]]::new()
        # Under the preference Continue: under Stop the engine throws a written error of such a function.
        $All = @(& { $ErrorActionPreference = 'Continue'; Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestPlainFn' -TimeoutSeconds 20 -Warnings $W -Errors $E 2>&1 3>&1 })
        $W | Should -HaveCount 0
        $E | Should -HaveCount 0
        @($All | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object { [string]$_ }) | Should -Be @('stand-in warning')
        @($All | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_.Exception.Message }) | Should -Be @('stand-in: written by a plain function')
        @($All | Where-Object { $_ -is [string] }) | Should -Be @('answer')
    }

    It 'passes a command that takes no common parameters no argument of the helper''s own when a list is given: a function that hands back the count of its arguments hands back 0 (form <Form>)' -ForEach @(@{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        function Get-RdaTestCountsArguments { $args.Count }
        $Extra = @{}
        if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
        if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
        Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestCountsArguments' -TimeoutSeconds 20 @Extra | Should -Be 0
    }

    It 'throws that the command was not run, and does not call it, when -Parameters is null' {
        function Get-RdaTestNullGuard { [CmdletBinding()] [OutputType([string])] param() $Global:RdaTestNullCalls++; 'ran' }
        $Global:RdaTestNullCalls = 0
        { Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestNullGuard' -Parameters $null -TimeoutSeconds 20 } | Should -Throw 'The command was not run: -Parameters is null.'
        $Global:RdaTestNullCalls | Should -Be 0
    }

    It 'shows the warning of a function to the caller and lists it too when a -Warnings list is given and the caller''s own -WarningAction Continue is in -Parameters' {
        $W = [System.Collections.Generic.List[object]]::new()
        $All = @(Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestFn' -Parameters @{ Mode = 'Two'; WarningAction = 'Continue' } -TimeoutSeconds 20 -Warnings $W 3>&1)
        @($All | Where-Object { $_ -is [System.Management.Automation.WarningRecord] } | ForEach-Object { [string]$_ }) | Should -Be @('stand-in warning')
        @($W | ForEach-Object { [string]$_ }) | Should -Be @('stand-in warning')
        @($All | Where-Object { $_ -is [string] }) | Should -Be @('one', 'two')
    }
}

Describe 'Invoke-RdaBoundedCommand: what comes back, in each form of the call' {

    It 'hands back what a direct call hands back to a variable: <Name>, from <Command>, form <Form>' -ForEach $script:ShapeMatrix {
        $Extra = @{}
        if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
        if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
        $Direct = & $Command -Shape $Shape
        $Back = Invoke-RdaBoundedCommand -CommandName $Command -Parameters @{ Shape = $Shape } -TimeoutSeconds 20 @Extra
        $DirectText = Get-RdaTestShape -Value $Direct -Nothing ($null -eq $Direct -and @($Direct).Count -eq 0)
        $BackText = Get-RdaTestShape -Value $Back -Nothing ($null -eq $Back -and @($Back).Count -eq 0)
        $DirectText | Should -BeExactly ($Is -f $script:ShapeNamespace)
        $BackText | Should -BeExactly $DirectText
    }

    It 'tells apart, in the text of a shape, what the type''s short name and the entries'' text do not' {
        Get-RdaTestShape -Value ([System.Collections.Generic.List[string]]@('a')) | Should -BeExactly 'System.Collections.Generic.List`1[System.String] of 1 (System.String a)'
        Get-RdaTestShape -Value ([System.Collections.Generic.List[object]]@('a')) | Should -BeExactly 'System.Collections.Generic.List`1[System.Object] of 1 (System.String a)'
        Get-RdaTestShape -Value @(@('a', 'b'), 'c') | Should -BeExactly 'System.Object[] of 2 (System.Object[] of 2 (System.String a, System.String b), System.String c)'
        Get-RdaTestShape -Value @('a b', 'c') | Should -BeExactly 'System.Object[] of 2 (System.String a b, System.String c)'
        Get-RdaTestShape -Value @(1, '1') | Should -BeExactly 'System.Object[] of 2 (System.Int32 1, System.String 1)'
    }

    It 'throws the cmdlet''s own failure, as the form with no list does, when the cmdlet failed and the script failed after it too (form <Form>)' -ForEach @(@{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $Plain = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = 'BreaksTheScriptAndFails' } -Form 'none'
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = 'BreaksTheScriptAndFails' } -Form $Form
        $Plain.Thrown.Exception.Message | Should -BeExactly 'stand-in: the cmdlet''s own failure'
        $R.Thrown.Exception.Message | Should -BeExactly $Plain.Thrown.Exception.Message
        $R.Thrown.Exception.GetType().FullName | Should -Be $Plain.Thrown.Exception.GetType().FullName
        $R.Thrown.FullyQualifiedErrorId | Should -Be $Plain.Thrown.FullyQualifiedErrorId
        $R.Out | Should -HaveCount 0
    }

    It 'throws, and says that no answer came back, when the script that runs the command with a list hands back no object: a block that leaves by <Leave> (form <Form>)' -ForEach @(
        foreach ($Leave in 'break', 'continue') { foreach ($Form in 'W', 'E', 'WE') { @{ Leave = $Leave; Form = $Form } } }
    ) {
        # The block is made from text, so it belongs to the runspace that runs it.
        $Block = [scriptblock]::Create(("'written'; {0}; 'not reached'" -f $Leave))
        $R = Invoke-RdaTestCall -CommandName 'ForEach-Object' -P @{ InputObject = 1; Process = $Block } -Form $Form
        $R.Thrown | Should -Not -BeNullOrEmpty
        $R.Thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $R.Thrown.Exception.Message | Should -BeExactly 'The command was run, but no answer came back from it.'
        $R.Out | Should -HaveCount 0

        # The next call with a list answers.
        $Again = Invoke-RdaTestCall -P @{ Mode = 'Two' } -Form $Form
        $Again.Thrown | Should -BeNullOrEmpty
        $Again.Out | Should -Be @('one', 'two')
    }

    It 'hands back, with no list, what a block that the command runs wrote before it left by <Leave>' -ForEach @(@{ Leave = 'break' }, @{ Leave = 'continue' }) {
        $Block = [scriptblock]::Create(("'written'; {0}; 'not reached'" -f $Leave))
        $R = Invoke-RdaTestCall -CommandName 'ForEach-Object' -P @{ InputObject = 1; Process = $Block } -Form 'none'
        $R.Thrown | Should -BeNullOrEmpty
        $R.Out | Should -Be @('written')
    }

    It 'hands back, with no list, what a block wrote before it left by a label that names no loop there, and with a list throws that no answer came back (form <Form>)' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $Block = [scriptblock]::Create("'written'; break nowhere; 'not reached'")
        $R = Invoke-RdaTestCall -CommandName 'ForEach-Object' -P @{ InputObject = 1; Process = $Block } -Form $Form
        if ($Form -eq 'none')
        {
            $R.Thrown | Should -BeNullOrEmpty
            $R.Out | Should -Be @('written')
        }
        else
        {
            $R.Thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
            $R.Thrown.Exception.Message | Should -BeExactly 'The command was run, but no answer came back from it.'
            $R.Out | Should -HaveCount 0
        }
    }

    It 'throws an error of the script that runs the cmdlet with a list, after the cmdlet returned: no empty answer (form <Form>)' -ForEach @(@{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        # With no list there is no such script: the stand-in answers.
        $Plain = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = 'BreaksTheScript' } -Form 'none'
        $Plain.Thrown | Should -BeNullOrEmpty
        $Plain.Out | Should -Be @('a')

        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = 'BreaksTheScript' } -Form $Form
        $R.Thrown | Should -Not -BeNullOrEmpty
        $R.Thrown.Exception.GetBaseException().Message | Should -Be 'stand-in: this value cannot be read'
        $R.Out | Should -HaveCount 0

        # The runspace is not left broken: the next call with a list answers.
        $Again = Invoke-RdaTestCall -P @{ Mode = 'Two' } -Form $Form
        $Again.Thrown | Should -BeNullOrEmpty
        $Again.Out | Should -Be @('one', 'two')
    }
}

Describe 'Invoke-RdaBoundedCommand: what a call leaves in the runspace of the pool that ran it' {

    BeforeAll {
        # A new pool for these tests: its runspace has run nothing yet, so what the look finds there was
        # left by the call before it. (In the form with no list the stand-in that breaks the script
        # writes into the top scope of an older runspace by itself.)
        $State = Get-RdaBoundedCallState
        [System.Threading.Monitor]::Enter($State)
        try { $State.Pools = @{} } finally { [System.Threading.Monitor]::Exit($State) }

        # Read from inside the pool's runspace: its id, the variables of the list script that are in its
        # top scope, and the count of records in its own error list.
        function Get-RdaTestLeft
        {
            $Look = [powershell]::Create()
            try
            {
                $Look.RunspacePool = Get-RdaBoundedCallPool -Command (Get-Command -Name 'Get-RdaTestShaped')
                $null = $Look.AddScript('[pscustomobject]@{ Runspace = [string][runspace]::DefaultRunspace.InstanceId; Variables = [string]((Get-Variable -Name "Rda*" -Scope Global -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object) -join ","); Errors = $Error.Count }')
                return $Look.Invoke()[0]
            }
            finally
            {
                $Look.Dispose()
            }
        }
    }

    It 'leaves no variable of the list script there, and no error record of a call with a list, after <Name>' -ForEach @(
        @{ Name = 'a call with -Warnings that ended well'; Shape = 'Three'; Form = 'W'; Throws = $false; Records = 0 }
        @{ Name = 'a call with -Errors that ended well'; Shape = 'Three'; Form = 'E'; Throws = $false; Records = 0 }
        @{ Name = 'a call with both lists that ended well'; Shape = 'Three'; Form = 'WE'; Throws = $false; Records = 0 }
        @{ Name = 'a call with -Errors whose cmdlet wrote an error and went on'; Shape = 'WritesAnError'; Form = 'E'; Throws = $false; Records = 0 }
        @{ Name = 'a call with -Errors whose cmdlet failed'; Shape = 'Fails'; Form = 'E'; Throws = $true; Records = 0 }
        @{ Name = 'a call with -Warnings whose cmdlet failed'; Shape = 'Fails'; Form = 'W'; Throws = $true; Records = 0 }
        @{ Name = 'a call with -Errors whose script failed after the cmdlet returned'; Shape = 'BreaksTheScript'; Form = 'E'; Throws = $true; Records = 0 }
        @{ Name = 'a call with both lists whose script failed after its cmdlet had failed'; Shape = 'BreaksTheScriptAndFails'; Form = 'WE'; Throws = $true; Records = 0 }
        @{ Name = 'a call with -Errors, then a call with no list that ended well'; Shape = 'Three'; Form = 'none'; Throws = $false; Records = 0 }
        # With no list no script runs: the engine keeps the record of that failed call, and nothing of the call before it.
        @{ Name = 'a call with -Errors, then a call with no list whose cmdlet failed (the engine keeps the one record of that failure)'; Shape = 'Fails'; Form = 'none'; Throws = $true; Records = 1 }
    ) {
        # For the form with no list: a call with a list first, in the same runspace.
        if ($Form -eq 'none') { $null = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = 'Three' } -Form 'E' }
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = $Shape } -Form $Form
        ($null -ne $R.Thrown) | Should -Be $Throws
        $Left = Get-RdaTestLeft
        # The look read the runspace the call ran in.
        $Left.Runspace | Should -BeExactly ([string]$script:ShapedType::RanIn)
        $Left.Variables | Should -BeExactly ''
        $Left.Errors | Should -Be $Records
    }

    It 'leaves no error record there after a call with -Errors that was given up at its limit, once that call has ended' {
        $script:Gate.Reset()
        try { $R = Invoke-RdaTestCall -P @{ Mode = 'WriteThenBlock' } -Form 'E' -Limit 0.5 }
        finally { $script:Gate.Set() }
        Test-RdaBoundedTimeout -Exception $R.Thrown | Should -BeTrue
        # The gate is open, so the call that was given up ends, and its runspace goes back to the pool:
        # the look then gets that runspace, which is the only one this pool has made.
        $Pool = Get-RdaBoundedCallPool -Command (Get-Command -Name 'Get-RdaTestProbe')
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        while ($Pool.GetAvailableRunspaces() -lt $Pool.GetMaxRunspaces() -and [datetime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 50 }
        $Pool.GetAvailableRunspaces() | Should -Be $Pool.GetMaxRunspaces()
        $Left = Get-RdaTestLeft
        $Left.Runspace | Should -BeExactly ([string](Get-Command -Name 'Get-RdaTestProbe').ImplementingType::RanIn)
        $Left.Variables | Should -BeExactly ''
        $Left.Errors | Should -Be 0
    }

    It 'does not read a variable of one of the list script''s names that a command left in the top scope of that runspace (form <Form>)' -ForEach @(@{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $null = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = 'LeavesOld' } -Form 'none'
        (Get-RdaTestLeft).Variables | Should -BeExactly 'RdaErrors,RdaFailure,RdaOutput,RdaWarnings'

        # A call that ends well: its own answer, no old failure thrown, nothing old in the lists.
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ Shape = 'Three' } -Form $Form
        $R.Thrown | Should -BeNullOrEmpty
        $R.Out | Should -Be @('a', 'b', 'c')
        $R.Warnings | Should -HaveCount 0
        $R.Errors | Should -HaveCount 0

        # A call whose cmdlet never starts, so that the engine sets none of the variables: its own
        # failure, nothing old in the lists.
        $R = Invoke-RdaTestCall -CommandName 'Get-RdaTestShaped' -P @{ NoSuchParameter = 1 } -Form $Form
        $R.Thrown.FullyQualifiedErrorId | Should -BeLike 'NamedParameterNotFound*'
        $R.Warnings | Should -HaveCount 0
        $R.Errors | Should -HaveCount 0
    }

    AfterAll {
        # The tests after these get a pool that holds none of those variables.
        $State = Get-RdaBoundedCallState
        [System.Threading.Monitor]::Enter($State)
        try { $State.Pools = @{} } finally { [System.Threading.Monitor]::Exit($State) }
    }
}

Describe 'Invoke-RdaBoundedCommand: a call given up at its limit' {
    It 'hands the time limit over with -Failed: it throws nothing and leaves no error line in a running transcript' {
        $Failed = @{}
        $Transcript = Join-Path $TestDrive ('transcript-{0}.txt' -f [guid]::NewGuid().ToString('N'))
        $script:Gate.Reset()
        $null = Start-Transcript -LiteralPath $Transcript -UseMinimalHeader
        try { $Out = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestProbe' -Parameters @{ Mode = 'Block' } -TimeoutSeconds 0.5 -Failed $Failed }
        finally { $null = Stop-Transcript; $script:Gate.Set() }
        $Out | Should -BeNullOrEmpty
        $Failed['Error'].Exception.Message | Should -BeExactly 'Get-RdaTestProbe did not answer within 0.5 s'
        Test-RdaBoundedTimeout -Exception $Failed['Error'].Exception | Should -BeTrue
        [System.IO.File]::ReadAllText($Transcript) | Should -Not -Match 'TerminatingError'
    }


    It 'is told to stop: a cmdlet that reacts to the request (Start-Sleep) ends at once, not when its sleep is over' {
        $Queue = Get-RdaAbandonedCallQueue -Kind Runspace
        $Thrown = try { Invoke-RdaBoundedCommand -CommandName 'Start-Sleep' -Parameters @{ Seconds = 20 } -TimeoutSeconds 1; $null } catch { $_.Exception }
        $Thrown | Should -BeOfType ([System.TimeoutException])
        $Left = @($Queue.ToArray())[-1]
        $Deadline = [datetime]::UtcNow.AddSeconds(5)
        while ([string]$Left.InvocationStateInfo.State -notin 'Completed', 'Failed', 'Stopped' -and [datetime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 100 }
        [string]$Left.InvocationStateInfo.State | Should -Be 'Stopped'
    }
}

Describe 'Invoke-RdaBoundedCommand: a function that leaves by break or continue outside a loop of its own' {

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
            try { $Back = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = $Leave } -TimeoutSeconds 20 @Extra }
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
function global:Get-RdaTestLeaves { [CmdletBinding()] [OutputType([string])] param([string]$Leave) $Global:RdaTestLeaveCalls++; if ($Global:RdaTestLeaveCalls -ge 10) { throw 'stand-in: called 10 times' }; 'written before'; if ($Leave -eq 'break') { break }; if ($Leave -eq 'continue') { continue }; 'not reached' }
$Global:RdaTestLeaveCalls = 0
$Extra = @{}
if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
$Said = 'no throw'
try { $null = & $Helper -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = $Leave } -TimeoutSeconds 20 @Extra } catch { $Said = [string]$_.Exception.Message }
'after the call: ' + $Said + ' (calls ' + $Global:RdaTestLeaveCalls + ')'
'@).AddArgument($script:CommonFile).AddArgument('Invoke-RdaBoundedCommand').AddArgument($Leave).AddArgument($Form)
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
        foreach ($Round in 1) { try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = 'WroteThenBreak' } -TimeoutSeconds 20 @Extra } catch { $Thrown = $_ } }
        $Thrown.Exception.Message | Should -BeExactly $script:LeaveSaid
        $Extra['Warnings'].Count | Should -Be 1
        $Extra['Errors'].Count | Should -Be 0
    }

    It 'throws an InvalidOperationException, which is not the error of the time limit (a function that leaves by <Leave>)' -ForEach @(@{ Leave = 'break' }, @{ Leave = 'continue' }) {
        $Global:RdaTestLeaveCalls = 0
        $Thrown = $null
        foreach ($Round in 1) { try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = $Leave } -TimeoutSeconds 20 } catch { $Thrown = $_ } }
        $Thrown.Exception.GetType().FullName | Should -BeExactly 'System.InvalidOperationException'
        Test-RdaBoundedTimeout -Exception $Thrown | Should -BeFalse
    }

    It 'lets a function <Name> of its caller, as from a direct call (form <Form>)' -ForEach @(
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
function global:Get-RdaTestEach { [CmdletBinding()] [OutputType([string])] param([string]$What) $Global:RdaTestEachCalls++; if ($Global:RdaTestEachCalls -ge 20) { throw 'stand-in: called 20 times' }; if ($What -eq 'read') { return [string]$foreach.Current }; if ($What -eq 'reset') { if ($Global:RdaTestEachCalls -eq 2) { $foreach.Reset() }; return 'call ' + $Global:RdaTestEachCalls }; if ($What -eq 'underscore') { return [string]$_ }; if ($What -eq 'psitem') { return [string]$PSItem }; if ($What -eq 'switch') { return [string]$switch.Current }; if ($What -eq 'args') { return (@($args) -join ',') }; return (@($input) -join ',') }
$Extra = @{}
if ($Form -in 'W', 'WE') { $Extra['Warnings'] = [System.Collections.Generic.List[object]]::new() }
if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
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
'@).AddArgument($script:CommonFile).AddArgument('Invoke-RdaBoundedCommand').AddArgument($What).AddArgument($Form)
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

    It 'limit: a function that leaves by ''<Leave>'', the label of the caller''s loop, acts on that loop as from a direct call, and nothing is thrown (form <Form>)' -ForEach @(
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
            try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = $Leave } -TimeoutSeconds 20 @Extra }
            catch { $Thrown = $_ }
            $After++
        }
        @($Begun, $After, $Global:RdaTestLeaveCalls) | Should -Be @($DirectBegun, $DirectAfter, $DirectCalls)
        $Thrown | Should -BeNullOrEmpty
    }

    It 'hands back the answer of a function that uses break and continue in its own loops and switch (form <Form>)' -ForEach @(@{ Form = 'none' }, @{ Form = 'W' }, @{ Form = 'E' }, @{ Form = 'WE' }) {
        $Extra = Get-RdaTestLeaveForm -Form $Form
        $Global:RdaTestLeaveCalls = 0
        $Back = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestLeaves' -Parameters @{ Leave = 'OwnLoop' } -TimeoutSeconds 20 @Extra
        @($Back) | Should -Be @('item 1', 'item 2', 'switch', 'done')
        $Global:RdaTestLeaveCalls | Should -Be 1
    }
}

Describe 'Invoke-RdaBoundedCommand: exit, a label that names no loop and a warning on the host, each in a process of its own' {

    BeforeAll {
        # Runs the script text as a file (or, with -AsCommandText, as the text of pwsh -Command) in a new PowerShell process,
        # with this session's environment, and hands back the lines it wrote and its exit code. A process that runs past
        # 60 s is ended, and the test fails.
        function Invoke-RdaTestProcess
        {
            param([string]$Text, [string]$Inner = '', [string]$Lib = '', [switch]$AsCommandText)
            $Folder = Join-Path $TestDrive ('cell-{0}' -f [guid]::NewGuid().ToString('N'))
            $null = New-Item -Path $Folder -ItemType Directory
            if ($Inner) { Set-Content -LiteralPath (Join-Path $Folder 'inner.ps1') -Value $Inner }
            if ($Lib) { Set-Content -LiteralPath (Join-Path $Folder 'lib.ps1') -Value $Lib }
            $File = Join-Path $Folder 'outer.ps1'
            Set-Content -LiteralPath $File -Value $Text
            $Start = [System.Diagnostics.ProcessStartInfo]::new([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
            # -AsCommandText: the text is given to pwsh -Command, so that no script file runs.
            $How = if ($AsCommandText) { @('-Command', $Text) } else { @('-File', $File) }
            foreach ($Argument in @('-NoLogo', '-NoProfile', '-NonInteractive') + $How) { $Start.ArgumentList.Add($Argument) }
            $Start.UseShellExecute = $false
            $Start.RedirectStandardOutput = $true
            $Process = [System.Diagnostics.Process]::Start($Start)
            try
            {
                $Read = $Process.StandardOutput.ReadToEndAsync()
                $Ended = $Process.WaitForExit(60000)
                if (-not $Ended) { $Process.Kill() }
                $Ended | Should -BeTrue
                # A host that has no terminal to read can still colour a warning: the colour codes are taken out.
                $Text = $Read.Result -creplace "\x1b\[[0-9;]*[A-Za-z]", ''
                [pscustomobject]@{ Lines = @($Text -split '\r?\n' | Where-Object { $_ }); Code = $Process.ExitCode }
            }
            finally
            {
                $Process.Dispose()
            }
        }
        # The first lines of each outer file: the product file, and a function that leaves by exit or by a label that
        # names no loop.
        $Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
        $script:CellHead = (". '{0}'`n" -f $Common.Replace("'", "''")) + @'
function global:Get-RdaTestGone { [CmdletBinding()] [OutputType([string])] param([string]$Leave) 'written before'; if ($Leave -eq 'exit') { exit 7 }; break nowhere }
'@
    }

    It 'shows a cmdlet''s warning on the host when no -Warnings list is given, and lists it without showing it when one is' {
        $R = Invoke-RdaTestProcess -Text ($script:CellHead + @'
foreach ($Form in 'none', 'W', 'E', 'WE')
{
    $W = [System.Collections.Generic.List[object]]::new()
    $Extra = @{}
    if ($Form -in 'W', 'WE') { $Extra['Warnings'] = $W }
    if ($Form -in 'E', 'WE') { $Extra['Errors'] = [System.Collections.Generic.List[object]]::new() }
    'form ' + $Form + ': before the call'
    $null = Invoke-RdaBoundedCommand -CommandName 'Write-Warning' -Parameters @{ Message = 'stand-in text' } -TimeoutSeconds 20 @Extra
    'form ' + $Form + ': listed ' + $W.Count
}
'@)
        $R.Lines | Should -Be @(
            'form none: before the call', 'WARNING: stand-in text', 'form none: listed 0'
            'form W: before the call', 'form W: listed 1'
            'form E: before the call', 'WARNING: stand-in text', 'form E: listed 0'
            'form WE: before the call', 'form WE: listed 1'
        )
        $R.Code | Should -Be 0
    }

    It 'shows a cmdlet''s warning on the host and lists it too when a -Warnings list is given and the caller''s own -WarningAction Continue is in -Parameters' {
        $R = Invoke-RdaTestProcess -Text ($script:CellHead + @'
$W = [System.Collections.Generic.List[object]]::new()
'before the call'
$null = Invoke-RdaBoundedCommand -CommandName 'Write-Warning' -Parameters @{ Message = 'stand-in text'; WarningAction = 'Continue' } -TimeoutSeconds 20 -Warnings $W
'listed ' + $W.Count
'@)
        $R.Lines | Should -Be @('before the call', 'WARNING: stand-in text', 'listed 1')
        $R.Code | Should -Be 0
    }

    It 'ends the innermost script file that is running, here the one that holds the call, and the script that ran that file goes on, when a function passed in calls exit' {
        $Inner = @'
try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestGone' -Parameters @{ Leave = 'exit' } -TimeoutSeconds 20 } finally { 'inner: its finally ran' }
'inner: the line after the call'
'@
        $R = Invoke-RdaTestProcess -Inner $Inner -Text ($script:CellHead + @'
'outer: before the inner file'
& (Join-Path $PSScriptRoot 'inner.ps1')
'outer: after the inner file, LASTEXITCODE ' + $LASTEXITCODE
'@)
        $R.Lines | Should -Be @('outer: before the inner file', 'inner: its finally ran', 'outer: after the inner file, LASTEXITCODE 7')
        $R.Code | Should -Be 0
    }

    It 'ends the file that called a function of a dot-sourced file, not that file, when the function calls the helper and the function passed in calls exit' {
        # lib.ps1 holds the function that calls the helper; inner.ps1 dot-sources lib.ps1 and calls that function.
        $Lib = @'
function Invoke-RdaTestLib { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestGone' -Parameters @{ Leave = 'exit' } -TimeoutSeconds 20; 'lib: the line after the call' }
'@
        $Inner = @'
. (Join-Path $PSScriptRoot 'lib.ps1')
try { Invoke-RdaTestLib } finally { 'inner: its finally ran' }
'inner: the line after the call'
'@
        $R = Invoke-RdaTestProcess -Lib $Lib -Inner $Inner -Text ($script:CellHead + @'
'outer: before the inner file'
& (Join-Path $PSScriptRoot 'inner.ps1')
'outer: after the inner file, LASTEXITCODE ' + $LASTEXITCODE
'@)
        $R.Lines | Should -Be @('outer: before the inner file', 'inner: its finally ran', 'outer: after the inner file, LASTEXITCODE 7')
        $R.Code | Should -Be 0
    }

    It 'ends pwsh, with that exit code, when a function passed in calls exit and no script file runs (the text of pwsh -Command)' {
        $R = Invoke-RdaTestProcess -AsCommandText -Text ($script:CellHead + @'
'command text: before the call'
try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestGone' -Parameters @{ Leave = 'exit' } -TimeoutSeconds 20 } finally { 'command text: its finally ran' }
'command text: the line after the call'
'@)
        $R.Lines | Should -Be @('command text: before the call', 'command text: its finally ran')
        $R.Code | Should -Be 7
    }

    It 'ends the running script at the call, quietly, with exit code 0 from pwsh -File, when a function passed in leaves by a label that names no loop' {
        $R = Invoke-RdaTestProcess -Text ($script:CellHead + @'
'outer: before the loop'
foreach ($Pass in 1..2) { try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestGone' -Parameters @{ Leave = 'label' } -TimeoutSeconds 20 } finally { 'outer: the finally of pass ' + $Pass } }
'outer: after the loop'
'@)
        $R.Lines | Should -Be @('outer: before the loop', 'outer: the finally of pass 1')
        $R.Code | Should -Be 0
    }

    It 'throws that no answer came back when a block that a cmdlet ran with a list called exit: the script goes on, and the process ends with that exit code' {
        $R = Invoke-RdaTestProcess -Text ($script:CellHead + @'
$E = [System.Collections.Generic.List[object]]::new()
try { $null = Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ InputObject = 1; Process = [scriptblock]::Create("'written before'; exit 7") } -TimeoutSeconds 20 -Errors $E; 'outer: no throw' } catch { 'outer: thrown: ' + $_.Exception.Message }
'outer: the last line'
'@)
        $R.Lines | Should -Be @('outer: thrown: The command was run, but no answer came back from it.', 'outer: the last line')
        $R.Code | Should -Be 7
    }

    It 'ends the process with the exit code of a block that a cmdlet ran and that called exit, when the script ends with <End>' -ForEach @(
        @{ End = 'no exit of its own'; Tail = ''; Code = 7 }
        @{ End = 'its own exit 3'; Tail = 'exit 3'; Code = 3 }
    ) {
        $R = Invoke-RdaTestProcess -Text ($script:CellHead + @'
$R = Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ InputObject = 1; Process = [scriptblock]::Create("'written before'; exit 7") } -TimeoutSeconds 20
'outer: handed back ' + $R
'outer: the last line'
'@ + "`n" + $Tail)
        $R.Lines | Should -Be @('outer: handed back written before', 'outer: the last line')
        $R.Code | Should -Be $Code
    }
}

Describe 'Invoke-RdaBoundedCommand: which commands are bounded' {

    It 'bounds an alias of a cmdlet like the cmdlet itself' {
        Set-Alias -Name 'Get-RdaTestAliased' -Value 'Get-RdaTestProbe' -Scope Local
        $script:Gate.Reset()
        try
        {
            $Thrown = try { Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestAliased' -Parameters @{ Mode = 'Block' } -TimeoutSeconds 1; $null } catch { $_.Exception }
        }
        finally
        {
            $script:Gate.Set()
            Remove-Item -Path 'Alias:\Get-RdaTestAliased' -ErrorAction SilentlyContinue
        }
        $Thrown | Should -BeOfType ([System.TimeoutException])
        Test-RdaBoundedTimeout -Exception $Thrown | Should -BeTrue
    }

    It 'does not bound a function: it runs in the caller''s runspace and answers when it is done, however long that takes' {
        function Get-RdaTestSlowFn { Start-Sleep -Seconds 2; 'late answer' }
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Answer = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestSlowFn' -TimeoutSeconds 0.5
        $Clock.Stop()
        $Answer | Should -Be 'late answer'
        $Clock.Elapsed.TotalSeconds | Should -BeGreaterThan 1.9
    }

    It 'does not bound a script file: it runs in the caller''s runspace and answers when it is done' {
        $File = Join-Path $TestDrive 'slow-file.ps1'
        Set-Content -LiteralPath $File -Value "[System.Threading.Thread]::Sleep(1500); 'late answer of the file, runspace ' + [runspace]::DefaultRunspace.Id"
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Answer = Invoke-RdaBoundedCommand -CommandName $File -TimeoutSeconds 0.3
        $Clock.Stop()
        $Answer | Should -Be ('late answer of the file, runspace ' + [runspace]::DefaultRunspace.Id)
        $Clock.Elapsed.TotalSeconds | Should -BeGreaterThan 1.4
    }

    It 'does not bound a program: it answers when it is done, and its exit code is the caller''s to read' -Skip:([bool]$IsWindows) {
        $Program = Join-Path $TestDrive 'slow-program'
        [System.IO.File]::WriteAllText($Program, "#!/bin/sh`nsleep 1.5`necho 'late answer of the program'`nexit 3`n")
        $null = & chmod +x $Program
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        $Answer = Invoke-RdaBoundedCommand -CommandName $Program -TimeoutSeconds 0.3
        $Code = $LASTEXITCODE
        $Clock.Stop()
        $Answer | Should -Be 'late answer of the program'
        $Code | Should -Be 3
        $Clock.Elapsed.TotalSeconds | Should -BeGreaterThan 1.4
    }

    It 'throws, and says that no answer came back, when a script file leaves by a plain break' {
        $File = Join-Path $TestDrive 'leaves.ps1'
        Set-Content -LiteralPath $File -Value "'written before'; break; 'not reached'"
        $Thrown = $null
        $Back = 'not set'
        foreach ($Round in 1) { try { $Back = Invoke-RdaBoundedCommand -CommandName $File -TimeoutSeconds 20 } catch { $Thrown = $_ } }
        $Thrown.Exception | Should -BeOfType ([System.InvalidOperationException])
        $Thrown.Exception.Message | Should -BeExactly 'The command was run, but no answer came back from it.'
        $Back | Should -BeExactly 'not set'
    }

    It 'shows the helper''s variables to a script function and to a script file, and not to a function of a module' {
        $Look = "'command name [' + [string]`$CommandName + '], limit [' + [string]`$TimeoutSeconds + ']'"
        Set-Item -Path 'Function:\Get-RdaTestSeesScript' -Value ([scriptblock]::Create('[CmdletBinding()] [OutputType([string])] param() ' + $Look))
        $Module = New-Module -Name 'RdaTestSeesModule' -ScriptBlock ([scriptblock]::Create('function Get-RdaTestSeesModule { [CmdletBinding()] [OutputType([string])] param() ' + $Look + ' }; Export-ModuleMember -Function Get-RdaTestSeesModule')) | Import-Module -PassThru
        $File = Join-Path $TestDrive 'sees.ps1'
        Set-Content -LiteralPath $File -Value $Look
        try
        {
            Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestSeesScript' -TimeoutSeconds 20 | Should -BeExactly 'command name [Get-RdaTestSeesScript], limit [20]'
            Invoke-RdaBoundedCommand -CommandName $File -TimeoutSeconds 20 | Should -BeExactly ('command name [' + $File + '], limit [20]')
            Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestSeesModule' -TimeoutSeconds 20 | Should -BeExactly 'command name [], limit []'
        }
        finally
        {
            Remove-Module -ModuleInfo $Module -Force -ErrorAction SilentlyContinue
        }
    }

    It 'keeps the culture a runspace started with and does not follow a later caller: in a pool that imports no module, opened under fr-FR and first called under de-DE, a later call from en-US reads de-DE' {
        # A new pool, opened under fr-FR by a caller that makes no call; the first call then comes under de-DE.
        $State = Get-RdaBoundedCallState
        [System.Threading.Monitor]::Enter($State)
        try { $State.Pools = @{} } finally { [System.Threading.Monitor]::Exit($State) }
        $Read = [scriptblock]::Create("[cultureinfo]::CurrentCulture.Name + ', 1.5 prints ' + (1.5).ToString()")
        $Saved = [cultureinfo]::CurrentCulture
        try
        {
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('fr-FR')
            $null = Get-RdaBoundedCallPool -Command (Get-Command -Name 'ForEach-Object')
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('de-DE')
            $First = Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ InputObject = 1; Process = $Read } -TimeoutSeconds 20
            [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('en-US')
            $Later = Invoke-RdaBoundedCommand -CommandName 'ForEach-Object' -Parameters @{ InputObject = 1; Process = $Read } -TimeoutSeconds 20
        }
        finally
        {
            [cultureinfo]::CurrentCulture = $Saved
            # The next test gets a pool of its own.
            [System.Threading.Monitor]::Enter($State)
            try { $State.Pools = @{} } finally { [System.Threading.Monitor]::Exit($State) }
        }
        $First | Should -BeExactly 'de-DE, 1.5 prints 1,5'
        $Later | Should -BeExactly 'de-DE, 1.5 prints 1,5'
    }
}

Describe 'Invoke-RdaBoundedCommand: a stop request during the wait' {

    It 'is read within a slice of the wait (0.2 s), and puts the call on the list of calls given up' {
        $script:Gate.Reset()
        $script:Entered.Reset()
        $Queue = Get-RdaAbandonedCallQueue -Kind Runspace
        $QueueBefore = $Queue.Count
        # The count goes back to 0 when a call finds it at 8 (the pools are replaced), so it starts at 0 here.
        $State = Get-RdaBoundedCallState
        [System.Threading.Monitor]::Enter($State)
        try { $State.Abandoned = 0 } finally { [System.Threading.Monitor]::Exit($State) }
        $AbandonedBefore = 0
        $Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
        $Ps = [powershell]::Create()
        try
        {
            # The caller runs in a runspace of its own, with the same compiled cmdlet.
            $null = $Ps.AddScript('param($C, $Dll) . $C; Import-Module $Dll; Invoke-RdaBoundedCommand -CommandName "Get-RdaTestProbe" -Parameters @{ Mode = "Block"; HoldMs = 8000 } -TimeoutSeconds 60').AddArgument($Common).AddArgument($script:Dll)
            $null = $Ps.BeginInvoke()
            # Until the cmdlet has started in the other runspace: the caller's wait began just before.
            $script:Entered.Wait(20000) | Should -BeTrue
            # Half a second into the wait. With slices of 0.2 s the request is read within
            # 0.2 s; with slices of 2 s it would be read 1.5 s later, and with one long wait
            # when the call ends (8 s here).
            [System.Threading.Thread]::Sleep(500)
            [string]$Ps.InvocationStateInfo.State | Should -Be 'Running'
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            $Ps.Stop()
            $Clock.Stop()
            $Clock.Elapsed.TotalSeconds | Should -BeLessThan 1
            [string]$Ps.InvocationStateInfo.State | Should -Be 'Stopped'
            $Queue.Count | Should -Be ($QueueBefore + 1)
            (Get-RdaBoundedCallState).Abandoned | Should -Be ($AbandonedBefore + 1)
        }
        finally
        {
            $script:Gate.Set()
            $Ps.Dispose()
        }
        # The call left on the list ends by itself once its cmdlet returns.
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        $Last = @($Queue.ToArray())[-1]
        while ([string]$Last.InvocationStateInfo.State -notin 'Completed', 'Failed', 'Stopped' -and [datetime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 100 }
        [string]$Last.InvocationStateInfo.State | Should -BeIn @('Completed', 'Failed', 'Stopped')
    }
}

Describe 'Invoke-RdaBoundedCommand: a caller ended in the instant after the start of the call' {

    It 'puts the call on the list of calls given up when its caller is ended at the line after the start' {
        $script:Gate.Reset()
        $script:Entered.Reset()
        $Queue = Get-RdaAbandonedCallQueue -Kind Runspace
        $QueueBefore = $Queue.Count
        # The count goes back to 0 when a call finds it at 8 (the pools are replaced), so it starts at 0 here.
        $State = Get-RdaBoundedCallState
        [System.Threading.Monitor]::Enter($State)
        try { $State.Abandoned = 0 } finally { [System.Threading.Monitor]::Exit($State) }
        $Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
        # The line that starts the call, and the first line after it that starts the clock of the wait.
        $Lines = @(Get-Content -LiteralPath $Common)
        $Start = @(0..($Lines.Count - 1) | Where-Object { $Lines[$_].Contains('$Handle = $Shell.BeginInvoke()') })
        $Start | Should -HaveCount 1
        $Next = @(($Start[0] + 1)..($Lines.Count - 1) | Where-Object { $Lines[$_].Trim() -ceq '$Clock = [System.Diagnostics.Stopwatch]::StartNew()' })[0]
        $Next | Should -Not -BeNullOrEmpty
        # Only comment lines may stand between the two.
        $Between = if ($Next -gt $Start[0] + 1) { @($Lines[($Start[0] + 1)..($Next - 1)]) } else { @() }
        @($Between | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') }) | Should -HaveCount 0
        $Ps = [powershell]::Create()
        try
        {
            # The caller runs in a runspace of its own, with the same compiled cmdlet. A line
            # breakpoint at the line after the start stops it there, and the handler of the
            # debugger's stop answers Stop, as a user who quits the debugger there does: the
            # script ends there, by an exception that no catch takes (TerminateException).
            $Script = 'param($C, $Dll, $Line) . $C; Import-Module $Dll; [runspace]::DefaultRunspace.Debugger.add_DebuggerStop({ param($Sender, $Stop) $Stop.ResumeAction = [System.Management.Automation.DebuggerResumeAction]::Stop }); $null = Set-PSBreakpoint -Script $C -Line $Line; Invoke-RdaBoundedCommand -CommandName "Get-RdaTestProbe" -Parameters @{ Mode = "Block"; HoldMs = 8000 } -TimeoutSeconds 60; "went on"'
            $null = $Ps.AddScript($Script).AddArgument($Common).AddArgument($script:Dll).AddArgument($Next + 1)
            $Running = $Ps.BeginInvoke()
            # The caller ends at once; the call it started does not (it blocks until the gate opens).
            $Running.AsyncWaitHandle.WaitOne(20000) | Should -BeTrue
            $Said = try { @($Ps.EndInvoke($Running) | ForEach-Object { [string]$_ }) } catch { @() }
            $Said | Should -Not -Contain 'went on' -Because 'the caller is ended at the breakpoint'
            $script:Entered.Wait(10000) | Should -BeTrue -Because 'the call was started'
            $Queue.Count | Should -Be ($QueueBefore + 1)
            (Get-RdaBoundedCallState).Abandoned | Should -Be 1
        }
        finally
        {
            $script:Gate.Set()
            $Ps.Dispose()
        }
        # The call left on the list ends by itself once its cmdlet returns.
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        $Last = @($Queue.ToArray())[-1]
        while ([string]$Last.InvocationStateInfo.State -notin 'Completed', 'Failed', 'Stopped' -and [datetime]::UtcNow -lt $Deadline) { Start-Sleep -Milliseconds 100 }
        [string]$Last.InvocationStateInfo.State | Should -BeIn @('Completed', 'Failed', 'Stopped')
    }
}

Describe 'Invoke-RdaBoundedCommand: a caller held past the limit before it could wait' {

    It 'takes a call that has ended as its answer, and does not give it up' {
        $Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
        # The test of the helper's wait loop, after the call has started and the clock with
        # it. A line breakpoint there holds the caller for 0.6 s, as a busy host would, with
        # a limit of 0.3 s: the limit has passed before the first slice, and the call
        # (which answers at once) has ended.
        $Line = @(Select-String -LiteralPath $Common -SimpleMatch -CaseSensitive 'while (-not $Ended -and $Clock.Elapsed.TotalSeconds -lt $TimeoutSeconds)')
        $Line | Should -HaveCount 1
        # The list of calls given up, not the count: the count goes back to 0 when the pools are replaced.
        $Queue = Get-RdaAbandonedCallQueue -Kind Runspace
        $QueueBefore = $Queue.Count
        $Held = Set-PSBreakpoint -Script $Common -Line $Line[0].LineNumber -Action { [System.Threading.Thread]::Sleep(600) }
        try
        {
            $Answer = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestProbe' -Parameters @{ Mode = 'Two' } -TimeoutSeconds 0.3
        }
        finally
        {
            Remove-PSBreakpoint -Breakpoint $Held
        }
        $Answer | Should -Be @('one', 'two')
        $Queue.Count | Should -Be $QueueBefore
    }
}

Describe 'Get-RdaAbandonedCallQueue' {

    It 'makes the list under the lock that guards it: a first call waits while another runspace holds the lock' {
        $Key = [string]::Intern('Rda.Abandoned.Runspace')
        $Saved = [AppDomain]::CurrentDomain.GetData($Key)
        [AppDomain]::CurrentDomain.SetData($Key, $null)
        $Release = [System.Threading.ManualResetEventSlim]::new($false)
        $Held = [System.Threading.ManualResetEventSlim]::new($false)
        $Holder = [powershell]::Create()
        $Asker = [powershell]::Create()
        try
        {
            $null = $Holder.AddScript('param($K, $Held, $Release) [System.Threading.Monitor]::Enter($K); try { $Held.Set(); $Release.Wait(20000) } finally { [System.Threading.Monitor]::Exit($K) }').AddArgument($Key).AddArgument($Held).AddArgument($Release)
            $HolderHandle = $Holder.BeginInvoke()
            $Held.Wait(10000) | Should -BeTrue
            $Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
            $null = $Asker.AddScript('param($C) . $C; $Q = Get-RdaAbandonedCallQueue -Kind Runspace; $Q.GetType().Name').AddArgument($Common)
            $AskerHandle = $Asker.BeginInvoke()
            # Held: the first call must still be waiting.
            $AskerHandle.AsyncWaitHandle.WaitOne(1500) | Should -BeFalse
            $Release.Set()
            $AskerHandle.AsyncWaitHandle.WaitOne(10000) | Should -BeTrue
            @($Asker.EndInvoke($AskerHandle))[0] | Should -Be 'ConcurrentQueue`1'
            $null = $Holder.EndInvoke($HolderHandle)
        }
        finally
        {
            $Release.Set()
            $Holder.Dispose()
            $Asker.Dispose()
            [AppDomain]::CurrentDomain.SetData($Key, $Saved)
        }
    }

    It 'gives every runspace the same list' {
        $Common = Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1'
        $Lists = @(1..4 | ForEach-Object -ThrottleLimit 4 -Parallel {
                . $using:Common
                Get-RdaAbandonedCallQueue -Kind Runspace
            })
        $Lists | Should -HaveCount 4
        foreach ($List in $Lists) { [object]::ReferenceEquals($List, (Get-RdaAbandonedCallQueue -Kind Runspace)) | Should -BeTrue }
    }
}

Describe 'The pool of a bounded call' {

    It 'holds up to 16 runspaces' {
        $null = Invoke-RdaBoundedCommand -CommandName 'Get-Random' -Parameters @{ Minimum = 1; Maximum = 2 } -TimeoutSeconds 30
        (Get-RdaBoundedCallState).Pools['Microsoft.PowerShell.Utility'].GetMaxRunspaces() | Should -Be 16
    }
}

Describe 'Get-RdaExceptionChain' {

    It 'reads inner exceptions, each inner exception of an AggregateException, and the exception of an error record' {
        $Socket = [System.Net.Sockets.SocketException]::new(10061)
        $Plain = [System.Exception]::new('plain')
        $Nested = [System.Exception]::new('outer', [System.Exception]::new('middle', $Socket))
        (Get-RdaExceptionChain -Exception $Nested).Count | Should -Be 3
        $Aggregate = [System.AggregateException]::new($Plain, $Socket)
        $Chain = Get-RdaExceptionChain -Exception $Aggregate
        $Chain.Contains($Socket) | Should -BeTrue
        $Chain.Contains($Plain) | Should -BeTrue
        $Record = [System.Management.Automation.ErrorRecord]::new($Socket, 'id', 'NotSpecified', $null)
        $Wrapper = [System.Management.Automation.RuntimeException]::new('wrapper', $null, $Record)
        $Chain = Get-RdaExceptionChain -Exception $Wrapper
        $Chain.Contains($Socket) | Should -BeTrue
    }

    It 'reads an error record given to it as the exception the record holds' {
        $Socket = [System.Net.Sockets.SocketException]::new(10061)
        $Outer = [System.Exception]::new('outer', $Socket)
        $Record = [System.Management.Automation.ErrorRecord]::new($Outer, 'id', 'NotSpecified', $null)
        $Chain = Get-RdaExceptionChain -Exception $Record
        $Chain.Count | Should -Be 2
        [object]::ReferenceEquals($Chain[0], $Outer) | Should -BeTrue
        $Chain.Contains($Socket) | Should -BeTrue
    }

    It 'stops at 20 exceptions, and reads an exception that holds itself once' {
        $Deep = [System.Exception]::new('level 30')
        foreach ($Level in 29..1) { $Deep = [System.Exception]::new('level ' + $Level, $Deep) }
        (Get-RdaExceptionChain -Exception $Deep).Count | Should -Be 20
        $Aggregate = [System.AggregateException]::new([System.Exception]::new('one'))
        (Get-RdaExceptionChain -Exception $Aggregate).Count | Should -BeLessOrEqual 3
    }
}

Describe 'Test-RdaBoundedTimeout' {

    It 'is true for the helper''s own time limit, given as the exception, as an error record, and inside another exception' {
        $Limit = [System.TimeoutException]::new('Get-RdaTestProbe did not answer within 2 s')
        $Limit.Data['RdaBoundedTimeout'] = $true
        $Record = [System.Management.Automation.ErrorRecord]::new($Limit, 'id', 'OperationTimeout', $null)
        Test-RdaBoundedTimeout -Exception $Limit | Should -BeTrue
        Test-RdaBoundedTimeout -Exception $Record | Should -BeTrue
        Test-RdaBoundedTimeout -Exception ([System.Management.Automation.ErrorRecord]::new([System.Exception]::new('outer', $Limit), 'id', 'NotSpecified', $null)) | Should -BeTrue
    }

    It 'is false for another timeout, given as the exception or as an error record, and for no exception' {
        $Other = [System.TimeoutException]::new('another timeout')
        Test-RdaBoundedTimeout -Exception $Other | Should -BeFalse
        Test-RdaBoundedTimeout -Exception ([System.Management.Automation.ErrorRecord]::new($Other, 'id', 'OperationTimeout', $null)) | Should -BeFalse
        Test-RdaBoundedTimeout -Exception $null | Should -BeFalse
    }
}

Describe 'Invoke-RdaBoundedCommand: the -Errors list when the call fails' {

    BeforeAll {
        function global:Get-RdaTestNested { [CmdletBinding()] param() Get-RdaTestThrower }
        function global:Get-RdaTestThrower { [CmdletBinding()] param() throw 'stand-in: thrown by a function it calls' }
        function global:Get-RdaTestStopInside { [CmdletBinding()] param() Write-Error 'stand-in: written with stop' -ErrorAction Stop }
    }

    AfterAll {
        Remove-Item -Path 'Function:\Get-RdaTestNested', 'Function:\Get-RdaTestThrower', 'Function:\Get-RdaTestStopInside' -ErrorAction SilentlyContinue
    }

    It 'holds only the non-terminating errors written before the failure: <Name>, form <Form>' -ForEach @(
        foreach ($Form in 'E', 'WE')
        {
            @{ Name = 'a script block that throws, run by a cmdlet'; C = 'ForEach-Object'; P = @{ InputObject = 1; Process = { throw 'stand-in: thrown in a block' } }; Listed = 0; Form = $Form }
            @{ Name = 'a script block that writes an error, then throws'; C = 'ForEach-Object'; P = @{ InputObject = 1; Process = { Write-Error 'stand-in: written' -ErrorAction Continue; throw 'stand-in: thrown after' } }; Listed = 1; Form = $Form }
            @{ Name = 'a cmdlet with -ErrorAction Stop in a script block'; C = 'ForEach-Object'; P = @{ InputObject = 1; Process = { Get-Item -LiteralPath '/nonexistent-rda-test' -ErrorAction Stop } }; Listed = 0; Form = $Form }
            @{ Name = 'a script block that throws, run by Invoke-Command'; C = 'Invoke-Command'; P = @{ ScriptBlock = { throw 'stand-in: thrown in a command' } }; Listed = 0; Form = $Form }
            @{ Name = 'a function that calls a function that throws'; C = 'Get-RdaTestNested'; P = @{}; Listed = 0; Form = $Form }
            @{ Name = 'a function that writes an error with -ErrorAction Stop'; C = 'Get-RdaTestStopInside'; P = @{}; Listed = 0; Form = $Form }
        }
    ) {
        $R = Invoke-RdaTestCall -CommandName $C -P $P -Form $Form
        $R.Thrown | Should -Not -BeNullOrEmpty
        $R.Errors.Count | Should -Be $Listed
        # What is listed is what was written before the failure, and nothing of the failure itself.
        foreach ($Entry in $R.Errors) { [string]$Entry.Exception.Message | Should -Be 'stand-in: written' }
    }
}
