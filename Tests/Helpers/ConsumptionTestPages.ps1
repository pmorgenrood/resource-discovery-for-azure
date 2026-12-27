# Made-up usage pages for the consumption phase tests (ConsumptionRowLoop.Tests.ps1).
# Placeholder ids and generic names only; nothing here comes from a real tenant.
#
# New-ConsumptionTestRows gives whole-window rows shaped as Get-UsageAggregates
# gives them (Quantity a decimal made from a double, UsageStartTime and
# UsageEndTime UTC DateTimes); each quantity is the double sum of one to three
# made-up parts (Pieces). The rows cover the cases the billing row loop
# treats apart: no InstanceData, InstanceData that is not JSON, JSON without
# 'Microsoft.Resources', no additionalInfo, a reservation row, a null resource
# URI, every additionalInfo key the loop reads (some in other letter case),
# text with commas, quotes and accents, three resource groups, and quantities
# such as 1.5E-05 and 0.0833333333333334.

function New-ConsumptionTestRows
{
    param([int]$Count = 2437, [datetime]$WindowStart = [datetime]::SpecifyKind([datetime]'2026-10-01', [System.DateTimeKind]::Utc), [int]$Days = 31)
    $Groups = @('rg-one', 'RG-TWO', 'rg-three')
    $QuantityText = @('0.0833333333333334', '2.0', '0.001344', '1.5E-05', '123456.789', '0', '1e-10', '0.369', '24')
    $Inv = [System.Globalization.CultureInfo]::InvariantCulture
    $Rows = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $Count; $i++)
    {
        $Rg = $Groups[$i % 3]
        $Uri = switch ($i % 4)
        {
            0 { '/subscriptions/sub-a/resourceGroups/{0}/providers/Microsoft.Compute/virtualMachines/VM-{1}' -f $Rg, ($i % 40) }
            1 { '/subscriptions/sub-a/resourceGroups/{0}/providers/Microsoft.Compute/disks/DISK-{1}' -f $Rg, ($i % 30) }
            2 { '/subscriptions/sub-a/resourceGroups/{0}/providers/Microsoft.Sql/servers/SQL-1/databases/DB-{1}' -f $Rg, ($i % 9) }
            default { '/subscriptions/sub-a/resourceGroups/{0}/providers/Microsoft.Network/publicIPAddresses/IP-{1}' -f $Rg, ($i % 12) }
        }
        $Info = [ordered]@{
            ConsumptionMeter = ('00000000-0000-0000-0000-{0:D12}' -f ($i % 17))
            ImageType        = $(if ($i % 2) { 'Canonical' } else { $null })
            ServiceType      = ('Standard_D2s_v3, "quoted" {0}' -f [char]0xE9)
            VCPUs            = ($i % 8)
            vCores           = $(if ($i % 3 -eq 0) { 4 } else { $null })
            AHB              = $(if ($i % 5 -eq 0) { 'True' } else { $null })
            OS               = $(if ($i % 2) { 'Linux' } else { 'Windows' })
            IsVM             = $(if ($i % 4 -eq 0) { 'true' } else { $null })
            NumberOfCores    = ($i % 6)
            Edition          = $(if ($i % 4 -eq 2) { 'Standard' } else { $null })
            LicenseType      = $(if ($i % 7 -eq 0) { 'LicenseIncluded' } else { $null })
        }
        if ($i % 11 -eq 0) { $Info.Remove('ImageType'); $Info['imagetype'] = 'Lower Case Key' }
        if ($i % 13 -eq 0) { $Info['HostLicenseType'] = 'Windows_Server'; $Info['NumberOfLogicalProcessors'] = 8; $Info['SLO'] = 'GP_Gen5_2'; $Info['ServerSku'] = 'Standard'; $Info['ServerEdition'] = 'Enterprise'; $Info['IsHAEnabled'] = 'False' }
        $Instance = (@{ 'Microsoft.Resources' = [ordered]@{ resourceUri = $Uri; location = 'westeurope'; additionalInfo = $Info } } | ConvertTo-Json -Compress -Depth 5)
        if ($i % 50 -eq 1) { $Instance = $null }
        elseif ($i % 53 -eq 2) { $Instance = 'not json {' }
        elseif ($i % 59 -eq 3) { $Instance = '{"other":1}' }
        elseif ($i % 61 -eq 4) { $Instance = ('{{"Microsoft.Resources":{{"resourceUri":"{0}","location":"eastus"}}}}' -f $Uri) }
        elseif ($i % 67 -eq 5) { $Instance = '{"Microsoft.Resources":{"resourceUri":"/providers/Microsoft.Capacity/reservationOrders/ORDER-1/reservations/RES-1","location":"global","additionalInfo":{"ReservationId":"RES-1","ReservationOrderId":"ORDER-1","ConsumptionMeter":"meter-r"}}}' }
        elseif ($i % 71 -eq 6) { $Instance = '{"Microsoft.Resources":{"resourceUri":null,"location":"westeurope","additionalInfo":{"ServiceType":"x"}}}' }

        # One to three pieces, on consecutive reported days from the first.
        $FirstDay = [int][math]::Floor($i * $Days / $Count)
        $PieceCount = if ($i % 6 -eq 0) { 3 } elseif ($i % 3 -eq 0) { 2 } else { 1 }
        $Pieces = @(for ($PieceIndex = 0; $PieceIndex -lt $PieceCount; $PieceIndex++)
            {
                $Text = $QuantityText[($i + $PieceIndex) % $QuantityText.Count]
                [pscustomobject]@{ Day = [math]::Min($FirstDay + $PieceIndex, $Days - 1); Quantity = [double]::Parse($Text, $Inv) }
            })
        # The sum is made a [decimal] through its text of 15 digits: the cast of a [double]
        # gives more digits from .NET 11 (PowerShell 7.7) on, and the rows are the same everywhere.
        $Sum = [double]0
        foreach ($Piece in $Pieces) { $Sum += $Piece.Quantity }
        $UsageDay = $WindowStart.AddDays([math]::Max(0, $FirstDay - 1))
        $Rows.Add([pscustomobject]@{
                InstanceData     = $Instance
                MeterCategory    = @('Virtual Machines', 'Storage', 'SQL Database', 'Networking')[$i % 4]
                MeterId          = ('meter-{0}' -f $i)
                MeterName        = ('D2s v3, "name" {0}' -f [char]0xFC)
                MeterRegion      = $(switch ($i % 5) { 0 { $null } 1 { '' } default { 'EU West' } })
                MeterSubCategory = 'Sub'
                Quantity         = [decimal]::Parse($Sum.ToString('G15', $Inv), [System.Globalization.NumberStyles]::Float, $Inv)
                Unit             = '1 Hour'
                UsageStartTime   = $UsageDay
                UsageEndTime     = $UsageDay.AddDays(1)
                Pieces           = $Pieces
            })
    }
    return , $Rows.ToArray()
}

# The whole-window rows as Get-UsageAggregates pages of $PageSize: fresh objects
# on every call (the phase changes the rows it is given), with a null row now
# and then, as an answer can hold.
function New-ConsumptionTestPages
{
    param([object[]]$Rows, [int]$PageSize = 1000)
    $Pages = [System.Collections.Generic.List[object]]::new()
    for ($First = 0; $First -lt $Rows.Count; $First += $PageSize)
    {
        $Last = [math]::Min($First + $PageSize, $Rows.Count) - 1
        $Aggregations = @(for ($i = $First; $i -le $Last; $i++)
            {
                $R = $Rows[$i]
                $Properties = if ($i % 97 -eq 96) { $null } else
                {
                    [pscustomobject]@{ InstanceData = $R.InstanceData; MeterCategory = $R.MeterCategory; MeterId = $R.MeterId; MeterName = $R.MeterName; MeterRegion = $R.MeterRegion; MeterSubCategory = $R.MeterSubCategory; Quantity = $R.Quantity; Unit = $R.Unit; UsageStartTime = $R.UsageStartTime; UsageEndTime = $R.UsageEndTime; InfoFields = $null }
                }
                [pscustomobject]@{ Properties = $Properties }
            })
        $Pages.Add([pscustomobject]@{ UsageAggregations = $Aggregations; ContinuationToken = $(if ($Last + 1 -lt $Rows.Count) { 'page-{0}' -f ($Pages.Count + 2) } else { $null }) })
    }
    return , $Pages.ToArray()
}
