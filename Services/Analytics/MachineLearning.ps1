param($Sub, $Resources, $Task, $ResourceIdDictionary)

If ($Task -eq 'Processing')
{
    $AzureML = $Resources | Where-Object { $_.TYPE -eq 'microsoft.machinelearningservices/workspaces' }

    if ($AzureML)
    {
        $Tmp = [System.Collections.Generic.List[object]]::new()

        foreach ($1 in $AzureML)
        {
            $Sub1 = $SUB | Where-Object { $_.id -eq $1.subscriptionId }
            $Data = $1.PROPERTIES
            # A missing value, or one that does not convert to a date, is 'Unknown'
            # rather than an exception that fails the whole collector.
            # A valid value is written in UTC on every host; one with no zone is taken as UTC.
            $Timecreated = try { if ($null -ne $Data.creationTime) { [datetime]::Parse($Data.creationTime, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal').ToString("yyyy-MM-dd HH:mm", [cultureinfo]::InvariantCulture) } else { 'Unknown' } } catch { 'Unknown' }

            # The four resources a workspace points at (storage account, key vault, app
            # insights, container registry) are *optional*: Azure gives $null for one the
            # workspace does not have, and the field is $null then. Each field is the
            # resource's whole id; under -Obfuscate its masked id, or 'obfuscated' for one
            # the dictionary does not hold.
            $StorageAcc = if ([string]::IsNullOrEmpty($Data.storageAccount)) { $null } else { $Data.storageAccount }
            $KeyVault = if ([string]::IsNullOrEmpty($Data.keyVault)) { $null } else { $Data.keyVault }
            $Insight = if ([string]::IsNullOrEmpty($Data.applicationInsights)) { $null } else { $Data.applicationInsights }
            $ContainerRegistry = if ([string]::IsNullOrEmpty($Data.containerRegistry)) { $null } else { $Data.containerRegistry }

            if ($null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0)
            {
                if ($null -ne $StorageAcc) { $StorageAcc = if ($ResourceIdDictionary.ContainsKey($StorageAcc)) { $ResourceIdDictionary[$StorageAcc] } else { 'obfuscated' } }
                if ($null -ne $KeyVault) { $KeyVault = if ($ResourceIdDictionary.ContainsKey($KeyVault)) { $ResourceIdDictionary[$KeyVault] } else { 'obfuscated' } }
                if ($null -ne $Insight) { $Insight = if ($ResourceIdDictionary.ContainsKey($Insight)) { $ResourceIdDictionary[$Insight] } else { 'obfuscated' } }
                if ($null -ne $ContainerRegistry) { $ContainerRegistry = if ($ResourceIdDictionary.ContainsKey($ContainerRegistry)) { $ResourceIdDictionary[$ContainerRegistry] } else { 'obfuscated' } }
            }

            $Obj = @{
                'ID'                        = $1.id;
                'Subscription'              = $Sub1.Name;
                'ResourceGroup'             = $1.RESOURCEGROUP;
                'Name'                      = $1.NAME;
                'Location'                  = $1.LOCATION;
                'SKU'                       = $1.sku.name;
                'FriendlyName'              = if ($null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0) { Protect-FreeTextValue $Data.friendlyName } else { $Data.friendlyName };
                'Description'               = if ($null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0) { Protect-FreeTextValue $Data.description } else { $Data.description };
                'ContainerRegistry'         = $ContainerRegistry;
                'StorageHNSEnabled'         = $Data.storageHnsEnabled;
                'StorageAccount'            = $StorageAcc;
                'KeyVault'                  = $KeyVault;
                'CreatedTime'               = $Timecreated;
                'ApplicationInsight'        = $Insight;
            }

            [void]$Tmp.Add($Obj)
        }

        $Tmp
    }
}
