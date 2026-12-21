# Requires -Modules Pester
# Offline coverage for Get-MetricFailureText in Extension/Metrics.ps1: the one
# line the debug log gets for a failed Get-AzMetric attempt. Get-AzMetric
# reports an Azure Monitor error as a PSInvalidOperationException whose message
# holds the SDK exception's whole text, stack trace included, and "Code: Null,
# Status code:Null, Reason phrase: Null"; the SDK exception it wraps carries
# Azure's answer (Response.StatusCode, Response.Content, Body.Code,
# Body.Message). The stand-in types below have those members. Extracted by AST
# like MetricsFailureReason.Tests.ps1 does, because the function lives inside
# the -Parallel block. The end-to-end line is in MetricsGrouping.Tests.ps1.
#
# Run with: Invoke-Pester ./Tests/MetricsErrorLine.Tests.ps1 -Output Detailed

BeforeAll {
    $Repo = Split-Path $PSScriptRoot -Parent
    $Source = Get-Content -LiteralPath (Join-Path $Repo 'Extension/Metrics.ps1') -Raw
    $Tokens = $null; $Errors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref]$Tokens, [ref]$Errors)
    $FnAst = $Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Get-MetricFailureText' }, $true) | Select-Object -First 1
    if (-not $FnAst) { throw 'Get-MetricFailureText was not found in Extension/Metrics.ps1' }
    . ([scriptblock]::Create($FnAst.Extent.Text))

    if (-not ('RdaTestMetricErrorResponseException' -as [type]))
    {
        Add-Type -TypeDefinition @'
public class RdaTestMetricErrorBody
{
    public string Code { get; set; }
    public string Message { get; set; }
}
public class RdaTestMetricResponse
{
    public System.Net.HttpStatusCode StatusCode { get; set; }
    public string ReasonPhrase { get; set; }
    public string Content { get; set; }
}
public class RdaTestMetricBrokenResponse
{
    public System.Net.HttpStatusCode StatusCode { get { throw new System.InvalidOperationException("status not readable"); } }
}
public class RdaTestMetricBrokenException : System.Exception
{
    public RdaTestMetricBrokenException(string message) : base(message) { }
    public RdaTestMetricBrokenResponse Response { get { return new RdaTestMetricBrokenResponse(); } }
}
public class RdaTestMetricLooseResponse
{
    public object StatusCode { get; set; }
    public string Content { get; set; }
}
public class RdaTestMetricLooseException : System.Exception
{
    public RdaTestMetricLooseException(string message) : base(message) { }
    public RdaTestMetricLooseResponse Response { get; set; }
}
public class RdaTestMetricErrorResponseException : System.Exception
{
    public RdaTestMetricErrorResponseException(string message) : base(message) { }
    public RdaTestMetricResponse Response { get; set; }
    public RdaTestMetricErrorBody Body { get; set; }
    public override string ToString()
    {
        return "Microsoft.Azure.Management.Monitor.Models.ErrorResponseException: " + Message +
            "\n   at Microsoft.Azure.Management.Monitor.MetricsOperations.ListWithHttpMessagesAsync(String resourceUri)" +
            "\n   at Microsoft.Azure.Commands.Insights.MonitorCmdletBase.ExecuteCmdlet()";
    }
}
'@
    }

    function script:New-SdkError([string]$Status, [string]$Code, [string]$Message, [string]$Content, [switch]$NoBody)
    {
        $Sdk = [RdaTestMetricErrorResponseException]::new("Operation returned an invalid status code '" + $Status + "'")
        $Sdk.Response = [RdaTestMetricResponse]@{ StatusCode = [System.Enum]::Parse([System.Net.HttpStatusCode], $Status); ReasonPhrase = $Status; Content = $Content }
        if (-not $NoBody) { $Sdk.Body = [RdaTestMetricErrorBody]@{ Code = $Code; Message = $Message } }
        return $Sdk
    }

    # Get-AzMetric's own wrapper (MonitorCmdletBase.ExecuteCmdlet) around the exception it got.
    function script:New-CmdletError([System.Exception]$Inner)
    {
        $Text = 'Exception type: ' + $Inner.GetType().Name + ', Message: ' + $Inner.ToString() + ', Code: Null, Status code:Null, Reason phrase: Null'
        return [System.Management.Automation.PSInvalidOperationException]::new($Text, $Inner)
    }

    $script:BadMetric = 'Failed to find metric configuration for provider: Microsoft.Compute, resource Type: disks, metric: Composite Disk Read Operations/sec, Valid metrics: Composite Disk Read Bytes/sec,Composite Disk Write Bytes/sec'
}

Describe 'Get-MetricFailureText' {

    It 'gives the HTTP status and Azure''s error code and message for an Azure error' {
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status BadRequest -Code 'BadRequest' -Message $script:BadMetric -Content '{}')) | Should -BeExactly ('HTTP 400 BadRequest, Azure error BadRequest: ' + $script:BadMetric)
    }

    It 'reads Azure''s error code and message from the response JSON when the SDK left the body empty' {
        $Json = @{ code = 'BadRequest'; message = $script:BadMetric } | ConvertTo-Json -Compress
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status BadRequest -Content $Json -NoBody)) | Should -BeExactly ('HTTP 400 BadRequest, Azure error BadRequest: ' + $script:BadMetric)
    }

    It 'reads an error the response JSON holds under "error"' {
        $Json = @{ error = @{ code = 'ResourceNotFound'; message = 'The resource was not found.' } } | ConvertTo-Json -Compress
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status NotFound -Content $Json -NoBody)) | Should -BeExactly 'HTTP 404 NotFound, Azure error ResourceNotFound: The resource was not found.'
    }

    It 'gives the HTTP status alone when the response holds no Azure error JSON' {
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status InternalServerError -Content 'upstream failure' -NoBody)) | Should -BeExactly 'HTTP 500 InternalServerError'
    }

    It 'gives a throttled answer its HTTP status and Azure error' {
        $Json = @{ error = @{ code = 'TooManyRequests'; message = 'Rate limit exceeded.' } } | ConvertTo-Json -Compress
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status TooManyRequests -Content $Json -NoBody)) | Should -BeExactly 'HTTP 429 TooManyRequests, Azure error TooManyRequests: Rate limit exceeded.'
    }

    It 'gives a body''s code alone when it has no message, and does not read the response JSON then' {
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status BadRequest -Code 'BadRequest' -Content '{"code":"Other","message":"not read"}')) | Should -BeExactly 'HTTP 400 BadRequest, Azure error BadRequest'
    }

    It 'gives the HTTP status alone when the response JSON is <Case>' -ForEach @(
        @{ Case = 'null'; Content = 'null' }
        @{ Case = 'a list'; Content = '[1,2]' }
        @{ Case = 'a bare string'; Content = '"plain text"' }
    ) {
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status BadRequest -Content $Content -NoBody)) | Should -BeExactly 'HTTP 400 BadRequest'
    }

    It 'joins the parts of a message split by a bare carriage return' {
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status BadRequest -Code 'BadRequest' -Message "first part`rsecond part" -Content '{}')) | Should -BeExactly 'HTTP 400 BadRequest, Azure error BadRequest: first part second part'
    }

    It 'keeps Azure''s own message whole when one of its lines starts with "at"' {
        Get-MetricFailureText -Exception (New-CmdletError (New-SdkError -Status BadRequest -Code 'BadRequest' -Message "Line one`n  at least one dimension is required" -Content '{}')) | Should -BeExactly 'HTTP 400 BadRequest, Azure error BadRequest: Line one at least one dimension is required'
    }

    It 'gives the messages under the wrapper, without its text, when there was no HTTP answer' {
        $Inner = [System.Net.Http.HttpRequestException]::new('Name or service not known (management.azure.com:443)', [System.IO.IOException]::new('Name or service not known'))
        Get-MetricFailureText -Exception (New-CmdletError $Inner) | Should -BeExactly 'Name or service not known (management.azure.com:443) -> Name or service not known'
    }

    It 'keeps the reason of a timed-out request and of the socket under it' {
        $Socket = [System.IO.IOException]::new('Operation canceled')
        $Inner = [System.Threading.Tasks.TaskCanceledException]::new('The request was canceled due to the configured HttpClient.Timeout of 100 seconds elapsing.', [System.TimeoutException]::new('The operation was canceled.', $Socket))
        Get-MetricFailureText -Exception (New-CmdletError $Inner) | Should -BeExactly 'The request was canceled due to the configured HttpClient.Timeout of 100 seconds elapsing. -> The operation was canceled. -> Operation canceled'
    }

    It 'follows every branch of an AggregateException down' {
        $Inner = [System.AggregateException]::new('both failed', [System.Exception[]]@([System.IO.IOException]::new('first branch'), [System.TimeoutException]::new('second branch', [System.IO.IOException]::new('second socket reason'))))
        Get-MetricFailureText -Exception (New-CmdletError $Inner) | Should -BeExactly 'both failed (first branch) (second branch) -> first branch -> second branch -> second socket reason'
    }

    It 'falls back to the outer message, without a stack trace, when the inner one is empty' {
        $Text = Get-MetricFailureText -Exception (New-CmdletError ([System.Exception]::new('')))
        $Text.StartsWith('Exception type: Exception, Message: ', [System.StringComparison]::Ordinal) | Should -BeTrue -Because $Text
        $Text.Contains(' at ') | Should -BeFalse -Because $Text
    }

    It 'gives a status number the enum has no name for once' {
        $Sdk = [RdaTestMetricErrorResponseException]::new('busy')
        $Sdk.Response = [RdaTestMetricResponse]@{ StatusCode = [System.Enum]::ToObject([System.Net.HttpStatusCode], 529); Content = '{}' }
        Get-MetricFailureText -Exception (New-CmdletError $Sdk) | Should -BeExactly 'HTTP 529'
    }

    It 'reads a status it cannot get as no HTTP answer' {
        Get-MetricFailureText -Exception (New-CmdletError ([RdaTestMetricBrokenException]::new('the SDK message'))) | Should -BeExactly 'the SDK message'
    }

    It 'gives a status that is a number or text as it is' {
        $Number = [RdaTestMetricLooseException]::new('loose')
        $Number.Response = [RdaTestMetricLooseResponse]@{ StatusCode = 429; Content = '{}' }
        Get-MetricFailureText -Exception (New-CmdletError $Number) | Should -BeExactly 'HTTP 429'
        $Word = [RdaTestMetricLooseException]::new('loose')
        $Word.Response = [RdaTestMetricLooseResponse]@{ StatusCode = 'TooManyRequestsText'; Content = '{}' }
        Get-MetricFailureText -Exception (New-CmdletError $Word) | Should -BeExactly 'HTTP TooManyRequestsText'
    }

    It 'drops a stack trace and joins the other lines of a message into one line' {
        $Ex = [System.Management.Automation.RuntimeException]::new("first line of the reason`r`nsecond line of the reason`n   at Some.Frame.Method()`n   at Other.Frame.Method()")
        Get-MetricFailureText -Exception $Ex | Should -BeExactly 'first line of the reason second line of the reason'
    }
}
