param($Sub, $Resources, $Task, $ResourceIdDictionary)

if ($Task -eq 'Processing')
{
    $DataBricks = $Resources | Where-Object { $_.TYPE -eq 'microsoft.databricks/workspaces' }

    if ($DataBricks)
    {
        $Tmp = [System.Collections.Generic.List[object]]::new()

        foreach ($1 in $DataBricks)
        {
            $Sub1 = $SUB | Where-Object { $_.id -eq $1.subscriptionId }
            $Data = $1.PROPERTIES
            $Sku = $1.SKU
            $Timecreated = $Data.createdDateTime
            # A missing value, or one that does not convert to a date, is 'Unknown'
            # rather than an exception that fails the whole collector.
            # A valid value is written in UTC on every host; one with no zone is taken as UTC.
            $Timecreated = try { if ($null -ne $Timecreated) { [datetime]::Parse($Timecreated, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal').ToString("yyyy-MM-dd HH:mm", [cultureinfo]::InvariantCulture) } else { 'Unknown' } } catch { 'Unknown' }

            # The workspace's own storage account is in its managed resource group, so the
            # group's id and the account's name give the account's whole id; under -Obfuscate
            # its masked id, or 'obfuscated' for one the dictionary does not hold. A serverless
            # workspace has neither, and the field is $null.
            $StorageAcc = [string]$Data.parameters.storageAccountName.value
            $ManagedGroup = ([string]$Data.managedResourceGroupId).TrimEnd('/')
            if ($StorageAcc -eq '') { $StorageAcc = $null }
            elseif ($ManagedGroup -ne '') { $StorageAcc = '{0}/providers/microsoft.storage/storageaccounts/{1}' -f $ManagedGroup, $StorageAcc }
            if ($null -ne $StorageAcc -and $null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0) { $StorageAcc = if ($ResourceIdDictionary.ContainsKey($StorageAcc)) { $ResourceIdDictionary[$StorageAcc] } else { 'obfuscated' } }

            $Obj = @{
                'ID'                        = $1.id;
                'Subscription'              = $Sub1.Name;
                'ResourceGroup'             = $1.RESOURCEGROUP;
                'Name'                      = $1.NAME;
                'Location'                  = $1.LOCATION;
                'Sku'               = $Sku.name;
                # ManagedResourceGroupId is theoretically always set on a workspace, but
                # split('/')[4] still fails if the property is missing or malformed.
                # Guard cheaply rather than crash the whole subscription. Under
                # -Obfuscate ResourceInventory.ps1 masks the real name with the
                # group's own token, the one the worker VMs and disks have.
                'ManagedResourceGroup'      = if ([string]::IsNullOrEmpty([string]$Data.managedResourceGroupId)) { $null } else { ([string]$Data.managedResourceGroupId).split('/')[4] };
                'StorageAccount'            = $StorageAcc;
                'StorageAccountSKU'         = $Data.parameters.storageAccountSkuName.value;
                'CreatedTime'               = $Timecreated;
            }

            [void]$Tmp.Add($Obj)
        }

        $Tmp
    }
}
