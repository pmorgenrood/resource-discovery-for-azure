# Run with: Invoke-Pester ./Tests/MarketplaceConsumption.Tests.ps1 -Output Detailed

BeforeAll {
    $RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $RepoRoot 'Functions/ResourceInventory.Functions.ps1')

    $script:AccountId = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-ai/providers/Microsoft.CognitiveServices/accounts/foundry-1'

    function New-MarketplaceRecord([string]$MeterId, [double]$Quantity, $Tags)
    {
        [PSCustomObject]@{
            tags       = $Tags
            properties = [PSCustomObject]@{
                meterId          = $MeterId
                offerName        = 'Claude in Microsoft Foundry (Anthropic hosted)'
                planName         = 'claude-ccu-anthropic-hosted-plan'
                unitOfMeasure    = 'per 1 ccu'
                consumedQuantity = $Quantity
                usageStart       = '2026-11-21T00:00:00Z'
                usageEnd         = '2026-11-21T23:59:59Z'
                instanceId       = $script:AccountId
            }
        }
    }

    if (-not (Get-Command Invoke-AzRestMethod -ErrorAction SilentlyContinue))
    {
        function Invoke-AzRestMethod { param($Method, $Path, $Uri) }
    }

    $script:UsageTags = [PSCustomObject]@{ deployment = 'claude-sonnet-5'; model = 'claude-sonnet-5'; usage_type = 'input-tokens'; owner = 'team-a' }
}

Describe 'ConvertTo-MarketplaceConsumptionRow' {
    It 'writes a consumption-unit record as a SaaS row named by offer, plan and meter' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1114.6764 -Tags $script:UsageTags)

        $Row.MeterCategory | Should -Be 'SaaS'
        $Row.MeterSubCategory | Should -Be 'Claude in Microsoft Foundry (Anthropic hosted)'
        $Row.MeterName | Should -Be 'Claude in Microsoft Foundry (Anthropic hosted) - claude-ccu-anthropic-hosted-plan - claude-consumption-units'
        $Row.MeterId | Should -Be 'claude-consumption-units'
        $Row.Quantity | Should -Be 1114.6764
        $Row.Unit | Should -Be 'per 1 ccu'
        $Row.ResourceId | Should -Be $script:AccountId
    }

    It 'keeps every tag as JSON' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags)

        $Tags = $Row.Tags | ConvertFrom-Json
        $Tags.model | Should -Be 'claude-sonnet-5'
        $Tags.usage_type | Should -Be 'input-tokens'
        $Tags.deployment | Should -Be 'claude-sonnet-5'
        $Tags.owner | Should -Be 'team-a'
    }

    It 'keeps only the model and usage type tags when obfuscating' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags) -Obfuscate

        @(($Row.Tags | ConvertFrom-Json).psobject.Properties.Name) | Should -Be @('model', 'usage_type')
    }

    It 'adds the deployment type of the deployment the tags name' {
        $Skus = @{ ($script:AccountId + '/deployments/claude-sonnet-5').ToLowerInvariant() = 'GlobalStandard' }

        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags) -DeploymentSkus $Skus

        $Row.DeploymentSku | Should -Be 'GlobalStandard'
    }

    It 'leaves the deployment type blank when the deployment is unknown' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags)

        $Row.DeploymentSku | Should -Be ''
    }

    It 'skips the monthly subscription record, which has no meter' {
        ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId '' -Quantity 1 -Tags $null) | Should -BeNullOrEmpty
    }

    It 'writes the same columns as the consumption CSV header' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags)

        ($Row.psobject.Properties.Name -join ',') | Should -Be 'InstanceData,MeterCategory,MeterId,MeterName,MeterRegion,MeterSubCategory,Quantity,Unit,UsageStartTime,UsageEndTime,ResourceId,ResourceLocation,ConsumptionMeter,ReservationId,ReservationOrderId,Tags,DeploymentSku'
    }
}

Describe 'Get-MarketplaceConsumptionRows' {
    BeforeEach {
        $script:ResourceIdDictionary = @{}
        Mock Write-Log { }
    }

    It 'reads the usage, the account region and the deployment type, and skips records without a meter' {
        Mock Invoke-AzRestMethod -ParameterFilter { $Path -like '*Microsoft.Consumption/marketplaces*' } {
            $Records = @(
                (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 868.081 -Tags $script:UsageTags)
                (New-MarketplaceRecord -MeterId '' -Quantity 1 -Tags $null)
            )
            [PSCustomObject]@{ StatusCode = 200; Content = (@{ value = $Records } | ConvertTo-Json -Depth 10) }
        }
        Mock Invoke-AzRestMethod -ParameterFilter { $Path -like '*/deployments?*' } {
            [PSCustomObject]@{ StatusCode = 200; Content = (@{ value = @(@{ name = 'claude-sonnet-5'; sku = @{ name = 'DataZoneStandard' } }) } | ConvertTo-Json -Depth 10) }
        }
        Mock Invoke-AzRestMethod -ParameterFilter { $Path -like '*/accounts/foundry-1?api-version*' } {
            [PSCustomObject]@{ StatusCode = 200; Content = '{"location":"westus3"}' }
        }

        $Rows = Get-MarketplaceConsumptionRows -SubscriptionId '00000000-0000-0000-0000-000000000001' -SubscriptionName 'Test' -Start '2026-11-01' -End '2026-12-01'

        $Rows.Count | Should -Be 1
        $Rows[0].ResourceLocation | Should -Be 'westus3'
        ($Rows[0].InstanceData | ConvertFrom-Json).'Microsoft.Resources'.Location | Should -Be 'westus3'
        $Rows[0].DeploymentSku | Should -Be 'DataZoneStandard'
        $Rows[0].RawResourceId | Should -Be $script:AccountId
    }

    It 'warns and returns no rows when the Marketplace API refuses the call' {
        Mock Invoke-AzRestMethod { [PSCustomObject]@{ StatusCode = 403; Content = '{"error":{"code":"AuthorizationFailed"}}' } }

        $Rows = Get-MarketplaceConsumptionRows -SubscriptionId '00000000-0000-0000-0000-000000000001' -SubscriptionName 'Test' -Start '2026-11-01' -End '2026-12-01'

        $Rows.Count | Should -Be 0
        Should -Invoke Write-Log -ParameterFilter { $Severity -eq 'Warning' }
    }
}

Describe 'Get-MarketplaceUsageKey' {
    It 'matches the bare usage-aggregate row Azure returns for the same Marketplace usage' {
        Get-MarketplaceUsageKey -ResourceId $script:AccountId.ToLowerInvariant() -MeterId 'claude-consumption-units' |
            Should -Be (Get-MarketplaceUsageKey -ResourceId $script:AccountId -MeterId 'claude-consumption-units')
    }
}

Describe 'Export-MarketplaceConsumption file bytes' {
    BeforeAll {
        $script:CsvPathBefore = $Global:ConsumptionFileCsv
    }

    AfterAll {
        $Global:ConsumptionFileCsv = $script:CsvPathBefore
    }

    # No #TYPE line is the default from PowerShell 6.0 on, so a write with
    # -NoTypeInformation gives the same bytes as one without it.
    It 'writes the bytes an Export-Csv -NoTypeInformation append writes: one header, no type line' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags)
        $Row | Add-Member -MemberType NoteProperty -Name RawResourceId -Value $script:AccountId
        $Global:ConsumptionFileCsv = Join-Path $TestDrive 'Written.csv'
        $Reference = Join-Path $TestDrive 'Reference.csv'
        $Columns = @('InstanceData', 'MeterCategory', 'MeterId', 'MeterName', 'MeterRegion', 'MeterSubCategory', 'Quantity', 'Unit', 'UsageStartTime', 'UsageEndTime', 'ResourceId', 'ResourceLocation', 'ConsumptionMeter', 'ReservationId', 'ReservationOrderId', 'Tags', 'DeploymentSku')

        foreach ($Call in 1, 2)
        {
            Export-MarketplaceConsumption -Rows @($Row) | Should -Be 1
            $Row | Select-Object $Columns | Export-Csv -LiteralPath $Reference -Encoding utf8 -Append -NoTypeInformation
        }

        $Lines = @(Get-Content -LiteralPath $Global:ConsumptionFileCsv)
        $Lines.Count | Should -Be 3
        $Lines[0] | Should -BeExactly ('"' + ($Columns -join '","') + '"')
        [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Global:ConsumptionFileCsv)) |
            Should -BeExactly ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Reference)))
    }
}

Describe 'Export-MarketplaceConsumption' {
    BeforeEach {
        $Global:ConsumptionFileCsv = 'Consumption.csv'
        $script:Exported = [System.Collections.Generic.List[object]]::new()
        Mock Export-Csv { $script:Exported.Add($InputObject) } -RemoveParameterType Encoding
    }

    It 'writes the rows without the -NoTypeInformation switch' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags)

        Export-MarketplaceConsumption -Rows @($Row) | Should -Be 1

        $script:Exported.Count | Should -Be 1
        Should -Invoke Export-Csv -Times 0 -Exactly -ParameterFilter { $PesterBoundParameters.ContainsKey('NoTypeInformation') }
    }

    It 'writes the rows in the consumption CSV columns, without the raw resource ID' {
        $Row = ConvertTo-MarketplaceConsumptionRow -Record (New-MarketplaceRecord -MeterId 'claude-consumption-units' -Quantity 1 -Tags $script:UsageTags)
        $Row | Add-Member -MemberType NoteProperty -Name RawResourceId -Value $script:AccountId

        Export-MarketplaceConsumption -Rows @($Row) | Should -Be 1

        ($script:Exported[0].psobject.Properties.Name -join ',') | Should -Be 'InstanceData,MeterCategory,MeterId,MeterName,MeterRegion,MeterSubCategory,Quantity,Unit,UsageStartTime,UsageEndTime,ResourceId,ResourceLocation,ConsumptionMeter,ReservationId,ReservationOrderId,Tags,DeploymentSku'
    }

    It 'writes nothing when there are no rows' {
        Export-MarketplaceConsumption -Rows @() | Should -Be 0
        Should -Invoke Export-Csv -Times 0
    }
}

Describe 'Marketplace usage times in the consumption CSV' {
    # ResourceInventory.ps1 sets en-US before it writes the CSV. ICU 72
    # and later give en-US a U+202F space before AM or PM; the second case
    # sets that time pattern on a copy of en-US. The third case writes in
    # a culture with other date and time patterns.
    It 'writes the times of an API record as the usage rows do in culture <Name>' -ForEach @(
        @{ Name = 'en-US'; CultureName = 'en-US'; Pattern = '' }
        @{ Name = 'en-US with U+202F before AM or PM'; CultureName = 'en-US'; Pattern = ('h:mm:ss' + [char]0x202F + 'tt') }
        @{ Name = 'de-DE'; CultureName = 'de-DE'; Pattern = '' }
    ) {
        $Json = '{"tags":null,"properties":{"meterId":"claude-consumption-units","consumedQuantity":1,"usageStart":"2026-11-21T00:00:00.0000000Z","usageEnd":"2026-11-21T23:59:59.0000000Z","instanceId":"' + $script:AccountId + '"}}'
        $Record = $Json | ConvertFrom-Json
        $Culture = [System.Globalization.CultureInfo]::GetCultureInfo($CultureName).Clone()
        if ($Pattern -ne '') { $Culture.DateTimeFormat.LongTimePattern = $Pattern }
        $Before = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $Path = Join-Path $TestDrive 'MarketplaceTimes.csv'
        try
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $Culture
            ConvertTo-MarketplaceConsumptionRow -Record $Record |
                Export-Csv -LiteralPath $Path -Encoding utf8 -NoTypeInformation
        }
        finally
        {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $Before
        }

        $Written = Import-Csv -LiteralPath $Path
        $Written.UsageStartTime | Should -BeExactly '11/21/2026 12:00:00 AM'
        $Written.UsageEndTime | Should -BeExactly '11/21/2026 11:59:59 PM'
    }
}
