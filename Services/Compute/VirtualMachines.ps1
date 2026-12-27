param($Sub, $Resources, $Task, $ResourceIdDictionary)

If ($Task -eq 'Processing')
{
    $VirtualMachines = $Resources | Where-Object { $_.TYPE -eq 'microsoft.compute/virtualmachines' }
    $Disk = $Resources | Where-Object { $_.TYPE -eq 'microsoft.compute/disks' }

    $Vmsizemap = @{}

    # One size lookup per subscription and region of the rows, so a gap is filed
    # under the subscription whose rows it leaves blank.
    $SizeLookups = [ordered]@{}
    foreach ($Row in $VirtualMachines)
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

    if ($VirtualMachines)
    {
        # Index the disks by id once so each VM finds its OS disk with a lookup
        # instead of scanning every disk. Resource ids compare case-insensitively,
        # as the -eq this replaces did. A disk with no id can never match, so it
        # is left out; disks sharing an id stay together in input order.
        $DiskById = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($DiskRow in $Disk)
        {
            if ($null -eq $DiskRow.id) { continue }
            $DiskKey = [string]$DiskRow.id
            if (-not $DiskById.ContainsKey($DiskKey))
            {
                $DiskById[$DiskKey] = [System.Collections.Generic.List[object]]::new()
            }
            $DiskById[$DiskKey].Add($DiskRow)
        }

        $Tmp = [System.Collections.Generic.List[object]]::new()

        foreach ($vm in $VirtualMachines)
        {
            $Sub1 = $SUB | Where-Object { $_.id -eq $vm.subscriptionId }
            $Data = $vm.PROPERTIES
            # A missing timeCreated, or one that does not convert to a date, is
            # 'Unknown' rather than an exception that fails every virtual machine.
            # A valid value is written in UTC on every host; one with no zone is taken as UTC.
            $Timecreated = try { if ($null -ne $Data.timeCreated) { [datetime]::Parse($Data.timeCreated, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal').ToString("yyyy-MM-dd HH:mm", [cultureinfo]::InvariantCulture) } else { 'Unknown' } } catch { 'Unknown' }

            $Lic = ''

            switch ($Data.licenseType)
            {
                'Windows_Server' { $Lic = 'AHUB for Windows' }
                'Windows_Client' { $Lic = 'Windows Client Multi-Tenant' }
                'RHEL_BYOS' { $Lic = 'AHUB for Redhat' }
                'SLES_BYOS' { $Lic = 'AHUB for SUSE' }
            }

            $Lic = if ($Lic) { $Lic } else { 'License Included' }

            if ($Data.storageProfile.osDisk.managedDisk.id)
            {
                $OSDiskRows = $null
                if ($DiskById.TryGetValue([string]$Data.storageProfile.osDisk.managedDisk.id, [ref]$OSDiskRows))
                {
                    $OSDisk = ($OSDiskRows | Select-Object -Unique).sku.name
                    $OSDiskSize = ($OSDiskRows | Select-Object -Unique).Properties.diskSizeGB
                }
                else
                {
                    $OSDisk = $null
                    $OSDiskSize = $null
                }
            }
            else
            {
                $OSDisk = if ($Data.storageProfile.osDisk.vhd.uri) { 'Custom VHD' } else { 'None' }
                $OSDiskSize = $Data.storageProfile.osDisk.diskSizeGB
            }

            # A size the size list for the region does not return (a retired size, for
            # example) leaves CPU and Memory empty rather than 0.
            $Cpus = $Vmsizemap[$Data.hardwareProfile.vmSize].CPU;
            $Ram = $Vmsizemap[$Data.hardwareProfile.vmSize].RAM;

            $PowerState = if ($null -ne $Data.extended.instanceView.powerState.displayStatus) { $Data.extended.instanceView.powerState.displayStatus } else { 'vm unknown' }

            # Tags sorted by name, case ignored (then by exact case), compared by their characters, so the same tags
            # give the same Tags field on every run and every host culture: Resource Graph can send them in another
            # order on another run. A VM with one tag keeps one object, not a list.
            $Tags = if (![string]::IsNullOrEmpty($vm.tags.psobject.properties))
            {
                $TagList = [System.Collections.Generic.List[object]]::new()
                foreach ($TagProperty in $vm.tags.psobject.properties) { $TagList.Add(($TagProperty | Select-Object Name, Value)) }
                $TagList.Sort([System.Comparison[object]] {
                        param($Left, $Right)
                        $Order = [string]::Compare([string]$Left.Name, [string]$Right.Name, [System.StringComparison]::OrdinalIgnoreCase)
                        if ($Order -ne 0) { $Order } else { [string]::CompareOrdinal([string]$Left.Name, [string]$Right.Name) }
                    })
                foreach ($Tag in $TagList) { $Tag }
            }
            else { $null }

            $ObfuscatedId = if (![string]::IsNullOrEmpty($Data.virtualMachineScaleSet.id)) { if ($null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0) { if ($ResourceIdDictionary.ContainsKey($Data.virtualMachineScaleSet.id)) { $ResourceIdDictionary[$Data.virtualMachineScaleSet.id] } else { 'obfuscated' } } else { $Data.virtualMachineScaleSet.id } } else { $null }

            $Obj = @{
                'ID'                            = $vm.id;
                'Subscription'                  = $Sub1.Name;
                'ResourceGroup'                 = $vm.RESOURCEGROUP;
                'Name'                          = $vm.NAME;
                'Location'                      = $vm.LOCATION;
                'AvailabilitySet'               = if ($null -ne $Data.availabilitySet) { 'true' } else { 'false' }
                'Size'                          = $Data.hardwareProfile.vmSize;
                'CPU'                           = $Cpus;
                'Memory'                        = $Ram;
                'Set'                           = $ObfuscatedId;
                'ImageReference'                = $Data.storageProfile.imageReference.publisher;
                'ImageVersion'                  = $Data.storageProfile.imageReference.exactVersion;
                'ImageSku'                      = $Data.storageProfile.imageReference.sku;
                'ImageOffer'                    = $Data.storageProfile.imageReference.offer;
                'HybridBenefit'                 = $Lic;
                'OSName'                        = $Data.extended.instanceView.osname;
                'OSType'                        = $Data.storageProfile.osDisk.osType;
                'OSVersion'                     = $Data.extended.instanceView.osversion;
                'OSDisk'                        = $OSDisk;
                'OSDiskSizeGB'                  = $OSDiskSize;
                'PowerState'                    = $PowerState;
                'Zones'                         = $vm.zones.count;
                'CreatedTime'                   = $Timecreated;
                'Tags'                          = $Tags;
            }

            [void]$Tmp.Add($Obj)
        }

        $Tmp
    }
}
