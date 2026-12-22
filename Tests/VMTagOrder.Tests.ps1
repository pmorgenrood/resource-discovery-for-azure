# VM collector tag order tests
# Run with: Invoke-Pester ./Tests/VMTagOrder.Tests.ps1 -Output Detailed
#
# Resource Graph can send the same tags of a virtual machine in another order on
# another run, so two runs over the same tags wrote a different Tags field. The
# VM collector writes the tags sorted by name, case ignored, in the same order on
# every host culture. These tests run the real Services/Compute/VirtualMachines.ps1
# on made-up VM records. Get-AzComputeResourceSku is mocked, so no Azure is needed.

BeforeAll {
    $script:Collector = Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'Services', 'Compute', 'VirtualMachines.ps1' | Resolve-Path | Select-Object -ExpandProperty Path

    # The canonical Azure documentation placeholder, not a real subscription.
    $script:DocGuid = '12345678-1234-1234-1234-123456789012'
    $script:Subs = @([pscustomobject]@{ id = $script:DocGuid; Name = 'sub-placeholder' })

    # Mock needs a command to intercept on a box without the Az.Compute module.
    function Get-AzComputeResourceSku { }
    # The size lookup (Get-RdaVmSizeSkus), when a test file that ran earlier in the session has loaded it, reads the
    # Azure context before it asks for sizes. No sign-in is needed here, so a made-up context answers; the command that
    # was there is put back in AfterAll.
    $script:GetAzContextAtStart = $null
    $Found = Get-Command -Name Get-AzContext -CommandType Function -ErrorAction SilentlyContinue
    if ($null -ne $Found) { $script:GetAzContextAtStart = $Found.ScriptBlock }
    function global:Get-AzContext { [pscustomobject]@{ Name = 'made-up context'; Environment = $null; Account = $null } }

    # One VM record whose tags come in the order given ('name=value' items), as Resource Graph sends them.
    function New-TaggedVm
    {
        param([string]$Name, [string[]]$Tags = @())
        $TagObject = [ordered]@{}
        foreach ($Pair in $Tags)
        {
            $Key, $Value = $Pair -split '=', 2
            $TagObject[$Key] = $Value
        }
        return [pscustomobject]@{
            TYPE           = 'microsoft.compute/virtualmachines'
            id             = "/subscriptions/$($script:DocGuid)/resourcegroups/rg-vm/providers/microsoft.compute/virtualmachines/$Name"
            NAME           = $Name
            RESOURCEGROUP  = 'rg-vm'
            LOCATION       = 'eastus'
            subscriptionId = $script:DocGuid
            PROPERTIES     = [pscustomobject]@{ hardwareProfile = [pscustomobject]@{ vmSize = 'Standard_D2s_v3' } }
            tags           = if ($Tags.Count -gt 0) { [pscustomobject]$TagObject } else { $null }
        }
    }

    function Invoke-VmCollector
    {
        param($Resources)
        return @(& $script:Collector -Sub $script:Subs -Resources @($Resources) -Task 'Processing' -ResourceIdDictionary $null)
    }

    # The row's tag names, in the order written, joined by commas.
    function Get-TagNameList
    {
        param($Row)
        return (@(@($Row.Tags) | ForEach-Object { $_.Name }) -join ',')
    }
}

AfterAll {
    Remove-Item -Path 'Function:\Get-AzContext' -ErrorAction SilentlyContinue
    if ($null -ne $script:GetAzContextAtStart) { Set-Item -Path 'Function:\global:Get-AzContext' -Value $script:GetAzContextAtStart }
}

Describe 'VM collector tag order' {

    BeforeAll {
        Mock -CommandName Get-AzComputeResourceSku -MockWith {
            [pscustomobject]@{
                Name         = 'Standard_D2s_v3'
                ResourceType = 'virtualMachines'
                Capabilities = @(
                    [pscustomobject]@{ Name = 'vCPUs'; Value = '2' }
                    [pscustomobject]@{ Name = 'MemoryGB'; Value = '8' }
                )
            }
        }
    }

    It 'writes the tags sorted by name, case ignored, each with its own value' {
        $Row = @(Invoke-VmCollector -Resources (New-TaggedVm -Name 'vm-a' -Tags @('zone=a', 'Env=dev', 'app=web', 'CostCenter=42')))[0]
        Get-TagNameList $Row | Should -BeExactly 'app,CostCenter,Env,zone'
        (@(@($Row.Tags) | ForEach-Object { $_.Value }) -join ',') | Should -BeExactly 'web,42,dev,a'
    }

    It 'writes the same Tags text for the same tags sent in two orders' {
        $First = @(Invoke-VmCollector -Resources (New-TaggedVm -Name 'vm-a' -Tags @('zone=a', 'Env=dev', 'app=web', 'CostCenter=42')))[0]
        $Second = @(Invoke-VmCollector -Resources (New-TaggedVm -Name 'vm-a' -Tags @('CostCenter=42', 'app=web', 'zone=a', 'Env=dev')))[0]
        $Json = ConvertTo-Json -InputObject $First.Tags -Depth 5 -Compress
        $Json | Should -BeExactly '[{"Name":"app","Value":"web"},{"Name":"CostCenter","Value":"42"},{"Name":"Env","Value":"dev"},{"Name":"zone","Value":"a"}]'
        ConvertTo-Json -InputObject $Second.Tags -Depth 5 -Compress | Should -BeExactly $Json
    }

    It 'writes the tags in the same order under the <Culture> culture' -ForEach @(
        @{ Culture = 'tr-TR' }
        @{ Culture = 'de-DE' }
        @{ Culture = 'en-US' }
    ) {
        $Old = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::new($Culture)
            $Row = @(Invoke-VmCollector -Resources (New-TaggedVm -Name 'vm-c' -Tags @('is=1', 'index=2', 'costcenter=3', 'Image=4', 'cost-center=5', 'Id=6')))[0]
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $Old }
        Get-TagNameList $Row | Should -BeExactly 'cost-center,costcenter,Id,Image,index,is' -Because 'names are compared by their characters, case ignored, not by the rules of a culture'
    }

    It 'keeps a single tag as one object, not a list' {
        $Row = @(Invoke-VmCollector -Resources (New-TaggedVm -Name 'vm-one' -Tags @('env=dev')))[0]
        ConvertTo-Json -InputObject $Row.Tags -Depth 5 -Compress | Should -BeExactly '{"Name":"env","Value":"dev"}'
    }

    It 'writes no Tags for a VM with no tags' {
        $Row = @(Invoke-VmCollector -Resources (New-TaggedVm -Name 'vm-none'))[0]
        $Row.Tags | Should -BeNullOrEmpty
        $Row.Keys | Should -Contain 'Tags'
    }

    It 'sorts the tags of each VM on its own' {
        $Rows = @(Invoke-VmCollector -Resources @(
                (New-TaggedVm -Name 'vm-1' -Tags @('b=1', 'a=2')),
                (New-TaggedVm -Name 'vm-2' -Tags @('d=3', 'c=4'))
            ))
        $Rows.Count | Should -Be 2
        Get-TagNameList $Rows[0] | Should -BeExactly 'a,b'
        Get-TagNameList $Rows[1] | Should -BeExactly 'c,d'
    }
}
