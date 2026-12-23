#Requires -Version 7.2
# =============================================================================
# RestErrorStatus.Tests.ps1
#
# The HTTP status of a REST answer outside 2xx, on every PowerShell the scripts
# accept (#Requires -Version 7.2).
#
# Three calls send their own requests through Invoke-AzRestMethod and throw an
# HttpRequestException for an answer they do not take: the role check's ARM
# call (Invoke-RoleCheckGet: 408, 429 and 5xx), the Resource Graph count
# (Get-SubscriptionResourceCounts: any status outside 2xx) and the usage page
# (Get-UsageAggregatesPage: any status outside 2xx). The retry policy
# (Invoke-ConsumptionCallWithRetry) reads the status of that exception
# (Get-ConsumptionErrorStatusCode, Get-ConsumptionErrorKind): a refusal (403)
# or a missing item (404) is not asked again; throttling (429) and a service
# that is not available (503) are asked again 3 times, after 2, 4 and 8
# seconds, and then the call ends with that status.
#
# The HttpRequestException constructor that takes a status, and its StatusCode
# property, exist on .NET 5 and later only; PowerShell 7.0 runs on .NET Core
# 3.1. There New-ConsumptionHttpException adds the status as a StatusCode note
# property, and on every version it keeps the status in Data['RdaHttpStatus']
# too, so the status reads the same with that constructor and without it. The
# facts of a failed usage page (Get-RdaErrorFacts, which reads StatusCode) name
# the status the same way.
#
# Test-RdaNetworkFailure reads that status too. An answer of Azure whose text
# holds a network phrase ("connection reset", "connection refused") is an
# answer, not a lost network: the call is not held for the network wait
# (Wait-RdaNetworkRecovery).
#
# The seam: a stand-in Invoke-AzRestMethod (a function, so
# Invoke-RdaBoundedCommand runs it in this runspace), and mocks of Start-Sleep
# and Wait-RdaNetworkRecovery. No network, no Azure.
#
# Run with:
#   Invoke-Pester ./Tests/RestErrorStatus.Tests.ps1 -Output Detailed
# =============================================================================

Describe 'REST errors keep their HTTP status on every PowerShell' {
    BeforeAll {
        $script:RepoRoot = Split-Path $PSScriptRoot -Parent
        . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        # Get-RdaErrorFacts, which ResourceInventory.ps1 dot-sources at its start.
        . (Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1')

        # Every call answers with the status and body these tests set.
        function global:Invoke-AzRestMethod
        {
            param([string]$Method, [string]$Path, [string]$Payload)
            $script:RestCalls++
            [pscustomobject]@{ StatusCode = $script:RestStatus; Content = $script:RestContent }
        }
    }

    AfterAll {
        Remove-Item -Path 'Function:\Invoke-AzRestMethod' -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $script:RestCalls = 0
        $script:RestStatus = 200
        $script:RestContent = '{}'
        $script:Slept = [System.Collections.Generic.List[int]]::new()
        Mock Start-Sleep { $script:Slept.Add([int]$Seconds) }
        Mock Wait-RdaNetworkRecovery { $false }
    }

    Describe 'New-ConsumptionHttpException' {
        It 'keeps the status <Status> in StatusCode, as an HttpStatusCode, and in Data' -ForEach @(
            @{ Status = 403 }
            @{ Status = 429 }
            @{ Status = 599 }
        ) {
            $Ex = New-ConsumptionHttpException -Message ('HTTP {0}' -f $Status) -Status $Status
            $Ex | Should -BeOfType ([System.Net.Http.HttpRequestException])
            $Ex.Message | Should -Be ('HTTP {0}' -f $Status)
            $Ex.Data['RdaHttpStatus'] | Should -Be $Status
            $Ex.PSObject.Properties['StatusCode'] | Should -Not -BeNullOrEmpty
            $Ex.StatusCode | Should -BeOfType ([System.Net.HttpStatusCode])
            [int]$Ex.StatusCode | Should -Be $Status
            Get-ConsumptionErrorStatusCode -Exception $Ex | Should -Be $Status
        }
    }

    Describe 'Get-ConsumptionErrorStatusCode and a status kept in Data' {
        It 'reads 403 from an HttpRequestException made without a status, also inside another exception, and the kind is Permanent' {
            $Ex = [System.Net.Http.HttpRequestException]::new('stand-in answer')
            $Ex.Data['RdaHttpStatus'] = 403
            Get-ConsumptionErrorStatusCode -Exception $Ex | Should -Be 403
            Get-ConsumptionErrorStatusCode -Exception ([System.Exception]::new('outer', $Ex)) | Should -Be 403
            Get-ConsumptionErrorKind -Exception $Ex | Should -Be 'Permanent'
        }

        It 'reads the inner 403 when the outer exception''s Data is null' {
            if (-not ('RdaTestNullDataException' -as [type]))
            {
                Add-Type -TypeDefinition 'public class RdaTestNullDataException : System.Exception { public RdaTestNullDataException(string message, System.Exception inner) : base(message, inner) { } public override System.Collections.IDictionary Data { get { return null; } } }'
            }
            $Outer = [RdaTestNullDataException]::new('outer', (New-ConsumptionHttpException -Message 'HTTP 403' -Status 403))
            $Outer.Data | Should -BeNullOrEmpty
            Get-ConsumptionErrorStatusCode -Exception $Outer | Should -Be 403
        }
    }

    Describe 'The role check''s ARM call (Invoke-RoleCheckGet)' {
        It 'reads <Status> from each answer, asks 4 times in all after 2, 4 and 8 s, and ends with that status' -ForEach @(
            @{ Status = 429 }
            @{ Status = 503 }
        ) {
            $script:RestStatus = $Status
            $R = Invoke-RoleCheckGet -Path '/subscriptions/sub-a/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01'
            $R.Status | Should -Be $Status
            $R.Error | Should -Be ('HTTP {0}' -f $Status)
            $script:RestCalls | Should -Be 4
            ($script:Slept -join ',') | Should -Be '2,4,8'
            Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        }

        It 'returns a 403 as the answer, asked once' {
            $script:RestStatus = 403
            $R = Invoke-RoleCheckGet -Path '/subscriptions/sub-a/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01'
            $R.Status | Should -Be 403
            $script:RestCalls | Should -Be 1
            ($script:Slept -join ',') | Should -Be ''
        }
    }

    Describe 'The Resource Graph count (Get-SubscriptionResourceCounts)' {
        It 'after a <Status>, asks <Calls> time(s) with <Said>, leaves the subscription out and names the status' -ForEach @(
            @{ Status = 403; Calls = 1; Waits = @(); Said = 'no wait' }
            @{ Status = 404; Calls = 1; Waits = @(); Said = 'no wait' }
            @{ Status = 429; Calls = 4; Waits = @(2, 4, 8); Said = 'waits of 2, 4 and 8 s' }
            @{ Status = 503; Calls = 4; Waits = @(2, 4, 8); Said = 'waits of 2, 4 and 8 s' }
        ) {
            $script:RestStatus = $Status
            $Out = @(Get-SubscriptionResourceCounts -SubscriptionIds @('sub-a') -Verbose 4>&1)
            $Counts = @($Out | Where-Object { $_ -is [hashtable] })
            $Counts.Count | Should -Be 1
            $Counts[0].ContainsKey('sub-a') | Should -BeFalse
            $Said = @($Out | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] -and $_.Message -like 'Resource count query failed*' } | ForEach-Object { $_.Message })
            ($Said -join ' | ') | Should -Be ('Resource count query failed for 1 subscription(s): Resource Graph returned HTTP {0}' -f $Status)
            $script:RestCalls | Should -Be $Calls
            ($script:Slept -join ',') | Should -Be ($Waits -join ',')
            Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        }
    }

    Describe 'The usage page (Get-UsageAggregatesPage) and the consumption check' {
        BeforeAll {
            $script:Window = Get-ConsumptionWindow -Now ([datetime]'2026-10-26T10:00:00')
        }

        It 'throws a <Status> with Azure''s reason and the status, read as <Kind>' -ForEach @(
            @{ Status = 403; Kind = 'Permanent' }
            @{ Status = 404; Kind = 'Permanent' }
            @{ Status = 429; Kind = 'Transient' }
            @{ Status = 503; Kind = 'Transient' }
        ) {
            $script:RestStatus = $Status
            $script:RestContent = '{"error":{"code":"StandInCode","message":"stand-in answer"}}'
            $Thrown = $null
            try { $null = Get-UsageAggregatesPage -SubscriptionId 'sub-a' -ReportedStartTime $script:Window.Start -ReportedEndTime $script:Window.End }
            catch { $Thrown = $_.Exception }
            $Thrown | Should -BeOfType ([System.Net.Http.HttpRequestException])
            $Thrown.Message | Should -Be 'StandInCode: stand-in answer'
            Get-ConsumptionErrorStatusCode -Exception $Thrown | Should -Be $Status
            Get-ConsumptionErrorKind -Exception $Thrown | Should -Be $Kind
        }

        It 'throws a <Status> whose facts name the status, as the consumption phase''s catch reads them (Get-RdaErrorFacts)' -ForEach @(
            @{ Status = 403 }
            @{ Status = 503 }
        ) {
            $script:RestStatus = $Status
            $script:RestContent = '{"error":{"code":"StandInCode","message":"stand-in answer"}}'
            $Facts = $null
            try { $null = Get-UsageAggregatesPage -SubscriptionId 'sub-a' -ReportedStartTime $script:Window.Start -ReportedEndTime $script:Window.End }
            catch { $Facts = Get-RdaErrorFacts $_ }
            $Facts | Should -Be ('exception=System.Net.Http.HttpRequestException status={0}' -f $Status)
        }

        It 'after a <Status>, asks <Calls> time(s) with <Said> and ends <Outcome>, naming the status' -ForEach @(
            @{ Status = 403; Calls = 1; Waits = @(); Said = 'no wait'; Outcome = 'Denied' }
            @{ Status = 404; Calls = 1; Waits = @(); Said = 'no wait'; Outcome = 'Error' }
            @{ Status = 429; Calls = 4; Waits = @(2, 4, 8); Said = 'waits of 2, 4 and 8 s'; Outcome = 'Error' }
            @{ Status = 503; Calls = 4; Waits = @(2, 4, 8); Said = 'waits of 2, 4 and 8 s'; Outcome = 'Error' }
        ) {
            $script:RestStatus = $Status
            $script:RestContent = '{"error":{"code":"StandInCode","message":"stand-in answer"}}'
            $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
            $Probe.Attempts | Should -Be $Calls
            $script:RestCalls | Should -Be $Calls
            ($script:Slept -join ',') | Should -Be ($Waits -join ',')
            Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
            $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe
            $Verdict.Outcome | Should -Be $Outcome
            $Verdict.Detail | Should -Be ('query failed (HTTP {0}, {1} attempt(s)): StandInCode: stand-in answer' -f $Status, $Calls)
        }
    }

    Describe 'An answer of Azure whose text names a network failure (Test-RdaNetworkFailure)' {
        BeforeAll {
            $script:Window = Get-ConsumptionWindow -Now ([datetime]'2026-10-26T10:00:00')
        }

        It 'is no network failure when the status <Status> is kept in Data only, as on PowerShell 7.0' -ForEach @(
            @{ Status = 403; Text = 'Connection refused for this client by policy.' }
            @{ Status = 503; Text = 'The backend connection was reset. Please retry.' }
        ) {
            $Ex = [System.Net.Http.HttpRequestException]::new($Text)
            $Ex.Data['RdaHttpStatus'] = $Status
            Test-RdaNetworkFailure -Exception $Ex | Should -BeFalse
            Test-RdaNetworkFailure -Exception ([System.Exception]::new('outer', $Ex)) | Should -BeFalse
        }

        It 'reads the text as a network failure when Data holds no status, or a status of 0' {
            $Ex = [System.Net.Http.HttpRequestException]::new('The backend connection was reset. Please retry.')
            Test-RdaNetworkFailure -Exception $Ex | Should -BeTrue
            $Ex.Data['RdaHttpStatus'] = 0
            Test-RdaNetworkFailure -Exception $Ex | Should -BeTrue
        }

        It 'after a <Status> that says "<Text>", the usage page asks <Calls> time(s) with <Said>, ends <Outcome> and does not wait for the network' -ForEach @(
            @{ Status = 403; Calls = 1; Waits = @(); Said = 'no wait'; Outcome = 'Denied'; Text = 'Connection refused for this client by policy.' }
            @{ Status = 503; Calls = 4; Waits = @(2, 4, 8); Said = 'waits of 2, 4 and 8 s'; Outcome = 'Error'; Text = 'The backend connection was reset. Please retry.' }
        ) {
            $script:RestStatus = $Status
            $script:RestContent = '{"error":{"code":"StandInCode","message":"' + $Text + '"}}'
            $Probe = Invoke-ConsumptionValueProbe -SubscriptionId 'sub-a' -Window $script:Window
            $Probe.Attempts | Should -Be $Calls
            $script:RestCalls | Should -Be $Calls
            ($script:Slept -join ',') | Should -Be ($Waits -join ',')
            Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
            $Verdict = Get-ConsumptionCheckVerdict -Probe $Probe
            $Verdict.Outcome | Should -Be $Outcome
            $Verdict.Detail | Should -Be ('query failed (HTTP {0}, {1} attempt(s)): StandInCode: {2}' -f $Status, $Calls, $Text)
        }
    }
}
