# Requires -Modules Pester
# =============================================================================
# NetworkFailureReading.Tests.ps1
#
# What Test-RdaNetworkFailure reads: each socket code, each English message text,
# the exceptions inside an AggregateException and an error record, an HTTP status
# under another property name, and what it does with an error record or a value
# that is no exception.
#
# WHY THIS TEST EXISTS
# --------------------
# The failure shape: a network failure read as an Azure answer waits for nothing
# and fails the subscription; an Azure answer read as a network failure waits ten
# minutes for a host that is up. Each line of the classifier below is a rule on
# its own, and a rule with no test can be removed with every test still green.
# These tests prove each socket code and each message text, the chain through an
# AggregateException's second inner exception and through an error record, an
# integer Status from 100 to 599 as an Azure answer (and not 99 or 600, nor an
# enum), a handshake failure that carries both an I/O error and an authentication
# failure as not network loss, and that an error record is read as its exception
# and a string or null as no network failure, also under strict mode.
#
# The seam: made-up exceptions in the shapes .NET builds. No network, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkFailureReading.Tests.ps1 -Output Detailed
# =============================================================================

BeforeDiscovery {
    $script:Codes = @('HostNotFound', 'TryAgain', 'NoData', 'NetworkDown', 'NetworkUnreachable', 'NetworkReset', 'HostDown', 'HostUnreachable', 'ConnectionAborted', 'ConnectionReset', 'ConnectionRefused', 'TimedOut', 'NotConnected', 'Shutdown') | ForEach-Object { @{ Code = $_ } }
    $script:Words = @(
        'nodename nor servname provided, or not known'
        'Name or service not known'
        'No such host is known.'
        'The remote name could not be resolved: ''management.azure.com'''
        'Temporary failure in name resolution'
        'Network is unreachable'
        'No route to host'
        'Connection reset by peer'
        'The connection was reset'
        'Connection refused'
    ) | ForEach-Object { @{ Text = $_ } }
}

BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
}

Describe 'Test-RdaNetworkFailure: the socket codes' {

    It 'is true for the socket code <Code>' -ForEach $script:Codes {
        $Failure = [System.Net.Http.HttpRequestException]::new('request failed', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]$Code))
        Test-RdaNetworkFailure -Exception $Failure | Should -BeTrue
    }

    It 'is false for a socket code that is not a loss of the network (AccessDenied), even with a network word in its message' {
        $Failure = [System.Net.Http.HttpRequestException]::new('request failed', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::AccessDenied))
        Test-RdaNetworkFailure -Exception $Failure | Should -BeFalse
    }
}

Describe 'Test-RdaNetworkFailure: the English message texts, read only when no exception in the chain carries a code' {

    It 'is true for the text "<Text>"' -ForEach $script:Words {
        Test-RdaNetworkFailure -Exception ([System.Exception]::new($Text)) | Should -BeTrue
    }

    It 'is false for a text that names no network failure' {
        Test-RdaNetworkFailure -Exception ([System.Exception]::new('The subscription is disabled.')) | Should -BeFalse
    }
}

Describe 'Test-RdaNetworkFailure: the chain' {

    It 'reads the second inner exception of an AggregateException' {
        $Aggregate = [System.AggregateException]::new([System.Exception]::new('first, no failure of the network'), [System.Net.Http.HttpRequestException]::new('second', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionRefused)))
        Test-RdaNetworkFailure -Exception $Aggregate | Should -BeTrue
    }

    It 'reads the exception of an error record held by an exception' {
        $Record = [System.Management.Automation.ErrorRecord]::new([System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound), 'id', 'NotSpecified', $null)
        $Wrapper = [System.Management.Automation.RuntimeException]::new('wrapper', $null, $Record)
        Test-RdaNetworkFailure -Exception $Wrapper | Should -BeTrue
    }

    It 'reads an error record as the exception it holds' {
        $Record = [System.Management.Automation.ErrorRecord]::new([System.Net.Http.HttpRequestException]::new('request failed', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionRefused)), 'id', 'NotSpecified', $null)
        Test-RdaNetworkFailure -Exception $Record | Should -BeTrue
    }

    It 'returns false for a string, a number and null, with strict mode off and on' -ForEach @(@{ Strict = $false }, @{ Strict = $true }) {
        try
        {
            if ($Strict) { Set-StrictMode -Version Latest }
            Test-RdaNetworkFailure -Exception 'connection refused' | Should -BeFalse
            Test-RdaNetworkFailure -Exception 42 | Should -BeFalse
            Test-RdaNetworkFailure -Exception $null | Should -BeFalse
        }
        finally
        {
            Set-StrictMode -Off
        }
    }
}

Describe 'Test-RdaNetworkFailure: an HTTP status under the name Status' {

    It 'reads an int Status of <Status> as an answer of Azure: <Expect>' -ForEach @(
        @{ Status = 99; Expect = 'a lost network (below 100)'; Network = $true }
        @{ Status = 100; Expect = 'an answer'; Network = $false }
        @{ Status = 503; Expect = 'an answer'; Network = $false }
        @{ Status = 599; Expect = 'an answer'; Network = $false }
        @{ Status = 600; Expect = 'a lost network (above 599)'; Network = $true }
        @{ Status = 0; Expect = 'a lost network (no answer)'; Network = $true }
    ) {
        $Failure = [System.Exception]::new('request failed', [System.TimeoutException]::new('timed out'))
        $Failure | Add-Member -NotePropertyName Status -NotePropertyValue $Status -Force
        Test-RdaNetworkFailure -Exception $Failure | Should -Be $Network
    }

    It 'does not read an enum Status as an HTTP status, although its number (200) is inside 100 to 599' {
        $Failure = [System.Exception]::new('request failed', [System.TimeoutException]::new('timed out'))
        $Failure | Add-Member -NotePropertyName Status -NotePropertyValue ([System.Net.FtpStatusCode]::CommandOK) -Force
        [int]$Failure.Status | Should -Be 200
        Test-RdaNetworkFailure -Exception $Failure | Should -BeTrue
    }

    It 'does not read a text Status as an HTTP status' {
        $Failure = [System.Exception]::new('request failed', [System.TimeoutException]::new('timed out'))
        $Failure | Add-Member -NotePropertyName Status -NotePropertyValue '404' -Force
        Test-RdaNetworkFailure -Exception $Failure | Should -BeTrue
    }
}

Describe 'Test-RdaNetworkFailure: a failed TLS handshake' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) {

    It 'is false when the chain holds both an I/O error and an authentication failure' {
        $Auth = [System.Security.Authentication.AuthenticationException]::new('The remote certificate is invalid', [System.IO.IOException]::new('Unable to read data from the transport connection.'))
        $Failure = [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::SecureConnectionError, 'The SSL connection could not be established, see inner exception.', $Auth, $null)
        Test-RdaNetworkFailure -Exception $Failure | Should -BeFalse
    }
}
