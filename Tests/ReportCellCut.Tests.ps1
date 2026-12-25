# Report cell cut tests (Extension/Summary.ps1)
# Run with: Invoke-Pester ./Tests/ReportCellCut.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# The HTML report shows at most 200 characters of a cell, then '...'. In an
# obfuscated report a masked id can be longer than that (a disk's
# AssociatedResource is the full masked id of its VM), and a cut through the
# last masked token left a piece of it that Reveal.ps1 cannot match, so it
# stayed masked in the revealed HTML. In an obfuscated report a cut that would
# split a masked token now ends after the token, and a value whose cut reaches
# its end is shown whole. Other reports are cut at 200 characters.
#
# In both reports a cut that would split a resource id ends after the id, because
# the resource's name is the id's last part. The note at the end of a Front Door's
# firewall column, ' (1 of 3 endpoints without WAF)', is always shown: without it
# the row reads as covered.
#
# A list of one object is a single object in the JSON, so a resource with one tag
# has an object where one with two tags has a list. Both show as Name=Value.
#
# The test renders synthetic inventories with the REAL Extension/Summary.ps1
# and reads the cells. The masked tokens are made at runtime; no real data.

BeforeAll {
    $script:Summary = Join-Path (Split-Path $PSScriptRoot -Parent) 'Extension/Summary.ps1'
    $script:Sub = '12345678-1234-1234-1234-123456789012'   # Azure docs placeholder

    function New-Token { param([string]$Prefix = 'prod_') $Prefix + [guid]::NewGuid().ToString() }

    # Renders one inventory (collector name -> records) and returns the HTML.
    function Get-ReportHtml
    {
        param([hashtable]$Inventory)
        $Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Dir -Force | Out-Null
        $Json = Join-Path $Dir 'Inventory_Test.json'
        $Html = Join-Path $Dir 'Report_Test.html'
        ($Inventory + @{ Version = '1.0.0' }) | ConvertTo-Json -Depth 6 | Set-Content -Path $Json -Encoding utf8
        & $script:Summary -JsonFile $Json -HtmlFile $Html *> $null
        return (Get-Content -Raw -Path $Html)
    }

    # A long value whose masked token starts before character 200 and ends after it.
    $script:Head = 'a' * 170 + '/'
    $script:Crossing = New-Token 'nonprod_'
    $script:CrossingRg = New-Token 'prod_rg_mc_'
    $script:EndsAt200 = 'b' * 159 + (New-Token)
    $script:NoToken = 'c' * 260

    function New-Records
    {
        param([scriptblock]$Name, [scriptblock]$Subscription)
        @(
            [ordered]@{ Name = (& $Name 1); Subscription = (& $Subscription); Ref = ($script:Head + $script:Crossing) }
            [ordered]@{ Name = (& $Name 2); Subscription = (& $Subscription); Ref = ($script:Head + $script:Crossing + '/tail') }
            [ordered]@{ Name = (& $Name 3); Subscription = (& $Subscription); Ref = ($script:EndsAt200 + '/zz') }
            [ordered]@{ Name = (& $Name 4); Subscription = (& $Subscription); Ref = $script:NoToken }
            [ordered]@{ Name = (& $Name 5); Subscription = (& $Subscription); Ref = @(('d' * 180), ('/' + $script:CrossingRg + '/x')) }
        )
    }

    $SubToken = New-Token
    $script:Obfuscated = Get-ReportHtml @{ Demo = @(New-Records -Name { New-Token } -Subscription { $SubToken }) }
    $script:Plain = Get-ReportHtml @{ Demo = @(New-Records -Name { param($n) "res-$n" } -Subscription { 'Demo Subscription' }) }
}

Describe 'Summary.ps1 cuts a long cell of an obfuscated report' {
    It 'is rendered as an obfuscated report' {
        $script:Obfuscated | Should -Match 'privacy-banner obfuscated'
    }

    It 'shows a value whole when the token its cut would split runs to its end' {
        $script:Obfuscated.Contains('<td>' + $script:Head + $script:Crossing + '</td>') | Should -BeTrue
    }

    It 'ends the cut after the token it would split, then ''...''' {
        $script:Obfuscated.Contains('<td>' + $script:Head + $script:Crossing + '...</td>') | Should -BeTrue
    }

    It 'keeps the 200-character cut when a token ends exactly there' {
        $script:Obfuscated.Contains('<td>' + $script:EndsAt200 + '...</td>') | Should -BeTrue
    }

    It 'keeps the 200-character cut of a value with no token' {
        $script:Obfuscated.Contains('<td>' + ('c' * 200) + '...</td>') | Should -BeTrue
    }

    It 'ends the cut of a list cell after a token with two hint words (an AKS ''mc_'' group)' {
        $script:Obfuscated.Contains('<td>' + ('d' * 180) + ', /' + $script:CrossingRg + '...</td>') | Should -BeTrue
    }
}

Describe 'Summary.ps1 cuts a long cell of a report that is not obfuscated' {
    It 'is rendered as an identifiable report' {
        $script:Plain | Should -Match 'privacy-banner identifiable'
    }

    It 'cuts every long value but a resource id at 200 characters, even through a token-shaped text' {
        $Values = @(($script:Head + $script:Crossing), ($script:Head + $script:Crossing + '/tail'), ($script:EndsAt200 + '/zz'), $script:NoToken, (('d' * 180) + ', /' + $script:CrossingRg + '/x'))
        foreach ($Value in $Values)
        {
            $script:Plain.Contains('<td>' + $Value.Substring(0, 200) + '...</td>') | Should -BeTrue -Because "'$($Value.Substring(0, 30))...' should be cut at 200"
        }
    }
}

Describe 'Summary.ps1 keeps the note and the ids of a long cell (<Kind>)' -ForEach @(
    @{ Kind = 'a report that is not obfuscated'; Masked = $false }
    @{ Kind = 'an obfuscated report'; Masked = $true }
) {
    BeforeAll {
        # The whole id of a firewall policy, as the collector writes it; every name a token in an obfuscated report.
        function New-PolicyId
        {
            param([string]$Name)
            $Group = if ($Masked) { $script:NoteGroup } else { 'rg-edge-weu' }
            $Policy = if ($Masked) { New-Token } else { $Name }
            '/subscriptions/{0}/resourcegroups/{1}/providers/microsoft.network/frontdoorwebapplicationfirewallpolicies/{2}' -f $script:NoteSub, $Group, $Policy
        }
        function Get-WafCell
        {
            param([string]$Value)
            $Row = [ordered]@{ Name = $(if ($Masked) { New-Token } else { 'fd-a' }); Subscription = $(if ($Masked) { New-Token } else { 'Demo Subscription' }); WebApplicationFirewall = $Value }
            $Html = Get-ReportHtml @{ Frontdoor = @($Row) }
            $Html | Should -Match $(if ($Masked) { 'privacy-banner obfuscated' } else { 'privacy-banner identifiable' })
            [regex]::Matches($Html, '<td>([^<]*)</td>')[-1].Groups[1].Value
        }
        $script:NoteSub = if ($Masked) { New-Token } else { $script:Sub }
        $script:NoteGroup = New-Token
        $script:Ids = @(1..4 | ForEach-Object { New-PolicyId "waf-policy-$_" })
        $script:Note = ' (1 of 5 endpoints without WAF)'
    }

    It 'shows the note after <Count> firewall ids' -ForEach @(@{ Count = 1 }, @{ Count = 2 }, @{ Count = 4 }) {
        $List = $script:Ids[0..($Count - 1)] -join ', '
        $Cell = Get-WafCell ($List + $script:Note)
        $Cell | Should -Match ([regex]::Escape($script:Note) + '$') -Because 'the row must not read as covered'
        # Of the ids, as many as reach character 200, each of them whole.
        $Shown = $Cell.Substring(0, $Cell.Length - $script:Note.Length)
        if ($List.Length -gt 200 -and -not $Shown.Equals($List)) { $Shown | Should -Match '\.\.\.$'; $Shown = $Shown.Substring(0, $Shown.Length - 3) }
        $List.StartsWith($Shown) | Should -BeTrue
        $Whole = @($Shown -split ', ')
        $Whole[-1] | Should -BeExactly $script:Ids[$Whole.Count - 1]
    }

    It 'cuts a list of ids after a whole id when it has no note' {
        $Cell = Get-WafCell ($script:Ids -join ', ')
        $Cell | Should -Match '\.\.\.$'
        $Whole = @($Cell.Substring(0, $Cell.Length - 3) -split ', ')
        $Whole[-1] | Should -BeExactly $script:Ids[$Whole.Count - 1]
    }

    It 'shows a value of 200 characters and a note whole, and cuts a longer one before the note' {
        Get-WafCell (('e' * 200) + $script:Note) | Should -BeExactly (('e' * 200) + $script:Note)
        Get-WafCell (('e' * 201) + $script:Note) | Should -BeExactly (('e' * 200) + '...' + $script:Note)
    }

    It 'shows a link of more than 200 characters with the name at its end' {
        $Group = if ($Masked) { New-Token } else { 'g' * 90 }
        $Name = if ($Masked) { New-Token } else { 'n' * 80 }
        $Link = "/subscriptions/$($script:NoteSub)/resourcegroups/$Group/providers/microsoft.compute/virtualmachinescalesets/$Name"
        $Link.Length | Should -BeGreaterThan 200
        Get-WafCell $Link | Should -BeExactly $Link
        Get-WafCell "$Link, $Link" | Should -BeExactly "$Link..."
        # A database's name can hold a space.
        $Database = "/subscriptions/$($script:NoteSub)/resourcegroups/$Group/providers/microsoft.sql/servers/$Name/databases/$('d' * 90) copy one"
        Get-WafCell $Database | Should -BeExactly $Database
    }
}

Describe 'Summary.ps1 shows a list of one object as it shows a longer list (<Kind>)' -ForEach @(
    @{ Kind = 'a report that is not obfuscated'; Masked = $false }
    @{ Kind = 'an obfuscated report'; Masked = $true }
) {
    BeforeAll {
        $script:TagText = if ($Masked) { New-Token } else { 'demo' }
        $script:RowNames = @(1..3 | ForEach-Object { if ($Masked) { New-Token } else { "res-$_" } })
        $script:RowSub = if ($Masked) { New-Token } else { 'Demo Subscription' }
        function New-Row { param([int]$N, $Tags) [ordered]@{ Name = $script:RowNames[$N]; Subscription = $script:RowSub; Tags = $Tags } }
        $script:One = [ordered]@{ Name = 'env'; Value = $script:TagText }
        $script:Two = @($script:One, [ordered]@{ Name = 'team'; Value = $script:TagText })
        $script:Banner = if ($Masked) { 'privacy-banner obfuscated' } else { 'privacy-banner identifiable' }
    }

    It 'shows one tag as Name=Value beside a resource with two (<Order>)' -ForEach @(@{ Order = 'the one tag first'; First = $true }, @{ Order = 'the two tags first'; First = $false }) {
        $Rows = if ($First) { @((New-Row 0 $script:One), (New-Row 1 $script:Two)) } else { @((New-Row 0 $script:Two), (New-Row 1 $script:One)) }
        $Html = Get-ReportHtml @{ Demo = $Rows }
        $Html | Should -Match $script:Banner
        $Html.Contains('<th data-col="Tags">Tags</th>') | Should -BeTrue
        $Html.Contains('<td>env={0}</td>' -f $script:TagText) | Should -BeTrue
        $Html.Contains('<td>env={0}, team={0}</td>' -f $script:TagText) | Should -BeTrue
        $Html.Contains('@{') | Should -BeFalse
    }

    It 'shows the tags when each resource has at most one' {
        $Html = Get-ReportHtml @{ Demo = @((New-Row 0 $null), (New-Row 1 $script:One), (New-Row 2 $script:One)) }
        $Html | Should -Match $script:Banner
        [regex]::Matches($Html, [regex]::Escape('<td>env={0}</td>' -f $script:TagText)).Count | Should -Be 2
    }

    It 'shows a single object without a Name and a Value as a list of such objects shows it' {
        $Html = Get-ReportHtml @{ Demo = @((New-Row 0 ([ordered]@{ Size = 'S' })), (New-Row 1 @([ordered]@{ Size = 'S' }, [ordered]@{ Size = 'M' }))) }
        $Html.Contains('<td>Size=S</td>') | Should -BeTrue
        $Html.Contains('<td>Size=S, Size=M</td>') | Should -BeTrue
        $Html.Contains('@{') | Should -BeFalse
    }

    It 'shows an object beside a text by its fields, <Case>' -ForEach @(
        @{ Case = 'one field'; Object = [ordered]@{ Size = 'S' }; Cell = 'Size=S' }
        @{ Case = 'several fields'; Object = [ordered]@{ Size = 'S'; Count = 2; On = $true; None = $null }; Cell = 'Size=S; Count=2; On=True; None=' }
        @{ Case = 'an object in a field'; Object = [ordered]@{ Size = 'S'; Disk = [ordered]@{ Kind = 'SSD'; GB = 5 } }; Cell = 'Size=S; Disk=(Kind=SSD; GB=5)' }
        @{ Case = 'a list in a field'; Object = [ordered]@{ Zones = @('1', '2') }; Cell = 'Zones=(1, 2)' }
        @{ Case = 'a pair whose value is an object'; Object = [ordered]@{ Name = 'disk'; Value = [ordered]@{ GB = 5 } }; Cell = 'disk=(GB=5)' }
        @{ Case = 'no field'; Object = [ordered]@{}; Cell = '' }
        @{ Case = 'characters of HTML'; Object = [ordered]@{ Size = '<b>&' }; Cell = 'Size=&lt;b&gt;&amp;' }
    ) {
        $Html = Get-ReportHtml @{ Demo = @((New-Row 0 $Object), (New-Row 1 'plain text')) }
        $Html | Should -Match $script:Banner
        $Html.Contains('<td>{0}</td>' -f $Cell) | Should -BeTrue
        $Html.Contains('<td>plain text</td>') | Should -BeTrue
        $Html.Contains('@{') | Should -BeFalse
    }

    It 'leaves out a column that holds only such objects' {
        $Html = Get-ReportHtml @{ Demo = @((New-Row 0 ([ordered]@{ Size = 'S' })), (New-Row 1 $null)) }
        $Html.Contains('data-col="Tags"') | Should -BeFalse
    }
}
