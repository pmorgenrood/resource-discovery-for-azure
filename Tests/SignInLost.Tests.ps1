# Requires -Modules Pester
# =============================================================================
# SignInLost.Tests.ps1
#
# A sign-in that runs out during a long run of Run-AllSubscriptions.ps1.
#
# WHY THIS TEST EXISTS
# --------------------
# A run over many subscriptions can last hours. When its sign-in runs out and
# cannot be renewed without a person (a refresh token that expired or was
# revoked, a sign-in frequency rule, MFA asked again, a client secret that
# expired or was removed, a disabled account, an expired password, a
# Conditional Access block), every later subscription fails the same way: each
# costs a full try, adds a failed run to the retry list, and the summary reads
# as if each subscription were broken. The run instead checks the token when a
# subscription fails (Get-RdaSignInLoss): when the check is refused for a
# sign-in only a person can renew, it collects no more subscriptions (in a
# parallel run: that stream), prints one line that says what fixes that cause,
# keeps what it collected, and names the subscription whose collection met it
# and the rest under Sign-In Ran Out. The sign-in stopped them, not the
# subscriptions themselves, so no failed run is counted for any of them: one
# already on the retry list keeps its entry and its count, with its own error and
# the sign-in's reason (Get-RdaSignInLostReason), and one that was not on it is
# not put there. The run exits 2 and says why, and keeps the resume state. After
# the operator fixes the sign-in, -Resume collects the rest, and the one the
# sign-in ran out on after all others.
#
# The check costs a failed subscription little: one try with its time limit and
# no network wait, none after a check that got no answer, and none while the
# token the last check gave is still in the sign-in library's cache. A Ctrl+C
# during the check stops the run as any Ctrl+C does (exit 130 and the
# Interrupted line).
#
# The seam: the functions with stand-in Az cmdlets (Pester mocks) and stand-in
# sign-in library exceptions (compiled here, with the fields of
# MsalServiceException the check reads), and Run-AllSubscriptions.ps1 as its own
# pwsh process against stand-in Azure and a stand-in ResourceInventory.ps1
# (Tests/Helpers/WrapperProcessHarness.ps1). No Azure. The wrapper writes to
# C:\InventoryReports on Windows, and the Ctrl+C case sends SIGINT, so the
# process tests do not run there.
#
# Run with:
#   Invoke-Pester ./Tests/SignInLost.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    $script:AzExpired = 'Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials. User interaction is required. This may be due to the conditional access policy settings such as multi-factor authentication (MFA).'

    # Stand-ins for the sign-in library's exceptions, with the fields the check
    # reads: ErrorCode (the OAuth error), StatusCode and ResponseBody
    # (https://learn.microsoft.com/en-us/dotnet/api/microsoft.identity.client.msalserviceexception).
    if (-not ('RdaSignInTest.MsalServiceException' -as [type]))
    {
        Add-Type -TypeDefinition @'
namespace RdaSignInTest
{
    public class MsalServiceException : System.Exception
    {
        public MsalServiceException(string errorCode, string message, int statusCode, string responseBody) : base(message)
        {
            ErrorCode = errorCode;
            StatusCode = statusCode;
            ResponseBody = responseBody;
        }
        public string ErrorCode { get; private set; }
        public int StatusCode { get; private set; }
        public string ResponseBody { get; private set; }
    }
    public class MsalUiRequiredException : MsalServiceException
    {
        public MsalUiRequiredException(string errorCode, string message) : base(errorCode, message, 400, null) { }
    }
}
'@
    }
    # A refused check whose exception is $Inner, wrapped as Az PowerShell wraps it.
    function script:New-RefusedProbe
    {
        param([System.Exception]$Inner)
        $Outer = [System.InvalidOperationException]::new('stand-in: the token request failed.', $Inner)
        [pscustomobject]@{ Kind = 'Refused'; Text = $Outer.Message; Failure = $Outer; ExpiresOn = $null }
    }
    function script:New-Msal
    {
        param([string]$ErrorCode, [string]$Message, [int]$StatusCode = 400, [string]$Body)
        [RdaSignInTest.MsalServiceException]::new($ErrorCode, $Message, $StatusCode, $Body)
    }
}

Describe 'Reading the text of a refused token check as a sign-in only a person can renew' {

    It 'reads <Case> as a lost sign-in' -ForEach @(
        @{ Case = 'the Az PowerShell sentence before a failed token request'; Text = 'Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials.' }
        @{ Case = 'user interaction is required'; Text = 'User interaction is required. This may be due to the conditional access policy settings such as multi-factor authentication (MFA).' }
        @{ Case = 'the OAuth error interaction_required'; Text = 'interaction_required: AADSTS50076: Due to a configuration change made by your administrator, you must use multi-factor authentication.' }
        @{ Case = 'the OAuth error invalid_grant with a code'; Text = 'invalid_grant: AADSTS700082: The refresh token has expired due to inactivity.' }
        @{ Case = 'the OAuth error invalid_grant alone'; Text = 'invalid_grant: The provided grant is not valid.' }
        @{ Case = 'the OAuth error invalid_client alone'; Text = 'invalid_client: The client credentials are not valid.' }
        @{ Case = 'the sign-in library''s exception'; Text = 'Microsoft.Identity.Client.MsalUiRequiredException: the token cannot be acquired silently' }
        @{ Case = 'a sign-in frequency code alone'; Text = 'AADSTS70043: The refresh token has expired or is invalid due to sign-in frequency checks by conditional access.' }
        @{ Case = 'a revoked grant code alone'; Text = 'AADSTS50173: The provided grant has expired due to it being revoked.' }
        @{ Case = 'an expired client secret'; Text = 'AADSTS7000222: The provided client secret keys for app are expired.' }
        @{ Case = 'a wrong client secret'; Text = 'AADSTS7000215: Invalid client secret provided.' }
        @{ Case = 'a disabled account'; Text = 'AADSTS50057: The user account is disabled.' }
        @{ Case = 'an expired password'; Text = 'AADSTS50055: The password is expired.' }
        @{ Case = 'a void session'; Text = 'AADSTS50132: The session is not valid due to password expiration or recent password change.' }
        @{ Case = 'a Conditional Access block'; Text = 'AADSTS53003: Access has been blocked by Conditional Access policies.' }
    ) {
        Test-RdaSignInLostText -Text $Text | Should -BeTrue
    }

    It 'does not read <Case> as a lost sign-in' -ForEach @(
        @{ Case = 'no text'; Text = '' }
        @{ Case = 'a network failure'; Text = 'No such host is known. (login.microsoftonline.com:443)' }
        @{ Case = 'a missing role'; Text = "AuthorizationFailed: The client does not have authorization to perform action 'Microsoft.ResourceGraph/resources/read'." }
        @{ Case = 'a code that only starts like a known one'; Text = 'AADSTS500761: some other error' }
        @{ Case = 'a code that only starts like the expired secret'; Text = 'AADSTS70002221: some other error' }
    ) {
        Test-RdaSignInLostText -Text $Text | Should -BeFalse
    }
}

Describe 'Get-RdaSignInLostKind: the error field first, then the text' {

    It 'reads <Case> as <Kind>' -ForEach @(
        @{ Case = 'invalid_client with an expired secret'; Kind = 'NewSecret'; Ex = { New-Msal -ErrorCode 'invalid_client' -Message 'AADSTS7000222: The provided client secret keys for app are expired.' -StatusCode 401 -Body '{"error":"invalid_client","error_codes":[7000222]}' } }
        @{ Case = 'invalid_client with a wrong secret'; Kind = 'NewSecret'; Ex = { New-Msal -ErrorCode 'invalid_client' -Message 'AADSTS7000215: Invalid client secret provided.' -StatusCode 401 -Body '{"error":"invalid_client","error_codes":[7000215]}' } }
        @{ Case = 'invalid_client named only in the answer'; Kind = 'NewSecret'; Ex = { New-Msal -ErrorCode '' -Message 'the token request failed' -StatusCode 401 -Body '{"error":"invalid_client"}' } }
        @{ Case = 'invalid_grant for a disabled account'; Kind = 'AccountDisabled'; Ex = { New-Msal -ErrorCode 'invalid_grant' -Message 'AADSTS50057: The user account is disabled.' -Body '{"error":"invalid_grant","error_codes":[50057]}' } }
        @{ Case = 'invalid_grant for an expired password'; Kind = 'PasswordExpired'; Ex = { New-Msal -ErrorCode 'invalid_grant' -Message 'the token request failed' -Body '{"error":"invalid_grant","error_codes":[50055]}' } }
        @{ Case = 'invalid_grant for a Conditional Access block'; Kind = 'AccessPolicy'; Ex = { New-Msal -ErrorCode 'invalid_grant' -Message 'AADSTS53003: Access has been blocked by Conditional Access policies.' -Body '{"error":"invalid_grant","error_codes":[53003]}' } }
        @{ Case = 'invalid_grant for a void session'; Kind = 'SignInAgain'; Ex = { New-Msal -ErrorCode 'invalid_grant' -Message 'AADSTS50132: The session is not valid due to password expiration or recent password change.' } }
        @{ Case = 'invalid_grant with no code'; Kind = 'SignInAgain'; Ex = { New-Msal -ErrorCode 'invalid_grant' -Message 'The provided grant is not valid.' } }
        @{ Case = 'interaction_required named only in the answer'; Kind = 'SignInAgain'; Ex = { New-Msal -ErrorCode '' -Message 'the token request failed' -Body '{"error":"interaction_required","error_codes":[50076]}' } }
        @{ Case = 'the library''s exception for a person to act'; Kind = 'SignInAgain'; Ex = { [RdaSignInTest.MsalUiRequiredException]::new('no_tokens_found', 'No token is in the cache.') } }
    ) {
        Get-RdaSignInLostKind -Probe (New-RefusedProbe -Inner (& $Ex)) | Should -BeExactly $Kind
    }

    It 'reads <Case> as no lost sign-in' -ForEach @(
        @{ Case = 'an error field that is no sign-in to renew, whatever the text says'; Ex = { New-Msal -ErrorCode 'invalid_request' -Message 'interaction_required: AADSTS50076: stand-in text' } }
        @{ Case = 'Microsoft Entra busy (HTTP 429), whatever the text says'; Ex = { New-Msal -ErrorCode '' -Message 'interaction_required: too many requests' -StatusCode 429 } }
        @{ Case = 'Microsoft Entra failing (HTTP 503), whatever the field says'; Ex = { New-Msal -ErrorCode 'invalid_grant' -Message 'the service is not available' -StatusCode 503 } }
        @{ Case = 'a tenant that is not found'; Ex = { New-Msal -ErrorCode 'invalid_tenant' -Message 'AADSTS90002: Tenant not found.' } }
    ) {
        Get-RdaSignInLostKind -Probe (New-RefusedProbe -Inner (& $Ex)) | Should -BeNullOrEmpty
    }

    # HttpRequestException has its StatusCode, and the constructor that sets it,
    # from .NET 5 on
    # (https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httprequestexception.statuscode),
    # so PowerShell 7.0 (.NET Core 3.1) cannot build this case. There the sign-in
    # library's int StatusCode (the HTTP 429 and 503 cases above) carries the status.
    It 'reads an HTTP 429 answer of another library as no lost sign-in' {
        $WithStatus = [System.Net.Http.HttpRequestException].GetConstructor([type[]]@([string], [System.Exception], [System.Nullable[System.Net.HttpStatusCode]]))
        if ($null -eq $WithStatus) { Set-ItResult -Skipped -Because 'this runtime has no HttpRequestException(String, Exception, Nullable<HttpStatusCode>) constructor (.NET 5 and later)'; return }
        $Ex = [System.Net.Http.HttpRequestException]::new('interaction_required: too many requests', $null, [System.Net.HttpStatusCode]::TooManyRequests)
        Get-RdaSignInLostKind -Probe (New-RefusedProbe -Inner $Ex) | Should -BeNullOrEmpty
    }

    It 'reads the text of a check with no exception (<Case>) as <Kind>' -ForEach @(
        @{ Case = 'a warning that a person must act'; Text = 'Unable to acquire token for tenant. User interaction is required.'; Kind = 'SignInAgain' }
        @{ Case = 'an expired secret'; Text = 'AADSTS7000222: The provided client secret keys for app are expired.'; Kind = 'NewSecret' }
        @{ Case = 'invalid_client'; Text = 'invalid_client: The client credentials are not valid.'; Kind = 'NewSecret' }
        @{ Case = 'a disabled account'; Text = 'AADSTS50057: The user account is disabled.'; Kind = 'AccountDisabled' }
        @{ Case = 'an expired password'; Text = 'AADSTS50055: The password is expired.'; Kind = 'PasswordExpired' }
        @{ Case = 'a Conditional Access block'; Text = 'AADSTS53003: Access has been blocked by Conditional Access policies.'; Kind = 'AccessPolicy' }
    ) {
        Get-RdaSignInLostKind -Probe ([pscustomobject]@{ Kind = 'Refused'; Text = $Text; Failure = $null; ExpiresOn = $null }) | Should -BeExactly $Kind
    }

    It 'gives no kind for a check that was not refused (<Kind>)' -ForEach @(@{ Kind = 'Ok' }, @{ Kind = 'Unanswered' }) {
        Get-RdaSignInLostKind -Probe ([pscustomobject]@{ Kind = $Kind; Text = $script:AzExpired; Failure = $null; ExpiresOn = $null }) | Should -BeNullOrEmpty
    }
}

Describe 'Get-RdaSignInLoss' {

    BeforeAll {
        function Get-AzAccessToken { [CmdletBinding()] param([string]$TenantId, [string]$ResourceUrl) $null = $TenantId, $ResourceUrl }
        function script:New-Timeout { $Timeout = [System.TimeoutException]::new('Get-AzAccessToken did not answer within 120 s'); $Timeout.Data['RdaBoundedTimeout'] = $true; $Timeout }
    }

    BeforeEach {
        $Global:RdaNetworkDown = $false
        $script:Tenant = [guid]::NewGuid().ToString()
        Mock Wait-RdaNetworkRecovery { $true }
    }

    AfterEach { $Global:RdaNetworkDown = $false }

    It 'names the loss when the token check is refused for a sign-in to renew' {
        Mock Get-AzAccessToken { throw $script:AzExpired }
        (Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState)).Kind | Should -BeExactly 'SignInAgain'
        Should -Invoke Get-AzAccessToken -Times 1 -Exactly -ParameterFilter { $TenantId -eq $script:Tenant }
    }

    It 'names the loss when the refusal comes as a warning with no token' {
        Mock Get-AzAccessToken { Write-Warning 'Unable to acquire token for tenant. User interaction is required.' }
        (Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState)).Kind | Should -BeExactly 'SignInAgain'
    }

    It 'names an expired client secret, which the sign-in library sends as invalid_client' {
        Mock Get-AzAccessToken { throw [System.InvalidOperationException]::new('stand-in: the token request failed.', (New-Msal -ErrorCode 'invalid_client' -Message 'AADSTS7000222: The provided client secret keys for app are expired.' -StatusCode 401)) }
        (Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState)).Kind | Should -BeExactly 'NewSecret'
    }

    It 'gives nothing when the token check gives a token: the subscription failed for itself' {
        Mock Get-AzAccessToken { [pscustomobject]@{ Token = 'token' } }
        Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState) | Should -BeNullOrEmpty
    }

    It 'gives nothing when the token check is refused for another cause' {
        Mock Get-AzAccessToken { throw 'AADSTS90002: Tenant not found.' }
        Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState) | Should -BeNullOrEmpty
    }

    It 'gives nothing when the token check got no answer in time' {
        Mock Get-AzAccessToken { throw (New-Timeout) }
        Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState) | Should -BeNullOrEmpty
    }

    It 'makes no token check once the network wait has given up: that stop is the network''s' {
        Mock Get-AzAccessToken { throw $script:AzExpired }
        $Global:RdaNetworkDown = $true
        Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState) | Should -BeNullOrEmpty
        Should -Invoke Get-AzAccessToken -Times 0 -Exactly
    }

    It 'makes one try with the time limit of a token check and no network wait' {
        Mock Invoke-RdaBoundedCommand { throw (New-Timeout) }
        Mock Invoke-RdaBoundedAzCall { throw 'not expected' }
        Get-RdaSignInLoss -Tenant $script:Tenant -State (New-RdaSignInCheckState) | Should -BeNullOrEmpty
        Should -Invoke Invoke-RdaBoundedCommand -Times 1 -Exactly -ParameterFilter { $CommandName -eq 'Get-AzAccessToken' -and $TimeoutSeconds -eq (Get-RdaCallTimeoutSeconds -Kind Graph) -and $Parameters['TenantId'] -eq $script:Tenant }
        Should -Invoke Invoke-RdaBoundedAzCall -Times 0 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'leaves a network failure of the check to the subscription''s own calls: no wait, no network stop' {
        Mock Get-AzAccessToken { throw [System.Net.Http.HttpRequestException]::new('No such host is known. (login.microsoftonline.com:443)', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
        $State = New-RdaSignInCheckState
        Get-RdaSignInLoss -Tenant $script:Tenant -State $State | Should -BeNullOrEmpty
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        $Global:RdaNetworkDown | Should -BeFalse -Because 'the subscription failed for its own reason and is counted as such'
        $State.Unanswered | Should -BeTrue
    }

    It 'makes no check for any later failure once a check got no answer' {
        Mock Get-AzAccessToken { throw (New-Timeout) }
        $State = New-RdaSignInCheckState
        foreach ($N in 1..3) { Get-RdaSignInLoss -Tenant $script:Tenant -State $State | Should -BeNullOrEmpty }
        Should -Invoke Get-AzAccessToken -Times 1 -Exactly
        $State.Checks | Should -Be 1
    }

    It 'makes no check until 10 minutes before the token the last check gave expires' {
        $script:Expires = [System.DateTimeOffset]::UtcNow.AddHours(1)
        Mock Get-AzAccessToken { [pscustomobject]@{ Token = 'token'; ExpiresOn = $script:Expires } }
        $State = New-RdaSignInCheckState
        foreach ($N in 1..3) { Get-RdaSignInLoss -Tenant $script:Tenant -State $State | Should -BeNullOrEmpty }
        Should -Invoke Get-AzAccessToken -Times 1 -Exactly -Because 'until then a check reads the same cached token'
        $State.OkUntil | Should -Be $script:Expires.AddMinutes(-10)
        # Once that time has come, the next failure checks again.
        $State.OkUntil = [System.DateTimeOffset]::UtcNow.AddMinutes(-1)
        Mock Get-AzAccessToken { throw $script:AzExpired }
        (Get-RdaSignInLoss -Tenant $script:Tenant -State $State).Kind | Should -BeExactly 'SignInAgain'
        Should -Invoke Get-AzAccessToken -Times 2 -Exactly
    }

    It 'checks at each failure when the token names no expiry, or the check was refused for another cause' -ForEach @(
        @{ Answer = { [pscustomobject]@{ Token = 'token' } } }
        @{ Answer = { throw 'AADSTS90002: Tenant not found.' } }
    ) {
        Mock Get-AzAccessToken $Answer
        $State = New-RdaSignInCheckState
        foreach ($N in 1..2) { Get-RdaSignInLoss -Tenant $script:Tenant -State $State | Should -BeNullOrEmpty }
        Should -Invoke Get-AzAccessToken -Times 2 -Exactly
    }
}

Describe 'What the run says about a lost sign-in' {

    It 'gives the subscriptions it did not start one fixed reason' {
        $Reason = Get-RdaSignInLostReason
        $Reason | Should -BeExactly (Get-RdaSignInLostReason)
        $Reason | Should -Match '^not collected: the sign-in to Azure ran out'
        $Reason | Should -Match 'sign in again, then run the command this run prints at its end$'
    }

    It 'keeps the error of the subscription whose collection met it, with the sign-in''s reason added' {
        Get-RdaSignInLostReason -Failure 'Resource Graph query failed: request failed. ' | Should -BeExactly 'Resource Graph query failed: request failed. (when it failed, the sign-in to Azure ran out and cannot be renewed without you, so no more subscriptions were started; sign in again, then run the command this run prints at its end)'
    }

    It 'says what fixes a sign-in lost for <Kind>' -ForEach @(
        @{ Kind = 'NewSecret'; Expect = "The service principal's client secret was refused (it expired or was removed): create a new secret for the app and sign in with it (Connect-AzAccount -ServicePrincipal -Tenant T)" }
        @{ Kind = 'AccountDisabled'; Expect = 'The account is disabled: an administrator enables it, or sign in with another account (Connect-AzAccount -Tenant T)' }
        @{ Kind = 'PasswordExpired'; Expect = "The account's password has expired: change it, then sign in again (Connect-AzAccount -Tenant T)" }
        @{ Kind = 'AccessPolicy'; Expect = 'A Conditional Access policy blocks the sign-in: an administrator allows it for this account and machine, then sign in again (Connect-AzAccount -Tenant T)' }
        @{ Kind = 'SignInAgain'; Expect = 'Sign in again (Connect-AzAccount -Tenant T)' }
        @{ Kind = ''; Expect = 'Sign in again (Connect-AzAccount -Tenant T)' }
    ) {
        Get-RdaSignInLostAdvice -Kind $Kind -Tenant 'T' -DeviceLogin $false | Should -BeExactly $Expect
    }

    It 'names the device code sign-in for a run that used it' {
        Get-RdaSignInLostAdvice -Kind 'SignInAgain' -Tenant 'T' -DeviceLogin $true | Should -BeExactly 'Sign in again (Connect-AzAccount -Tenant T -UseDeviceAuthentication)'
        Get-RdaSignInLostLine -Tenant 'T' -DeviceLogin $true | Should -BeLike '*Sign in again (Connect-AzAccount -Tenant T -UseDeviceAuthentication), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, unless the end of this run says to start a new run.'
    }

    It 'says which stops: the run, or with -Stream that stream' {
        Get-RdaSignInLostLine -Tenant 'T' | Should -BeExactly 'ERROR: The sign-in to Azure for tenant T ran out and cannot be renewed without you, so this run collects no more subscriptions; what it collected is kept. Sign in again (Connect-AzAccount -Tenant T), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, unless the end of this run says to start a new run.'
        Get-RdaSignInLostLine -Tenant 'T' -Kind 'AccountDisabled' -Stream | Should -BeLike 'ERROR: The sign-in to Azure for tenant T ran out and cannot be renewed without you, so this stream collects no more subscriptions; what it collected is kept. The account is disabled: *'
    }

    # A run without -Resume starts a new run once the unfinished one started more
    # than -ResumeMaxAgeDays ago, so a line that says how to go on names -Resume
    # in the form a reader types: the command that results.
    It 'names the run that continues this one with -Resume, for <Kind><Where>' -ForEach @(
        @{ Kind = 'SignInAgain'; Where = ''; Stream = $false; DeviceLogin = $false }
        @{ Kind = 'SignInAgain'; Where = ', with -DeviceLogin'; Stream = $false; DeviceLogin = $true }
        @{ Kind = 'NewSecret'; Where = ', in a stream'; Stream = $true; DeviceLogin = $false }
        @{ Kind = 'AccountDisabled'; Where = ''; Stream = $false; DeviceLogin = $false }
        @{ Kind = 'PasswordExpired'; Where = ', in a stream'; Stream = $true; DeviceLogin = $false }
        @{ Kind = 'AccessPolicy'; Where = ''; Stream = $false; DeviceLogin = $false }
    ) {
        $Line = Get-RdaSignInLostLine -Tenant 'T' -Kind $Kind -DeviceLogin $DeviceLogin -Stream:$Stream
        $Line | Should -BeExactly ('{0}, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, unless the end of this run says to start a new run.' -f $Line.Substring(0, $Line.IndexOf(', then run the same command without -Fresh or -ResumeFailedOnly, with -Resume', [System.StringComparison]::Ordinal))) -Because $Line
        $Line.Substring($Line.IndexOf('what it collected is kept. ', [System.StringComparison]::Ordinal) + 'what it collected is kept. '.Length) | Should -BeExactly ('{0}, then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, unless the end of this run says to start a new run.' -f (Get-RdaSignInLostAdvice -Kind $Kind -Tenant 'T' -DeviceLogin $DeviceLogin))
        $Line | Should -Not -Match 'the same command again|re-run|prints at its end' -Because $Line
    }
}

Describe 'Resolve-StreamSummary and why a stream''s sign-in ran out' {

    It 'keeps SignIn <Case>' -ForEach @(
        @{ Case = 'on a failed row'; List = 'Failed'; Field = ',"SignIn":"NewSecret"'; Expect = 'NewSecret' }
        @{ Case = 'on a not-attempted row (the one whose collection met it, or one the stream did not start)'; List = 'NotAttempted'; Field = ',"SignIn":"AccessPolicy"'; Expect = 'AccessPolicy' }
        @{ Case = 'as empty when a failed row has none (an older stream summary)'; List = 'Failed'; Field = ''; Expect = '' }
        @{ Case = 'as empty when it is not text'; List = 'NotAttempted'; Field = ',"SignIn":7'; Expect = '' }
    ) {
        $RunId = '11111111-2222-3333-4444-555555555555'
        $Json = '{"RunId":"' + $RunId + '","StreamId":"0","' + $List + '":[{"Id":"sub-a","Name":"A","Reason":"r"' + $Field + '}]}'
        $Read = Resolve-StreamSummary -Summary ($Json | ConvertFrom-Json) -RunId $RunId -StreamId '0' -ExpectedIds @('sub-a')
        $Read.Accepted | Should -BeTrue -Because $Read.Reason
        @($Read.$List)[0].SignIn | Should -BeExactly $Expect
    }
}

Describe 'The retry list after the sign-in ran out while a subscription was collected (Restore-FailedAttemptCount -DropNew)' {

    # The write-ahead step counted one more failed run, and the failure set the
    # reason (Set-FailedAttemptReason); the sign-in stopped that run, not the
    # subscription, so the count goes back to what it was at the run's start.
    It 'takes off an entry the list did not have at the run''s start' {
        $Before = @([pscustomobject]@{ Id = 'other'; Name = 'Other'; Reason = 'r'; Attempts = 2; LastFailedAt = 'x' })
        $After = Add-FailedAttempt -Existing $Before -Id 'met' -Name 'Met' -Reason 'its collection started and no result was saved'
        $After = Set-FailedAttemptReason -Existing $After -Id 'met' -Name 'Met' -Reason (Get-RdaSignInLostReason -Failure 'boom')
        $List = @(Restore-FailedAttemptCount -Existing $After -Before $Before -Id 'met' -DropNew)
        @($List | ForEach-Object { $_.Id }) | Should -Be @('other')
        $List[0].Attempts | Should -Be 2
    }

    It 'keeps an entry the list had at the run''s start, with its count as it was and the reason of this run' {
        $Before = @([pscustomobject]@{ Id = 'met'; Name = 'Met'; Reason = 'earlier'; Attempts = 2; LastFailedAt = 'x' })
        $After = Add-FailedAttempt -Existing $Before -Id 'met' -Name 'Met' -Reason 'its collection started and no result was saved'
        $After = Set-FailedAttemptReason -Existing $After -Id 'met' -Name 'Met' -Reason (Get-RdaSignInLostReason -Failure 'boom')
        @($After)[0].Attempts | Should -Be 3 -Because 'the write-ahead step counted this run'
        $List = @(Restore-FailedAttemptCount -Existing $After -Before $Before -Id 'met' -DropNew)
        $List | Should -HaveCount 1
        $List[0].Attempts | Should -Be 2
        $List[0].Reason | Should -BeExactly (Get-RdaSignInLostReason -Failure 'boom')
    }

    It 'without -DropNew keeps a new entry at 0, as a network stop does' {
        $After = Add-FailedAttempt -Existing @() -Id 'met' -Name 'Met' -Reason 'r'
        $List = @(Restore-FailedAttemptCount -Existing $After -Before @() -Id 'met')
        $List | Should -HaveCount 1
        $List[0].Attempts | Should -Be 0
    }
}

Describe 'The subscriptions the next run collects last' {

    BeforeAll {
        $script:LastDir = Join-Path $TestDrive ('last-' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:LastDir | Out-Null
    }
    BeforeEach {
        Remove-Variable -Name RdaCollectLastForState -Scope Script -ErrorAction SilentlyContinue
        $script:LastFile = Join-Path $script:LastDir ('{0}.json' -f [guid]::NewGuid().ToString('N'))
    }
    AfterAll { Remove-Variable -Name RdaCollectLastForState -Scope Script -ErrorAction SilentlyContinue }

    It 'keeps the list in every later save, puts the latest one last and drops a completed one' {
        Save-CompletedSubscriptionIds -Path $script:LastFile -Tenant 't' -SignInStopped @('sub-a', $null)
        Save-CompletedSubscriptionIds -Path $script:LastFile -Tenant 't' -SignInStopped @('sub-b')
        Save-CompletedSubscriptionIds -Path $script:LastFile -Tenant 't' -Ids @('sub-c')
        @(Get-CollectLastSubscriptionIds -Path $script:LastFile -Tenant 't') | Should -Be @('sub-a', 'sub-b')
        @(Get-CollectLastSubscriptionIds -Path $script:LastFile -Tenant 'other') | Should -BeNullOrEmpty
        Save-CompletedSubscriptionIds -Path $script:LastFile -Tenant 't' -SignInStopped @('sub-a')
        @(Get-CollectLastSubscriptionIds -Path $script:LastFile -Tenant 't') | Should -Be @('sub-b', 'sub-a')
        Save-CompletedSubscriptionIds -Path $script:LastFile -Tenant 't' -Ids @('sub-b', 'sub-c')
        @(Get-CollectLastSubscriptionIds -Path $script:LastFile -Tenant 't') | Should -Be @('sub-a')
        # The next run reads the list from the file and keeps it as well.
        Remove-Variable -Name RdaCollectLastForState -Scope Script
        Save-CompletedSubscriptionIds -Path $script:LastFile -Tenant 't' -Ids @('sub-b', 'sub-c')
        @(Get-CollectLastSubscriptionIds -Path $script:LastFile -Tenant 't') | Should -Be @('sub-a')
    }

    It 'writes no list into the file when the sign-in did not run out' {
        Save-CompletedSubscriptionIds -Path $script:LastFile -Tenant 't' -Ids @('sub-a')
        (Get-Content -LiteralPath $script:LastFile -Raw | ConvertFrom-Json).PSObject.Properties.Name | Should -Not -Contain 'CollectLastSubscriptionIds'
    }

    It 'orders <Case>' -ForEach @(
        @{ Case = 'the listed ones at the end, in the order of the list'; Subs = 'a', 'b', 'c', 'd'; Last = 'c', 'a'; Want = 'b', 'd', 'c', 'a' }
        @{ Case = 'without one the run does not collect'; Subs = 'a', 'b'; Last = 'x', 'a'; Want = 'b', 'a' }
        @{ Case = 'as they are with an empty list'; Subs = 'a', 'b'; Last = @(); Want = 'a', 'b' }
        @{ Case = 'one that is alone'; Subs = @('a'); Last = @('a'); Want = @('a') }
    ) {
        $Order = @(Get-CollectOrder -Subscriptions @($Subs | ForEach-Object { [pscustomobject]@{ Id = $_ } }) -LastIds $Last)
        @($Order | ForEach-Object { $_.Id }) | Should -Be $Want
    }
}

Describe 'Run-AllSubscriptions.ps1 when the sign-in runs out part-way' -Skip:$IsWindows {

    BeforeAll {
        $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
        $script:TestBase = Join-Path $TmpBase ('SignInLost_' + [guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
        $script:Tenant = [guid]::NewGuid().ToString()
        . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
        $script:Tool = New-RdaWrapperProcessTool -TestBase $script:TestBase
        $script:ExitTwoLine = 'a subscription was not collected because the sign-in to Azure ran out (see Sign-In Ran Out)'

        # The stand-in ResourceInventory.ps1: for an id in SignInLostIds the sign-in
        # runs out while it is collected, and from then on every collection fails
        # as a run whose sign-in ran out does (the mark is in the case's folder).
        $Inventory = Join-Path (Split-Path $script:Tool.Wrapper -Parent) 'ResourceInventory.ps1'
        $Marker = '# One bounded call that never answers is given up and left behind in this process,'
        $Text = Get-Content -LiteralPath $Inventory -Raw
        if (-not $Text.Contains($Marker)) { throw 'The stand-in ResourceInventory.ps1 of the harness has changed: its marker line is gone.' }
        $Lost = @'
$LostMark = Join-Path $CaseHome 'signin-lost'
if (@($Scenario.SignInLostIds) -contains $SubscriptionID) { Set-Content -LiteralPath $LostMark -Value 'lost' }
if (Test-Path -LiteralPath $LostMark) { throw 'Resource Graph query failed: request failed: Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials. User interaction is required.' }
'@
        Set-Content -LiteralPath $Inventory -Value ($Text.Replace($Marker, $Lost + $Marker)) -Encoding utf8

        # The stand-in Az.Accounts: once the mark is there, a token check is refused
        # as Az PowerShell refuses it for a sign-in that ran out, or with the
        # scenario's LostText. With HoldCheck the check first waits (as one on a
        # sign-in address that does not answer), after it leaves <home>/check-held.
        # With CheckNoAnswer the check gets no answer in time (a TimeoutException),
        # after it leaves one file <home>/token-check-<process id>-<guid>.
        # The later definition is the one the module exports.
        $Accounts = Join-Path $script:Tool.Modules (Join-Path 'Az.Accounts' (Join-Path '99.0.0' 'Az.Accounts.psm1'))
        $Token = @'

function Get-AzAccessToken
{
    [CmdletBinding()] param($TenantId, $ResourceUrl, [switch]$AsSecureString)
    if (Test-Path -LiteralPath (Join-Path $env:RDA_STANDIN_HOME 'signin-lost'))
    {
        $Scenario = Get-RdaStandInScenario
        if ($Scenario.CheckNoAnswer)
        {
            Set-Content -LiteralPath (Join-Path $env:RDA_STANDIN_HOME ('token-check-{0}-{1}' -f $PID, [guid]::NewGuid().ToString('N'))) -Value ([string]$TenantId)
            throw [System.TimeoutException]::new('stand-in: the token check got no answer in time')
        }
        if ($Scenario.HoldCheck)
        {
            Set-Content -LiteralPath (Join-Path $env:RDA_STANDIN_HOME 'check-held') -Value ([string]$PID)
            $Deadline = (Get-Date).AddSeconds(240)
            while ((Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 200 }
        }
        if ($Scenario.LostText) { throw ('stand-in: ' + [string]$Scenario.LostText) }
        throw 'stand-in: Your Azure credentials have not been set up or have expired, please run Connect-AzAccount to set up your Azure credentials. User interaction is required.'
    }
    $Claims = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"oid":"stand-in-caller"}')).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    [pscustomobject]@{ Token = ('e30.{0}.c2ln' -f $Claims); Type = 'Bearer'; ExpiresOn = (Get-Date).AddHours(1) }
}
'@
        Add-Content -LiteralPath $Accounts -Value $Token -Encoding utf8

        function script:New-CaseHome
        {
            $CaseHome = Join-Path $script:TestBase ([guid]::NewGuid().ToString().Substring(0, 8))
            New-Item -ItemType Directory -Path (Join-Path $CaseHome 'InventoryReports') -Force | Out-Null
            return $CaseHome
        }

        function script:New-Scenario
        {
            param([string]$CaseHome, [object[]]$Subs, [string[]]$LostIds = @(), [string]$LostText = '', [switch]$HoldCheck, [switch]$CheckNoAnswer, [string[]]$IncompleteIds = @())
            $File = Join-Path $CaseHome ('scenario-{0}.json' -f [guid]::NewGuid().ToString('N').Substring(0, 6))
            $Body = [pscustomobject]@{ Tenant = $script:Tenant; Subscriptions = @($Subs); SignInLostIds = @($LostIds); LostText = $LostText; HoldCheck = [bool]$HoldCheck; CheckNoAnswer = [bool]$CheckNoAnswer; CollectorIncompleteIds = @($IncompleteIds) }
            Set-Content -LiteralPath $File -Value ([string]($Body | ConvertTo-Json -Depth 4)) -Encoding utf8
            return $File
        }

        # One run in $CaseHome over $Subs; returns the run and the ids it collected or tried.
        function script:Invoke-Step
        {
            param([string]$CaseHome, [object[]]$Subs, [string[]]$LostIds = @(), [string]$LostText = '', [int]$Streams = 1, [string[]]$ExtraArguments = @(), [switch]$CheckNoAnswer, [string[]]$IncompleteIds = @())
            $File = New-Scenario -CaseHome $CaseHome -Subs $Subs -LostIds $LostIds -LostText $LostText -CheckNoAnswer:$CheckNoAnswer -IncompleteIds $IncompleteIds
            $CalledFile = Join-Path $CaseHome 'called.txt'
            $CalledBefore = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile }).Count
            $Run = Invoke-RdaWrapperProcess -Tool $script:Tool -CaseHome $CaseHome -Scenario $File -Tenant $script:Tenant -Streams $Streams -TimeoutSeconds 240 -ExtraArguments $ExtraArguments
            if (-not $Run.Ended) { throw 'The wrapper run did not end within 240 seconds.' }
            $Text = @($Run.Text | ForEach-Object { [string]$_ })
            [pscustomobject]@{
                ExitCode = $Run.ExitCode
                Text     = $Text
                Why      = ($Text -join "`n") + "`n" + [string]$Run.Error
                Called   = @(if (Test-Path -LiteralPath $CalledFile) { Get-Content -LiteralPath $CalledFile | Select-Object -Skip $CalledBefore })
            }
        }

        function script:New-Subs([int]$Count)
        {
            @(1..$Count | ForEach-Object { [pscustomobject]@{ Id = [guid]::NewGuid().ToString(); Name = ('Sub {0}' -f $_) } })
        }

        function script:Get-ResumeStateText([string]$CaseHome)
        {
            @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Force -File -Filter '*.json' | Where-Object { $_.Name -like '*resume*' } | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n"
        }

        # The ids of one list of the resume state file: of FailedAttempts the ids of its entries.
        function script:Get-ResumeStateIds([string]$CaseHome, [string]$Key)
        {
            $State = Get-ResumeStateText -CaseHome $CaseHome | ConvertFrom-Json
            if ($null -ne $State.PSObject.Properties[$Key]) { @($State.$Key | Where-Object { $_ } | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.Id } }) }
        }

        # The operator signs in again: a token check and every collection work.
        function script:Restore-SignIn([string]$CaseHome) { Remove-Item -LiteralPath (Join-Path $CaseHome 'signin-lost') -Force }

        # The process id of each token check the stand-in got with CheckNoAnswer.
        function script:Get-TokenCheckProcessIds([string]$CaseHome)
        {
            @(Get-ChildItem -LiteralPath $CaseHome -File -Filter 'token-check-*' | ForEach-Object { $_.Name.Split('-')[2] })
        }

        # The Ctrl+C case: a test runner started in the background by a
        # non-interactive shell ignores SIGINT, and its child processes inherit
        # that, so the run is started through perl, which sets SIGINT back to the
        # default before it starts pwsh (as Tests/InterruptedRun.Tests.ps1 does).
        $script:Perl = Get-Command -Name perl -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $script:SigIntIgnored = (-not $IsWindows) -and @((Get-Content -LiteralPath '/proc/self/status' -ErrorAction SilentlyContinue | Where-Object { $_ -like 'SigIgn:*' }) -replace '^SigIgn:\s*', '' | Where-Object { ([Convert]::ToUInt64($_, 16) -band 2) -ne 0 }).Count -gt 0
        $script:Started = [System.Collections.Generic.List[object]]::new()
    }

    AfterAll {
        foreach ($Proc in @($script:Started))
        {
            try { if (-not $Proc.HasExited) { $Proc.Kill($true); $null = $Proc.WaitForExit(10000) } }
            catch { Write-Verbose ('process already gone: {0}' -f $_.Exception.Message) }
        }
        if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'stops collecting in a sequential run, says what to do, exits 2, and -Resume after a new sign-in collects the rest' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 3
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $First = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[1])

        $First.Called | Should -Be @($Ids[0], $Ids[1]) -Because ("the subscription after the one that met the lost sign-in is not started:`n" + $First.Why)
        $Stop = @($First.Text | Where-Object { $_.Contains(('ERROR: The sign-in to Azure for tenant {0} ran out and cannot be renewed without you, so this run collects no more subscriptions' -f $script:Tenant), [System.StringComparison]::Ordinal) })
        $Stop | Should -HaveCount 1 -Because $First.Why
        $Stop[0] | Should -BeLike ('*Sign in again (Connect-AzAccount -Tenant {0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, unless the end of this run says to start a new run.' -f $script:Tenant) -Because $First.Why
        # The one that met it and the one after it, in the order of their ids.
        $Named = @($Subs[1], $Subs[2] | Sort-Object -Property Id -Culture 'en-US' | ForEach-Object { $_.Name }) -join ', '
        @($First.Text | Where-Object { $_ -eq ('Sign-In Ran Out:         2 ({0}) - the sign-in to Azure ran out and could not be renewed without you, so the run did not collect them; no failed run is counted for them' -f $Named) }) | Should -HaveCount 1 -Because $First.Why
        @($First.Text | Where-Object { $_ -like 'Subscriptions Failed:*' }) | Should -HaveCount 0 -Because ("the sign-in stopped Sub 2, not Sub 2 itself:`n" + $First.Why)
        $At = [array]::FindIndex($First.Text, [Predicate[string]] { param($L) $L -like ('Sign in again (Connect-AzAccount -Tenant {0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to collect what is left:' -f $script:Tenant) })
        $At | Should -BeGreaterOrEqual 0 -Because $First.Why
        $First.Text[$At + 1] | Should -Match '\./Run-AllSubscriptions\.ps1 -TenantID .* -Resume' -Because $First.Why
        $First.ExitCode | Should -Be 2 -Because $First.Why
        @($First.Text | Where-Object { $_.Contains($script:ExitTwoLine, [System.StringComparison]::Ordinal) }) | Should -HaveCount 1 -Because ("the exit code's reason names the stop:`n" + $First.Why)
        # The state is kept, with the completed one; no failed run is counted
        # for the one that met it (it was on no retry list, so it is not put
        # there) nor for the one not started.
        $State = Get-ResumeStateText -CaseHome $CaseHome
        $State | Should -Match ([regex]::Escape($Ids[0])) -Because 'the state is kept and holds the completed subscription'
        $State | Should -Not -Match ([regex]::Escape('Resource Graph query failed')) -Because 'the sign-in stopped the one that met it, not the subscription itself'
        Get-ResumeStateIds -CaseHome $CaseHome -Key 'FailedAttempts' | Should -BeNullOrEmpty -Because 'no failed run is counted for the one whose collection met the lost sign-in'
        $State | Should -Not -Match ([regex]::Escape($Ids[2])) -Because 'nothing is counted for a subscription the run did not start'

        # The operator signs in again; the same command with -Resume carries on.
        Remove-Item -LiteralPath (Join-Path $CaseHome 'signin-lost') -Force
        $Second = Invoke-Step -CaseHome $CaseHome -Subs $Subs -ExtraArguments @('-Resume')

        @($Second.Called | Sort-Object) | Should -Be @(@($Ids[1], $Ids[2]) | Sort-Object) -Because ("the completed one is skipped, the other two are collected:`n" + $Second.Why)
        @($Second.Text | Where-Object { $_ -like 'Sign-In Ran Out:*' }) | Should -HaveCount 0
        $Second.ExitCode | Should -Be 0 -Because $Second.Why
    }

    # A host where .NET runs in globalization-invariant mode (some slim containers) can make no culture but the
    # invariant one: a sort given -Culture 'en-US' throws.
    # https://learn.microsoft.com/en-us/dotnet/core/runtime-config/globalization#invariant-mode
    It 'names the subscription it did not start under Sign-In Ran Out on a host in .NET globalization-invariant mode, with no error' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 3
        $Ids = @($Subs | ForEach-Object { $_.Id })
        $Saved = $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT
        try
        {
            $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1'
            $Run = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[1])
        }
        finally { $env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = $Saved }
        # The one that met it and the one after it, in the order of their ids, as in the case above.
        $Named = @($Subs[1], $Subs[2] | Sort-Object -Property Id -Culture 'en-US' | ForEach-Object { $_.Name }) -join ', '
        @($Run.Text | Where-Object { $_ -like ('Sign-In Ran Out:*2 ({0})*' -f $Named) }) | Should -HaveCount 1 -Because $Run.Why
        $Run.ExitCode | Should -Be 2 -Because $Run.Why
        # The text of the error .NET gives for a culture it cannot make.
        $Run.Why | Should -Not -Match 'is an invalid culture identifier' -Because 'no sort may fail for want of a culture'
    }

    It 'says at the end what fixes the sign-in also when the last subscription met it, for the cause it names' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 2
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $Run = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[1]) -LostText 'AADSTS50057: The user account is disabled.'

        $Run.Called | Should -Be @($Ids[0], $Ids[1]) -Because $Run.Why
        @($Run.Text | Where-Object { $_.Contains(('so this run collects no more subscriptions; what it collected is kept. The account is disabled: an administrator enables it, or sign in with another account (Connect-AzAccount -Tenant {0})' -f $script:Tenant), [System.StringComparison]::Ordinal) }) | Should -HaveCount 1 -Because $Run.Why
        @($Run.Text | Where-Object { $_ -eq 'Sign-In Ran Out:         1 (Sub 2) - the sign-in to Azure ran out and could not be renewed without you, so the run did not collect them; no failed run is counted for them' }) | Should -HaveCount 1 -Because $Run.Why
        $At = [array]::FindIndex($Run.Text, [Predicate[string]] { param($L) $L -like ('The account is disabled: an administrator enables it, or sign in with another account (Connect-AzAccount -Tenant {0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to collect what is left:' -f $script:Tenant) })
        $At | Should -BeGreaterOrEqual 0 -Because $Run.Why
        $Run.Text[$At + 1] | Should -Match '\./Run-AllSubscriptions\.ps1 -TenantID .* -Resume' -Because $Run.Why
        $Run.ExitCode | Should -Be 2 -Because $Run.Why
        # The state is kept with the completed one, and the one that met the
        # lost sign-in is on no list: a run with -Resume collects it.
        $State = Get-ResumeStateText -CaseHome $CaseHome
        $State | Should -Match ([regex]::Escape($Ids[0])) -Because ('the state is kept while a subscription is not collected:' + "`n" + $Run.Why)
        Get-ResumeStateIds -CaseHome $CaseHome -Key 'FailedAttempts' | Should -BeNullOrEmpty -Because 'no failed run is counted for the one whose collection met the lost sign-in'
        Remove-Item -LiteralPath (Join-Path $CaseHome 'signin-lost') -Force
        $Next = Invoke-Step -CaseHome $CaseHome -Subs $Subs -ExtraArguments @('-Resume')
        $Next.Called | Should -Be @($Ids[1]) -Because ("the run with -Resume collects only the one the sign-in stopped:`n" + $Next.Why)
        $Next.ExitCode | Should -Be 0 -Because $Next.Why
    }

    # A subscription that takes longer than the sign-in lasts stops every run it is in. Collected
    # in the order of the listing each time, it would keep those behind it from being collected.
    It 'collects the subscription the sign-in ran out on after all others in the next run, and only it in the run after that' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 4
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $First = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0])
        $First.Called | Should -Be @($Ids[0]) -Because $First.Why
        Restore-SignIn -CaseHome $CaseHome
        $Second = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0]) -ExtraArguments @('-Resume')
        $Second.Called | Should -Be @($Ids[1], $Ids[2], $Ids[3], $Ids[0]) -Because ("every other subscription gets its turn first:`n" + $Second.Why)
        $Second.ExitCode | Should -Be 2 -Because $Second.Why
        @(Get-ResumeStateIds -CaseHome $CaseHome -Key 'CompletedSubscriptionIds' | Sort-Object) | Should -Be @($Ids[1..3] | Sort-Object)
        Restore-SignIn -CaseHome $CaseHome
        $Third = Invoke-Step -CaseHome $CaseHome -Subs $Subs -ExtraArguments @('-Resume')
        $Third.Called | Should -Be @($Ids[0]) -Because ("the others are collected once, by the run before:`n" + $Third.Why)
        $Third.ExitCode | Should -Be 0 -Because $Third.Why
    }

    It 'names the subscription a stream was collecting for the end of the next run, and none it did not start' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 4
        $Ids = @($Subs | ForEach-Object { $_.Id })

        # Stream 0 has Sub 1 and Sub 3. Stream 1 can meet the lost sign-in too.
        $First = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0]) -Streams 2
        $First.ExitCode | Should -Be 2 -Because $First.Why
        Get-ResumeStateIds -CaseHome $CaseHome -Key 'CollectLastSubscriptionIds' | Should -Contain $Ids[0] -Because $First.Why
        Get-ResumeStateIds -CaseHome $CaseHome -Key 'CollectLastSubscriptionIds' | Should -Not -Contain $Ids[2] -Because $First.Why
        Restore-SignIn -CaseHome $CaseHome
        $Second = Invoke-Step -CaseHome $CaseHome -Subs $Subs -Streams 2 -ExtraArguments @('-Resume')
        @(@($First.Called) + @($Second.Called) | Sort-Object -Unique) | Should -Be @($Ids | Sort-Object) -Because 'none is left out'
        @($Second.Called | Group-Object | Where-Object { $_.Count -gt 1 }) | Should -BeNullOrEmpty -Because 'none is collected twice'
        $Second.ExitCode | Should -Be 0 -Because $Second.Why
    }

    It 'with two streams collects the subscription the sign-in ran out on last in its stream' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 4
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $null = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0])
        Restore-SignIn -CaseHome $CaseHome
        # Sub 2, Sub 3, Sub 4, Sub 1: stream 0 has Sub 2 and Sub 4, stream 1 has Sub 3 and Sub 1.
        $Second = Invoke-Step -CaseHome $CaseHome -Subs $Subs -Streams 2 -ExtraArguments @('-Resume')
        $Second.Called | Should -HaveCount 4 -Because $Second.Why
        $Second.Called.IndexOf($Ids[0]) | Should -BeGreaterThan $Second.Called.IndexOf($Ids[2]) -Because $Second.Why
        $Second.ExitCode | Should -Be 0 -Because $Second.Why
    }

    It 'with -ResumeFailedOnly too collects the subscription the sign-in ran out on after all others' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 3
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $null = Invoke-Step -CaseHome $CaseHome -Subs $Subs -IncompleteIds $Ids
        $First = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0]) -ExtraArguments @('-ResumeFailedOnly')
        $First.Called | Should -Be @($Ids[0]) -Because $First.Why
        Restore-SignIn -CaseHome $CaseHome
        $Second = Invoke-Step -CaseHome $CaseHome -Subs $Subs -ExtraArguments @('-ResumeFailedOnly')
        $Second.Called | Should -Be @($Ids[1], $Ids[2], $Ids[0]) -Because $Second.Why
        $Second.ExitCode | Should -Be 0 -Because $Second.Why
    }

    # A sign-in that runs out while the metrics or the consumption of a subscription are read
    # leaves its report without them: the next subscription is the first one that fails.
    It 'collects last the subscription before it too when that one was left without some of its data<Where>' -ForEach @(
        @{ Where = ''; Streams = 1; Count = 3; Long = 0; Met = 1; Other = 2 }
        @{ Where = ' in a stream'; Streams = 2; Count = 6; Long = 0; Met = 2; Other = 4 }
    ) {
        $CaseHome = New-CaseHome
        $Subs = New-Subs $Count
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $First = Invoke-Step -CaseHome $CaseHome -Subs $Subs -IncompleteIds @($Ids[$Long]) -LostIds @($Ids[$Met]) -Streams $Streams
        $First.Called | Should -Contain $Ids[$Met] -Because $First.Why
        $Last = @(Get-ResumeStateIds -CaseHome $CaseHome -Key 'CollectLastSubscriptionIds')
        $Last[-1] | Should -Be $Ids[$Long] -Because $First.Why
        $Last | Should -Contain $Ids[$Met]
        $Last | Should -Not -Contain $Ids[$Other]
        Restore-SignIn -CaseHome $CaseHome
        $Second = Invoke-Step -CaseHome $CaseHome -Subs $Subs -Streams 1 -ExtraArguments @('-Resume')
        $Second.Called[-1] | Should -Be $Ids[$Long] -Because $Second.Why
        $Second.Called.IndexOf($Ids[$Other]) | Should -BeLessThan $Second.Called.IndexOf($Ids[$Met]) -Because $Second.Why
        $Second.ExitCode | Should -Be 0 -Because $Second.Why
    }

    It 'collects in the order of the listing <Case>' -ForEach @(
        @{ Case = 'when the resume state file has no list of those to collect last'; Extra = '-Resume'; DropList = $true }
        @{ Case = 'in a new run'; Extra = '-Fresh'; DropList = $false }
    ) {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 3
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $null = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0])
        Restore-SignIn -CaseHome $CaseHome
        if ($DropList)
        {
            $StateFile = @(Get-ChildItem -LiteralPath (Join-Path $CaseHome 'InventoryReports') -Force -File -Filter '.resume-state-*.json')[0].FullName
            $State = Get-Content -LiteralPath $StateFile -Raw | ConvertFrom-Json
            $State.PSObject.Properties.Remove('CollectLastSubscriptionIds')
            Set-Content -LiteralPath $StateFile -Value ($State | ConvertTo-Json -Depth 6) -Encoding utf8
        }
        $Second = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[1]) -ExtraArguments @($Extra)
        $Second.Called | Should -Be @($Ids[0], $Ids[1]) -Because $Second.Why
        Get-ResumeStateIds -CaseHome $CaseHome -Key 'CollectLastSubscriptionIds' | Should -Be @($Ids[1]) -Because 'the list is this run''s own'
    }

    It 'stops each parallel stream whose sign-in ran out after the subscription that met it, and exits 2' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 4
        $Ids = @($Subs | ForEach-Object { $_.Id })

        # Every subscription is one whose collection meets a lost sign-in, so each
        # stream's first subscription meets it and its second is not started.
        $Run = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds $Ids -Streams 2

        $Run.Called | Should -HaveCount 2 -Because ("each of the two streams tries one subscription only:`n" + $Run.Why)
        # The two whose collection met it and the two not started, in the order of their ids.
        $Named = @($Subs | Sort-Object -Property Id -Culture 'en-US' | ForEach-Object { $_.Name }) -join ', '
        @($Run.Text | Where-Object { $_ -eq ('Sign-In Ran Out:         4 ({0}) - the sign-in to Azure ran out and could not be renewed without you, so the run did not collect them; no failed run is counted for them' -f $Named) }) | Should -HaveCount 1 -Because $Run.Why
        @($Run.Text | Where-Object { $_ -like 'Subscriptions Failed:*' }) | Should -HaveCount 0 -Because ("the sign-in stopped them, not the subscriptions themselves:`n" + $Run.Why)
        $Run.ExitCode | Should -Be 2 -Because $Run.Why
        @($Run.Text | Where-Object { $_.Contains($script:ExitTwoLine, [System.StringComparison]::Ordinal) }) | Should -HaveCount 1 -Because $Run.Why
        # No failed run is counted for any of them, and the state is kept.
        $State = Get-ResumeStateText -CaseHome $CaseHome
        $State | Should -Not -BeNullOrEmpty -Because ("the state is kept while a subscription is not collected:`n" + $Run.Why)
        Get-ResumeStateIds -CaseHome $CaseHome -Key 'FailedAttempts' | Should -BeNullOrEmpty -Because 'no failed run is counted for any of them'
        Get-ResumeStateIds -CaseHome $CaseHome -Key 'CompletedSubscriptionIds' | Should -BeNullOrEmpty -Because 'none was collected'
    }

    It 'says at the end what fixes the sign-in when each stream''s last subscription met it, for the cause the streams name' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 2
        $Ids = @($Subs | ForEach-Object { $_.Id })

        # One subscription a stream, each meets the stop: no stream has a
        # subscription left to name, so only the cause they name tells the advice.
        $Run = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds $Ids -LostText 'AADSTS7000222: The provided client secret keys for app are expired.' -Streams 2

        $Run.Called | Should -HaveCount 2 -Because $Run.Why
        $Named = @($Subs | Sort-Object -Property Id -Culture 'en-US' | ForEach-Object { $_.Name }) -join ', '
        @($Run.Text | Where-Object { $_ -eq ('Sign-In Ran Out:         2 ({0}) - the sign-in to Azure ran out and could not be renewed without you, so the run did not collect them; no failed run is counted for them' -f $Named) }) | Should -HaveCount 1 -Because $Run.Why
        @($Run.Text | Where-Object { $_ -like ("The service principal's client secret was refused (it expired or was removed): create a new secret for the app and sign in with it (Connect-AzAccount -ServicePrincipal -Tenant {0}), then run the same command without -Fresh or -ResumeFailedOnly, with -Resume, to collect what is left:" -f $script:Tenant) }) | Should -HaveCount 1 -Because $Run.Why
        $Run.ExitCode | Should -Be 2 -Because $Run.Why
    }

    # -ParallelStreams 2 with one subscription to collect runs it in the wrapper's
    # own process, in the path for one subscription left.
    It 'stops as any Ctrl+C does when Ctrl+C comes during the token check<Where>: the Interrupted line and exit 130' -ForEach @(
        @{ Where = ''; Streams = 1; Count = 2; OneLeft = 0 }
        @{ Where = ' of a parallel run with one subscription to collect'; Streams = 2; Count = 1; OneLeft = 1 }
    ) {
        if (-not $script:Perl -and $script:SigIntIgnored) { Set-ItResult -Skipped -Because 'this test process ignores Ctrl+C (SIGINT), so the run it starts would too, and perl is not there to set it back'; return }
        $CaseHome = New-CaseHome
        $Subs = New-Subs $Count
        $Ids = @($Subs | ForEach-Object { $_.Id })
        $File = New-Scenario -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0]) -HoldCheck

        # The wrapper as Invoke-RdaWrapperProcess starts it, through perl or sh.
        $Command = @((Join-Path $PSHOME 'pwsh'), '-NoLogo', '-NoProfile', '-NonInteractive', '-File', $script:Tool.Wrapper, '-TenantID', $script:Tenant, '-ParallelStreams', [string]$Streams)
        if ($script:Perl)
        {
            $Info = [System.Diagnostics.ProcessStartInfo]::new($script:Perl.Source)
            $Launcher = @('-e', '$SIG{INT} = "DEFAULT"; exec { $ARGV[0] } @ARGV or die "exec: $!"')
        }
        else
        {
            $Info = [System.Diagnostics.ProcessStartInfo]::new('/bin/sh')
            $Launcher = @('-c', 'exec "$@"', 'sh')
        }
        foreach ($Arg in @($Launcher + $Command)) { $Info.ArgumentList.Add($Arg) }
        $Info.UseShellExecute = $false
        $Info.RedirectStandardInput = $true
        $Info.RedirectStandardOutput = $true
        $Info.RedirectStandardError = $true
        $Info.Environment['HOME'] = $CaseHome
        $Info.Environment['PSModulePath'] = $script:Tool.Modules
        $Info.Environment['POWERSHELL_TELEMETRY_OPTOUT'] = '1'
        $Info.Environment['PATH'] = $script:Tool.Bin + [IO.Path]::PathSeparator + $env:PATH
        $Info.Environment['RDA_STANDIN_AZURE'] = $File
        $Info.Environment['RDA_STANDIN_HOME'] = $CaseHome
        $Info.Environment['NO_COLOR'] = '1'
        $Proc = [System.Diagnostics.Process]::Start($Info)
        $script:Started.Add($Proc)
        $Proc.StandardInput.Close()
        $Out = $Proc.StandardOutput.ReadToEndAsync()
        $Err = $Proc.StandardError.ReadToEndAsync()

        $Held = Join-Path $CaseHome 'check-held'
        $Deadline = (Get-Date).AddSeconds(120)
        while (-not (Test-Path -LiteralPath $Held) -and -not $Proc.HasExited -and (Get-Date) -lt $Deadline) { Start-Sleep -Milliseconds 200 }
        $Why = { "Output: " + ([string]$Out.Result) + "`nError: " + ([string]$Err.Result) }
        if (-not (Test-Path -LiteralPath $Held))
        {
            if (-not $Proc.HasExited) { $Proc.Kill($true) }
            $null = $Proc.WaitForExit(10000)
            throw ('The token check after the failed subscription was not held within 120 seconds. ' + (& $Why))
        }
        Start-Sleep -Seconds 1
        & kill -s INT $Proc.Id
        if (-not $Proc.WaitForExit(120000)) { $Proc.Kill($true); $null = $Proc.WaitForExit(10000); throw ('The run did not end within 120 seconds of the Ctrl+C. ' + (& $Why)) }
        $Proc.WaitForExit()
        $Text = @(([string]$Out.Result -replace "`e\[[0-9;?]*[A-Za-z]", '') -split "`r?`n")

        $Proc.ExitCode | Should -Be 130 -Because (& $Why)
        @($Text | Where-Object { $_ -like 'Interrupted (Ctrl+C) before all subscriptions were processed.*' }) | Should -HaveCount 1 -Because (& $Why)
        @($Text | Where-Object { $_ -like 'ERROR: The sign-in to Azure for tenant*' }) | Should -HaveCount 0 -Because 'the check was stopped before it gave an answer'
        @($Text | Where-Object { $_ -eq 'Only one subscription to process; running sequentially.' }) | Should -HaveCount $OneLeft -Because (& $Why)
    }

    # One check state for the run, and one for each stream (New-RdaSignInCheckState):
    # once a token check got no answer, a later failed subscription makes none.
    It 'makes one token check in a sequential run when the first check gets no answer and two more subscriptions fail' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 3
        $Ids = @($Subs | ForEach-Object { $_.Id })

        $Run = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds @($Ids[0]) -CheckNoAnswer

        $Run.Called | Should -Be $Ids -Because ("a check with no answer stops nothing, so each subscription is tried:`n" + $Run.Why)
        @(Get-TokenCheckProcessIds -CaseHome $CaseHome) | Should -HaveCount 1 -Because ("the first failure's check got no answer, so the next two make none:`n" + $Run.Why)
        @($Run.Text | Where-Object { $_ -like 'ERROR: The sign-in to Azure for tenant*' }) | Should -HaveCount 0 -Because $Run.Why
    }

    It 'makes one token check in each parallel stream when its first check gets no answer and two more of its subscriptions fail' {
        $CaseHome = New-CaseHome
        $Subs = New-Subs 6
        $Ids = @($Subs | ForEach-Object { $_.Id })

        # Two streams of three subscriptions each, and every collection fails.
        $Run = Invoke-Step -CaseHome $CaseHome -Subs $Subs -LostIds $Ids -Streams 2 -CheckNoAnswer

        @($Run.Called | Sort-Object) | Should -Be @($Ids | Sort-Object) -Because ("a check with no answer stops no stream, so each subscription is tried:`n" + $Run.Why)
        $PerStream = @(Get-TokenCheckProcessIds -CaseHome $CaseHome | Group-Object | ForEach-Object { $_.Count })
        $PerStream | Should -Be @(1, 1) -Because ("each stream's first failure's check got no answer, so its next two make none:`n" + $Run.Why)
        @($Run.Text | Where-Object { $_ -like '*The sign-in to Azure for tenant*' }) | Should -HaveCount 0 -Because $Run.Why
    }
}
