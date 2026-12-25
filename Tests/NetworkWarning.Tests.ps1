# Requires -Modules Pester
# =============================================================================
# NetworkWarning.Tests.ps1
#
# A network failure that an Az cmdlet gives only as a warning
# (Invoke-RdaBoundedAzCall and Test-RdaNetworkWarningText in
# Functions/Common.Functions.ps1).
#
# WHY THIS TEST EXISTS
# --------------------
# Get-AzSubscription asks for a token of the tenant first. When the network does
# not carry that request, the cmdlet writes the warning "Unable to acquire token
# for tenant '<tenant>' with error '<message>'" and ends with no subscription and
# no error. The failure shape: the run reads that as a sign-in that lists no
# subscription, does not wait for the network, and tells the customer to sign in
# again or to check a role, while the network was away for a minute. These tests
# prove that such a warning starts the network wait and the call is made again,
# that after the last wait the text of the warning is the reason the caller gets,
# that a warning about the sign-in itself starts no wait, and that a call that
# gave any output keeps it.
#
# The seam: Pester mocks of Invoke-RdaBoundedCommand and of the wait. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkWarning.Tests.ps1 -Output Detailed
# =============================================================================

BeforeDiscovery {
    $script:NetworkTexts = @(
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'Name or service not known (login.example.test:443)'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'No such host is known. (login.example.test:443)'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'nodename nor servname provided, or not known (login.example.test:443)'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'Resource temporarily unavailable (login.example.test:443)'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'Connection refused (login.example.test:443)'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'Connection timed out (login.example.test:443)'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'The request was canceled due to the configured HttpClient.Timeout of 100 seconds elapsing.'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'A task was canceled.'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'An error occurred while sending the request.'" }
    )
    $script:OtherTexts = @(
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'User interaction is required.'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'AADSTS50076: use multi-factor authentication. Connection reset.'" }
        @{ Text = "Unable to acquire token for tenant 'domain.example.test' with error 'The SSL connection could not be established, see inner exception.'" }
        @{ Text = 'Upcoming breaking changes in the cmdlet' }
        @{ Text = '' }
    )
}

BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    $script:HadContext = $null -ne (Get-Command -Name 'Get-AzContext' -CommandType Function -ErrorAction SilentlyContinue)
    if (-not $script:HadContext) { function global:Get-AzContext { } }
    $script:Lost = "Unable to acquire token for tenant 'domain.example.test' with error 'Name or service not known (login.example.test:443)'"
    $script:SignIn = "Unable to acquire token for tenant 'domain.example.test' with error 'User interaction is required.'"
}

AfterAll {
    if (-not $script:HadContext) { Remove-Item -Path 'Function:\Get-AzContext' -ErrorAction SilentlyContinue }
}

Describe 'The text of a warning' {

    It 'reads as a network failure: <Text>' -ForEach $script:NetworkTexts {
        Test-RdaNetworkWarningText -Text $Text | Should -BeTrue
    }

    It 'does not read as a network failure: <Text>' -ForEach $script:OtherTexts {
        Test-RdaNetworkWarningText -Text $Text | Should -BeFalse
    }
}

Describe 'A call whose only trace of a network failure is a warning' {

    BeforeEach {
        Reset-RdaNetworkState
        Mock Write-Log { }
        Mock Get-AzContext { [pscustomobject]@{ Environment = [pscustomobject]@{ ActiveDirectoryAuthority = 'https://login.example.test/' } } }
        # Each entry is one try of the call: @{ Warnings = <texts>; Output = <objects> }.
        $script:Tries = [System.Collections.Generic.Queue[object]]::new()
        Mock Invoke-RdaBoundedCommand {
            $Try = $script:Tries.Dequeue()
            foreach ($Text in @($Try.Warnings)) { if ($null -ne $Text -and $null -ne $Warnings) { $Warnings.Add([System.Management.Automation.WarningRecord]::new($Text)) } }
            $Try.Output
        }
    }

    AfterEach {
        Reset-RdaNetworkState
    }

    It 'waits for the network and is made again, and nothing of the first try is left' {
        Mock Wait-RdaNetworkRecovery { $true }
        $script:Tries.Enqueue(@{ Warnings = @($script:Lost); Output = $null })
        $script:Tries.Enqueue(@{ Warnings = @(); Output = [pscustomobject]@{ Id = 'one' } })
        $List = [System.Collections.Generic.List[object]]::new()
        @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Warnings $List -Activity 'the subscription list').Id | Should -Be 'one'
        $List.Count | Should -Be 0
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $Activity -ceq 'the subscription list' }
    }

    It 'throws the text of the warning once the wait gave up, and lists it no more' {
        Mock Wait-RdaNetworkRecovery { $false }
        $script:Tries.Enqueue(@{ Warnings = @('an earlier warning', $script:Lost); Output = $null })
        $List = [System.Collections.Generic.List[object]]::new()
        $Thrown = $null
        try { $null = Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Warnings $List } catch { $Thrown = $_.Exception }
        $Thrown.Message | Should -BeExactly $script:Lost
        Test-RdaNetworkFailure -Exception $Thrown | Should -BeTrue
        @($List | ForEach-Object { [string]$_ }) | Should -Be @('an earlier warning')
    }

    It 'is made at most 6 times when each wait ends well and the warning stays' {
        Mock Wait-RdaNetworkRecovery { $true }
        foreach ($I in 1..10) { $script:Tries.Enqueue(@{ Warnings = @($script:Lost); Output = $null }) }
        { Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Warnings ([System.Collections.Generic.List[object]]::new()) } | Should -Throw
        Should -Invoke Invoke-RdaBoundedCommand -Times 6 -Exactly
    }

    It 'keeps what it gave, with the warning, when it gave any output' {
        Mock Wait-RdaNetworkRecovery { $true }
        $script:Tries.Enqueue(@{ Warnings = @($script:Lost); Output = [pscustomobject]@{ Id = 'one' } })
        $List = [System.Collections.Generic.List[object]]::new()
        @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Warnings $List).Id | Should -Be 'one'
        $List.Count | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'starts no wait for a warning about the sign-in' {
        Mock Wait-RdaNetworkRecovery { $true }
        $script:Tries.Enqueue(@{ Warnings = @($script:SignIn); Output = $null })
        $List = [System.Collections.Generic.List[object]]::new()
        @(Invoke-RdaBoundedAzCall -CommandName 'Get-AzSubscription' -Warnings $List | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $List.Count | Should -Be 1
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'the subscription list of a direct run names the network failure as its problem, and asks the sign-in address in the wait' {
        Mock Wait-RdaNetworkRecovery { $false }
        $script:Tries.Enqueue(@{ Warnings = @($script:Lost); Output = $null })
        $Problems = [System.Collections.Generic.List[string]]::new()
        @(Get-RdaTenantSubscriptions -Tenant 'domain.example.test' -Problems $Problems).Count | Should -Be 0
        @($Problems) | Should -Be @($script:Lost)
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly -ParameterFilter { $HostUri -ceq 'https://login.example.test/' }
    }

    It 'a token check with <Name> says Unanswered for the network and Refused for the sign-in' -ForEach @(
        @{ Name = 'the network wait'; NoWait = $false }
        @{ Name = 'no network wait'; NoWait = $true }
    ) {
        Mock Wait-RdaNetworkRecovery { $false }
        $script:Tries.Enqueue(@{ Warnings = @($script:Lost); Output = $null })
        (Get-AzPsTokenProbe -Tenant 'domain.example.test' -NoNetworkWait:$NoWait).Kind | Should -Be 'Unanswered'
        $script:Tries.Enqueue(@{ Warnings = @($script:SignIn); Output = $null })
        (Get-AzPsTokenProbe -Tenant 'domain.example.test' -NoNetworkWait:$NoWait).Kind | Should -Be 'Refused'
    }
}

Describe 'Every read of the subscription list' {

    It 'collects the warnings, so that such a failure is seen, in <File>' -ForEach @(
        @{ File = 'ResourceInventory.ps1'; Calls = 2 }
        @{ File = 'Run-AllSubscriptions.ps1'; Calls = 2 }
        @{ File = 'Functions/Common.Functions.ps1'; Calls = 1 }
    ) {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Split-Path $PSScriptRoot -Parent) $File), [ref]$null, [ref]$null)
        $Found = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.CommandAst] -and $Node.GetCommandName() -eq 'Invoke-RdaBoundedAzCall' -and $Node.Extent.Text.Contains("'Get-AzSubscription'") }, $true))
        $Found.Count | Should -Be $Calls
        foreach ($Call in $Found) { @($Call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -eq 'Warnings' }).Count | Should -Be 1 -Because $Call.Extent.Text }
    }
}
