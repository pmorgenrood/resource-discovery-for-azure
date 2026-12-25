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

Describe 'Marketplace records without a meter id' {
    BeforeAll {
        # A waiting row, or a row with a meter id, as Get-MarketplaceConsumptionRows makes it.
        function script:New-ListRow
        {
            param([string]$MeterId = '', $Quantity, [string]$Plan = 'claude-ccu-anthropic-hosted-plan', [string]$Resource = $script:AccountId, [string]$Day = '2026-11-21')
            $Record = New-MarketplaceRecord -MeterId $MeterId -Quantity 0 -Tags $null
            $Record.properties.consumedQuantity = $Quantity
            $Record.properties.planName = $Plan
            $Record.properties.instanceId = $Resource
            $Row = ConvertTo-MarketplaceConsumptionRow -Record $Record -AllowNoMeterId
            $Row | Add-Member -MemberType NoteProperty -Name RawResourceId -Value $Resource
            $Row | Add-Member -MemberType NoteProperty -Name UsageDay -Value $Day
            $Row
        }
        $script:WrittenAtOnce = @()
        # What the file holds after bare usage rows of the amounts $Bare: 'bare <amount>',
        # 'waiting <amount>' or 'metered <amount>' for each row, in the order written.
        function script:Get-Written
        {
            param([object[]]$Metered, [object[]]$Waiting, [object[]]$Bare, [string]$MeterId = 'claude-consumption-units', [string]$Resource = $script:AccountId.ToLowerInvariant(), [string]$Day = '2026-11-21')
            $Matcher = New-MarketplaceMatcher -Rows $Metered -Waiting $Waiting
            $Held = @(foreach ($Amount in $Bare)
                {
                    $Match = Select-MarketplaceMatch -Matcher $Matcher -ResourceId $Resource -MeterId $MeterId -Day $Day -Quantity $Amount
                    if ($Match.Keep) { $script:WrittenAtOnce += @('bare ' + (Get-MarketplaceAmountText -Value $Amount)) }
                    if ($null -eq $Match.Held) { continue }
                    $Match.Held.UsageRow = [pscustomobject]@{ MeterId = $MeterId; Quantity = $Amount; UsageStartTime = $null; UsageEndTime = $null }
                    $Match.Held.BareRow = [pscustomobject]@{ InstanceData = ''; MeterCategory = ''; Quantity = $Amount }
                    $Match.Held.Instance = [pscustomobject]@{}
                    $Match.Held
                })
            $script:WrittenAtOnce
            $script:WrittenAtOnce = @()
            foreach ($Row in (Resolve-MarketplaceHeldRow -Matcher $Matcher -Held $Held).Rows) { $(if ($Row.MeterCategory) { 'waiting ' } else { 'bare ' }) + (Get-MarketplaceAmountText -Value $Row.Quantity) }
            foreach ($Row in (Get-MarketplaceRowsToWrite -Matcher $Matcher -Rows $Metered)) { 'metered ' + (Get-MarketplaceAmountText -Value $Row.Quantity) }
        }
    }

    It 'gives such a record a row only with -AllowNoMeterId, its name open for the meter id' {
        $Record = New-MarketplaceRecord -MeterId '' -Quantity 12.5 -Tags $null
        ConvertTo-MarketplaceConsumptionRow -Record $Record | Should -BeNullOrEmpty
        $Row = ConvertTo-MarketplaceConsumptionRow -Record $Record -AllowNoMeterId

        $Row.MeterId | Should -BeExactly ''
        $Row.MeterName | Should -BeExactly 'Claude in Microsoft Foundry (Anthropic hosted) - claude-ccu-anthropic-hosted-plan - '
        $Row.MeterSubCategory | Should -BeExactly 'Claude in Microsoft Foundry (Anthropic hosted)'
        $Row.Unit | Should -BeExactly 'per 1 ccu'
        $Row.Tags | Should -BeExactly ''
        $Row.DeploymentSku | Should -BeExactly ''
    }

    It 'writes a waiting record in place of one bare row of its resource, day and amount: <Case>' -ForEach @(
        @{ Case = 'one of each'; Waiting = @(12.5); Bare = @(12.5); Expected = 'waiting 12.5' }
        @{ Case = 'a decimal in the usage and a double in the list'; Waiting = @([double]1114.6764); Bare = @([decimal]1114.6764); Expected = 'waiting 1114.6764' }
        @{ Case = 'a whole number and a decimal with zeros'; Waiting = @([long]24); Bare = @([decimal]::Parse('24.000', [cultureinfo]::InvariantCulture)); Expected = 'waiting 24' }
        @{ Case = 'two alike are two pairs'; Waiting = @(5.5, 5.5); Bare = @(5.5, 5.5); Expected = 'waiting 5.5, waiting 5.5' }
        @{ Case = 'a third bare row of the amount stays'; Waiting = @(5.5, 5.5); Bare = @(5.5, 5.5, 5.5); Expected = 'waiting 5.5, waiting 5.5, bare 5.5' }
        @{ Case = 'a second record of the amount has no row'; Waiting = @(5.5, 5.5); Bare = @(5.5); Expected = 'waiting 5.5' }
        @{ Case = 'another amount stays'; Waiting = @(868.081); Bare = @(342.012); Expected = 'bare 342.012' }
        @{ Case = 'an amount that differs only by rounding stays'; Waiting = @(1.23456789); Bare = @(1.2345679); Expected = 'bare 1.2345679' }
        @{ Case = 'a record with no amount matches none'; Waiting = @($null); Bare = @($null, 0); Expected = 'bare , bare 0' }
    ) {
        $Rows = @($Waiting | ForEach-Object { New-ListRow -Quantity $_ })
        (Get-Written -Waiting $Rows -Bare $Bare) -join ', ' | Should -BeExactly $Expected
    }

    It 'leaves a bare row of <Case> as it is' -ForEach @(
        @{ Case = 'another day'; With = @{ Day = '2026-11-20' } }
        @{ Case = 'another resource'; With = @{ Resource = '/subscriptions/00000000-0000-0000-0000-000000000001/resourcegroups/rg-ai/providers/microsoft.cognitiveservices/accounts/foundry-2' } }
        @{ Case = 'no meter id'; With = @{ MeterId = '' } }
        @{ Case = 'no resource'; With = @{ Resource = '' } }
    ) {
        (Get-Written -Waiting @((New-ListRow -Quantity 12.5), (New-ListRow -Quantity 12.5 -Resource '')) -Bare @(12.5) @With) -join ', ' | Should -BeExactly 'bare 12.5'
    }

    It 'writes records of one amount that name different plans only when there are as many bare rows: <Case>' -ForEach @(
        @{ Case = 'two rows'; Bare = @(5.5, 5.5, 7); Expected = 'waiting 5.5, waiting 5.5, waiting 7' }
        @{ Case = 'one row'; Bare = @(5.5, 7); Expected = 'bare 5.5, waiting 7' }
        @{ Case = 'three rows'; Bare = @(5.5, 5.5, 5.5, 7); Expected = 'bare 5.5, bare 5.5, bare 5.5, waiting 7' }
    ) {
        $Waiting = @((New-ListRow -Quantity 5.5), (New-ListRow -Quantity 5.5 -Plan 'another-plan'), (New-ListRow -Quantity 7))
        (Get-Written -Waiting $Waiting -Bare $Bare) -join ', ' | Should -BeExactly $Expected
    }

    It 'keeps each usage once when a day has records with and without a meter id: <Case>' -ForEach @(
        @{ Case = 'the row of the record with a meter id first'; Metered = @(5); Waiting = @(7); Bare = @(5, 7); Expected = 'waiting 7, metered 5' }
        @{ Case = 'the row of the waiting record first'; Metered = @(5); Waiting = @(7); Bare = @(7, 5); Expected = 'waiting 7, metered 5' }
        @{ Case = 'both of one amount'; Metered = @(5); Waiting = @(5); Bare = @(5, 5); Expected = 'waiting 5, metered 5' }
        @{ Case = 'both of one amount and one bare row'; Metered = @(5); Waiting = @(5); Bare = @(5); Expected = 'metered 5' }
        @{ Case = 'a bare row of neither amount stays, and the record with a meter id is not written beside it'; Metered = @(5); Waiting = @(7); Bare = @(4, 7); Expected = 'bare 4, waiting 7' }
        @{ Case = 'the record with a meter id has no bare row yet'; Metered = @(5); Waiting = @(7); Bare = @(7); Expected = 'waiting 7' }
        @{ Case = 'the usage pages have no bare row of that day yet'; Metered = @(5); Waiting = @(7); Bare = @(); Expected = 'metered 5' }
        @{ Case = 'the waiting record has the amount of the bare row of a record that lists more'; Metered = @(5.5); Waiting = @(5); Bare = @(5); Expected = 'waiting 5' }
        @{ Case = 'two records with a meter id and a bare row of the first'; Metered = @(5, 6); Waiting = @(7); Bare = @(5); Expected = 'metered 5' }
        @{ Case = 'two records with a meter id and a bare row of the second, beside the row of the waiting record'; Metered = @(6, 5); Waiting = @(7); Bare = @(5, 7); Expected = 'waiting 7, metered 5' }
        @{ Case = 'two records with a meter id, each with its bare row'; Metered = @(5, 6); Waiting = @(7); Bare = @(6, 7, 5); Expected = 'waiting 7, metered 5, metered 6' }
        @{ Case = 'one of two records with a meter id finds its row'; Metered = @(5, 6); Waiting = @(7); Bare = @(5, 6.5, 7); Expected = 'bare 6.5, waiting 7, metered 5' }
    ) {
        $MeteredRows = @($Metered | ForEach-Object { New-ListRow -MeterId 'claude-consumption-units' -Quantity $_ })
        $WaitingRows = @($Waiting | ForEach-Object { New-ListRow -Quantity $_ })
        (Get-Written -Metered $MeteredRows -Waiting $WaitingRows -Bare $Bare) -join ', ' | Should -BeExactly $Expected
    }

    It 'lets a record with a meter id cover each bare row of its key on a day with no other record' {
        $Metered = @(New-ListRow -MeterId 'claude-consumption-units' -Quantity 5)
        $Waiting = @(New-ListRow -Quantity 7 -Day '2026-11-20')
        (Get-Written -Metered $Metered -Waiting $Waiting -Bare @(5, 4, 3)) -join ', ' | Should -BeExactly 'metered 5'
    }

    It 'takes a record without a meter id as <Kind> when isRecurringCharge is <Case>' -ForEach @(
        @{ Case = 'not there'; Json = ''; Kind = 'usage'; Plan = 0 }
        @{ Case = 'false'; Json = ',"isRecurringCharge":false'; Kind = 'usage'; Plan = 0 }
        @{ Case = 'the text "false"'; Json = ',"isRecurringCharge":"false"'; Kind = 'usage'; Plan = 0 }
        @{ Case = 'null'; Json = ',"isRecurringCharge":null'; Kind = 'usage'; Plan = 0 }
        @{ Case = 'true'; Json = ',"isRecurringCharge":true'; Kind = 'a monthly plan charge'; Plan = 1 }
        @{ Case = 'the text "true"'; Json = ',"isRecurringCharge":"true"'; Kind = 'a monthly plan charge'; Plan = 1 }
    ) {
        Mock Write-Log { }
        $script:Content = '{"value":[{"properties":{"offerName":"o","planName":"p","unitOfMeasure":"per 1 ccu","consumedQuantity":1,"usageStart":"2026-11-21T00:00:00.0000000Z","usageEnd":"2026-11-21T23:59:59.0000000Z","instanceId":"/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-ai/providers/Microsoft.SaaS/resources/saas-1"' + $Json + '}}]}'
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 200; Content = $script:Content } }
        $Outcome = @{}
        $Rows = Get-MarketplaceConsumptionRows -SubscriptionId '00000000-0000-0000-0000-000000000001' -SubscriptionName 'Test' -Start '2026-11-01' -End '2026-12-01' -Outcome $Outcome

        $Rows.Count | Should -Be 0
        $Outcome['RecordsRead'] | Should -Be 1
        $Outcome['PlanCharges'] | Should -Be $Plan
        $Outcome['Waiting'].Count | Should -Be (1 - $Plan)
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Severity -eq 'Info' -and $Message -ceq 'Marketplace records found: 1...' }
    }

    It 'counts <Expected> estimate(s) when isEstimated is <Case>' -ForEach @(
        @{ Case = 'not there'; Json = ''; Expected = 0 }
        @{ Case = 'false'; Json = ',"isEstimated":false'; Expected = 0 }
        @{ Case = 'the text "false"'; Json = ',"isEstimated":"false"'; Expected = 0 }
        @{ Case = 'null'; Json = ',"isEstimated":null'; Expected = 0 }
        @{ Case = 'true'; Json = ',"isEstimated":true'; Expected = 1 }
        @{ Case = 'the text "true"'; Json = ',"isEstimated":"true"'; Expected = 1 }
    ) {
        Mock Write-Log { }
        $Record = '{"properties":{"offerName":"o","planName":"p","meterId":"claude-consumption-units","unitOfMeasure":"per 1 ccu","consumedQuantity":1,"usageStart":"2026-11-21T00:00:00.0000000Z","usageEnd":"2026-11-21T23:59:59.0000000Z","instanceId":"/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-ai/providers/Microsoft.SaaS/resources/saas-1"@}}'
        $script:Content = '{"value":[' + $Record.Replace('@', '') + ',' + $Record.Replace('@', $Json) + ']}'
        Mock Invoke-AzRestMethod { [pscustomobject]@{ StatusCode = 200; Content = $script:Content } }
        $Outcome = @{}
        $null = Get-MarketplaceConsumptionRows -SubscriptionId '00000000-0000-0000-0000-000000000001' -SubscriptionName 'Test' -Start '2026-11-01' -End '2026-12-01' -Outcome $Outcome

        $Outcome['RecordsRead'] | Should -Be 2
        $Outcome['Estimated'] | Should -Be $Expected
    }

    It 'says what became of the records: <Expected>' -ForEach @(
        @{ With = @{ Read = 3; Written = 3 }; Expected = 'Marketplace usage of Alpha: 3 record(s) read, 3 written.' }
        @{ With = @{ Read = 16; Written = 12; PlanCharges = 4 }; Expected = 'Marketplace usage of Alpha: 16 record(s) read, 12 written, 4 not written: 4 monthly plan charge(s), 0 with no matching usage row.' }
        @{ With = @{ Read = 4; Written = 1; PlanCharges = 1; Unmatched = @{ LastDay = 2; NoRow = 0; OtherRow = 0 } }; Expected = 'Marketplace usage of Alpha: 4 record(s) read, 1 written, 3 not written: 1 monthly plan charge(s), 2 with no matching usage row. This is normal on the last day, when the usage rows can hold only part of the day: a usage row Azure sent for such a record stays in the file as it came.' }
        @{ With = @{ Read = 4; Written = 1; PlanCharges = 1; Unmatched = @{ LastDay = 0; NoRow = 2; OtherRow = 0 } }; Expected = 'Marketplace usage of Alpha: 4 record(s) read, 1 written, 3 not written: 1 monthly plan charge(s), 2 with no matching usage row. 2 of an earlier day with no usage row left for it, so that usage is not in the file.' }
        @{ With = @{ Read = 6; Written = 0; PlanCharges = 0; Unmatched = @{ LastDay = 1; NoRow = 2; OtherRow = 3 } }; Expected = 'Marketplace usage of Alpha: 6 record(s) read, 0 written, 6 not written: 0 monthly plan charge(s), 6 with no matching usage row. 1 of the last day: this is normal, as the usage rows can hold only part of that day, and a usage row Azure sent for such a record stays in the file as it came. 2 of an earlier day with no usage row left for it, so that usage is not in the file. 3 of an earlier day for which Azure sent usage rows of the same resource, but none that can be matched: those rows stay in the file as they came.' }
        @{ With = @{ Read = 1; Written = 0; PlanCharges = 0; Unmatched = @{ LastDay = 0; NoRow = 0; OtherRow = 0 } }; Expected = 'Marketplace usage of Alpha: 1 record(s) read, 0 written, 1 not written: 0 monthly plan charge(s), 1 with no matching usage row.' }
        @{ With = @{ Read = 3; Written = 3; Estimated = 2 }; Expected = 'Marketplace usage of Alpha: 3 record(s) read, 3 written. Azure marks 2 of these records as an estimate, which can still change.' }
        @{ With = @{ Read = 16; Written = 12; PlanCharges = 4; Estimated = 16 }; Expected = 'Marketplace usage of Alpha: 16 record(s) read, 12 written, 4 not written: 4 monthly plan charge(s), 0 with no matching usage row. Azure marks 16 of these records as an estimate, which can still change.' }
        @{ With = @{ Read = 4; Written = 1; PlanCharges = 1; Estimated = 1; Unmatched = @{ LastDay = 0; NoRow = 2; OtherRow = 0 } }; Expected = 'Marketplace usage of Alpha: 4 record(s) read, 1 written, 3 not written: 1 monthly plan charge(s), 2 with no matching usage row. 2 of an earlier day with no usage row left for it, so that usage is not in the file. Azure marks 1 of these records as an estimate, which can still change.' }
        @{ With = @{ Read = 4; Written = 1; PlanCharges = 1; Stopped = $true; Estimated = 1 }; Expected = 'Marketplace usage of Alpha: 4 record(s) read, 1 written before the usage pull stopped. Azure marks 1 of these records as an estimate, which can still change.' }
        @{ With = @{ Read = 4; Written = 1; PlanCharges = 1; Stopped = $true }; Expected = 'Marketplace usage of Alpha: 4 record(s) read, 1 written before the usage pull stopped.' }
    ) {
        Get-MarketplaceUsageSummary -Name 'Alpha' @With | Should -BeExactly $Expected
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
