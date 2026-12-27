# Numbers with a fraction are written the same on every PowerShell version
# Run with: Invoke-Pester ./Tests/NumberDigits.Tests.ps1 -Output Detailed
#
# From .NET 11 (PowerShell 7.7) the cast of a [double] to [decimal] keeps the exact binary
# value, so 342.012 becomes 342.01200000000000045474735089. ConvertTo-RdaDecimal gives the
# 15 digits every earlier version gives. The usage library gives a quantity as a [decimal]
# made from a [double], so the rows here are made with the same cast. No live Azure is
# needed; every id and number is made up.

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:Root 'Functions/Common.Functions.ps1')
    . (Join-Path $script:Root 'Functions/ResourceInventory.Functions.ps1')
    $script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
    if (-not (Get-Command Get-AzContext -ErrorAction SilentlyContinue)) { function Get-AzContext { } }
}

Describe 'ConvertTo-RdaDecimal' {
    It 'gives <Text> read as a double as <Expected>' -ForEach @(
        @{ Text = '342.012'; Expected = '342.012' }
        @{ Text = '0.1'; Expected = '0.1' }
        @{ Text = '-0.1'; Expected = '-0.1' }
        @{ Text = '-123456.789'; Expected = '-123456.789' }
        @{ Text = '1E-05'; Expected = '0.00001' }
        @{ Text = '1.344E-3'; Expected = '0.001344' }
        @{ Text = '1.234E-20'; Expected = '0.00000000000000000001234' }
        @{ Text = '1.5E3'; Expected = '1500' }
        @{ Text = '744.0'; Expected = '744' }
        @{ Text = '0'; Expected = '0' }
        @{ Text = '98765432109.8765'; Expected = '98765432109.8765' }
        @{ Text = '0.52'; Expected = '0.52' }
        @{ Text = '1.7'; Expected = '1.7' }
        # 15 digits, then 16 and 17: the 15 that a [double] holds for sure.
        @{ Text = '0.0833333333333334'; Expected = '0.0833333333333334' }
        @{ Text = '123456.789012345'; Expected = '123456.789012345' }
        @{ Text = '0.1666666666666667'; Expected = '0.166666666666667' }
        @{ Text = '0.16666666666666666'; Expected = '0.166666666666667' }
        @{ Text = '-12345.678901234567'; Expected = '-12345.6789012346' }
        # The last digit comes from the steps of .NET 8; "G15" gives ...271 and ...001.
        @{ Text = '0.4574451443602705'; Expected = '0.45744514436027' }
        @{ Text = '3.1350973887200149'; Expected = '3.13509738872002' }
        # More than 28 digits after the point: cut there.
        @{ Text = '1.23456789012345E-20'; Expected = '0.0000000000000000000123456789' }
        @{ Text = '123456789012345.67'; Expected = '123456789012346' }
        @{ Text = '600000000000000.5'; Expected = '600000000000000' }
        # A power of ten above 22 is not exact as a [double].
        @{ Text = '1.97965275122768E-10'; Expected = '0.000000000197965275122768' }
        @{ Text = '-4.88225351780758E-09'; Expected = '-0.00000000488225351780758' }
        @{ Text = '1.23456789012345E-12'; Expected = '0.00000000000123456789012345' }
    ) {
        $Double = [double]::Parse($Text, $script:Invariant)
        (ConvertTo-RdaDecimal $Double).ToString($script:Invariant) | Should -BeExactly $Expected
        # The same number once a library has made a [decimal] of it.
        (ConvertTo-RdaDecimal ([decimal]$Double)).ToString($script:Invariant) | Should -BeExactly $Expected
    }

    It 'keeps every digit of <Text>, which did not come from a double' -ForEach @(
        @{ Text = '12.50' }
        @{ Text = '24.000' }
        @{ Text = '0.1234567890123456789' }
        @{ Text = '-342.01200000000000045' }
        @{ Text = '12345678901234567' }
        @{ Text = '9007199254740992' }
        @{ Text = '1234567890123456' }
        # The largest [decimal]: as a [double] it is too large to be cast back.
        @{ Text = '79228162514264337593543950335' }
    ) {
        (ConvertTo-RdaDecimal ([decimal]::Parse($Text, $script:Invariant))).ToString($script:Invariant) | Should -BeExactly $Text
    }

    It 'gives a whole number with every digit, and no value as 0' {
        (ConvertTo-RdaDecimal ([long]1234567890123456789)).ToString($script:Invariant) | Should -BeExactly '1234567890123456789'
        ConvertTo-RdaDecimal $null | Should -Be 0
    }

    It 'gives a number with a fraction from 1E15 up to 15 digits or more' {
        # Earlier versions round it to 15 digits, which is up to 5 away here.
        [math]::Abs((ConvertTo-RdaDecimal 1234567890123456.5) - [decimal]1234567890123456) | Should -BeLessOrEqual 5
    }
}

Describe 'Read-ConsumptionUsagePage' {
    It 'gives each quantity with the digits Azure sent, and no other change' {
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-a' } } }
        $script:Sent = @('342.012', '-0.369', '1E-05', '24', '123456.789')
        $script:Page = [pscustomobject]@{
            ContinuationToken = 'page-2'
            UsageAggregations = @(foreach ($Text in $script:Sent) { [pscustomobject]@{ Properties = [pscustomobject]@{ MeterId = "meter-$Text"; Quantity = [decimal][double]::Parse($Text, $script:Invariant) } } }) + @([pscustomobject]@{ Properties = $null })
        }
        Mock Invoke-RdaBoundedCommand { $script:Page }

        $Read = Read-ConsumptionUsagePage -Subscription ([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' }) -Parameters @{}

        $Read.ContinuationToken | Should -BeExactly 'page-2'
        @($Read.UsageAggregations).Count | Should -Be 6
        @($Read.UsageAggregations.Properties | Where-Object { $null -ne $_ } | ForEach-Object { '{0} {1}' -f $_.MeterId, $_.Quantity.ToString($script:Invariant) }) |
            Should -BeExactly @('meter-342.012 342.012', 'meter--0.369 -0.369', 'meter-1E-05 0.00001', 'meter-24 24', 'meter-123456.789 123456.789')
        foreach ($Row in $Read.UsageAggregations.Properties) { if ($null -ne $Row) { $Row.Quantity | Should -BeOfType [decimal] } }
    }
}

Describe 'Get-MarketplaceUsageOverText' {
    It 'gives the usage on top of a record as the difference of the numbers Azure sent' {
        $Rows = @([pscustomobject]@{ RawResourceId = '/r/one'; MeterId = 'meter-1'; UsageDay = '2026-11-21'; MeterName = 'plan - meter-1'; Quantity = 100.1 })
        $Matcher = New-MarketplaceMatcher -Rows $Rows -Waiting @()
        $null = Select-MarketplaceMatch -Matcher $Matcher -ResourceId '/r/one' -MeterId 'meter-1' -Day '2026-11-21' -Quantity ([decimal]::Parse('100.3', $script:Invariant))
        Get-MarketplaceUsageOverText -Matcher $Matcher -Rows $Rows | Should -BeExactly '1 resource and day pair(s), 0.2 of meter meter-1'
    }
}

Describe 'Memory size of a virtual machine' {
    BeforeAll {
        $script:CacheAtStart = $Global:RdaVmSizeSkuCache
        $Global:RdaVmSizeSkuCache = @{}
        # A function, not the command of the module: the size lookup calls a function in this session, where the mock is.
        function Get-AzComputeResourceSku { param($Location, $DefaultProfile) }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 's' } } }
        Mock Get-AzComputeResourceSku { [pscustomobject]@{ Name = 'Made_Up'; ResourceType = 'virtualMachines'; Capabilities = @([pscustomobject]@{ Name = 'vCPUs'; Value = '2' }, [pscustomobject]@{ Name = 'MemoryGB'; Value = '5.7' }) } }
    }

    AfterAll { $Global:RdaVmSizeSkuCache = $script:CacheAtStart }

    It 'writes 5.7 GB as 5.7 for <Collector>' -ForEach @(
        @{ Collector = 'Compute/VirtualMachines'; Type = 'microsoft.compute/virtualmachines' }
        @{ Collector = 'Containers/VMSS'; Type = 'microsoft.compute/virtualmachinescalesets' }
    ) {
        $Resource = [pscustomobject]@{ id = '/subscriptions/s/m1'; name = 'm1'; type = $Type; location = 'made-up'; resourcegroup = 'rg'; subscriptionid = 's'; sku = [pscustomobject]@{ name = 'Made_Up'; capacity = 1 }; properties = [pscustomobject]@{ hardwareprofile = [pscustomobject]@{ vmsize = 'Made_Up' } } }
        $Row = @(& (Join-Path $script:Root "Services/$Collector.ps1") -Sub @([pscustomobject]@{ id = 's'; Name = 'sub' }) -Resources @($Resource) -Task 'Processing' -ResourceIdDictionary $null)[0]
        $Row | ConvertTo-Json -Compress -Depth 5 | Should -Match '"(Memory|RAM)":5\.7[,}]'
    }
}

Describe 'Log Analytics workspace' {
    It 'writes the daily quota <Sent> as <Written>' -ForEach @(
        @{ Sent = '0.023'; Written = '0.023' }
        @{ Sent = '12.7'; Written = '12.7' }
        @{ Sent = '-1.0'; Written = '-1.0' }
        @{ Sent = '5'; Written = '5.0' }
    ) {
        $Resources = '[{"id":"/subscriptions/s/w1","name":"w1","type":"microsoft.operationalinsights/workspaces","subscriptionid":"s","properties":{"workspacecapping":{"dailyquotagb":' + $Sent + '}}}]' | ConvertFrom-Json
        $Row = @(& (Join-Path $script:Root 'Services/Analytics/WrkSpace.ps1') -Sub @([pscustomobject]@{ id = 's'; Name = 'sub' }) -Resources $Resources -Task 'Processing' -ResourceIdDictionary $null)[0]
        $Row | ConvertTo-Json -Compress | Should -Match ('"DailyQuotaGB":' + [regex]::Escape($Written) + '[,}]')
    }
}
