# Requires -Modules Pester
# =============================================================================
# ProxySignInWholeRun.Tests.ps1
#
# A whole run behind a proxy that refuses each request: no file the run wrote and
# no line it printed holds the user or the password of the proxy's address.
#
# WHY THIS TEST EXISTS
# --------------------
# PowerShell itself writes the text of an error that leaves a cmdlet into a running
# transcript, also when the script catches it ("PS>TerminatingError(): ..."). So a
# test of the lines the tool writes cannot show that a transcript is clean. The Az
# stand-ins here are compiled cmdlets, as the real ones are: they run where a real
# call runs, with its time limit, and their error is the one .NET gives.
#
# Every user, password, address and id here is made up. No Azure, no sign-in. Run with:
#   Invoke-Pester ./Tests/ProxySignInWholeRun.Tests.ps1 -Output Detailed
# =============================================================================

# On Windows a run writes under C:\InventoryReports, not under this test's folder.
BeforeDiscovery { $script:Cases = @(
        @{ Name = 'a direct run whose resource list is refused'; Entry = 'DirectOne'; Cut = 'graph'; Flags = ''; Exit = 1 }
        @{ Name = 'a masked direct run whose resource list is refused'; Entry = 'DirectOne'; Cut = 'graph'; Flags = 'Obfuscate'; Exit = 1 }
        @{ Name = 'a direct run whose later calls are refused'; Entry = 'DirectOne'; Cut = 'later'; Flags = ''; Exit = 5 }
        @{ Name = 'a direct run with -Debug whose later calls are refused'; Entry = 'DirectOne'; Cut = 'later'; Flags = 'Debug'; Exit = 5 }
        @{ Name = 'a masked direct run whose later calls are refused'; Entry = 'DirectOne'; Cut = 'later'; Flags = 'Obfuscate'; Exit = 5 }
        @{ Name = 'a run of all subscriptions whose resource list is refused'; Entry = 'Wrapper'; Cut = 'graph'; Flags = ''; Exit = 2 }
        @{ Name = 'a masked run of all subscriptions whose resource list is refused'; Entry = 'Wrapper'; Cut = 'graph'; Flags = 'Obfuscate'; Exit = 2 }
        @{ Name = 'a run of all subscriptions whose later calls are refused'; Entry = 'Wrapper'; Cut = 'later'; Flags = ''; Exit = 5 }
    ) }

BeforeAll {
    . (Join-Path $PSScriptRoot 'Helpers/EntryScriptRun.ps1')
    # Compiled Invoke-AzRestMethod and Get-AzSubscription: the answers are those of the
    # helper's own stand-ins, read once for each kind of request; a request of a kind in
    # RDA_TEST_CUT ends as a request that the proxy refused.
    $Source = @'
using System; using System.Collections.Generic; using System.Management.Automation; using System.Text.RegularExpressions;
namespace RdaTestRefusingProxy
{
    public static class Say
    {
        public static readonly List<string[]> Answers = new List<string[]>();
        public static int Refused;
        public static bool Cut(string kind) { return ("," + Environment.GetEnvironmentVariable("RDA_TEST_CUT") + ",").Contains("," + kind + ","); }
        public static ErrorRecord Refusal()
        {
            System.Threading.Interlocked.Increment(ref Refused);
            string text = "The proxy tunnel request to proxy 'http://made-user:q1%40x7made@proxy.example.test:8080/' failed with status code '407'.\"";
            return new ErrorRecord(new System.Net.Http.HttpRequestException(text, new InvalidOperationException(text), System.Net.HttpStatusCode.ProxyAuthenticationRequired), "Refused", ErrorCategory.ConnectionError, null);
        }
        public static PSObject Answer(string target, string payload)
        {
            string kind = target.Contains("ResourceGraph") ? "graph" : (target.Contains("loganalytics") || target.Contains("diagnosticSettings") ? "later" : "checks");
            if (Cut(kind)) { return null; }
            Match one = Regex.Match(target + " " + payload, "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}");
            string status = "404", body = "{\"error\":{\"code\":\"NotFound\",\"message\":\"no stand-in for this path\",\"details\":[]}}";
            foreach (string[] a in Answers) { if (Regex.IsMatch(target, a[0]) && Regex.IsMatch(payload, a[1])) { status = "200"; body = a[2].Replace("SUBSCRIPTION", one.Value); break; } }
            PSObject r = new PSObject();
            r.Properties.Add(new PSNoteProperty("StatusCode", int.Parse(status)));
            r.Properties.Add(new PSNoteProperty("Content", body));
            r.Properties.Add(new PSNoteProperty("Headers", new System.Collections.Hashtable()));
            return r;
        }
    }
    [Cmdlet("Invoke", "AzRestMethod")] public class Rest : PSCmdlet
    {
        [Parameter] public string Method { get; set; }
        [Parameter] public string Path { get; set; }
        [Parameter] public string Payload { get; set; }
        [Parameter] public string Uri { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { PSObject r = Say.Answer(Path + Uri, Payload + ""); if (r == null) { ThrowTerminatingError(Say.Refusal()); } WriteObject(r); }
    }
    [Cmdlet("Get", "AzComputeResourceSku")] public class Sku : PSCmdlet
    {
        [Parameter] public string Location { get; set; }
        [Parameter] public object DefaultProfile { get; set; }
        protected override void ProcessRecord() { if (Say.Cut("later")) { WriteError(Say.Refusal()); } }
    }
}
'@
    $script:Tool = New-RdaEntryScriptTool -TestBase (Join-Path $TestDrive 'whole')
    $Dll = Join-Path $script:Tool.Base 'RdaTestRefusingProxy.dll'
    Add-Type -TypeDefinition $Source -OutputAssembly $Dll -OutputType Library
    $Added = @'
$Rest = ${function:Invoke-AzRestMethod}
Remove-Item -LiteralPath 'Function:\Invoke-AzRestMethod', 'Function:\Get-AzComputeResourceSku'
Import-Module -Name 'RDA_DLL' -Global
$Graph = { param($Query) (& $Rest -Path '/providers/Microsoft.ResourceGraph/resources' -Payload (@{ subscriptions = @('SUBSCRIPTION'); query = $Query } | ConvertTo-Json)).Content }
foreach ($Answer in @(
        , @('ResourceGraph', 'ResourceCount = count\(\) by subscriptionId', (& $Graph 'ResourceCount = count() by subscriptionId'))
        , @('ResourceGraph', 'desktopvirtualizationresources.*summarize count\(\)', (& $Graph 'desktopvirtualizationresources summarize count()'))
        , @('ResourceGraph', 'desktopvirtualizationresources', (& $Graph 'desktopvirtualizationresources'))
        , @('ResourceGraph', 'summarize count\(\)', (& $Graph 'summarize count()'))
        , @('ResourceGraph', '', (& $Graph 'resources'))
        , @('/resourcegroups\?', '', '{"value":[]}')
        , @('/roleAssignments\?', '', (& $Rest -Path '/subscriptions/SUBSCRIPTION/x/roleAssignments?').Content)
        , @('/roleDefinitions/', '', (& $Rest -Path '/subscriptions/SUBSCRIPTION/roleDefinitions/reader').Content)
        , @('Microsoft\.Authorization/permissions\?', '', (& $Rest -Path '/subscriptions/SUBSCRIPTION/providers/Microsoft.Authorization/permissions?').Content)
    )) { [RdaTestRefusingProxy.Say]::Answers.Add([string[]]@($Answer[0], ('(?is)' + $Answer[1]), $Answer[2])) }
foreach ($Name in @($env:RDA_TEST_FLAGS -split ',' | Where-Object { $_ })) { $Arguments[$Name] = $true }
'@.Replace('RDA_DLL', $Dll)
    $Runner = [System.IO.File]::ReadAllText($script:Tool.Runner)
    $Mark = 'Set-Location -LiteralPath $Tree'
    if (-not $Runner.Contains($Mark)) { throw 'The runner of the helper has another form.' }
    $Runner = $Runner.Replace($Mark, $Added + "`n" + $Mark).Replace('LogsQueries = $Global:HQueries', 'LogsQueries = [RdaTestRefusingProxy.Say]::Refused')
    [System.IO.File]::WriteAllText($script:Tool.Runner, $Runner)

    $script:Before = @{}
    foreach ($Name in 'HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy', 'RDA_TEST_CUT', 'RDA_TEST_FLAGS', 'RDA_BOUNDED_CALLS')
    {
        $script:Before[$Name] = [System.Environment]::GetEnvironmentVariable($Name)
        [System.Environment]::SetEnvironmentVariable($Name, $null)
    }
    $env:HTTPS_PROXY = 'http://made-user:q1@x7made@proxy.example.test:8080'

    # Every text the runs left: each file, and each file in a zip.
    function Get-WrittenText
    {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        foreach ($File in @(Get-ChildItem -LiteralPath $script:Tool.Base -Directory -Filter 'home-*' | Get-ChildItem -Recurse -File))
        {
            [pscustomobject]@{ Name = $File.Name; Text = [System.IO.File]::ReadAllText($File.FullName) }
            if ($File.Extension -ne '.zip') { continue }
            $Zip = [System.IO.Compression.ZipFile]::OpenRead($File.FullName)
            foreach ($Entry in $Zip.Entries)
            {
                $Reader = [System.IO.StreamReader]::new($Entry.Open())
                [pscustomobject]@{ Name = $File.Name + '!' + $Entry.FullName; Text = $Reader.ReadToEnd() }
                $Reader.Dispose()
            }
            $Zip.Dispose()
        }
    }
}

AfterAll {
    foreach ($Name in @($script:Before.Keys)) { [System.Environment]::SetEnvironmentVariable($Name, $script:Before[$Name]) }
}

Describe 'A run behind a proxy that refuses each request' -Skip:$IsWindows {

    BeforeEach {
        Get-ChildItem -LiteralPath $script:Tool.Base -Directory -Filter 'home-*' | Remove-Item -Recurse -Force
    }

    It 'writes no user and no password of the proxy: <Name>' -ForEach $script:Cases {
        $env:RDA_TEST_CUT = $Cut
        $env:RDA_TEST_FLAGS = $Flags
        $Run = Invoke-RdaEntryScript -Tool $script:Tool -Entry $Entry
        $Run.ExitCode | Should -Be $Exit
        $Run.LogsQueries | Should -BeGreaterThan 0 -Because 'the proxy refused at least one request of this run'
        $Written = @(Get-WrittenText)
        # The user and the password apart. The names only: a value never goes to a test log.
        @($Written | Where-Object { $_.Text -match 'made-user' }).Name | Should -BeNullOrEmpty
        @($Written | Where-Object { $_.Text -match 'x7made' }).Name | Should -BeNullOrEmpty
        # The host and the port stay readable.
        @($Written | Where-Object { $_.Text -match '\*\*\*@proxy\.example\.test:8080' }).Count | Should -BeGreaterThan 0
    }
}
