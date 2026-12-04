# Requires -Modules Pester
# =============================================================================
# NetworkOlderRuntime.Tests.ps1
#
# How Test-RdaNetworkFailure (Functions/Common.Functions.ps1) reads an answer
# cut off before its end on every PowerShell the tool accepts.
#
# WHY THIS TEST EXISTS
# --------------------
# The tool accepts PowerShell 7.0 and later (#Requires -Version 7.0). On .NET 8
# (PowerShell 7.4) an answer cut off by a VPN reconnect carries
# HttpRequestError.ResponseEnded, which waits for the network. .NET Core 3.1 to
# .NET 7 (PowerShell 7.0 to 7.3) have no such code: the same cut is a plain
# IOException thrown by System.Net.Http. The failure shape: that form read as a
# normal failure, given only the short retries. These tests prove that both
# forms wait for the network, read from the type and the source of the
# exception, never from its message, which can be translated.
#
# The seam: made-up exceptions in the shapes .NET builds (the source is set as
# the HTTP client's own exception carries it). The real exceptions of
# PowerShell 7.0.13 and 7.4.6 are read by the loopback probe the change notes
# name. No network, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkOlderRuntime.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')

    # An IOException as the HTTP client of .NET Core 3.1 to .NET 7 throws it.
    function script:New-HttpIOException([string]$Message, [string]$Source = 'System.Net.Http')
    {
        $Io = [System.IO.IOException]::new($Message)
        $Io.Source = $Source
        $Io
    }
}

Describe 'Test-RdaNetworkFailure for an answer cut off before its end' {

    It 'is true for the older runtimes'' form, whatever its message says: <Case>' -ForEach @(
        @{ Case = 'headers cut, in English'; Text = 'The response ended prematurely.'; Wrap = $true }
        @{ Case = 'body cut, in English, not wrapped (Invoke-WebRequest)'; Text = 'The response ended prematurely, with at least 995 additional bytes expected.'; Wrap = $false }
        @{ Case = 'headers cut, in German'; Text = 'Die Antwort wurde vorzeitig beendet.'; Wrap = $true }
        @{ Case = 'body cut, in Japanese, not wrapped'; Text = ([string][char]0x5FDC + [char]0x7B54 + [char]0x304C + [char]0x9014 + [char]0x4E2D + [char]0x3067 + [char]0x7D42 + [char]0x4E86 + [char]0x3057 + [char]0x307E + [char]0x3057 + [char]0x305F + [char]0x3002); Wrap = $false }
    ) {
        $Io = New-HttpIOException -Message $Text
        $Ex = if ($Wrap) { [System.Net.Http.HttpRequestException]::new('Beim Senden der Anforderung ist ein Fehler aufgetreten.', $Io) } else { $Io }
        Test-RdaNetworkFailure -Exception $Ex | Should -BeTrue
    }

    It 'is false for an IOException that the HTTP client did not throw, even one that names the same words' {
        $Io = New-HttpIOException -Message 'The response ended prematurely.' -Source 'System.Private.CoreLib'
        Test-RdaNetworkFailure -Exception ([System.Net.Http.HttpRequestException]::new('An error occurred while sending the request.', $Io)) | Should -BeFalse
        Test-RdaNetworkFailure -Exception (New-HttpIOException -Message 'There is not enough space on the disk.' -Source 'System.Private.CoreLib') | Should -BeFalse
    }

    It 'is false for a subclass of IOException from the HTTP client, and for one with an inner error that is no network loss' {
        $Sub = [System.IO.EndOfStreamException]::new('Unable to read beyond the end of the stream.')
        $Sub.Source = 'System.Net.Http'
        Test-RdaNetworkFailure -Exception $Sub | Should -BeFalse
        $Io = [System.IO.IOException]::new('Unable to read data from the transport connection.', [System.ObjectDisposedException]::new('stream'))
        $Io.Source = 'System.Net.Http'
        Test-RdaNetworkFailure -Exception $Io | Should -BeFalse
    }

    It 'is true for the .NET 8 code ResponseEnded' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) {
        $Ex = [System.Net.Http.HttpIOException]::new([System.Net.Http.HttpRequestError]::ResponseEnded, 'The response ended prematurely.', $null)
        Test-RdaNetworkFailure -Exception $Ex | Should -BeTrue
    }

    It 'is still false for an answer from Azure, whatever the exception under it' {
        $Ex = [System.Net.Http.HttpRequestException]::new('The response ended prematurely.', (New-HttpIOException -Message 'The response ended prematurely.'))
        $Ex | Add-Member -NotePropertyName StatusCode -NotePropertyValue 503 -Force
        Test-RdaNetworkFailure -Exception $Ex | Should -BeFalse
    }
}
