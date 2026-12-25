# Requires -Modules Pester
# =============================================================================
# VmSizeStatuslessRetry.Tests.ps1
#
# How the VM size lookup (Get-RdaVmSizeSkus in Functions/Common.Functions.ps1)
# treats a failure that carries no HTTP status and is not network loss.
#
# WHY THIS TEST EXISTS
# --------------------
# A proxy that refuses the CONNECT tunnel reaches PowerShell 7.4 (.NET 8) as a
# bare ProxyTunnelError, with no status; a proxy whose own uplink is down
# answers the same way. It is left out of the ten-minute network wait on
# purpose, and Resource Graph pages and usage pages give it their short
# retries. The failure shape: a VM size lookup that gives it no retry, so one
# such failure leaves a region's VMs and scale sets with blank CPU and memory.
# These tests prove that such a failure is retried with the short backoff, that
# a proxy that answers with a status (403) still fails at once, and that a reset
# link inside the tunnel still waits for the network.
#
# The seam: stand-ins for Get-AzContext and Get-AzComputeResourceSku replaced
# by Pester mocks, and made-up exceptions in the shapes .NET builds. No Azure.
#
# Run with:
#   Invoke-Pester ./Tests/VmSizeStatuslessRetry.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'Functions/Common.Functions.ps1')
    function Get-AzComputeResourceSku { param($Location, $DefaultProfile) }
    function Get-AzContext { param([switch]$ListAvailable) }
    function New-SizeList { @([pscustomobject]@{ Name = 'Standard_D2'; ResourceType = 'virtualMachines'; Capabilities = @([pscustomobject]@{ Name = 'vCPUs'; Value = '2' }) }) }
}

# HttpRequestError and its constructors are .NET 8 (PowerShell 7.4) and later.
Describe 'Get-RdaVmSizeSkus after a failure with no HTTP status' -Skip:($null -eq ('System.Net.Http.HttpRequestError' -as [type])) {

    BeforeEach {
        $Global:RdaVmSizeSkuCache = @{}
        $Global:RdaNetworkDown = $false
        $Global:MetricsFailedSubs = @()
        $script:Calls = 0
        Mock Write-Log { }
        Mock Start-Sleep { }
        Mock Get-Random { 0 }
        Mock Wait-RdaNetworkRecovery { $true }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' } } }
    }

    AfterEach {
        $Global:RdaVmSizeSkuCache = $null
        $Global:MetricsFailedSubs = $null
    }

    It 'retries a bare proxy tunnel failure with a short backoff and reads the sizes' {
        Mock Get-AzComputeResourceSku {
            $script:Calls++
            if ($script:Calls -eq 1) { throw [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'The proxy tunnel request to proxy failed.', $null, $null) }
            New-SizeList
        }
        @(Get-RdaVmSizeSkus -Location 'eastus')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Get-AzComputeResourceSku -Times 2 -Exactly
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 0
    }

    It 'gives up after the short retries, keeps the failure to its region and marks the subscription incomplete' {
        Mock Get-AzComputeResourceSku {
            if ($Location -eq 'eastus') { throw [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'The proxy tunnel request to proxy failed.', $null, $null) }
            New-SizeList
        }
        Get-RdaVmSizeSkus -Location 'eastus' | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -Times 4 -Exactly -ParameterFilter { $Location -eq 'eastus' }
        @(Get-RdaVmSizeSkus -Location 'westus')[0].Name | Should -Be 'Standard_D2'
        $Global:RdaVmSizeSkuCache.ContainsKey('sub-a|unavailable') | Should -BeFalse
        @(Get-MetricsIncompleteEntries -Entries $Global:MetricsFailedSubs).Count | Should -Be 1
    }

    It 'waits for the network when the proxy asks for a sign-in (HTTP 407)' {
        Mock Get-AzComputeResourceSku {
            $script:Calls++
            if ($script:Calls -eq 1) { throw [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, "The proxy tunnel request to proxy 'http://proxy.example.test:8080/' failed with status code '407'.", $null, $null) }
            New-SizeList
        }
        @(Get-RdaVmSizeSkus -Location 'eastus')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'fails at once when the proxy answers with a status (HTTP 403)' {
        Mock Get-AzComputeResourceSku {
            $script:Calls++
            throw [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'Forbidden by the proxy.', $null, [System.Net.HttpStatusCode]::Forbidden)
        }
        Get-RdaVmSizeSkus -Location 'eastus' | Should -BeNullOrEmpty
        Should -Invoke Get-AzComputeResourceSku -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
        Should -Invoke Wait-RdaNetworkRecovery -Times 0 -Exactly
    }

    It 'waits for the network when the tunnel''s link was reset' {
        Mock Get-AzComputeResourceSku {
            $script:Calls++
            if ($script:Calls -eq 1) { throw [System.Net.Http.HttpRequestException]::new([System.Net.Http.HttpRequestError]::ProxyTunnelError, 'request failed', [System.Net.Sockets.SocketException]::new([int][System.Net.Sockets.SocketError]::ConnectionReset), $null) }
            New-SizeList
        }
        @(Get-RdaVmSizeSkus -Location 'eastus')[0].Name | Should -Be 'Standard_D2'
        Should -Invoke Wait-RdaNetworkRecovery -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }
}
