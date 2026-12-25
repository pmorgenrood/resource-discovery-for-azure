# Requires -Modules Pester
# =============================================================================
# MaskedScreenKnownName.Tests.ps1
#
# A value the run knows (a tenant or subscription id, the name of a subscription,
# a resource group or a resource) is found in a line of a -Obfuscate run whatever
# stands around it: every kind of name in every shape of line that Azure, .NET
# and the tool write. The places where a name stays readable are listed below.
# Made-up names and placeholder ids only; no Azure, no wrapper.
#
# Run with:
#   Invoke-Pester ./Tests/MaskedScreenKnownName.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/MaskedScreen.Functions.ps1')
    Initialize-RdaMaskedScreenType
    $script:Tool = Get-RdaToolText -ToolFolder $script:RepoRoot

    $script:SubId = '4d3c21e8-5b6d-4e9f-8a13-7c2b9d0e6f51'
    $script:SubToken = 'prod_5c1e7a90-0a0b-4000-8000-0c0d0e000001'
    $script:SubPart = '5c1e7a90-0a0b-4000-8000-0c0d0e000001'
    $script:TenantId = '9e8d7c6b-1a2b-4c3d-9e4f-5a6b7c8d9e0f'
    $script:TenantPart = 'c3d9b1f7-0000-4000-8000-000000000004'
    $script:NameToken = 'prod_621109b9-0000-4000-8000-000000000005'

    # A screen with the words of the tool itself, one tenant, one subscription, and lists of
    # one group and one resource.
    function script:New-KnownScreen
    {
        param([string]$Subscription = 'Tailspin', [string]$SubscriptionToken = $script:SubToken, [string]$Group = 'wtgrp', [string]$GroupToken = 'prod_5c942870-0000-4000-8000-000000000006', [string]$Resource = 'wtres', [string]$ResourceToken = 'prod_5c942870-0000-4000-8000-000000000007', [string[]]$KeepPath = @('/opt/contoso/tool'))
        $New = [RdaMaskedScreen.ScreenV1]::new('/home/ola', $KeepPath, $script:Tool.Words, $script:Tool.Hosts, $script:Tool.Types)
        $New.AddTenant($script:TenantId, 'tenant_' + $script:TenantPart)
        $New.AddSubscription($script:SubId, $Subscription, $SubscriptionToken)
        $ById = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $ById["/subscriptions/$($script:SubId)/resourcegroups/$Group/providers/microsoft.compute/disks/$Resource"] = $ResourceToken
        $New.SetResources($ById, @{ $Group = $GroupToken })
        return $New
    }
}

Describe 'Every known name in every shape of line' {

    BeforeAll {
        $script:Names = [ordered]@{
            'one word' = 'kestrelpay-01'; 'letters only' = 'kestrelpay'; 'letters and digits' = 'kestrel01'; 'spaces' = 'Kestrel Billing Nordic'; 'dots' = 'kestrel.billing.se'; 'brackets' = 'Kestrel (Nordic) [k]'; 'apostrophe' = "Kestrel's Billing"
            'quotes' = 'Kestrel "Billing" k'; 'accents' = "Kestr$([char]0xE9)l-K$([char]0xE4)se"; 'Chinese' = "$([char]0x7EA2)$([char]0x96BC)$([char]0x652F)$([char]0x4ED8)"
            'Chinese with a space' = "$([char]0x7EA2)$([char]0x96BC) $([char]0x652F)$([char]0x4ED8)"; 'emoji and a word' = "$([char]::ConvertFromUtf32(0x1F985)) Kestrel"
            'emoji only' = "$([char]::ConvertFromUtf32(0x1F985))$([char]::ConvertFromUtf32(0x1F985))"; 'one emoji' = [char]::ConvertFromUtf32(0x1F985)
            'dash in front' = '-kestrelpay'; 'dash at the end' = 'kestrelpay-'; 'underscores' = '_kestrelpay_'; 'dollar' = 'Kestrel$Billing'; 'backtick' = 'Kestrel`Billing'; 'ampersand' = 'Kestrel & Billing'
            'semicolon and comma' = 'Kestrel; Billing, Nordic'; 'slash' = 'Kestrel/Billing'; 'percent' = 'Kestrel 100%'; 'plus and equals' = '=Kestrel+Billing'; 'hash and question mark' = 'Kestrel #1?'
            'words of the tool' = 'Kestrel Metrics Test'; 'alert rule' = 'Failure Anomalies - kestrelpay-ai'; 'three letters' = 'kqx'
            'two letters' = 'kq'; 'one letter' = 'q'; 'digits' = '77120934'; 'word of the tool' = 'prod'
        }
        # {0} the name, {1} the subscription id, {2} the name with percent signs, {3} with JSON escapes, {4} in capitals.
        $script:Shapes = [ordered]@{
            'after subscription' = 'Processing subscription: {0} ({1})'
            'in a sentence' = 'Could not read {0} because of a timeout.'
            'in quotes' = "The Resource 'Microsoft.Compute/disks/{0}' under resource group '{0}' was not found."
            'in an id' = 'over scope /subscriptions/{1}/resourceGroups/{0}/providers/Microsoft.Compute/disks/{0} or the scope is invalid'
            'in an id in quotes' = "over scope '/subscriptions/{1}/resourceGroups/{0}/providers/Microsoft.Compute/disks/{0}' is bad"
            'with percent signs' = 'GET https://management.azure.com/x?scope=%2Fsubscriptions%2F{1}%2FresourceGroups%2F{2}%2Fproviders%2FMicrosoft.Compute%2Fdisks%2F{2}&api-version=2024-01-01'
            'with percent signs twice' = 'redirect=https%3A%2F%2Flogin.example%2Fx%3Fscope%3D%252Fsubscriptions%252F{1}%252FresourceGroups%252F{5}%252Fend'
            'in JSON' = '{{"name":"{3}","id":"\/subscriptions\/{1}\/resourceGroups\/{3}"}}'
            'in JSON in JSON' = '{{"message":"{{\"name\":\"{6}\"}}"}}'
            'in JSON with letters as numbers' = '{{"name":"{7}"}}'
            'after a line break in JSON' = '{{"message":"failed:\n{3}\n"}}'
            'in longer names' = 'disk {0}_OsDisk_1 of {0}-nic and x-{0} and a.{0}.b'
            'in capitals' = 'machine {4} failed'
            'in a web host' = 'https://{0}.vault.azure.net/ and {0}.blob.core.windows.net and sb://{0}.servicebus.windows.net/'
            'in a metrics line' = '[Metrics]   0.15s idx=1 Virtual Machines/{0}/Percentage CPU'
            'between signs' = 'a:{0}:b=({0})[{0}]{0},{0};<{0}>|{0}|{0}={0}'
            'in several lines' = "line one`n   at {0}`nline {0} three`t{0}"
            'next to letters' = 'x{0}y and 0{0} and {0}z'
            'in a mail address' = 'user {0}@kestrel.example and anna@{0}.example'
            'in a command' = 'Get-AzResource -ResourceGroupName {0} -Name {0}; az disk show --name={0}'
            'in a web query' = 'GET /x?name={2}&group={2}#{2}'
        }
        # The places where a name stays readable: names of one or two letters or of digits only
        # and names that are a word of the tool, where no name stands; a word of letters only, and
        # a short one, with letters right next to it.
        $Plain = @('in a sentence', 'in longer names', 'in capitals', 'between signs', 'in several lines', 'next to letters', 'in a command', 'in a web query', 'after a line break in JSON')
        $script:Limit = @{ 'two letters' = $Plain; 'one letter' = $Plain; 'digits' = $Plain; 'word of the tool' = $Plain; 'three letters' = @('next to letters'); 'letters only' = @('next to letters') }

        function script:ConvertTo-Escaped
        {
            param([string]$Name, [switch]$Letters)
            $Json = if ($Letters) { ConvertTo-Json -InputObject $Name -EscapeHandling EscapeNonAscii } else { ConvertTo-Json -InputObject $Name }
            return $Json.Substring(1, $Json.Length - 2)
        }
        # What the line says without its percent signs and JSON escapes.
        function script:ConvertFrom-Escaped
        {
            param([string]$Text)
            foreach ($Round in 1..3) { $Text = [regex]::Replace([uri]::UnescapeDataString($Text), '\\(?:u([0-9a-fA-F]{4})|(["/\\])|[nrt])', { param($Match) if ($Match.Groups[1].Success) { [string][char][convert]::ToInt32($Match.Groups[1].Value, 16) } elseif ($Match.Groups[2].Success) { $Match.Groups[2].Value } else { ' ' } }) }
            return $Text
        }
    }

    It 'gives no known <Kind> away, and hides nothing but what is listed' -ForEach @(@{ Kind = 'subscription' }, @{ Kind = 'resource group' }, @{ Kind = 'resource' }) {
        $Seen = [System.Collections.Generic.List[string]]::new()
        $Listed = [System.Collections.Generic.List[string]]::new()
        foreach ($Case in $script:Names.GetEnumerator())
        {
            $Name = $Case.Value
            # The last part of an Azure id holds no slash.
            if ($Kind -eq 'resource' -and $Name.Contains('/')) { continue }
            $Screen = switch ($Kind)
            {
                'subscription' { script:New-KnownScreen -Subscription $Name -SubscriptionToken $script:NameToken }
                'resource group' { script:New-KnownScreen -Group $Name -GroupToken $script:NameToken }
                'resource' { script:New-KnownScreen -Resource $Name -ResourceToken $script:NameToken }
            }
            # The name, and each word of it that says something.
            $Parts = @($Name) + @([regex]::Matches($Name, '(?i)kestr\w*|billing|nordic|\p{Lo}{2,}') | ForEach-Object { $_.Value })
            foreach ($Shape in $script:Shapes.GetEnumerator())
            {
                $Json = script:ConvertTo-Escaped -Name $Name
                $Percent = [uri]::EscapeDataString($Name)
                $Line = $Shape.Value -f $Name, $script:SubId, $Percent, $Json, $Name.ToUpperInvariant(), [uri]::EscapeDataString($Percent), $Json.Replace('\', '\\').Replace('"', '\"'), (script:ConvertTo-Escaped -Name $Name -Letters)
                $Got = $Screen.Protect($Line)
                $Tokens = '(?:prod|nonprod|tenant|id|name|user|host)_[0-9a-f-]{36}|[0-9a-f]{8}-[0-9a-f-]{27}'
                $Left = (script:ConvertFrom-Escaped -Text $Got) -replace $Tokens, '<token>'
                $Fixed = (script:ConvertFrom-Escaped -Text ($Shape.Value -f '', '', '', '', '', '', '', ''))
                $Bad = @($Parts | Where-Object { $Left.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and ($_.Length -gt 2 -or -not [char]::IsAscii($_[0]) -or [regex]::Matches($Left, '(?i)' + [regex]::Escape($_)).Count -gt [regex]::Matches($Fixed, '(?i)' + [regex]::Escape($_)).Count) })
                if ($Got.IndexOf($script:SubId, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $Bad += 'the subscription id' }
                if ($Bad.Count -eq 0) { continue }
                if (@($script:Limit[$Case.Key]) -contains $Shape.Key -and $Bad -notcontains 'the subscription id') { $Listed.Add($Case.Key + '/' + $Shape.Key) }
                else { $Seen.Add(('{0}, {1}: {2} => {3}' -f $Case.Key, $Shape.Key, ($Bad -join ', '), $Got)) }
            }
            $Screen.Failed | Should -Be 0
        }
        ($Seen -join "`n") | Should -BeNullOrEmpty
        # The list above names nothing that is masked.
        $Unused = @(foreach ($Key in $script:Limit.Keys) { foreach ($Shape in $script:Limit[$Key]) { if ($Listed -notcontains ($Key + '/' + $Shape)) { $Key + '/' + $Shape } } })
        ($Unused -join "`n") | Should -BeNullOrEmpty
    }
}

Describe 'The token of a known name' {

    It 'stands in place of the whole name, and the rest of the line stays: <What>' -ForEach @(
        @{ What = 'a name with spaces in an id'; Name = 'Kestrel Billing Nordic'; Text = 'over /subscriptions/{1}/resourceGroups/wtgrp/providers/Microsoft.Compute/disks/{0} now'; Out = 'over /subscriptions/{2}/resourceGroups/{4}/providers/Microsoft.Compute/disks/{3} now' }
        @{ What = 'an ampersand after a type'; Name = 'Kestrel & Billing'; Text = 'at Microsoft.Compute/disks/{0}, twice'; Out = 'at Microsoft.Compute/disks/{3}, twice' }
        @{ What = 'percent signs'; Name = 'Kestrel Billing'; Text = 'GET x?s=%2Fsubscriptions%2F{1}%2FresourceGroups%2Fwtgrp%2Fproviders%2FMicrosoft.Compute%2Fdisks%2FKestrel%20Billing&n=1'; Out = 'GET x?s=%2Fsubscriptions%2F{2}%2FresourceGroups%2F{4}%2Fproviders%2FMicrosoft.Compute%2Fdisks%2F{3}&n=1' }
        @{ What = 'JSON'; Name = "K$([char]0xE4)se"; Text = '{{"id":"\/subscriptions\/{1}\/resourceGroups\/WTGRP","name":"K\u00e4se"}}'; Out = '{{"id":"\/subscriptions\/{2}\/resourceGroups\/{4}","name":"{3}"}}' }
        @{ What = 'after x-'; Name = 'kestrelpay-01'; Text = 'the x-{0}, and _{0}_'; Out = 'the x-{3}, and _{3}_' }
        @{ What = 'after letters'; Name = 'Kestrel Billing'; Text = 'the x{0}.'; Out = 'the x{3}.' }
        @{ What = 'after letters, with a digit'; Name = 'dc001'; Text = 'the x{0}.'; Out = 'the x{3}.' }
        @{ What = 'the disk and the card of a machine'; Name = 'dc1'; Text = '{0}-nic, {0}_OsDisk_1_ab12, {0}.vhd and nic-{0}'; Out = '{3}-nic, {3}_OsDisk_1_ab12, {3}.vhd and nic-{3}' }
        @{ What = 'three letters'; Name = 'erp'; Text = '{0}-nic of {0}, enterprise'; Out = '{3}-nic of {3}, enterprise' }
        @{ What = 'a region in a longer name'; Name = 'erp'; Text = '{0}-westeurope in westeurope'; Out = '{3}-westeurope in westeurope' }
        @{ What = 'after a line break in JSON'; Name = 'kestrelpay-01'; Text = '"failed:\n{0}\nend"'; Out = '"failed:\n{3}\nend"' }
        @{ What = 'emoji'; Name = [char]::ConvertFromUtf32(0x1F985); Text = 'the {0} is up'; Out = 'the {3} is up' }
    ) {
        $Screen = script:New-KnownScreen -Resource $Name -ResourceToken $script:NameToken
        $Screen.Protect(($Text -f $Name, $script:SubId)) | Should -BeExactly ($Out -f $Name, $script:SubId, $script:SubToken, $script:NameToken, 'prod_5c942870-0000-4000-8000-000000000006')
    }

    It 'is a token of its own for a longer word that starts with the name: <Text>' -ForEach @(@{ Text = 'vm kestrelpay-012 is up' }, @{ Text = 'vm kestrelpay-01b is up' }) {
        $Screen = script:New-KnownScreen -Resource 'kestrelpay-01' -ResourceToken $script:NameToken
        $Screen.Protect($Text) | Should -Match '^vm name_[0-9a-f-]{36} is up$'
    }

    It 'takes no part of a word of the tool for a name: <Text>' -ForEach @(
        @{ Name = 'collector'; Text = 'The collectors are done' }
        @{ Name = 'machine'; Text = 'type microsoft.compute/virtualmachines' }
        @{ Name = 'cafe'; Text = 'request id cafe1234-cafe-4afe-8afe-cafecafecafe is Azure''s' }
        @{ Name = 'europe'; Text = 'in westeurope and northeurope' }
        @{ Name = 'central'; Text = 'in North Central US, Sweden Central and swedencentral' }
        @{ Name = 'retail'; Text = 'the Retailer of xretail and retail2' }
        @{ Name = 'dc1'; Text = 'the xdc1 and dc12' }
        @{ Name = 'storage'; Text = 'provider Microsoft.Storage and Microsoft.Storage/storageAccounts/read' }
        @{ Name = 'network'; Text = 'type Microsoft.Network/networkInterfaces, network lost' }
        @{ Name = 'cdn'; Text = 'provider Microsoft.Cdn/profiles/read' }
        @{ Name = 'kestrels'; Text = 'type Microsoft.Zoo/kestrels, action Microsoft.Zoo/kestrels/read' }
        @{ Name = 'name'; Text = 'token name_5c1e7a90-0a0b-4000-8000-0c0d0e000001' }
    ) {
        $Screen = script:New-KnownScreen -Resource $Name -ResourceToken $script:NameToken
        $Screen.Protect($Text) | Should -BeExactly $Text
    }

    It 'is found next to a provider of the same name, and another resource of that name has its own token' {
        $Screen = script:New-KnownScreen -Resource 'cdn' -ResourceToken $script:NameToken
        $Screen.Protect("/subscriptions/$($script:SubId)/resourceGroups/wtgrp/providers/Microsoft.Cdn/profiles/cdn, name 'cdn'") | Should -Match "^/subscriptions/$($script:SubToken)/resourceGroups/prod_5c942870-0000-4000-8000-000000000006/providers/Microsoft[.]Cdn/profiles/name_[0-9a-f-]{36}, name '$($script:NameToken)'`$"
    }

    It 'leaves the tool''s own folder readable, and only that folder' {
        $Screen = script:New-KnownScreen -Resource 'kestreldb' -ResourceToken $script:NameToken -KeepPath @('/data', '/srv/kestreldb/reports')
        $Screen.Protect('/subscriptions/x/resourceGroups/wtgrp/providers/Microsoft.Sql/servers/s/databases/kestreldb') | Should -Not -Match 'kestrel'
        $Screen.Protect("written to '/srv/kestreldb/reports/a.csv' and /data.") | Should -BeExactly "written to '/srv/kestreldb/reports/a.csv' and /data."
        # Many of them in one line.
        $Many = '/data ' * 20000
        $Screen.Protect($Many) | Should -BeExactly $Many
    }
}

Describe 'Every known id in every shape' {

    It 'gives the subscription id its token''s id: <Text>' -ForEach @(
        @{ Text = 'workspace DefaultWorkspace-{0}-WEU could not be found' }
        @{ Text = 'group DefaultResourceGroup_{0}' }
        @{ Text = 'x{0}y glued' }
        @{ Text = 'in {{{0}}} and ({0}) and "{0}"' }
        @{ Text = 'id_{0} and user_{0} and prod_{0}' }
        @{ Text = 'x=%2Fsubscriptions%2f{0}%2Fend' ; Token = $true }
        @{ Text = 'scope=%252Fsubscriptions%252F{0}%252Fend' ; Token = $true }
        @{ Text = '"\/subscriptions\/{0}\/end"' ; Token = $true }
        @{ Text = 'Request id: {0}' }
        @{ Text = '"x-ms-correlation-request-id": "{0}"' }
    ) {
        $Screen = script:New-KnownScreen
        $Want = $Text -f $(if ($Token) { $script:SubToken } else { $script:SubPart })
        $Screen.Protect(($Text -f $script:SubId)) | Should -BeExactly $Want
        $Screen.Protect(($Text -f $script:SubId.ToUpperInvariant())) | Should -BeExactly $Want
        # It stays masked in the lines after.
        $Screen.Protect("subscription $($script:SubId) and tenant $($script:TenantId)") | Should -BeExactly "subscription $($script:SubPart) and tenant $($script:TenantPart)"
    }

    It 'finds it without dashes and cut short, and writes the token''s id the same way' {
        $Screen = script:New-KnownScreen
        $Screen.Protect('id 4d3c21e85b6d4e9f8a137c2b9d0e6f51 and st4D3C21E85B6D') | Should -BeExactly 'id 5c1e7a900a0b400080000c0d0e000001 and st5c1e7a900a0b'
        $Screen.Protect('id 4d3c21e8-5b6d-4e9f-8a13... cut') | Should -BeExactly 'id 5c1e7a90-0a0b-4000-8000... cut'
        # Its first 8 signs alone are its short tag in brackets only.
        $Screen.Protect('short 4d3c21e8 tag, [4d3c21e8] and (4d3c21e8-)') | Should -BeExactly 'short 4d3c21e8 tag, [5c1e7a90] and (4d3c21e8-)'
        # Another id that starts the same way is another id.
        $Screen.Protect('4d3c21e8-0000-4000-8000-000000000000') | Should -Match '^[0-9a-f-]{36}$'
        $Screen.Protect('4d3c21e8-0000-4000-8000-000000000000') | Should -Not -Match '^4d3c21e8|^5c1e7a90'
    }

    It 'takes no number for the start of an id' {
        $Screen = [RdaMaskedScreen.ScreenV1]::new('/home/ola', [string[]]@(), $script:Tool.Words, $script:Tool.Hosts, $script:Tool.Types)
        $Screen.AddSubscription('20261225-aaaa-bbbb-cccc-111111111111', 'Tailspin', $script:SubToken)
        $Screen.Protect('RunAll_20261225101500.log') | Should -BeExactly 'RunAll_20261225101500.log'
        $Screen.Protect('[20261225] start') | Should -BeExactly '[5c1e7a90] start'
    }

    It 'masks a tenant or subscription id that a line called a request id before the run knew it' {
        $Screen = script:New-KnownScreen
        $Other = '77777777-1111-2222-3333-444444444444'
        $Screen.Protect("Request id: $Other") | Should -BeExactly "Request id: $Other"
        $Screen.AddSubscription($Other, 'Fabrikam Old', $script:NameToken)
        $Screen.Protect("Request id: $Other") | Should -BeExactly 'Request id: 621109b9-0000-4000-8000-000000000005'
    }
}

Describe 'A web host that no list holds' {

    It 'is masked after <Start>, and an IP address stays' -ForEach @(@{ Start = 'https://' }, @{ Start = 'sb://' }, @{ Start = 'amqps://' }) {
        $Screen = script:New-KnownScreen
        $Screen.Protect("no answer of ${Start}tawny-owl.servicebus.windows.net/ (10.20.30.40)") | Should -Match ('^no answer of ' + $Start + 'host_[0-9a-f-]{36}/ \(10\.20\.30\.40\)$')
    }
}

Describe 'The fixed words of Azure in a path' {

    It 'stay readable: <Path>' -ForEach @(
        @{ Path = 'providers/Microsoft.Compute/locations/westeurope/usages' }
        @{ Path = 'providers/Microsoft.Compute/locations/West Europe' }
        @{ Path = 'providers/Microsoft.Compute/locations/eastus2euap/vmSizes/Standard_D2s_v3' }
        @{ Path = 'providers/Microsoft.Compute/locations/newregion9/usages/cores' }
        @{ Path = 'providers/Microsoft.Storage/locations/unitedstates' }
    ) {
        $Screen = script:New-KnownScreen -Group 'westeurope' -Resource 'eastus2euap'
        $Screen.Protect("GET '/subscriptions/$($script:SubId)/$Path' failed") | Should -BeExactly "GET '/subscriptions/$($script:SubToken)/$Path' failed"
        $Screen.Protect("at $($Path -replace '^providers/', ''),") | Should -BeExactly "at $($Path -replace '^providers/', ''),"
    }

    It 'are a name where a name stands' {
        $Screen = script:New-KnownScreen -Group 'westeurope' -GroupToken $script:NameToken
        $Screen.Protect("/subscriptions/$($script:SubId)/resourceGroups/westeurope/x") | Should -BeExactly "/subscriptions/$($script:SubToken)/resourceGroups/$($script:NameToken)/x"
        $Screen.Protect("location 'westeurope', region westeurope") | Should -BeExactly "location 'westeurope', region westeurope"
    }

    It 'do not hide a name of the run at such a place' {
        $Screen = script:New-KnownScreen -Resource 'kestrelpay-01' -ResourceToken $script:NameToken
        $Screen.Protect("/subscriptions/$($script:SubId)/providers/Microsoft.KeyVault/locations/westeurope/deletedVaults/other-vault") | Should -Match '/locations/westeurope/deletedVaults/name_[0-9a-f-]{36}$'
        $Screen.Protect("/subscriptions/$($script:SubId)/providers/Microsoft.Compute/locations/kestrelpay-01/x") | Should -Not -Match 'kestrel'
    }

    It 'are an action, not a name: <Text>' -ForEach @(@{ Text = "perform action 'Microsoft.Resources/subscriptions/read' over" }, @{ Text = "perform action 'Microsoft.Resources/subscriptions/resourceGroups/read' over" }, @{ Text = "perform action 'Microsoft.Resources/subscriptions/resources/read' over" }) {
        (script:New-KnownScreen).Protect($Text) | Should -BeExactly $Text
    }
}

Describe 'A very long line' {

    It 'takes no more than a few seconds: <What>' -ForEach @(
        @{ What = 'one word'; Part = 'QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNkZWZnaGlqa2xtbm9wcXJzdHV2d3h5ejAxMjM0NTY3ODkt_'; Start = '' }
        @{ What = 'a word and a mail address'; Part = 'abcdefgh.'; Start = 'anna@contoso.example ' }
        @{ What = 'dots'; Part = 'a.'; Start = '' }
        @{ What = 'the start of a type'; Part = 'microsoft.'; Start = 'microsoft.compute/x ' }
        @{ What = 'the start of a command'; Part = 'Get-AzX '; Start = '' }
        @{ What = 'slashes'; Part = 'a/'; Start = '/subscriptions/' }
        @{ What = 'brackets'; Part = ')'; Start = '/subscriptions/x' }
        @{ What = 'the start of a name'; Part = 'kestrelpay-0'; Start = '' }
        @{ What = 'the start of an id'; Part = '4d3c21e8-5b6d-4e9f-8a13-'; Start = '' }
        @{ What = 'dashes'; Part = '-'; Start = '' }
        @{ What = 'percent signs'; Part = '%252F'; Start = '' }
        @{ What = 'backslashes'; Part = '\'; Start = '' }
        @{ What = 'quotes'; Part = 'name "'; Start = '' }
        @{ What = 'a word of the tool that is a name'; Part = 'prod/'; Start = '' }
        @{ What = 'request ids'; Part = 'request id '; Start = '' }
    ) {
        $Screen = script:New-KnownScreen -Resource 'kestrelpay-01' -Group 'prod'
        $Line = $Start + ($Part * [int](1MB / $Part.Length))
        $Watch = [System.Diagnostics.Stopwatch]::StartNew()
        $Got = $Screen.Protect($Line)
        $Watch.Stop()
        $Screen.Failed | Should -Be 0
        $Got.Length | Should -BeGreaterThan 0
        $Watch.Elapsed.TotalSeconds | Should -BeLessThan 5
    }
}
