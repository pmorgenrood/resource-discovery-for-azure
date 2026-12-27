param($Sub, $Resources, $Task, $ResourceIdDictionary)

if ($Task -eq 'Processing')
{
    $Vmss = $Resources | Where-Object { $_.TYPE -eq 'microsoft.compute/virtualmachinescalesets' }
    $AutoScale = $Resources | Where-Object { $_.TYPE -eq "microsoft.insights/autoscalesettings" -and $_.Properties.enabled -eq 'true' }
    $AKS = $Resources | Where-Object { $_.TYPE -eq 'microsoft.containerservice/managedclusters' }
    $SFC = $Resources | Where-Object { $_.TYPE -eq 'microsoft.servicefabric/clusters' }

    $Vmsizemap = @{}

    # One size lookup per subscription and region of the rows, so a gap is filed
    # under the subscription whose rows it leaves blank.
    $SizeLookups = [ordered]@{}
    foreach ($Row in $Vmss)
    {
        $LookupKey = '{0}|{1}' -f ([string]$Row.subscriptionId).ToLowerInvariant(), ([string]$Row.location).ToLowerInvariant()
        if (-not $SizeLookups.Contains($LookupKey)) { $SizeLookups[$LookupKey] = $Row }
    }

    foreach ($LookupRow in $SizeLookups.Values)
    {
        $Location = $LookupRow.location
        $SavedDebugPref = $DebugPreference
        $DebugPreference = 'SilentlyContinue'
        # Bounded, waits out a network loss, and read once per subscription and region
        # for both size collectors (Get-RdaVmSizeSkus); unread sizes are left blank,
        # and the subscription is marked incomplete. A caller without that function
        # (a collector test) asks directly, and asks nothing once the network is
        # marked down; it still needs ConvertTo-RdaDecimal for the memory.
        if (Get-Command -Name 'Get-RdaVmSizeSkus' -ErrorAction SilentlyContinue) { $Skus = @(Get-RdaVmSizeSkus -Location $Location -SubscriptionId ([string]$LookupRow.subscriptionId)) }
        elseif ($Global:RdaNetworkDown) { $Skus = @() }
        else { $Skus = Get-AzComputeResourceSku -Location $Location | Where-Object { $_.ResourceType -eq 'virtualMachines' } }
        $DebugPreference = $SavedDebugPref

        foreach ($vmsize in $Skus)
        {
            $CpuCap = ($vmsize.Capabilities | Where-Object { $_.Name -eq 'vCPUs' }).Value
            $MemCap = ($vmsize.Capabilities | Where-Object { $_.Name -eq 'MemoryGB' }).Value
            if ($null -ne $CpuCap -and -not $Vmsizemap.ContainsKey($vmsize.Name))
            {
                $Vmsizemap[$vmsize.Name] = @{
                    CPU = [int]$CpuCap
                    RAM = [math]::Max((ConvertTo-RdaDecimal $MemCap), 0)
                }
            }
        }
    }

    if ($Vmss)
    {
        $Tmp = [System.Collections.Generic.List[object]]::new()

        foreach ($1 in $Vmss)
        {
            $Sub1 = $SUB | Where-Object { $_.id -eq $1.subscriptionId }
            $Data = $1.PROPERTIES
            $OS = $Data.virtualMachineProfile.storageProfile.osDisk.osType
            # The image version, as VirtualMachines.ps1 reads exactVersion; a scale
            # set model usually carries only the requested version (e.g. 'latest').
            $ImageReference = $Data.virtualMachineProfile.storageProfile.imageReference
            $ImageVersion = if (-not [string]::IsNullOrEmpty($ImageReference.exactVersion)) { $ImageReference.exactVersion } elseif (-not [string]::IsNullOrEmpty($ImageReference.version)) { $ImageReference.version } else { $null }
            $Scaling = ($AutoScale | Where-Object { $_.Properties.targetResourceUri -eq $1.id })

            if ([string]::IsNullOrEmpty($Scaling)) { $AutoSc = $false }else { $AutoSc = $true }

            # A group name is unique in its subscription only, so the cluster must be in the scale set's own.
            $RelatedAKSId = ($AKS | Where-Object { $_.subscriptionId -eq $1.subscriptionId -and $_.properties.nodeResourceGroup -eq $1.resourceGroup }).id
            if ([string]::IsNullOrEmpty($RelatedAKSId)) { $RelatedId = ($SFC | Where-Object { -not [string]::IsNullOrEmpty($_.Properties.clusterEndpoint) -and $_.Properties.clusterEndpoint -in $1.properties.virtualMachineProfile.extensionProfile.extensions.properties.settings.clusterEndpoint }).id }else { $RelatedId = $RelatedAKSId }
            # The cluster's whole id, the first when several match; its masked id under -Obfuscate.
            $RelatedId = @($RelatedId)[0]
            $Related = if ([string]::IsNullOrEmpty($RelatedId)) { $RelatedId } elseif ($null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0) { if ($ResourceIdDictionary.ContainsKey($RelatedId)) { $ResourceIdDictionary[$RelatedId] } else { 'obfuscated' } } else { $RelatedId }

            # A missing timeCreated, or one that does not convert to a date, is
            # 'Unknown' rather than an exception that fails every scale set.
            # A valid value is written in UTC on every host; one with no zone is taken as UTC.
            $Timecreated = try { if ($null -ne $Data.timeCreated) { [datetime]::Parse($Data.timeCreated, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal').ToString("yyyy-MM-dd HH:mm", [cultureinfo]::InvariantCulture) } else { 'Unknown' } } catch { 'Unknown' }

            # A missing size, or one the SKU list does not know, leaves vCPUs and RAM
            # empty rather than 0.
            $SkuName = $1.sku.name
            $Cpus = if ($null -ne $SkuName) { $Vmsizemap[$SkuName].CPU } else { $null }
            $Ram = if ($null -ne $SkuName) { $Vmsizemap[$SkuName].RAM } else { $null }

            $Obj = @{
                'ID'                            = $1.id;
                'Subscription'                  = $Sub1.Name;
                'ResourceGroup'                 = $1.RESOURCEGROUP;
                'AKS'                           = $Related;
                'Name'                          = $1.NAME;
                'Location'                      = $1.LOCATION;
                'SKUTier'                       = $1.sku.tier;
                'VMSize'                        = $1.sku.name;
                'Instances'                     = $1.sku.capacity;
                'AutoscaleEnabled'              = $AutoSc;
                'License'                       = $Data.virtualMachineProfile.licenseType;
                'vCPUs'                         = $Cpus;
                'RAM'                           = $Ram;
                'VMOS'                          = $OS;
                'OSImage'                       = $Data.virtualMachineProfile.storageProfile.imageReference.offer;
                'ImageVersion'                  = $ImageVersion;
                'DiskSizeGB'                    = $Data.virtualMachineProfile.storageProfile.osDisk.diskSizeGB;
                'StorageAccountType'            = $Data.virtualMachineProfile.storageProfile.osDisk.managedDisk.storageAccountType;
                'AcceleratedNetworkingEnabled'  = $Data.virtualMachineProfile.networkProfile.networkInterfaceConfigurations.properties.enableAcceleratedNetworking;
                'CreatedTime'                   = $Timecreated;
            }

            [void]$Tmp.Add($Obj)
        }

        $Tmp
    }
}
