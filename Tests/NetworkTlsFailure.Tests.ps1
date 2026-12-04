# Requires -Modules Pester
# =============================================================================
# NetworkTlsFailure.Tests.ps1
#
# How Test-RdaNetworkFailure (Functions/Common.Functions.ps1) reads a TLS
# handshake that failed (HttpRequestError SecureConnectionError, .NET 8 and
# later).
#
# WHY THIS TEST EXISTS
# --------------------
# .NET reports every failed TLS handshake as SecureConnectionError: one cut off
# by a lost link, and one refused for a bad certificate, an untrusted
# intercepting proxy or a protocol rule. SslStream reports those refusals as an
# AuthenticationException, and a cut-off handshake carries an I/O or socket
# error. The failure shape: a certificate, trust or protocol failure read as
# network loss, which waits about ten minutes and then stops the run as if Azure
# could not be reached, although waiting cannot cure it. These tests prove that
# such a failure is not network loss, that a handshake error with no cause in
# its chain is not either, and that a handshake cut off by an I/O or socket
# error is.
#
# The seam: made-up exceptions in the shapes .NET builds. No network, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkTlsFailure.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')

    function New-TlsFailure
    {
        param([System.Exception]$Inner)
        [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::SecureConnectionError, 'The SSL connection could not be established, see inner exception.', $Inner, $null)
    }
}

# HttpRequestError and its constructor are .NET 8 (PowerShell 7.4) and later.
Describe 'Test-RdaNetworkFailure for a failed TLS handshake' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) {

    It 'is false for <Case>, which waiting cannot cure' -ForEach @(
        @{ Case = 'a certificate that does not validate'; Inner = { [System.Security.Authentication.AuthenticationException]::new('The remote certificate is invalid according to the validation procedure: RemoteCertificateChainErrors') } }
        @{ Case = 'a certificate whose name does not match'; Inner = { [System.Security.Authentication.AuthenticationException]::new('The remote certificate is invalid because of errors in the certificate chain: RemoteCertificateNameMismatch') } }
        @{ Case = 'no protocol both ends allow'; Inner = { [System.Security.Authentication.AuthenticationException]::new('Authentication failed, see inner exception.', [System.ComponentModel.Win32Exception]::new(-2146893007, 'The client and server cannot communicate, because they do not possess a common algorithm.')) } }
    ) {
        Test-RdaNetworkFailure -Exception (New-TlsFailure -Inner (& $Inner)) | Should -BeFalse
    }

    # SecureConnectionError alone says only that the handshake failed, not that the
    # link was lost.
    It 'is false for a handshake error with no inner cause (<Case>)' -ForEach @(
        @{ Case = 'the runtime''s own text'; Message = 'The SSL connection could not be established, see inner exception.' }
        @{ Case = 'certificate text'; Message = 'certificate rejected' }
        @{ Case = 'protocol text'; Message = 'no shared TLS protocol version' }
    ) {
        $Bare = [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::SecureConnectionError, $Message, $null, $null)
        Test-RdaNetworkFailure -Exception $Bare | Should -BeFalse
    }

    It 'is true for <Case>' -ForEach @(
        @{ Case = 'a handshake cut off by the other end'; Inner = { [System.IO.IOException]::new('Received an unexpected EOF or 0 bytes from the transport stream.') } }
        @{ Case = 'a handshake whose connection was reset'; Inner = { [System.IO.IOException]::new('Unable to read data from the transport connection: Connection reset by peer.', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) } }
        @{ Case = 'an authentication failure whose cause is a reset connection'; Inner = { [System.Security.Authentication.AuthenticationException]::new('Authentication failed, see inner exception.', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset)) } }
    ) {
        Test-RdaNetworkFailure -Exception (New-TlsFailure -Inner (& $Inner)) | Should -BeTrue
    }

    It 'does not wait for the network when a Resource Graph page fails with a bare handshake error' {
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')
        function Invoke-AzRestMethod { param($Method, $Path, $Payload) }
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-AzRestMethod { throw [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::SecureConnectionError, 'certificate rejected', $null, $null) }
        $Global:RdaNetworkDown = $false
        $Page = Invoke-AzGraphPage -Query 'resources' -SubscriptionId 'sub-a'
        $Page.Ok | Should -BeFalse
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'does not wait for the network when a Resource Graph page fails on a certificate' {
        . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')
        function Invoke-AzRestMethod { param($Method, $Path, $Payload) }
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-AzRestMethod { throw (New-TlsFailure -Inner ([System.Security.Authentication.AuthenticationException]::new('The remote certificate is invalid according to the validation procedure'))) }
        $Global:RdaNetworkDown = $false
        $Page = Invoke-AzGraphPage -Query 'resources' -SubscriptionId 'sub-a'
        $Page.Ok | Should -BeFalse
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }
}
