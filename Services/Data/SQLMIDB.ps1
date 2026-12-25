param($Sub, $Resources, $Task, $ResourceIdDictionary)

if ($Task -eq 'Processing')
{
    $SQLSERVERMIDB = $Resources | Where-Object { $_.TYPE -eq 'microsoft.sql/managedinstances/databases' }

    if ($SQLSERVERMIDB)
    {
        $Tmp = [System.Collections.Generic.List[object]]::new()

        foreach ($1 in $SQLSERVERMIDB)
        {
            $Sub1 = $SUB | Where-Object { $_.id -eq $1.subscriptionId }
            $Data = $1.PROPERTIES
            # The managed instance's whole id: the database's own id up to its last
            # '/databases/'. Its masked id under -Obfuscate.
            $InstanceId = $1.id -replace '/databases/[^/]*$', ''

            $Obj = @{
                'ID'                        = $1.id;
                'Subscription'              = $Sub1.Name;
                'ResourceGroup'             = $1.RESOURCEGROUP;
                'ManagedInstance'           = if ($null -ne $ResourceIdDictionary -and $ResourceIdDictionary.Count -gt 0) { if ($ResourceIdDictionary.ContainsKey($InstanceId)) { $ResourceIdDictionary[$InstanceId] } else { 'obfuscated' } } else { $InstanceId };
                'Name'                      = $1.NAME;
                'Location'                  = $1.LOCATION;
                'Collation'                 = $Data.collation;
                'CreationDate'              = $Data.creationDate;
                'DefaultSecondaryLocation'  = $Data.defaultSecondaryLocation;
                'Status'                    = $Data.status;
            }

            [void]$Tmp.Add($Obj)
        }

        $Tmp
    }
}
