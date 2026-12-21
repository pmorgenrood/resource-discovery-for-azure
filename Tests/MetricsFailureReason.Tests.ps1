# Requires -Modules Pester
# Offline coverage for Get-MetricFailureReason in Extension/Metrics.ps1: the fixed
# words the metrics incomplete entry gives for why a Get-AzMetric request still
# failed after its retries. Extracted by AST like MetricsNotFoundNoRetry.Tests.ps1
# does, because the function lives inside the -Parallel block. The end-to-end
# entries are in MetricsGrouping.Tests.ps1.
#
# Run with: Invoke-Pester ./Tests/MetricsFailureReason.Tests.ps1 -Output Detailed

BeforeAll {
    $Repo = Split-Path $PSScriptRoot -Parent
    # Test-RdaNetworkFailure, which the runspace is given, reads a network failure.
    . (Join-Path $Repo 'Functions/Common.Functions.ps1')
    $Source = Get-Content -LiteralPath (Join-Path $Repo 'Extension/Metrics.ps1') -Raw
    $Tokens = $null; $Errors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref]$Tokens, [ref]$Errors)
    foreach ($Name in 'Get-MetricExceptionChain', 'Get-MetricExceptionStatus', 'Get-MetricFailureReason')
    {
        $FnAst = $Ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $Name }, $true) | Select-Object -First 1
        if (-not $FnAst) { throw "$Name was not found in Extension/Metrics.ps1" }
        . ([scriptblock]::Create($FnAst.Extent.Text))
    }

    function script:Get-Reason([hashtable]$Over)
    {
        $P = @{ TimedOut = $false; Throttled = $false; LastError = 'x'; Exception = $null }
        foreach ($K in $Over.Keys) { $P[$K] = $Over[$K] }
        Get-MetricFailureReason @P
    }
}

Describe 'Get-MetricFailureReason' {

    It 'gives <Want> for a request that was not sent: <Case>' -ForEach @(
        @{ Case = 'the network wait gave up'; LastError = 'Not sent: Azure could not be reached for the whole network wait'; Want = 'network' }
        @{ Case = 'stuck requests hold every slot'; LastError = 'Not sent: 16 earlier request(s) are still stuck and hold every request slot'; Want = 'not sent' }
    ) {
        Get-Reason @{ LastError = $LastError } | Should -BeExactly $Want
    }

    It 'gives timeout and throttling for the last attempt that ran out of its time limit or was throttled' {
        Get-Reason @{ TimedOut = $true; LastError = 'Timed out after 120s' } | Should -BeExactly 'timeout'
        Get-Reason @{ Throttled = $true; Exception = [System.Exception]::new("Operation returned an invalid status code 'TooManyRequests'") } | Should -BeExactly 'throttling'
    }

    It 'reads the HTTP status of <Case> as <Want>' -ForEach @(
        @{ Case = 'a Get-AzMetric message'; Make = { [System.Exception]::new("Operation returned an invalid status code 'InternalServerError'") }; Want = 'server error' }
        @{ Case = 'a 503 status code'; Make = { [System.Net.Http.HttpRequestException]::new('unavailable', $null, [System.Net.HttpStatusCode]::ServiceUnavailable) }; Want = 'server error' }
        @{ Case = 'a 401 status code'; Make = { [System.Net.Http.HttpRequestException]::new('no', $null, [System.Net.HttpStatusCode]::Unauthorized) }; Want = 'sign-in refused' }
        @{ Case = 'a 403 message'; Make = { [System.Exception]::new("Operation returned an invalid status code 'Forbidden'") }; Want = 'access refused' }
        @{ Case = 'a 409 status code'; Make = { [System.Net.Http.HttpRequestException]::new('conflict', $null, [System.Net.HttpStatusCode]::Conflict) }; Want = 'HTTP 409' }
        @{ Case = 'a 500 that wraps a 404'; Make = { [System.Net.Http.HttpRequestException]::new('failed', [System.Net.Http.HttpRequestException]::new('gone', $null, [System.Net.HttpStatusCode]::NotFound), [System.Net.HttpStatusCode]::InternalServerError) }; Want = 'server error' }
    ) {
        Get-Reason @{ Exception = (& $Make) } | Should -BeExactly $Want
    }

    It 'gives network for a host that could not be looked up' {
        $Ex = [System.Net.Http.HttpRequestException]::new('No such host is known. (management.azure.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
        Get-Reason @{ Exception = $Ex } | Should -BeExactly 'network'
    }

    It 'gives sign-in when Az asks to sign in again' {
        Get-Reason @{ Exception = [System.Exception]::new('Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials.') } | Should -BeExactly 'sign-in'
        Get-Reason @{ Exception = [System.Exception]::new('AADSTS700082: The refresh token has expired due to inactivity.') } | Should -BeExactly 'sign-in'
    }

    It 'gives other error for anything else, and holds no text of the error' {
        Get-Reason @{ Exception = [System.Exception]::new('vm-secret-name broke') } | Should -BeExactly 'other error'
        Get-Reason @{ Exception = $null } | Should -BeExactly 'other error'
    }
}
