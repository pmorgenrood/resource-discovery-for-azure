# Fields that hold a name with no row of its own, or a part of the row's own id
# Run with: Invoke-Pester ./Tests/MaskedNameFields.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Under -Obfuscate a domain, a provider, a hub, a device vendor, a NetApp account, pool
# and volume, and a cluster name are each a token. So rows can be told apart and joined, and
# Reveal.ps1 -All gives the real value back. One real value has one token: in every
# row and field, when a finished plain report is masked (Protect-RdaReport.ps1), in a
# run with the dictionary of an earlier one (-ObfuscationDictionary), and when that run
# is merged into the earlier report (Merge-RecoveryData).
#
# The REAL collectors run on synthetic records shaped as the inventory builds them
# (JSON text lowercased, then ConvertFrom-Json). Generic names and the documentation
# placeholder subscription id only. No Azure.

BeforeDiscovery {
    $script:Fields = @(
        @{ Section = 'ARCServers'; Field = 'DomainName'; Collector = 'Services/Compute/ARCServers.ps1'; Real = 'shop.example' }
        @{ Section = 'ExpressRoute'; Field = 'Provider'; Collector = 'Services/Networking/ExpressRoute.ps1'; Real = 'sample telecom' }
        @{ Section = 'VirtualWAN'; Field = 'HUBName'; Collector = 'Services/Networking/VirtualWAN.ps1'; Real = 'hub-east' }
        @{ Section = 'VirtualWAN'; Field = 'DeviceVendor'; Collector = 'Services/Networking/VirtualWAN.ps1'; Real = 'sample edge works' }
        @{ Section = 'VirtualWAN'; Field = 'LinkProviderName'; Collector = 'Services/Networking/VirtualWAN.ps1'; Real = 'sample telecom' }
        @{ Section = 'NetApp'; Field = 'NetAppAccount'; Collector = 'Services/Storage/NetApp.ps1'; Real = 'netapp-shop'; Part = 8 }
        @{ Section = 'NetApp'; Field = 'CapacityPool'; Collector = 'Services/Storage/NetApp.ps1'; Real = 'pool-a'; Part = 10 }
        @{ Section = 'NetApp'; Field = 'Volume'; Collector = 'Services/Storage/NetApp.ps1'; Real = 'vol-a'; Part = 12 }
        @{ Section = 'ARO'; Field = 'Clusters'; Collector = 'Services/Compute/ARO.ps1'; Real = 'aro-shop'; Part = 8 }
    )
}

BeforeAll {
    $script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    . (Join-Path $script:Root 'Functions/ResourceInventory.Functions.ps1')
    . (Join-Path $script:Root 'Functions/OfflineObfuscation.Functions.ps1')
    . (Join-Path $script:Root 'Functions/RevealObfuscation.Functions.ps1')
    . (Join-Path $script:Root 'Functions/AllSubHtmlSummary.Functions.ps1')
    . (Join-Path $script:Root 'Functions/RecoveryMerge.Functions.ps1')
    foreach ($Block in (Get-RdaLiveMaskFunction -RepoRoot $script:Root)) { . $Block }
    # The Azure documentation placeholder; not a real subscription id.
    $script:Guid = '12345678-1234-1234-1234-123456789012'
    $script:Subs = @([pscustomobject]@{ id = $script:Guid; Name = 'sub-placeholder' })
    $script:Token = '^(?:non)?prod_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

    function New-Record
    {
        param([string]$Id, [string]$Type, $Properties, [string]$Name)
        if (-not $Name) { $Name = $Id.Split('/')[-1] }
        @{ id = "/subscriptions/$($script:Guid)/resourcegroups/rg-a/providers/$Id"; name = $Name; type = $Type; resourceGroup = 'rg-a'; location = 'eastus'; subscriptionId = $script:Guid; sku = @{ tier = 't'; family = 'f' }; properties = $Properties }
    }

    # The made-up estate. $Domain, $Provider and $Vendor are the values Azure sent.
    function New-Estate
    {
        param($Domain = 'shop.example', $Provider = 'sample telecom', $Vendor = 'sample edge works')
        $Id = { param($Text) "/subscriptions/$($script:Guid)/resourcegroups/rg-a/providers/$Text" }
        $Links = @(@{ properties = @{ linkProperties = @{ linkProviderName = $Provider; linkSpeedInMbps = 100 } } })
        $Records = @(
            New-Record -Id 'microsoft.hybridcompute/machines/arc-a' -Type 'microsoft.hybridcompute/machines' -Properties @{ domainName = $Domain; status = 'connected' }
            New-Record -Id 'microsoft.hybridcompute/machines/arc-b' -Type 'microsoft.hybridcompute/machines' -Properties @{ domainName = $Domain; status = 'connected' }
            New-Record -Id 'microsoft.network/expressroutecircuits/er-a' -Type 'microsoft.network/expressroutecircuits' -Properties @{ serviceProviderProperties = @{ serviceProviderName = $Provider }; peeringLocation = 'city' }
            New-Record -Id 'microsoft.network/virtualwans/wan-a' -Type 'microsoft.network/virtualwans' -Properties @{ virtualHubs = @(@{ id = & $Id 'microsoft.network/virtualhubs/hub-east' }); vpnSites = @(@{ id = & $Id 'microsoft.network/vpnsites/site-a' }) }
            New-Record -Id 'microsoft.network/virtualhubs/hub-east' -Type 'microsoft.network/virtualhubs' -Properties @{ state = 'ready' }
            New-Record -Id 'microsoft.network/vpnsites/site-a' -Type 'microsoft.network/vpnsites' -Properties @{ deviceProperties = @{ deviceVendor = $Vendor }; vpnSiteLinks = $Links }
            New-Record -Id 'microsoft.netapp/netappaccounts/netapp-shop' -Type 'microsoft.netapp/netappaccounts' -Properties @{ state = 'ready' }
            New-Record -Id 'microsoft.netapp/netappaccounts/netapp-shop/capacitypools/pool-a/volumes/vol-a' -Type 'microsoft.netapp/netappaccounts/capacitypools/volumes' -Properties @{ serviceLevel = 'premium'; usageThreshold = 1099511627776 } -Name 'netapp-shop/pool-a/vol-a'
            New-Record -Id 'microsoft.netapp/netappaccounts/netapp-shop/capacitypools/pool-a/volumes/vol-b' -Type 'microsoft.netapp/netappaccounts/capacitypools/volumes' -Properties @{ serviceLevel = 'premium'; usageThreshold = 1099511627776 } -Name 'netapp-shop/pool-a/vol-b'
            New-Record -Id 'microsoft.redhatopenshift/openshiftclusters/aro-shop' -Type 'microsoft.redhatopenshift/openshiftclusters' -Properties @{ clusterProfile = @{ version = '4' } }
        )
        return @((ConvertTo-Json -InputObject $Records -Depth 20).ToLower() | ConvertFrom-Json)
    }

    # The dictionaries of a new -Obfuscate run, with the entries of $Seed as -ObfuscationDictionary loads them.
    function Initialize-MaskedRun
    {
        param($Records, $Seed)
        $Global:Subscriptions = $script:Subs
        foreach ($Name in 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary') { Set-Variable -Scope Global -Name $Name -Value (New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::OrdinalIgnoreCase)) }
        foreach ($Name in 'TagValueDictionary', 'FreeTextDictionary') { Set-Variable -Scope Global -Name $Name -Value (New-Object 'System.Collections.Generic.Dictionary[string,string]') }
        $Global:ObfuscationSubscriptionTokens = @{}
        $Global:ObfuscationResourceGroupTokens = @{}
        $Global:ObfuscationSubscriptionIndex = $null
        if ($null -ne $Seed)
        {
            foreach ($Prop in $Seed.ResourceIdMap.PSObject.Properties) { $Global:ResourceIdDictionary[$Prop.Value] = $Prop.Name }
            foreach ($Prop in $Seed.ResourceNameMap.PSObject.Properties) { $Global:ResourceNameDictionary[$Prop.Value] = $Prop.Name }
            if ($null -ne $Seed.FreeTextMap) { foreach ($Prop in $Seed.FreeTextMap.PSObject.Properties) { $Global:FreeTextDictionary[$Prop.Value] = $Prop.Name } }
        }
        Add-RdaObfuscationToken -Rows $Records
    }

    function Get-Row
    {
        param([string]$Collector, $Records, [switch]$Plain)
        $Dictionary = if ($Plain) { $null } else { $Global:ResourceIdDictionary }
        return , @(& (Join-Path $script:Root $Collector) -Sub $script:Subs -Resources $Records -Task 'Processing' -ResourceIdDictionary $Dictionary)
    }

    # The dictionary file of the run, read back.
    function Get-DictionaryFile { return (Get-RdaObfuscationDictionary | ConvertTo-Json -Depth 5 | ConvertFrom-Json) }
}

AfterAll {
    Remove-Variable -Scope Global -Name Subscriptions, ResourceIdDictionary, ResourceNameDictionary, ResourceSubscriptionDictionary, ResourceResourceGroupDictionary, TagValueDictionary, FreeTextDictionary, ObfuscationSubscriptionTokens, ObfuscationResourceGroupTokens, ObfuscationSubscriptionIndex -ErrorAction SilentlyContinue
}

Describe 'A name with no row of its own, or a part of the row''s own id, is a token in a masked report' -ForEach @{ AllFields = $script:Fields } {
    BeforeEach {
        $script:Records = New-Estate
        Initialize-MaskedRun -Records $script:Records
    }

    It '<Section> <Field> is the name in a plain run and its own token in a masked one' -ForEach $script:Fields {
        (Get-Row $Collector $script:Records -Plain)[0].$Field | Should -BeExactly $Real
        $Row = (Get-Row $Collector $script:Records)[0]
        $Row.$Field | Should -Match $script:Token
        if ($Part) { $Row.$Field | Should -BeExactly $Global:ResourceIdDictionary[$Row.ID].Split('/')[$Part] -Because 'it is the same part of the row''s own masked id' }
        else { $Global:FreeTextDictionary[$Real] | Should -BeExactly $Row.$Field }
    }

    It '<Section> <Field> gets the same token when the plain report is masked later' -ForEach $script:Fields {
        $Live = (Get-Row $Collector $script:Records)[0].$Field
        $Row = (Get-Row $Collector $script:Records -Plain)[0]
        Protect-RdaOfflineField -Row $Row -Rules @(Get-RdaOfflineFieldRule | Where-Object { $_.Section -eq $Section }) -NameIndexes @{}
        $Row.$Field | Should -BeExactly $Live
        @(Test-RdaMaskedSlot -Row $Row -Field $Field -RealValue (Get-RdaRealValueSet)).Count | Should -Be 0
    }

    It '<Section> <Field> gets the same token in a run with the dictionary of the first run' -ForEach $script:Fields {
        $First = (Get-Row $Collector $script:Records)[0].$Field
        Initialize-MaskedRun -Records $script:Records -Seed (Get-DictionaryFile)
        (Get-Row $Collector $script:Records)[0].$Field | Should -BeExactly $First
    }

    It '<Section> <Field> keeps the token of the first run when the second run is merged into its report' -ForEach $script:Fields {
        $First = (Get-Row $Collector $script:Records)[0].$Field
        $Work = Join-Path $TestDrive ('merge-' + $Section + $Field)
        $Gap = Join-Path $Work 'gap'
        $Recovery = Join-Path $Work 'recovery'
        $null = New-Item -ItemType Directory -Path $Gap, $Recovery -Force
        # The first report holds every section but this one; the second run read this one only.
        $Report = [ordered]@{ Version = '1' }
        foreach ($Other in @($AllFields | Where-Object { $_.Section -ne $Section })) { $Report[$Other.Section] = @(Get-Row $Other.Collector $script:Records | ForEach-Object { $_ }) }
        $Report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Gap 'Inventory_R_1.json') -Encoding utf8
        $Seed = Get-DictionaryFile
        $Seed | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Gap 'ObfuscationDictionary_R_1.json') -Encoding utf8
        Initialize-MaskedRun -Records $script:Records -Seed $Seed
        [ordered]@{ Version = '1'; $Section = @(Get-Row $Collector $script:Records | ForEach-Object { $_ }) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Recovery 'Inventory_R_2.json') -Encoding utf8
        Get-DictionaryFile | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Recovery 'ObfuscationDictionary_R_2.json') -Encoding utf8
        $null = Merge-RecoveryData -GapBundlePath $Gap -RecoveryBundlePath $Recovery -OutputPath (Join-Path $Work 'out') 3> $null 6> $null
        $Merged = Get-Content -LiteralPath (Join-Path $Work 'out/Inventory_R_1.json') -Raw | ConvertFrom-Json
        @($Merged.PSObject.Properties.Name) | Should -HaveCount 6 -Because 'the merged report holds the five sections and the version'
        $Row = @($Merged.$Section)[0]
        $Row.$Field | Should -BeExactly $First
        $Dictionary = Get-Content -LiteralPath (Join-Path $Work 'out/ObfuscationDictionary_R_1.json') -Raw | ConvertFrom-Json
        if ($Part) { ([string]$Dictionary.ResourceIdMap.($Global:ResourceIdDictionary[$Row.ID])).Split('/')[$Part] | Should -BeExactly $Real }
        else { $Dictionary.FreeTextMap.$First | Should -BeExactly $Real }
    }

    It '<Section> <Field> gets a token too in a run with a dictionary that lacks free text' -ForEach $script:Fields {
        $Seed = Get-DictionaryFile
        $Seed.PSObject.Properties.Remove('FreeTextMap')
        Initialize-MaskedRun -Records $script:Records -Seed $Seed
        $Row = (Get-Row $Collector $script:Records)[0]
        $Row.$Field | Should -Match $script:Token
        if ($Part) { $Row.$Field | Should -BeExactly $Global:ResourceIdDictionary[$Row.ID].Split('/')[$Part] }
    }

    It 'gives one token to one domain on two machines, and to one provider in two parts of the report' {
        $Arc = Get-Row 'Services/Compute/ARCServers.ps1' $script:Records
        $Arc[0].DomainName | Should -BeExactly $Arc[1].DomainName
        (Get-Row 'Services/Networking/VirtualWAN.ps1' $script:Records)[0].LinkProviderName | Should -BeExactly (Get-Row 'Services/Networking/ExpressRoute.ps1' $script:Records)[0].Provider
    }

    It 'gives two volumes of one NetApp account that account''s own name token, and each its own volume token' {
        $Rows = Get-Row 'Services/Storage/NetApp.ps1' $script:Records
        $Account = $Global:ResourceNameDictionary["/subscriptions/$($script:Guid)/resourcegroups/rg-a/providers/microsoft.netapp/netappaccounts/netapp-shop"]
        foreach ($Row in $Rows) { $Row.NetAppAccount | Should -BeExactly $Account }
        $Rows[0].CapacityPool | Should -BeExactly $Rows[1].CapacityPool
        $Rows[0].Volume | Should -Not -Be $Rows[1].Volume
    }

    It 'leaves an empty <Field> of <Section> empty, in a run and when the plain report is masked later' -ForEach @($script:Fields | Where-Object { $_.Field -in 'DomainName', 'Provider', 'LinkProviderName', 'DeviceVendor' }) {
        foreach ($Empty in $null, '')
        {
            $Records = New-Estate -Domain $Empty -Provider $Empty -Vendor $Empty
            Initialize-MaskedRun -Records $Records
            $Live = (Get-Row $Collector $Records)[0].$Field
            $Live | Should -BeNullOrEmpty
            $Row = (Get-Row $Collector $Records -Plain)[0]
            Protect-RdaOfflineField -Row $Row -Rules @(Get-RdaOfflineFieldRule | Where-Object { $_.Section -eq $Section }) -NameIndexes @{}
            $Row.$Field | Should -BeExactly $Live -Because 'both ways of masking write the same'
        }
    }

    It 'is given back by Reveal -All, every field' {
        $Masked = [ordered]@{}
        $Plain = [ordered]@{}
        foreach ($Case in @{ Section = 'ARCServers'; Collector = 'Services/Compute/ARCServers.ps1'; Fields = @('DomainName') }, @{ Section = 'ExpressRoute'; Collector = 'Services/Networking/ExpressRoute.ps1'; Fields = @('Provider') }, @{ Section = 'VirtualWAN'; Collector = 'Services/Networking/VirtualWAN.ps1'; Fields = @('HUBName', 'DeviceVendor', 'LinkProviderName') }, @{ Section = 'NetApp'; Collector = 'Services/Storage/NetApp.ps1'; Fields = @('NetAppAccount', 'CapacityPool', 'Volume') }, @{ Section = 'ARO'; Collector = 'Services/Compute/ARO.ps1'; Fields = @('Clusters') })
        {
            $Plain[$Case.Section] = @(Get-Row $Case.Collector $script:Records -Plain | ForEach-Object { $_ } | Select-Object -Property $Case.Fields)
            $Masked[$Case.Section] = @(Get-Row $Case.Collector $script:Records | ForEach-Object { $_ } | Select-Object -Property $Case.Fields)
        }
        $Work = Join-Path $TestDrive 'reveal'
        $null = New-Item -ItemType Directory -Path (Join-Path $Work 'in') -Force
        $Masked | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Work 'in/Inventory_1.json') -Encoding utf8
        Get-RdaObfuscationDictionary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Work 'ObfuscationDictionary_1.json') -Encoding utf8
        Compress-Archive -LiteralPath (Join-Path $Work 'in/Inventory_1.json') -DestinationPath (Join-Path $Work 'ResourcesReport_1.zip')
        $null = Invoke-RdaReveal -InputZip (Join-Path $Work 'ResourcesReport_1.zip') -DictionaryPath (Join-Path $Work 'ObfuscationDictionary_1.json') -All -OutputZip (Join-Path $Work 'out.zip') 6> $null
        Expand-Archive -LiteralPath (Join-Path $Work 'out.zip') -DestinationPath (Join-Path $Work 'out')
        $Back = Get-Content -LiteralPath (Join-Path $Work 'out/Inventory_1.json') -Raw | ConvertFrom-Json
        ($Back | ConvertTo-Json -Depth 5) | Should -BeExactly ($Plain | ConvertTo-Json -Depth 5)
    }
}

Describe 'A tag name that holds a resource id is one token in a masked report, and every other tag name stays' {
    BeforeAll {
        # Such a name as Azure's portal writes one, of a resource with these names.
        function New-LinkName([string]$Start, [string]$Name) { return ($Start + "$($script:Guid)/resourceGroups/rg-hush/providers/Microsoft.Web/serverfarms/" + $Name) }
        function New-TaggedRow([string]$Machine, $Tags)
        {
            return @{ ID = "/subscriptions/$($script:Guid)/resourcegroups/rg-a/providers/microsoft.hybridcompute/machines/$Machine"; Name = $Machine; Subscription = 'sub-placeholder'; ResourceGroup = 'rg-a'; Tags = @(foreach ($Tag in $Tags) { [pscustomobject]@{ Name = $Tag[0]; Value = $Tag[1] } }) }
        }
    }

    BeforeEach { Initialize-MaskedRun -Records (New-Estate) }

    It 'masks the name <Start>...' -ForEach @(@{ Start = 'hidden-link:/subscriptions/' }, @{ Start = 'Hidden-Related:/SUBSCRIPTIONS/' }, @{ Start = '/subscriptions/' }) {
        $Name = New-LinkName $Start 'plan-hush'
        $Row = New-TaggedRow 'arc-a' @(, @($Name, 'Resource'))
        Protect-RdaCollectorRow -Rows @($Row) -Collector 'ARCServers'
        $Row.Tags[0].Name | Should -Match $script:Token
        $Global:FreeTextDictionary[$Name] | Should -BeExactly $Row.Tags[0].Name
        $Row.Tags[0].Value | Should -BeExactly $Global:TagValueDictionary['Resource'] -Because 'the value has its own tag token'
        ($Row | ConvertTo-Json -Depth 5) | Should -Not -Match ('hush|' + $script:Guid)
    }

    It 'leaves the name <Name> as it is, and masks its value' -ForEach @(@{ Name = 'owner-jane' }, @{ Name = 'Environment' }, @{ Name = 'subscriptions' }, @{ Name = 'hidden-title' }, @{ Name = 'link:/subscriptions/' }, @{ Name = 'a/b' }) {
        $Row = New-TaggedRow 'arc-a' @(, @($Name, 'team-blue'))
        Protect-RdaCollectorRow -Rows @($Row) -Collector 'ARCServers'
        $Row.Tags[0].Name | Should -BeExactly $Name
        $Row.Tags[0].Value | Should -Match $script:Token
        $Global:FreeTextDictionary.Count | Should -Be 0
    }

    It 'keeps two such tags of one resource two, in their order, also one with no value, and gives one name on two resources one token' {
        $One = New-LinkName 'hidden-link:/subscriptions/' 'plan-hush-1'
        $Two = New-LinkName 'hidden-link:/subscriptions/' 'plan-hush-2'
        $First = New-TaggedRow 'arc-a' @(@('before', 'x1'), @($Two, 'Resource'), @($One, ''), @('last', 'x2'))
        $Second = New-TaggedRow 'arc-b' @(, @($One, 'Resource'))
        Protect-RdaCollectorRow -Rows @($First, $Second) -Collector 'ARCServers'
        $First.Tags.Count | Should -Be 4
        @($First.Tags.Name) | Should -Be @('before', $Global:FreeTextDictionary[$Two], $Global:FreeTextDictionary[$One], 'last')
        $First.Tags[1].Name | Should -Not -Be $First.Tags[2].Name
        $First.Tags[2].Value | Should -BeExactly '' -Because 'an empty value stays empty'
        $Second.Tags[0].Name | Should -BeExactly $First.Tags[2].Name
    }

    It 'is given back by Reveal -All and -Fields FreeText, and a report masked with such a name and a vendor in it is revealed as it is' {
        $Name = New-LinkName 'hidden-link:/subscriptions/' 'plan-hush'
        $Row = New-TaggedRow 'arc-a' @(, @($Name, 'Resource'))
        Protect-RdaCollectorRow -Rows @($Row) -Collector 'ARCServers'
        $Work = Join-Path $TestDrive 'tag-reveal'
        $null = New-Item -ItemType Directory -Path $Work -Force
        $List = Join-Path $Work 'ObfuscationDictionary_1.json'
        Get-RdaObfuscationDictionary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $List -Encoding utf8
        # The second row is as a report without these two tokens holds it.
        $Older = New-TaggedRow 'arc-b' @(, @($Name, $Global:TagValueDictionary['Resource']))
        $Older.DeviceVendor = 'sample edge works'
        $Read = {
            param([string]$Case, [hashtable]$Choice)
            $Dir = Join-Path $Work $Case
            $null = New-Item -ItemType Directory -Path (Join-Path $Dir 'in') -Force
            [ordered]@{ ARCServers = @($Row, $Older) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Dir 'in/Inventory_1.json') -Encoding utf8
            Compress-Archive -LiteralPath (Join-Path $Dir 'in/Inventory_1.json') -DestinationPath (Join-Path $Dir 'ResourcesReport_1.zip')
            $null = Invoke-RdaReveal -InputZip (Join-Path $Dir 'ResourcesReport_1.zip') -DictionaryPath $List -OutputZip (Join-Path $Dir 'out.zip') @Choice 6> $null
            Expand-Archive -LiteralPath (Join-Path $Dir 'out.zip') -DestinationPath (Join-Path $Dir 'out')
            return (Get-Content -LiteralPath (Join-Path $Dir 'out/Inventory_1.json') -Raw | ConvertFrom-Json).ARCServers
        }
        $All = & $Read 'all' @{ All = $true }
        $All[0].Tags[0].Name | Should -BeExactly $Name
        $All[0].Tags[0].Value | Should -BeExactly 'Resource'
        $All[1].Tags[0].Name | Should -BeExactly $Name
        $All[1].Tags[0].Value | Should -BeExactly 'Resource'
        $All[1].DeviceVendor | Should -BeExactly 'sample edge works'
        $Text = & $Read 'text' @{ Fields = 'FreeText' }
        $Text[0].Tags[0].Name | Should -BeExactly $Name
        $Text[0].Tags[0].Value | Should -BeExactly $Row.Tags[0].Value -Because 'the tag value is not in the choice'
    }
}
