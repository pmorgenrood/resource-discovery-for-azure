# Requires -Modules Pester
# =============================================================================
# ProxySignInHidden.Tests.ps1
#
# The user and the password that the address of a proxy can hold are in no line
# the tool writes: Hide-RdaProxySignIn (Functions/Common.Functions.ps1), and the
# places that call it.
#
# WHY THIS TEST EXISTS
# --------------------
# When a proxy refuses a request, .NET writes the whole address of the proxy into
# its error text, with the user and the password of HTTPS_PROXY. The tool repeats
# the error of a failed Azure call on the screen, in its logs and in its lists of
# what failed, and a customer can send those files on. The host and the port of
# the proxy stay readable: they say which proxy it was.
#
# Every user, password and address here is made up. No Azure, no sign-in. Run with:
#   Invoke-Pester ./Tests/ProxySignInHidden.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    $script:Names = @('HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy')
    $script:Before = @{}
    foreach ($Name in $script:Names) { $script:Before[$Name] = [System.Environment]::GetEnvironmentVariable($Name) }
    function Clear-ProxyVariable
    {
        foreach ($Name in $script:Names) { [System.Environment]::SetEnvironmentVariable($Name, $null) }
    }
    # The address as the proxy class of .NET gives it, and so as its error text holds it.
    function Get-DotNetAddress([string]$Value)
    {
        $Was = [System.Environment]::GetEnvironmentVariable('HTTPS_PROXY')
        try
        {
            [System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Value)
            $Type = [System.Net.Http.HttpClient].Assembly.GetType('System.Net.Http.HttpEnvironmentProxy')
            $Made = [object[]]@($null)
            if (-not $Type.GetMethod('TryCreate', [System.Reflection.BindingFlags]'Public,NonPublic,Static').Invoke($null, $Made)) { return $null }
            return [string]$Made[0].GetProxy([uri]'https://azure.example.test/')
        }
        finally { [System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Was) }
    }
}

AfterAll {
    foreach ($Name in $script:Names) { [System.Environment]::SetEnvironmentVariable($Name, $script:Before[$Name]) }
}

Describe 'Hide-RdaProxySignIn' {

    BeforeEach { Clear-ProxyVariable }
    AfterEach { Clear-ProxyVariable }

    It 'hides <Name> in the error text of .NET, and keeps the host and the port' -ForEach @(
        @{ Name = 'a user and a password'; Value = 'http://made-user:made-pass@proxy.example.test:8080'; Secrets = @('made-user', 'made-pass') }
        @{ Name = 'a user only'; Value = 'http://made-user@proxy.example.test:8080'; Secrets = @('made-user') }
        @{ Name = 'a password with @, : and / as typed'; Value = 'http://made-user:q1@x7:z3/k9@proxy.example.test:8080'; Secrets = @('made-user', 'q1', 'x7', 'z3', 'k9') }
        @{ Name = 'a password in percent code'; Value = 'http://made-user:q1%40x7%3Az3%2Fk9@proxy.example.test:8080'; Secrets = @('made-user', 'q1', 'x7', 'z3', 'k9') }
        @{ Name = 'a password with a quote, a space, ? and #'; Value = "http://made-user:q1'x7 z3?k9#w5@proxy.example.test:8080"; Secrets = @('made-user', 'q1', 'x7', 'z3', 'k9', 'w5') }
        @{ Name = 'an address with no http://'; Value = 'made-user:made-pass@proxy.example.test:8080'; Secrets = @('made-user', 'made-pass') }
        @{ Name = 'a user with a domain'; Value = 'http://made-dom\made-user:made-pass@proxy.example.test:8080'; Secrets = @('made-dom', 'made-user', 'made-pass') }
    ) {
        $Address = Get-DotNetAddress -Value $Value
        $Address | Should -Match 'proxy\.example\.test'
        $Text = "The proxy tunnel request to proxy '{0}' failed with status code '407'." -f $Address
        # From the text alone, and with the variable of the process set.
        foreach ($Known in $null, $Value)
        {
            [System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Known)
            $Hidden = Hide-RdaProxySignIn -Text $Text
            $Hidden | Should -BeExactly "The proxy tunnel request to proxy 'http://***@proxy.example.test:8080/' failed with status code '407'."
            foreach ($Secret in $Secrets) { $Hidden.Contains($Secret) | Should -BeFalse }
        }
        # The value as typed, in a text that is not from .NET, twice in one line.
        $Hidden = Hide-RdaProxySignIn -Text ('first {0} then {0} end' -f $Value)
        foreach ($Secret in $Secrets) { $Hidden.Contains($Secret) | Should -BeFalse }
        ([regex]::Matches($Hidden, 'proxy\.example\.test:8080')).Count | Should -Be 2
        $Hidden | Should -Match '^first .* then .* end$'
    }

    It 'knows the values of the variable <Name>' -ForEach @('HTTPS_PROXY', 'https_proxy', 'HTTP_PROXY', 'http_proxy', 'ALL_PROXY', 'all_proxy' | ForEach-Object { @{ Name = $_ } }) {
        [System.Environment]::SetEnvironmentVariable($Name, 'http://made-user:q1/x7:z3@proxy.example.test:8080')
        # Forms that only the known values can find: the slash ends the part an address can hold.
        Hide-RdaProxySignIn -Text 'open http://made-user:q1/x7:z3@proxy.example.test:8080 failed' | Should -BeExactly 'open http://***@proxy.example.test:8080 failed'
        Hide-RdaProxySignIn -Text 'user info made-user:q1/x7:z3 refused' | Should -BeExactly 'user info *** refused'
        Hide-RdaProxySignIn -Text 'user info made-user:q1%2fx7%3az3 refused' | Should -BeExactly 'user info *** refused'
    }

    It 'hides a long password that stands alone, and leaves a word' {
        $env:HTTPS_PROXY = 'http://made-user:made-pass-1@proxy.example.test:8080'
        Hide-RdaProxySignIn -Text 'refused: made-pass-1' | Should -BeExactly 'refused: ***'
        $env:HTTPS_PROXY = 'http://made-user:password@proxy.example.test:8080'
        Hide-RdaProxySignIn -Text 'its password expired' | Should -BeExactly 'its password expired'
        Hide-RdaProxySignIn -Text 'to password@proxy.example.test' | Should -BeExactly 'to ***@proxy.example.test'
    }

    It 'leaves <Name> as it is' -ForEach @(
        @{ Name = 'an address with no user'; Text = "The proxy tunnel request to proxy 'http://proxy.example.test:8080/' failed with status code '407'." }
        @{ Name = 'an e-mail address'; Text = 'signed in as someone@example.test (tenant example.test)' }
        @{ Name = 'an address and then an e-mail address'; Text = 'see https://example.test/help or write to someone@example.test' }
        @{ Name = 'a resource id with an @'; Text = '/subscriptions/s/resourceGroups/g/providers/Microsoft.Web/sites/a@b' }
        @{ Name = 'a resource id with an @ in an address'; Text = 'GET https://management.azure.com/subscriptions/s/resourceGroups/g/providers/Microsoft.Web/sites/a@b?x=c@d' }
        @{ Name = 'an address whose query holds an @'; Text = 'GET https://example.test?mail=someone@example.test' }
        @{ Name = 'text with no address'; Text = 'plain text' }
        @{ Name = 'an empty text'; Text = '' }
    ) {
        foreach ($Known in $null, 'http://proxy.example.test:8080', 'http://made-user:made-pass@proxy.example.test:8080')
        {
            [System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Known)
            Hide-RdaProxySignIn -Text $Text | Should -BeExactly $Text
        }
    }

    It 'gives one fixed sentence, and no error, when it cannot read the text' {
        Mock Get-RdaProxySignInPattern { throw 'stand-in: made-pass' }
        Hide-RdaProxySignIn -Text 'http://made-user:made-pass@proxy.example.test:8080' | Should -BeExactly '(This line was left out: it could not be checked for the user and password of a proxy.)'
    }

    It 'gives a pattern that compiled code can use, which hides the same' {
        $env:HTTPS_PROXY = 'http://made-user:q1/x7@proxy.example.test:8080'
        $Pattern = Get-RdaProxySignInPattern
        $Pattern | Should -BeOfType [regex]
        $Pattern.Replace('open http://made-user:q1/x7@proxy.example.test:8080', '***') | Should -BeExactly 'open http://***@proxy.example.test:8080'
    }

    It 'reads a long text in a short time' {
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        $Long = ('https://' + ('a' * 200) + ' ') * 5000
        $Clock = [System.Diagnostics.Stopwatch]::StartNew()
        Hide-RdaProxySignIn -Text $Long | Should -BeExactly $Long
        $Clock.Elapsed.TotalSeconds | Should -BeLessThan 5
    }
}

Describe 'The places that write an error text' {

    BeforeEach {
        Clear-ProxyVariable
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        $script:Error407 = "The proxy tunnel request to proxy 'http://made-user:made-pass@proxy.example.test:8080/' failed with status code '407'."
        $script:LogsBefore = @($Global:ErrorLogFile, $Global:DebugLogFile)
        $Global:ErrorLogFile = Join-Path $TestDrive 'error.log'
        $Global:DebugLogFile = Join-Path $TestDrive 'debug.log'
    }

    AfterEach {
        $Global:ErrorLogFile, $Global:DebugLogFile = $script:LogsBefore
        Clear-ProxyVariable
    }

    It 'Write-Log hides them on the screen, in the error log and in the debug log' {
        $Screen = [string](Write-Log -Message $script:Error407 -Severity 'Error' -ToDebugLog 6>&1)
        foreach ($Text in $Screen, (Get-Content -LiteralPath $Global:ErrorLogFile -Raw), (Get-Content -LiteralPath $Global:DebugLogFile -Raw))
        {
            $Text | Should -Match 'http://\*\*\*@proxy\.example\.test:8080/'
            $Text | Should -Not -Match 'made-user|made-pass'
        }
    }

    It 'the line of a failed sign-in hides them' {
        Get-RdaWrapperSignInErrorLine -Message $script:Error407 | Should -BeExactly "ERROR: Authentication failed. The proxy tunnel request to proxy 'http://***@proxy.example.test:8080/' failed with status code '407'."
    }
}

Describe 'Hide-RdaProxySignInInError' {

    BeforeEach {
        Clear-ProxyVariable
        $script:Error407 = "The proxy tunnel request to proxy 'http://made-user:made-pass@proxy.example.test:8080/' failed with status code '407'."
        $script:Clean407 = "The proxy tunnel request to proxy 'http://***@proxy.example.test:8080/' failed with status code '407'."
    }

    It 'cleans the exception and each one inside it, and keeps the object, the types and the status' {
        $Inner = [System.Net.Http.HttpRequestException]::new($script:Error407, $null, [System.Net.HttpStatusCode]::ProxyAuthenticationRequired)
        $Outer = [System.InvalidOperationException]::new(('outside: ' + $script:Error407), $Inner)
        $Clean = Hide-RdaProxySignInInError -ErrorObject $Outer
        [object]::ReferenceEquals($Clean, $Outer) | Should -BeTrue
        $Clean.Message | Should -BeExactly ('outside: ' + $script:Clean407)
        $Clean.InnerException | Should -BeOfType [System.Net.Http.HttpRequestException]
        $Clean.InnerException.Message | Should -BeExactly $script:Clean407
        $Clean.InnerException.StatusCode | Should -Be 407
        $Clean.ToString() | Should -Not -Match 'made-user|made-pass'
        Test-RdaNetworkFailure -Exception $Clean | Should -BeTrue
    }

    It 'cleans an error record, its details and a group of exceptions' {
        $Group = [System.AggregateException]::new('one or more', [System.Exception[]]@([System.Exception]::new($script:Error407), [System.Exception]::new($script:Error407)))
        $Record = [System.Management.Automation.ErrorRecord]::new($Group, 'x', 'NotSpecified', $null)
        $Record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new($script:Error407)
        $Clean = Hide-RdaProxySignInInError -ErrorObject $Record
        [object]::ReferenceEquals($Clean, $Record) | Should -BeTrue
        [string]$Clean | Should -BeExactly $script:Clean407
        $Clean.Exception.ToString() | Should -Not -Match 'made-user|made-pass'
        @($Clean.Exception.InnerExceptions | Where-Object { $_.Message -ceq $script:Clean407 }).Count | Should -Be 2
    }

    It 'cleans a warning' {
        $Warning = [System.Management.Automation.WarningRecord]::new($script:Error407)
        [object]::ReferenceEquals((Hide-RdaProxySignInInError -ErrorObject $Warning), $Warning) | Should -BeTrue
        $Warning.Message | Should -BeExactly $script:Clean407
    }

    It 'has cleaned each warning and each error that an Azure call hands back (<Way>)' -ForEach @(@{ Way = 'a list of each'; Listed = $true }, @{ Way = 'thrown'; Listed = $false }) {
        function global:Get-RdaTestRefused { [CmdletBinding()] param() Write-Warning $env:RDA_TEST_TEXT; Write-Error $env:RDA_TEST_TEXT }
        $env:RDA_TEST_TEXT = $script:Error407
        try
        {
            $Said = [System.Collections.Generic.List[object]]::new()
            $Failed = [System.Collections.Generic.List[object]]::new()
            if ($Listed) { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestRefused' -TimeoutSeconds 20 -Warnings $Said -Errors $Failed }
            else
            {
                try { $null = Invoke-RdaBoundedCommand -CommandName 'Get-RdaTestRefused' -TimeoutSeconds 20 -Warnings $Said }
                catch { $Failed.Add($_) }
            }
            @($Said).Count | Should -Be 1
            [string]$Said[0] | Should -BeExactly $script:Clean407
            @($Failed).Count | Should -Be 1
            [string]$Failed[0] | Should -BeExactly $script:Clean407
        }
        finally
        {
            $env:RDA_TEST_TEXT = $null
            Remove-Item -LiteralPath 'Function:\Get-RdaTestRefused'
        }
    }

    It 'has cleaned each warning in the list of a cmdlet that ran in another runspace' {
        $Said = [System.Collections.Generic.List[object]]::new()
        $null = Invoke-RdaBoundedCommand -CommandName 'Write-Warning' -Parameters @{ Message = $script:Error407 } -TimeoutSeconds 60 -Warnings $Said
        $Said.Count | Should -Be 1
        [string]$Said[0] | Should -BeExactly $script:Clean407
    }

    It 'has cleaned each error in the list of a cmdlet that ran in another runspace' {
        $Failed = [System.Collections.Generic.List[object]]::new()
        $null = Invoke-RdaBoundedCommand -CommandName 'Write-Error' -Parameters @{ Message = $script:Error407 } -TimeoutSeconds 60 -Errors $Failed
        $Failed.Count | Should -Be 1
        [string]$Failed[0] | Should -BeExactly $script:Clean407
        $Failed[0].Exception.Message | Should -BeExactly $script:Clean407
    }

    It 'gives an exception with the clean text alone when the type makes its own text' {
        if (-not ('RdaTestOwnText' -as [type])) { Add-Type -TypeDefinition 'public class RdaTestOwnText : System.Exception { private readonly string own; public RdaTestOwnText(string text) { own = text; } public override string Message { get { return own; } } }' }
        $Clean = Hide-RdaProxySignInInError -ErrorObject ([RdaTestOwnText]::new($script:Error407))
        $Clean | Should -BeOfType [System.InvalidOperationException]
        $Clean.Message | Should -BeExactly $script:Clean407
        $Clean.ToString() | Should -Not -Match 'made-user|made-pass'
    }

    It 'leaves <Name> as it is' -ForEach @(
        @{ Name = 'an error with no proxy address'; Value = [System.Exception]::new('plain') }
        @{ Name = 'an error that is clean already'; Value = [System.Exception]::new('http://***@proxy.example.test:8080/ failed') }
        @{ Name = 'a text'; Value = 'plain' }
        @{ Name = 'nothing'; Value = $null }
    ) {
        $Text = [string]$Value
        $Clean = Hide-RdaProxySignInInError -ErrorObject $Value
        [object]::ReferenceEquals($Clean, $Value) | Should -BeTrue
        [string]$Clean | Should -BeExactly $Text
    }
}

Describe 'Hide-RdaProxySignInInFile' {

    BeforeEach {
        Clear-ProxyVariable
        $script:File = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.txt')
        $script:Dirty = "first`r`nopen http://made-user:made-pass@proxy.example.test:8080/ r$([char]0xE9)seau`nlast line with no end"
        $script:Clean = "first`r`nopen http://***@proxy.example.test:8080/ r$([char]0xE9)seau`nlast line with no end"
        Mock Write-Log { }
    }
    AfterEach { Clear-ProxyVariable }

    It 'reads no file when no proxy variable holds a user: <Name>' -ForEach @(@{ Name = 'none is set'; Value = $null }, @{ Name = 'an address alone'; Value = 'http://proxy.example.test:8080' }) {
        [System.Environment]::SetEnvironmentVariable('HTTPS_PROXY', $Value)
        # Held open for this test alone: a read of it would fail and be reported.
        $Held = [System.IO.File]::Open($script:File, 'Create', 'ReadWrite', 'None')
        try { Hide-RdaProxySignInInFile -Path $script:File | Should -BeTrue }
        finally { $Held.Dispose() }
        Should -Invoke Write-Log -Times 0 -Exactly
        Mock Get-RdaProxySignInPattern { throw 'not asked for' }
        Hide-RdaProxySignInInFile -Path $script:File | Should -BeTrue
        Should -Invoke Get-RdaProxySignInPattern -Times 0 -Exactly
    }

    It 'keeps the encoding <Name>, the line ends, the last line and each other line' -ForEach @(
        @{ Name = 'UTF-8'; Encoding = [System.Text.UTF8Encoding]::new($false) }
        @{ Name = 'UTF-8 with a mark'; Encoding = [System.Text.UTF8Encoding]::new($true) }
        @{ Name = 'UTF-16'; Encoding = [System.Text.UnicodeEncoding]::new($false, $true) }
    ) {
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        [System.IO.File]::WriteAllText($script:File, $script:Dirty, $Encoding)
        Hide-RdaProxySignInInFile -Path $script:File | Should -BeTrue
        $Wanted = $script:File + '.wanted'
        [System.IO.File]::WriteAllText($Wanted, $script:Clean, $Encoding)
        [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($script:File)) | Should -BeExactly ([System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Wanted)))
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '*.tmp').Count | Should -Be 0
    }

    It 'keeps the rights of a file that only its owner can read' -Skip:$IsWindows {
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        [System.IO.File]::WriteAllText($script:File, $script:Dirty)
        & chmod 600 $script:File
        Hide-RdaProxySignInInFile -Path $script:File | Should -BeTrue
        (Get-Item -LiteralPath $script:File).UnixMode | Should -BeExactly '-rw-------'
        [System.IO.File]::ReadAllText($script:File) | Should -BeExactly $script:Clean
    }

    It 'reads a file of more than one part, with a value that lies across two parts and a very long line' {
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        $Line = 'open http://made-user:made-pass@proxy.example.test:8080/ '
        $Text = [System.Text.StringBuilder]::new()
        foreach ($N in 1..4000) { $null = $Text.Append('line ').Append($N).Append(' ').Append($Line).Append("`n") }
        foreach ($N in 1..40000) { $null = $Text.Append($Line) }
        [System.IO.File]::WriteAllText($script:File, $Text.ToString())
        Hide-RdaProxySignInInFile -Path $script:File | Should -BeTrue
        [System.IO.File]::ReadAllText($script:File) -ceq $Text.ToString().Replace('made-user:made-pass@', '***@') | Should -BeTrue
    }

    It 'leaves the file as it was, and says so once with no value, when it cannot be written' {
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        [System.IO.File]::WriteAllText($script:File, $script:Dirty)
        Mock Move-Item { throw 'stand-in: made-pass' }
        Hide-RdaProxySignInInFile -Path $script:File | Should -BeFalse
        [System.IO.File]::ReadAllText($script:File) | Should -BeExactly $script:Dirty
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '*.tmp').Count | Should -Be 0
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Warning' -and $Message -ceq ('The file {0} may hold the user and the password of your proxy: they could not be taken out. Look for the address of the proxy in it before you send it to anyone.' -f $script:File) }
    }

    It 'stops at a file with no text encoding, and leaves it' {
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        $Bytes = [byte[]]@(65, 66, 10, 195, 40, 10)
        [System.IO.File]::WriteAllBytes($script:File, $Bytes)
        Hide-RdaProxySignInInFile -Path $script:File | Should -BeFalse
        ([System.IO.File]::ReadAllBytes($script:File) -join ',') | Should -BeExactly ($Bytes -join ',')
    }

    It 'takes no path and a path with no file' {
        $env:HTTPS_PROXY = 'http://made-user:made-pass@proxy.example.test:8080'
        Hide-RdaProxySignInInFile -Path '' | Should -BeTrue
        Hide-RdaProxySignInInFile -Path $script:File | Should -BeTrue
        Should -Invoke Write-Log -Times 0 -Exactly
    }
}
