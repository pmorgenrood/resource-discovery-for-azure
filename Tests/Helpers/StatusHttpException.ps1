# An HttpRequestException that carries its own StatusCode, as the status readers
# see one (Get-ConsumptionErrorStatusCode in Functions/Common.Functions.ps1 and
# Get-MetricExceptionStatus in Extension/Metrics.ps1), on every PowerShell 7 the
# scripts accept (#Requires -Version 7.2). The constructor that takes a status
# and the StatusCode property exist on .NET 5 and later only
# (https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httprequestexception.-ctor,
# https://learn.microsoft.com/en-us/dotnet/api/system.net.http.httprequestexception.statuscode);
# PowerShell 7.0 runs on .NET Core 3.1. There the exception is made with the
# message and inner exception only, and the status is added as a StatusCode note
# property, which both readers find the same way (PSObject.Properties['StatusCode']).
function New-TestStatusHttpException
{
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [Parameter(Mandatory = $true)][System.Net.HttpStatusCode]$Status,
        [System.Exception]$Inner = $null
    )
    $WithStatus = [System.Net.Http.HttpRequestException].GetConstructor([type[]]@([string], [System.Exception], [System.Nullable[System.Net.HttpStatusCode]]))
    if ($null -ne $WithStatus) { return $WithStatus.Invoke(@($Message, $Inner, $Status)) }
    $Failure = [System.Net.Http.HttpRequestException]::new($Message, $Inner)
    $Failure | Add-Member -NotePropertyName StatusCode -NotePropertyValue $Status
    return $Failure
}
