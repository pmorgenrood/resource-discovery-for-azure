# A sign-in token request that got no answer, in the AVD user count calls
# Run with: Invoke-Pester ./Tests/AVDUsersSignInTimeout.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Before a call is sent, Az asks the sign-in libraries for a token. When that request gets no answer in time, the
# error names the sign-in, and the library error inside it has a status of 0: MSAL's MsalServiceException has an
# int StatusCode (https://learn.microsoft.com/en-us/dotnet/api/microsoft.identity.client.msalserviceexception.statuscode),
# which no HTTP answer set, over the timeout
# (https://github.com/AzureAD/microsoft-authentication-library-for-dotnet/blob/main/src/client/Microsoft.Identity.Client/Http/HttpManager.cs).
# Read as an answer of Azure, that 0 would make the error a refusal: the pool would be marked as not readable,
# with advice about rights, no row and no entry in the incomplete list. It is a failure of the network: the
# collector waits for Azure and asks again, and when the wait gives up the pool is named as not read.
# A refusal stays a refusal: a status above 0, or a status of 0 with no network error inside.
#
# The seam: the real collector in a fresh session, with the errors built from the sign-in libraries' own types
# (Azure.Identity.AuthenticationFailedException over Microsoft.Identity.Client.MsalServiceException), read from
# the files of the installed Az.Accounts module. The files are loaded as libraries only: no module is imported,
# no sign-in is made and no call is sent. A fresh session, so the libraries are not left in the session of the
# other tests. Where Az.Accounts is not installed the test is skipped; Tests/AVDUsers.Tests.ps1 holds the same
# cases on a stand-in with the same shape.

Describe 'An AVD user count call whose sign-in token request got no answer' {
    BeforeAll {
        $Root = Split-Path $PSScriptRoot -Parent
        $Child = @'
param([string]$Root)
$ErrorActionPreference = 'Stop'
$Module = @(Get-Module -ListAvailable -Name Az.Accounts | Sort-Object -Property Version -Descending)[0]
$Lib = $null
if ($null -ne $Module)
{
    $Found = @(Get-ChildItem -LiteralPath $Module.ModuleBase -Recurse -File -Filter 'Microsoft.Identity.Client.dll' | Where-Object { Test-Path -LiteralPath (Join-Path $_.DirectoryName 'Azure.Identity.dll') })
    if ($Found.Count -gt 0) { $Lib = $Found[0].DirectoryName }
}
if ($null -eq $Lib) { 'NOLIB'; exit 0 }
foreach ($Name in 'Microsoft.Identity.Client.dll', 'Azure.Core.dll', 'Azure.Identity.dll') { $null = [System.Reflection.Assembly]::LoadFrom((Join-Path $Lib $Name)) }
# Azure PowerShell's own wrapper of a failed token request (AzPSArgumentException over the sign-in library's error),
# from the module's own assemblies; its message starts with the module's InvalidArmContext text.
# https://github.com/Azure/azure-powershell/blob/main/src/Accounts/Authentication/Factories/AuthenticationFactory.cs
foreach ($Name in 'Microsoft.Azure.PowerShell.Common.dll', 'Microsoft.Azure.PowerShell.Authentication.dll') { try { $null = [System.Reflection.Assembly]::LoadFrom((Join-Path $Module.ModuleBase $Name)) } catch { $null = $_ } }
$AzType = @([System.AppDomain]::CurrentDomain.GetAssemblies() | ForEach-Object { $_.GetType('Microsoft.Azure.Commands.Common.Exceptions.AzPSArgumentException', $false) } | Where-Object { $null -ne $_ })[0]
$ArmText = $null
$ResType = @([System.AppDomain]::CurrentDomain.GetAssemblies() | ForEach-Object { $_.GetType('Microsoft.Azure.Commands.Common.Authentication.Properties.Resources', $false) } | Where-Object { $null -ne $_ })[0]
if ($null -ne $ResType) { $ArmText = [string]$ResType.GetProperty('InvalidArmContext', [System.Reflection.BindingFlags]'Public, NonPublic, Static').GetValue($null) }
'AZTYPE {0}' -f ($null -ne $AzType -and -not [string]::IsNullOrEmpty($ArmText))
function New-AzWrapped([System.Exception]$Inner)
{
    $Ctor = @($AzType.GetConstructors() | Where-Object { $P = @($_.GetParameters()); $P.Count -ge 2 -and $P[0].ParameterType -eq [string] -and $P[1].ParameterType -eq [System.Exception] } | Sort-Object { @($_.GetParameters()).Count })[0]
    $CtorArgs = @(($ArmText + [System.Environment]::NewLine + $Inner.Message), $Inner) + @(@($Ctor.GetParameters()) | Select-Object -Skip 2 | ForEach-Object { if ($_.HasDefaultValue) { $_.DefaultValue } elseif ($_.ParameterType.IsValueType) { [System.Activator]::CreateInstance($_.ParameterType) } else { $null } })
    $Ctor.Invoke($CtorArgs)
}
. (Join-Path $Root 'Functions/Common.Functions.ps1')
# The reader of Retry-After that a run has loaded (Get-AzGraphRetryAfterSeconds).
. (Join-Path $Root 'Functions/ResourceInventory.Functions.ps1')
# The sign-in library's error for a token request answered with $Status and Retry-After: the answer's headers are
# kept on the error (MsalServiceException.Headers).
# https://learn.microsoft.com/en-us/dotnet/api/microsoft.identity.client.msalserviceexception.headers
function New-Throttled([int]$Status, [double]$RetryAfterSeconds)
{
    $E = [Microsoft.Identity.Client.MsalServiceException]::new('request_throttled', 'Your app has been throttled by AAD due to too many requests.', $Status)
    $Answer = [System.Net.Http.HttpResponseMessage]::new()
    $Answer.Headers.RetryAfter = [System.Net.Http.Headers.RetryConditionHeaderValue]::new([timespan]::FromSeconds($RetryAfterSeconds))
    $null = [Microsoft.Identity.Client.MsalServiceException].GetProperty('Headers').GetSetMethod($true).Invoke($E, @(, $Answer.Headers))
    $E
}

$Sub = '00000000-1111-2222-3333-444444444444'
$Pool = "/subscriptions/$Sub/resourcegroups/rg-vdi/providers/microsoft.desktopvirtualization/hostpools/pool-a"
$Workspace = "/subscriptions/$Sub/resourcegroups/rg-vdi/providers/microsoft.operationalinsights/workspaces/law-one"
$Global:SignInTest = @{
    Settings  = (@{ value = @(@{ name = 'to-law'; properties = @{ workspaceId = $Workspace; logs = @(@{ category = 'Connection'; enabled = $true }) } }) } | ConvertTo-Json -Depth 10 -Compress)
    Workspace = (@{ properties = @{ customerId = 'aaaaaaaa-0000-0000-0000-000000000001' } } | ConvertTo-Json -Depth 10 -Compress)
    Answer    = (@{ tables = @(@{ name = 'PrimaryResult'; columns = @(@('Level', 'Pool', 'Host', 'MonthlyUsers', 'PeakConcurrentSessions', 'ConnectionCount') | ForEach-Object { @{ name = $_; type = 'string' } }); rows = @(, @('HostPool', $Pool, '', 7, 4, 52)) }) } | ConvertTo-Json -Depth 10 -Compress)
}
function Global:Write-Log { param([string]$Message, [string]$Severity, [switch]$NoConsole, [switch]$ToDebugLog) $Global:SignInTest.Log.Add($Message) }
function Global:Get-AzContext { [pscustomobject]@{ Name = 'made-up context'; Environment = $null; Account = $null } }
function Global:Start-Sleep { param($Seconds) $Global:SignInTest.Sleeps++; $Global:SignInTest.Waited.Add([double]$Seconds) }
function Global:Wait-RdaNetworkRecovery
{
    param($Activity, $ScheduleSeconds, $BudgetSeconds, $Exception)
    $Global:SignInTest.Waits++
    if (-not $Global:SignInTest.WaitAnswers) { $Global:RdaNetworkDown = $true }
    [bool]$Global:SignInTest.WaitAnswers
}
# The first Logs query fails with the case's error (every query with FailAll; the first diagnostic-settings call
# instead with FailOn 'settings'); every other call answers.
function Global:Invoke-AzRestMethod
{
    [CmdletBinding()] param($Uri, $ResourceId, $Path, $Method, $Payload)
    $Target = if ($Uri) { [string]$Uri } else { [string]$Path }
    if ($Target -match 'diagnosticSettings')
    {
        $Global:SignInTest.SettingsCalls++
        if ($Global:SignInTest.FailOn -eq 'settings' -and $Global:SignInTest.SettingsCalls -eq 1) { throw $Global:SignInTest.Failure }
        return [pscustomobject]@{ StatusCode = 200; Content = $Global:SignInTest.Settings }
    }
    if ($Target -match 'workspaces/law-one\?') { return [pscustomobject]@{ StatusCode = 200; Content = $Global:SignInTest.Workspace } }
    $Global:SignInTest.Queries++
    if ($Global:SignInTest.FailOn -ne 'settings' -and ($Global:SignInTest.Queries -eq 1 -or $Global:SignInTest.FailAll)) { throw $Global:SignInTest.Failure }
    return [pscustomobject]@{ StatusCode = 200; Content = $Global:SignInTest.Answer }
}

$Timeout = { [System.Threading.Tasks.TaskCanceledException]::new('The operation was canceled.') }
$Cases = @(
    @{ Name = 'no answer, Azure answers again'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: Request to the endpoint timed out.', [Microsoft.Identity.Client.MsalServiceException]::new('request_timeout', 'Request to the endpoint timed out.', (& $Timeout))) } }
    @{ Name = 'no answer, the wait gives up'; WaitAnswers = $false; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: Request to the endpoint timed out.', [Microsoft.Identity.Client.MsalServiceException]::new('request_timeout', 'Request to the endpoint timed out.', (& $Timeout))) } }
    @{ Name = 'refused with status 401'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: AADSTS7000215: Invalid client secret provided.', [Microsoft.Identity.Client.MsalServiceException]::new('invalid_client', 'AADSTS7000215: Invalid client secret provided.', 401, (& $Timeout))) } }
    @{ Name = 'refused with status 403'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: AADSTS50105: The signed in user is not assigned to a role for the application.', [Microsoft.Identity.Client.MsalServiceException]::new('access_denied', 'AADSTS50105: The signed in user is not assigned to a role for the application.', 403, (& $Timeout))) } }
    @{ Name = 'refused with no status and no network error inside'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: AADSTS50076: You must use multi-factor authentication.', [Microsoft.Identity.Client.MsalServiceException]::new('invalid_grant', 'AADSTS50076: You must use multi-factor authentication.')) } }
    @{ Name = 'answered 503 by the sign-in service'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: Service is unavailable to process the request.', [Microsoft.Identity.Client.MsalServiceException]::new('service_not_available', 'Service is unavailable to process the request.', 503)) } }
    @{ Name = 'answered 429 with Retry-After 7 by the sign-in service'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: Your app has been throttled by AAD due to too many requests.', (New-Throttled -Status 429 -RetryAfterSeconds 7)) } }
    # The request-loop refusal of a user sign-in: no 429, an error that asks for a new sign-in.
    # https://learn.microsoft.com/en-us/entra/msal/dotnet/advanced/client-and-server-throttling
    @{ Name = 'refused as a request loop'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: AADSTS50196: The server terminated an operation because it encountered a loop while processing a request.', [Microsoft.Identity.Client.MsalUiRequiredException]::new('invalid_grant', 'AADSTS50196: The server terminated an operation because it encountered a loop while processing a request.')) } }
    @{ Name = 'answered 429 by the sign-in service'; WaitAnswers = $true; Make = { [Azure.Identity.AuthenticationFailedException]::new('AzurePowerShellCredential authentication failed: Your app has been throttled by AAD due to too many requests.', [Microsoft.Identity.Client.MsalServiceException]::new('request_throttled', 'Your app has been throttled by AAD due to too many requests.', 429)) } }
)
if ($null -ne $AzType -and -not [string]::IsNullOrEmpty($ArmText))
{
    $Cases += @(
        @{ Name = 'Azure PowerShell wraps a 503 of the token request, once'; WaitAnswers = $true; Make = { New-AzWrapped ([Microsoft.Identity.Client.MsalServiceException]::new('service_not_available', 'Service is unavailable to process the request.', 503)) } }
        @{ Name = 'Azure PowerShell wraps a 429 of the token request, once'; WaitAnswers = $true; Make = { New-AzWrapped ([Microsoft.Identity.Client.MsalServiceException]::new('request_throttled', 'Your app has been throttled by AAD due to too many requests.', 429)) } }
        @{ Name = 'Azure PowerShell wraps a 503 of the token request, on every query'; WaitAnswers = $true; FailAll = $true; Make = { New-AzWrapped ([Microsoft.Identity.Client.MsalServiceException]::new('service_not_available', 'Service is unavailable to process the request.', 503)) } }
        @{ Name = 'Azure PowerShell wraps a 429 of the token request, on every query'; WaitAnswers = $true; FailAll = $true; Make = { New-AzWrapped ([Microsoft.Identity.Client.MsalServiceException]::new('request_throttled', 'Your app has been throttled by AAD due to too many requests.', 429)) } }
        @{ Name = 'Azure PowerShell wraps a 429 with Retry-After 7 of the token request, on every query'; WaitAnswers = $true; FailAll = $true; Make = { New-AzWrapped (New-Throttled -Status 429 -RetryAfterSeconds 7) } }
        @{ Name = 'Azure PowerShell wraps a 503 of the token request of the diagnostic-settings call, once'; WaitAnswers = $true; FailOn = 'settings'; Make = { New-AzWrapped ([Microsoft.Identity.Client.MsalServiceException]::new('service_not_available', 'Service is unavailable to process the request.', 503)) } }
        @{ Name = 'Azure PowerShell wraps a 401 of the token request'; WaitAnswers = $true; Make = { New-AzWrapped ([Microsoft.Identity.Client.MsalServiceException]::new('invalid_client', 'AADSTS7000215: Invalid client secret provided.', 401)) } }
        @{ Name = 'Azure PowerShell wraps a 403 of the token request'; WaitAnswers = $true; Make = { New-AzWrapped ([Microsoft.Identity.Client.MsalServiceException]::new('access_denied', 'AADSTS50105: The signed in user is not assigned to a role for the application.', 403)) } }
    )
}
foreach ($Case in $Cases)
{
    $Failure = & $Case.Make
    $Global:SignInTest.Failure = $Failure
    $Global:SignInTest.WaitAnswers = $Case.WaitAnswers
    $Global:SignInTest.FailAll = [bool]$Case.FailAll
    $Global:SignInTest.FailOn = [string]$Case.FailOn
    $Global:SignInTest.SettingsCalls = 0
    $Global:SignInTest.Queries = 0
    $Global:SignInTest.Waits = 0
    $Global:SignInTest.Sleeps = 0
    $Global:SignInTest.Waited = [System.Collections.Generic.List[double]]::new()
    $Global:SignInTest.Log = [System.Collections.Generic.List[string]]::new()
    $Global:RdaNetworkDown = $false
    $Types = @(); for ($E = $Failure; $null -ne $E; $E = $E.InnerException) { $Types += $E.GetType().FullName }
    $Status = $Failure.InnerException.StatusCode
    $Network = Test-RdaNetworkFailure -Exception $Failure
    $Resources = @([pscustomobject]@{ ID = $Pool; NAME = 'pool-a'; TYPE = 'microsoft.desktopvirtualization/hostpools'; LOCATION = 'westeurope'; RESOURCEGROUP = 'rg-vdi'; subscriptionId = $Sub; PROPERTIES = [pscustomobject]@{ hostPoolType = 'Pooled' } })
    $CollectorIncomplete = [System.Collections.Generic.List[string]]::new()
    $Rows = @(& (Join-Path $Root 'Services/Compute/AVDUsers.ps1') -Sub @([pscustomobject]@{ id = $Sub; Name = 'sub-vdi' }) -Resources $Resources -Task 'Processing' -ResourceIdDictionary $null)
    $NoAccess = @($Global:SignInTest.Log | Where-Object { $_.Contains('host pool pool-a not read: NoAccess.', [System.StringComparison]::Ordinal) }).Count
    'CASE {0} | TYPES {1} | STATUS {2} {3} | NETWORK {4} | QUERIES {5} | WAITS {6} | SLEEPS {7} | ROWS {8} | NOACCESS {9} | INCOMPLETE {10}' -f $Case.Name, ($Types -join ' > '), $Status, $Status.GetType().Name, $Network, $Global:SignInTest.Queries, $Global:SignInTest.Waits, $Global:SignInTest.Sleeps, $Rows.Count, $NoAccess, ($CollectorIncomplete -join ' / ')
    'SETTINGS {0} | {1}' -f $Case.Name, $Global:SignInTest.SettingsCalls
    'WAITED {0} | {1}' -f $Case.Name, (@($Global:SignInTest.Waited | ForEach-Object { $_.ToString([cultureinfo]::InvariantCulture) }) -join ',')
}
'@
        $Work = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('AvdSignInTimeout-{0}' -f [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Work -Force | Out-Null
        try
        {
            $File = Join-Path $Work 'child.ps1'
            Set-Content -LiteralPath $File -Value $Child -Encoding utf8
            $Info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
            foreach ($Arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $File, '-Root', $Root)) { $Info.ArgumentList.Add([string]$Arg) }
            $Info.UseShellExecute = $false
            $Info.RedirectStandardInput = $true
            $Info.RedirectStandardOutput = $true
            $Info.RedirectStandardError = $true
            $Proc = [System.Diagnostics.Process]::Start($Info)
            $Proc.StandardInput.Close()
            $StdOut = $Proc.StandardOutput.ReadToEndAsync()
            $StdErr = $Proc.StandardError.ReadToEndAsync()
            $script:Ended = $Proc.WaitForExit(120000)
            if (-not $script:Ended) { $Proc.Kill($true) }
            $Proc.WaitForExit()
            $script:ExitCode = $Proc.ExitCode
            $script:Out = @(([string]$StdOut.Result) -split "`r?`n" | Where-Object { $_.Length -gt 0 })
            $script:Why = ($script:Out -join "`n") + "`n" + [string]$StdErr.Result
        }
        finally { Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue }
        $script:NoLibrary = $script:Out -contains 'NOLIB'
        $script:Chain = 'Azure.Identity.AuthenticationFailedException > Microsoft.Identity.Client.MsalServiceException > System.Threading.Tasks.TaskCanceledException'
    }

    It 'the session with the sign-in libraries ends, with a result for each case' {
        $script:Ended | Should -BeTrue -Because $script:Why
        $script:ExitCode | Should -Be 0 -Because $script:Why
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        @($script:Out | Where-Object { $_.StartsWith('CASE ', [System.StringComparison]::Ordinal) }).Count | Should -Be $(if ($script:Out -contains 'AZTYPE True') { 17 } else { 9 }) -Because $script:Why
    }

    It 'waits for Azure and asks again: the pool is read, and no missing right is named' {
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        $script:Out | Should -Contain "CASE no answer, Azure answers again | TYPES $($script:Chain) | STATUS 0 Int32 | NETWORK True | QUERIES 2 | WAITS 1 | SLEEPS 0 | ROWS 1 | NOACCESS 0 | INCOMPLETE " -Because $script:Why
    }

    It 'names the pool as not read when the wait gives up, and sends no further call' {
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        $script:Out | Should -Contain "CASE no answer, the wait gives up | TYPES $($script:Chain) | STATUS 0 Int32 | NETWORK True | QUERIES 1 | WAITS 1 | SLEEPS 0 | ROWS 0 | NOACCESS 0 | INCOMPLETE AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed)." -Because $script:Why
    }

    It 'refuses a sign-in error with an HTTP status of <Status> at once, though a timeout is inside it' -ForEach @(
        @{ Status = 401 }
        @{ Status = 403 }
    ) {
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        $script:Out | Should -Contain "CASE refused with status $Status | TYPES $($script:Chain) | STATUS $Status Int32 | NETWORK False | QUERIES 1 | WAITS 0 | SLEEPS 0 | ROWS 0 | NOACCESS 1 | INCOMPLETE " -Because $script:Why
    }

    It 'asks again after a token request that the sign-in service answers with <Status>, and reads the pool' -ForEach @(
        @{ Status = 503; Chain = 'Azure.Identity.AuthenticationFailedException > Microsoft.Identity.Client.MsalServiceException' }
        @{ Status = 429; Chain = 'Azure.Identity.AuthenticationFailedException > Microsoft.Identity.Client.MsalServiceException' }
    ) {
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        $script:Out | Should -Contain "CASE answered $Status by the sign-in service | TYPES $Chain | STATUS $Status Int32 | NETWORK False | QUERIES 2 | WAITS 0 | SLEEPS 1 | ROWS 1 | NOACCESS 0 | INCOMPLETE " -Because $script:Why
    }

    It 'on the error Azure PowerShell itself throws for a failed token request: <Case>' -ForEach @(
        @{ Case = 'a 503 once, then the pool is read'; Name = 'Azure PowerShell wraps a 503 of the token request, once'; Status = 503; Want = 'QUERIES 2 | WAITS 0 | SLEEPS 1 | ROWS 1 | NOACCESS 0 | INCOMPLETE '; Settings = 1 }
        @{ Case = 'a 429 once, then the pool is read'; Name = 'Azure PowerShell wraps a 429 of the token request, once'; Status = 429; Want = 'QUERIES 2 | WAITS 0 | SLEEPS 1 | ROWS 1 | NOACCESS 0 | INCOMPLETE '; Settings = 1 }
        @{ Case = 'a 503 on every query: the tries, then the pool is named incomplete'; Name = 'Azure PowerShell wraps a 503 of the token request, on every query'; Status = 503; Want = 'QUERIES 4 | WAITS 0 | SLEEPS 3 | ROWS 0 | NOACCESS 0 | INCOMPLETE AVD user counts: 1 of 1 host pool(s) not read after their retries (QueryFailed).'; Settings = 1 }
        @{ Case = 'a 429 on every query: the tries, then the pool is named incomplete as throttled'; Name = 'Azure PowerShell wraps a 429 of the token request, on every query'; Status = 429; Want = 'QUERIES 4 | WAITS 0 | SLEEPS 3 | ROWS 0 | NOACCESS 0 | INCOMPLETE AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).'; Settings = 1 }
        @{ Case = 'a 503 of the diagnostic-settings call once, then the pool is read'; Name = 'Azure PowerShell wraps a 503 of the token request of the diagnostic-settings call, once'; Status = 503; Want = 'QUERIES 1 | WAITS 0 | SLEEPS 1 | ROWS 1 | NOACCESS 0 | INCOMPLETE '; Settings = 2 }
        @{ Case = 'a 401 is refused at once'; Name = 'Azure PowerShell wraps a 401 of the token request'; Status = 401; Want = 'QUERIES 1 | WAITS 0 | SLEEPS 0 | ROWS 0 | NOACCESS 1 | INCOMPLETE '; Settings = 1 }
        @{ Case = 'a 403 is refused at once'; Name = 'Azure PowerShell wraps a 403 of the token request'; Status = 403; Want = 'QUERIES 1 | WAITS 0 | SLEEPS 0 | ROWS 0 | NOACCESS 1 | INCOMPLETE '; Settings = 1 }
    ) {
        if ($script:NoLibrary -or $script:Out -notcontains 'AZTYPE True') { Set-ItResult -Skipped -Because 'Az.Accounts with its own error type and text is not installed here'; return }
        $script:Out | Should -Contain "CASE $Name | TYPES Microsoft.Azure.Commands.Common.Exceptions.AzPSArgumentException > Microsoft.Identity.Client.MsalServiceException | STATUS $Status Int32 | NETWORK False | $Want" -Because $script:Why
        $script:Out | Should -Contain "SETTINGS $Name | $Settings" -Because $script:Why
    }

    It 'waits the 7 seconds the sign-in service asks for with a 429, on the sign-in library''s own error' {
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        $script:Out | Should -Contain 'CASE answered 429 with Retry-After 7 by the sign-in service | TYPES Azure.Identity.AuthenticationFailedException > Microsoft.Identity.Client.MsalServiceException | STATUS 429 Int32 | NETWORK False | QUERIES 2 | WAITS 0 | SLEEPS 1 | ROWS 1 | NOACCESS 0 | INCOMPLETE ' -Because $script:Why
        $script:Out | Should -Contain 'WAITED answered 429 with Retry-After 7 by the sign-in service | 7' -Because $script:Why
        # With no Retry-After on the error the wait is 1 second.
        $script:Out | Should -Contain 'WAITED answered 429 by the sign-in service | 1' -Because $script:Why
    }

    It 'waits those 7 seconds before each new try on the error Azure PowerShell itself throws, and ends after the fourth try' {
        if ($script:NoLibrary -or $script:Out -notcontains 'AZTYPE True') { Set-ItResult -Skipped -Because 'Az.Accounts with its own error type and text is not installed here'; return }
        $script:Out | Should -Contain 'CASE Azure PowerShell wraps a 429 with Retry-After 7 of the token request, on every query | TYPES Microsoft.Azure.Commands.Common.Exceptions.AzPSArgumentException > Microsoft.Identity.Client.MsalServiceException | STATUS 429 Int32 | NETWORK False | QUERIES 4 | WAITS 0 | SLEEPS 3 | ROWS 0 | NOACCESS 0 | INCOMPLETE AVD user counts: 1 of 1 host pool(s) not read after their retries (Throttled).' -Because $script:Why
        $script:Out | Should -Contain 'WAITED Azure PowerShell wraps a 429 with Retry-After 7 of the token request, on every query | 7,7,7' -Because $script:Why
    }

    It 'refuses the request-loop error of a user sign-in (AADSTS50196, no 429) at once' {
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        $script:Out | Should -Contain 'CASE refused as a request loop | TYPES Azure.Identity.AuthenticationFailedException > Microsoft.Identity.Client.MsalUiRequiredException | STATUS 0 Int32 | NETWORK False | QUERIES 1 | WAITS 0 | SLEEPS 0 | ROWS 0 | NOACCESS 1 | INCOMPLETE ' -Because $script:Why
    }

    It 'refuses a sign-in error with a status of 0 and no network error inside it at once' {
        if ($script:NoLibrary) { Set-ItResult -Skipped -Because 'Az.Accounts with its sign-in libraries is not installed here'; return }
        $script:Out | Should -Contain 'CASE refused with no status and no network error inside | TYPES Azure.Identity.AuthenticationFailedException > Microsoft.Identity.Client.MsalServiceException | STATUS 0 Int32 | NETWORK False | QUERIES 1 | WAITS 0 | SLEEPS 0 | ROWS 0 | NOACCESS 1 | INCOMPLETE ' -Because $script:Why
    }
}
