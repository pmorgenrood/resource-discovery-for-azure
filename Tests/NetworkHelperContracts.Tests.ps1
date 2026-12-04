# Requires -Modules Pester
# =============================================================================
# NetworkHelperContracts.Tests.ps1
#
# Small contracts of the network-loss helpers that hold today and that a later
# change could break without any other test failing.
#
# WHY THIS TEST EXISTS
# --------------------
# Each case below is a rule the code keeps on purpose: the VM size lookup's
# jitter on a plain backoff; Exit-Wrapper's plain exit when Common is not
# loaded; the failed-run count restore for every shape the retry list takes;
# the banner heading for each kind of incomplete entry; a stream summary row
# written before the Network flag existed; the function names the wrapper
# helpers' comments point at; a Resource Graph page's attempt count after a
# network wait; and no second Resource Graph request once the network wait has
# given up. Each test is proved by a planted fault that makes it fail.
#
# The seam: the helpers called in this process with Pester mocks, and one
# child pwsh for an exit code. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkHelperContracts.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/ResourceInventory.Functions.ps1')
    function Get-AzComputeResourceSku { param($Location, $DefaultProfile) }
    function Get-AzContext { param([switch]$ListAvailable) }
    function Invoke-AzRestMethod { param($Method, $Path, $Payload) }
}

Describe 'The VM size lookup''s backoff' {

    It 'adds jitter to a plain backoff as to a Retry-After: 2^attempt s plus Get-Random / 1000' {
        $Global:RdaVmSizeSkuCache = @{}
        $Global:RdaNetworkDown = $false
        $Global:MetricsFailedSubs = @()
        $script:Calls = 0
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Get-Random { 250 }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' } } }
        Mock Get-ConsumptionErrorStatusCode { 503 }
        Mock Get-RdaRetryAfterSeconds { 0 }
        Mock Get-AzComputeResourceSku {
            $script:Calls++
            if ($script:Calls -le 2) { throw [System.Exception]::new('Service unavailable') }
            @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines' })
        }
        @(Get-RdaVmSizeSkus -Location 'eastus')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2.25 }
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 4.25 }
        Should -Invoke Start-Sleep -Times 2 -Exactly
        $Global:RdaVmSizeSkuCache = $null
        $Global:MetricsFailedSubs = $null
    }
}

Describe 'Exit-Wrapper without Common.Functions.ps1' {

    It 'ends the script with its code by a plain exit' {
        $Script = Join-Path $TestDrive 'exit-wrapper.ps1'
        Set-Content -LiteralPath $Script -Encoding utf8 -Value @'
param([string]$Functions)
. $Functions
if (Get-Command -Name 'Exit-RdaProcess' -ErrorAction SilentlyContinue) { throw 'Common.Functions.ps1 is loaded' }
$WrapperTranscriptStarted = $false
Exit-Wrapper -Code 7
'@
        $null = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Script -Functions (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1') 2>&1
        $LASTEXITCODE | Should -Be 7
    }

    It 'ends its own process through Exit-RdaProcess when Common.Functions.ps1 is loaded and a given-up call still waits' {
        # Exit-RdaProcess names the given-up call and ends the process with the
        # code at once; a plain exit names nothing. The child gets 60 s.
        $Script = Join-Path $TestDrive 'exit-wrapper-stuck.ps1'
        Set-Content -LiteralPath $Script -Encoding utf8 -Value @'
param([string]$Common, [string]$Functions)
. $Common
. $Functions
Reset-RdaNetworkState
$Stuck = Start-ThreadJob -ScriptBlock { [System.Threading.Thread]::Sleep(600000) }
(Get-RdaAbandonedCallQueue -Kind ThreadJob).Enqueue($Stuck)
$WrapperTranscriptStarted = $false
$WrapperEndsProcess = $true
Exit-Wrapper -Code 7
'@
        $Start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($Arg in @('-NoProfile', '-NonInteractive', '-File', $Script, '-Common', (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'), '-Functions', (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1'))) { $Start.ArgumentList.Add($Arg) }
        $Start.RedirectStandardOutput = $true
        $Start.RedirectStandardError = $true
        $Start.UseShellExecute = $false
        $Child = [System.Diagnostics.Process]::Start($Start)
        $StdOut = $Child.StandardOutput.ReadToEndAsync()
        $StdErr = $Child.StandardError.ReadToEndAsync()
        $Ended = $Child.WaitForExit(60000)
        if (-not $Ended)
        {
            $Child.Kill($true)
            $Child.WaitForExit()
        }
        $Text = $StdOut.GetAwaiter().GetResult() + $StdErr.GetAwaiter().GetResult()
        $Ended | Should -BeTrue -Because ('the child must end within 60 s; output: ' + $Text)
        $Child.ExitCode | Should -Be 7
        $Text | Should -MatchExactly 'ending this process directly'
    }
}

Describe 'Restore-FailedAttemptCount' {

    It 'sets the id''s count back to <Expect> for <Case>' -ForEach @(
        @{ Case = 'one entry before, as a scalar'; Before = { [pscustomobject]@{ Id = 'sub-a'; Name = 'A'; Attempts = 2; Reason = 'r' } }; Expect = 2 }
        @{ Case = 'no list before'; Before = { $null }; Expect = 0 }
        @{ Case = 'a list without that id'; Before = { @([pscustomobject]@{ Id = 'sub-b'; Name = 'B'; Attempts = 1; Reason = 'r' }) }; Expect = 0 }
    ) {
        $Existing = [pscustomobject]@{ Id = 'sub-a'; Name = 'A'; Attempts = 3; Reason = 'its collection started and no result was saved' }
        $List = @(Restore-FailedAttemptCount -Existing $Existing -Before (& $Before) -Id 'sub-a')
        $List.Count | Should -Be 1
        $List[0].Attempts | Should -Be $Expect
        $List[0].Reason | Should -Be 'its collection started and no result was saved'
    }

    It 'leaves the other entries and drops empty ones' {
        $Existing = @([pscustomobject]@{ Id = 'sub-a'; Attempts = 3 }, $null, [pscustomobject]@{ Id = 'sub-b'; Attempts = 5 })
        $List = @(Restore-FailedAttemptCount -Existing $Existing -Before @([pscustomobject]@{ Id = 'sub-a'; Attempts = 1 }) -Id 'sub-a')
        @($List | ForEach-Object { '{0}={1}' -f [string]($_.Id), [string]($_.Attempts) }) | Should -Be @('sub-a=1', 'sub-b=5')
    }
}

Describe 'Get-MetricsIncompleteHeading' {

    It 'is <Heading> for <Case>' -ForEach @(
        @{ Case = 'no entry'; Entries = @(); Heading = 'metrics' }
        @{ Case = 'a sign-in skip only'; Entries = @([pscustomobject]@{ Id = 's'; Name = 'S' }); Heading = 'metrics' }
        @{ Case = 'an incomplete metrics entry'; Entries = @([pscustomobject]@{ Id = 's'; Name = 'S'; Complete = $false }); Heading = 'metrics' }
        @{ Case = 'an incomplete VM size entry'; Entries = @([pscustomobject]@{ Id = 's'; Name = 'S'; Complete = $false; Source = 'VmSizes' }); Heading = 'VM sizes' }
        @{ Case = 'both kinds'; Entries = @([pscustomobject]@{ Id = 's'; Name = 'S'; Complete = $false; Source = 'VmSizes' }, [pscustomobject]@{ Id = 't'; Name = 'T'; Complete = $false }); Heading = 'metrics and VM sizes' }
    ) {
        Get-MetricsIncompleteHeading -Entries $Entries | Should -Be $Heading
    }
}

Describe 'Resolve-StreamSummary and the Network flag of a NotAttempted row' {

    It 'reads <Case> as Network <Network>' -ForEach @(
        @{ Case = 'a row without the flag (an older stream summary)'; Row = '{"Id":"sub-a","Name":"A","Reason":"r"}'; Network = $false }
        @{ Case = 'a row with Network true'; Row = '{"Id":"sub-a","Name":"A","Reason":"r","Network":true}'; Network = $true }
        @{ Case = 'a row with Network as text'; Row = '{"Id":"sub-a","Name":"A","Reason":"r","Network":"true"}'; Network = $false }
    ) {
        $RunId = '11111111-2222-3333-4444-555555555555'
        $Json = '{"RunId":"' + $RunId + '","StreamId":"0","NotAttempted":[' + $Row + ']}'
        $Read = Resolve-StreamSummary -Summary ($Json | ConvertFrom-Json) -RunId $RunId -StreamId '0' -ExpectedIds @('sub-a')
        $Read.Accepted | Should -BeTrue -Because $Read.Reason
        @($Read.NotAttempted)[0].Network | Should -Be $Network
    }
}

Describe 'The wrapper helpers'' comments' {

    It 'name only functions that exist' {
        $Defined = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($File in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'Functions') -Filter '*.ps1')
        {
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$null, [ref]$null)
            foreach ($Fn in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { [void]$Defined.Add(($Fn.Name -replace '^Global:', '')) }
        }
        $Named = @(Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1') | Where-Object { $_ -cmatch '^\s*#' } | ForEach-Object { [regex]::Matches($_, '\b(?:Test|Exit|Reset|Wait|Invoke|Restore)-(?:Rda|Wrapper)\w+') | ForEach-Object { $_.Value } } | Sort-Object -Unique -Culture 'en-US')
        $Named.Count | Should -BeGreaterThan 0
        @($Named | Where-Object { -not $Defined.Contains($_) }) | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-AzGraphPage after a network failure' {

    BeforeEach {
        Reset-RdaNetworkState
        $script:Calls = 0
        Mock Write-Log { }
        Mock Start-Sleep { }
    }

    AfterEach {
        Reset-RdaNetworkState
    }

    It 'counts one request for a page asked twice around a network wait that ended well' {
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Invoke-AzRestMethod {
            $script:Calls++
            if ($script:Calls -eq 1) { throw [System.Net.Http.HttpRequestException]::new('Name or service not known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound)) }
            [pscustomobject]@{ StatusCode = 200; Content = '{"data":[]}' }
        }
        $Page = Invoke-AzGraphPage -Query 'resources' -SubscriptionId 'sub-a'
        $Page.Ok | Should -BeTrue
        $script:Calls | Should -Be 2
        $Page.Attempts | Should -Be 1
    }

    It 'sends no second request once the network wait has given up' {
        Mock Wait-RdaNetworkRecovery { $Global:RdaNetworkDown = $true; $false }
        Mock Invoke-AzRestMethod {
            $script:Calls++
            throw [System.Net.Http.HttpRequestException]::new('Name or service not known', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::HostNotFound))
        }
        $Page = Invoke-AzGraphPage -Query 'resources' -SubscriptionId 'sub-a'
        $Page.Ok | Should -BeFalse
        $Page.Error | Should -MatchExactly 'could not be reached for the whole network wait'
        $script:Calls | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
    }
}
