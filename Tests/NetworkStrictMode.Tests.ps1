# Requires -Modules Pester
# =============================================================================
# NetworkStrictMode.Tests.ps1
#
# The network helpers in Functions/Common.Functions.ps1 under a caller that
# runs Set-StrictMode -Version Latest.
#
# WHY THIS TEST EXISTS
# --------------------
# The tool supports callers under strict mode (Tests/StrictModeArmPages.Tests.ps1),
# where reading a variable that was never set throws. The failure shape: a
# network helper that reads a global nothing has set yet, so the first bounded
# call throws before Azure is asked, the first Resource Graph page fails its
# retries and discovery fails for every subscription. These tests prove that the
# first bounded call, a bounded call that runs out of time, the network wait and
# the VM size lookup all work under strict mode with none of their globals set.
#
# The seam: real cmdlets (Get-Random, Wait-Event) through Invoke-RdaBoundedCommand,
# and Pester mocks for Start-Sleep, the endpoint check and the size list. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/NetworkStrictMode.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    function Get-AzComputeResourceSku { param($Location, $DefaultProfile) }
    function Get-AzContext { param([switch]$ListAvailable) }
    $script:Names = @('RdaNetworkDown', 'RdaStreamProcess', 'RdaVmSizeSkuCache')
}

Describe 'Network helpers under Set-StrictMode -Version Latest with none of their globals set' {

    BeforeEach {
        $script:Saved = @{}
        # Read by exact name (a name given to -Name is a wildcard pattern), and removed
        # by the constant names of $script:Names.
        foreach ($Var in @(Get-Variable -Scope Global | Where-Object { $script:Names -contains $_.Name })) { $script:Saved[$Var.Name] = $Var.Value }
        Remove-Variable -Name 'RdaNetworkDown', 'RdaStreamProcess', 'RdaVmSizeSkuCache' -Scope Global -ErrorAction SilentlyContinue
        $script:SavedBoundedCalls = $env:RDA_BOUNDED_CALLS
        $env:RDA_BOUNDED_CALLS = $null
        Mock Write-Log { }
    }

    AfterEach {
        Set-StrictMode -Off
        $env:RDA_BOUNDED_CALLS = $script:SavedBoundedCalls
        Remove-Variable -Name 'RdaNetworkDown', 'RdaStreamProcess', 'RdaVmSizeSkuCache' -Scope Global -ErrorAction SilentlyContinue
        foreach ($Name in $script:Saved.Keys) { Set-Variable -Name $Name -Scope Global -Value $script:Saved[$Name] }
    }

    It 'runs the first bounded cmdlet call in its own runspace and returns its answer' {
        Set-StrictMode -Version Latest
        $Answer = Invoke-RdaBoundedCommand -CommandName 'Get-Random' -Parameters @{ Minimum = 5; Maximum = 6 } -TimeoutSeconds 20
        Set-StrictMode -Off
        $Answer | Should -Be 5
        (Get-RdaBoundedCallState).Pools.Count | Should -BeGreaterThan 0
    }

    It 'gives up a first bounded call that runs out of time with its own time limit error' {
        $Failure = $null
        # The count is the process's own (kept in the AppDomain); a pool is made again
        # once it reaches 8, before the call.
        $Before = (Get-RdaBoundedCallState).Abandoned
        if ($Before -ge 8) { $Before = 0 }
        Set-StrictMode -Version Latest
        try { Invoke-RdaBoundedCommand -CommandName 'Wait-Event' -Parameters @{ SourceIdentifier = 'rda-strict-never-raised'; Timeout = 3 } -TimeoutSeconds 0.3 }
        catch { $Failure = $_.Exception }
        Set-StrictMode -Off
        $Failure | Should -Not -BeNullOrEmpty
        Test-RdaBoundedTimeout -Exception $Failure | Should -BeTrue
        (Get-RdaBoundedCallState).Abandoned | Should -Be ($Before + 1)
        # Let the given-up call end, so it holds no runspace after this test.
        $Deadline = [datetime]::UtcNow.AddSeconds(20)
        while ((Get-RdaStuckCallCount -Kind Runspace) -gt 0 -and [datetime]::UtcNow -lt $Deadline) { [System.Threading.Thread]::Sleep(100) }
    }

    It 'waits for the network and reads the network as up' {
        Mock Start-Sleep { }
        Mock Test-RdaAzureEndpoint { [pscustomobject]@{ Ok = $true; Status = 400; Failure = $null } }
        Set-StrictMode -Version Latest
        $Back = Wait-RdaNetworkRecovery -Activity 'a test call'
        $Down = Test-RdaNetworkDown
        Set-StrictMode -Off
        $Back | Should -BeTrue
        $Down | Should -BeFalse
    }

    It 'looks up VM sizes' {
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }; Account = [pscustomobject]@{ Id = 'reader' } } }
        Mock Get-AzComputeResourceSku { @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines'; Capabilities = @([pscustomobject]@{ Name = 'vCPUs'; Value = '2' }) }) }
        Set-StrictMode -Version Latest
        $Skus = @(Get-RdaVmSizeSkus -Location 'eastus')
        Set-StrictMode -Off
        $Skus[0].Name | Should -Be 'Standard_D2'
    }
}
