# Requires -Modules Pester
# =============================================================================
# MaskedScreenFilter.Tests.ps1
#
# The filter of a -Obfuscate run (Functions/MaskedScreen.Functions.ps1): a line
# of the run goes in, the same line with tokens for its real names and ids comes
# out. Also the transcript the run writes itself, the PrivateNames_*.csv file
# that leads back from a token to its name, and what a person may type as a
# token. Made-up names and placeholder ids only; no Azure, no wrapper.
#
# Run with:
#   Invoke-Pester ./Tests/MaskedScreenFilter.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/MaskedScreen.Functions.ps1')
    Initialize-RdaMaskedScreenType

    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:Base = Join-Path $TmpBase ('MaskedScreenFilter_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:Base -Force | Out-Null

    $script:Guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    $script:TenantId = '99999999-1111-2222-3333-444444444444'
    $script:Retail = '11111111-aaaa-bbbb-cccc-111111111111'
    $script:Finance = '22222222-aaaa-bbbb-cccc-222222222222'
    $script:Plain = '33333333-aaaa-bbbb-cccc-333333333333'
    $script:RetailToken = 'prod_5c1e7a90-0000-4000-8000-000000000001'
    $script:FinanceToken = 'prod_8d40f2b6-0000-4000-8000-000000000002'
    $script:PlainToken = 'prod_a27b9e14-0000-4000-8000-000000000003'
    $script:TenantToken = 'tenant_c3d9b1f7-0000-4000-8000-000000000004'
    $script:VmId = "/subscriptions/$($script:Retail)/resourcegroups/rg-payroll/providers/microsoft.compute/virtualmachines/vm-payroll-01"
    $script:VmToken = 'prod_621109b9-0000-4000-8000-000000000005'
    $script:GroupToken = 'prod_5c942870-0000-4000-8000-000000000006'

    # A screen that knows one tenant, three subscriptions, one group and one machine.
    function script:New-Screen
    {
        param([hashtable]$Resources = @{ $script:VmId = $script:VmToken }, [hashtable]$Groups = @{ 'rg-payroll' = $script:GroupToken }, [string]$HomeFolder = '/home/ola', [switch]$NoNames)
        $Words = [string[]]@('prod', 'completed', 'the', 'for', 'subscription', 'azure', 'metrics', 'done', 'resources', 'collected', 'vm', 'network', 'could', 'not', 'be', 'reached')
        $New = [RdaMaskedScreen.ScreenV1]::new($HomeFolder, [string[]]@('/opt/contoso/tool', '/home/ola/InventoryReports'), $Words, [string[]]@('management.azure.com', 'learn.microsoft.com'), [string[]]@('microsoft.sql/servers/databases', 'microsoft.compute/virtualmachines'))
        if ($NoNames) { return $New }
        $New.AddTenant($script:TenantId, $script:TenantToken)
        $New.AddSubscription($script:Retail, 'Contoso Retail (EU)', $script:RetailToken)
        $New.AddSubscription($script:Finance, 'contoso-finance', $script:FinanceToken)
        $New.AddSubscription($script:Plain, 'prod', $script:PlainToken)
        $ById = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($Key in $Resources.Keys) { $ById[$Key] = $Resources[$Key] }
        $New.SetResources($ById, $Groups)
        return $New
    }
}

AfterAll {
    $Global:RdaMaskedScreen = $null
    if ($script:Base -and (Test-Path -LiteralPath $script:Base)) { Remove-Item -LiteralPath $script:Base -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'Protect: known names and ids' {

    BeforeAll { $script:Screen = script:New-Screen }

    It 'gives a subscription its token and its id the id part of the token' {
        $script:Screen.Protect("Processing subscription: Contoso Retail (EU) ($($script:Retail))") | Should -BeExactly "Processing subscription: $($script:RetailToken) (5c1e7a90-0000-4000-8000-000000000001)"
    }

    It 'gives the short tag of a log line the start of the token' {
        $script:Screen.Protect('[25-12-2026 00:39:43] [11111111] [Metrics] idx=1') | Should -BeExactly '[25-12-2026 00:39:43] [5c1e7a90] [Metrics] idx=1'
    }

    It 'masks every name in an Azure id and keeps its shape' {
        $script:Screen.Protect("over scope '$($script:VmId)'.") | Should -BeExactly "over scope '/subscriptions/$($script:RetailToken)/resourcegroups/$($script:GroupToken)/providers/microsoft.compute/virtualmachines/$($script:VmToken)'."
    }

    It 'ignores letter case' {
        $script:Screen.Protect('machine VM-PAYROLL-01 in RG-Payroll') | Should -BeExactly "machine $($script:VmToken) in $($script:GroupToken)"
    }

    It 'masks a known name inside a longer one, at any place in it' {
        $script:Screen.Protect('disk vm-payroll-01_OsDisk_1') | Should -BeExactly "disk $($script:VmToken)_OsDisk_1"
        $script:Screen.Protect('nic-vm-payroll-01') | Should -BeExactly "nic-$($script:VmToken)"
        $script:Screen.Protect('contoso-finance.example-suffix') | Should -BeExactly "$($script:FinanceToken).example-suffix"
    }

    It 'reads the longest name first' {
        $Two = script:New-Screen
        $Two.AddSubscription('44444444-aaaa-bbbb-cccc-444444444444', 'Contoso Retail', 'prod_44440000-0000-4000-8000-000000000007')
        $Two.Protect('Contoso Retail (EU) and Contoso Retail.') | Should -BeExactly "$($script:RetailToken) and prod_44440000-0000-4000-8000-000000000007."
    }

    It 'tells two subscriptions with one name apart by the id after it, and names neither without one' {
        $Two = script:New-Screen
        $Two.AddSubscription('44444444-aaaa-bbbb-cccc-444444444444', 'Contoso Retail (EU)', 'prod_44440000-0000-4000-8000-000000000007')
        $Two.AddSubscription('66666666-aaaa-bbbb-cccc-666666666666', 'contoso-finance', 'prod_66660000-0000-4000-8000-000000000009')
        $Two.Protect("Contoso Retail (EU) ($($script:Retail))") | Should -BeExactly "$($script:RetailToken) (5c1e7a90-0000-4000-8000-000000000001)"
        $Two.Protect('Contoso Retail (EU) (44444444-aaaa-bbbb-cccc-444444444444)') | Should -BeExactly 'prod_44440000-0000-4000-8000-000000000007 (44440000-0000-4000-8000-000000000007)'
        $Two.Protect('contoso-finance (66666666-aaaa-bbbb-cccc-666666666666)') | Should -BeExactly 'prod_66660000-0000-4000-8000-000000000009 (66660000-0000-4000-8000-000000000009)'
        $Alone = $Two.Protect('contoso-finance is done')
        $Alone | Should -Match ('^name_' + $script:Guid + ' is done$')
        $Two.Protect('contoso-finance is done') | Should -BeExactly $Alone
    }

    It 'shows a new token of a subscription from then on, and keeps the lines that hold the old one' {
        $Seeded = script:New-Screen
        $Seeded.AddSubscription($script:Finance, 'contoso-finance', 'prod_12340000-0000-4000-8000-000000000012')
        $Seeded.AddSubscription($script:Retail, 'Contoso Retail (EU)', 'prod_12340000-0000-4000-8000-000000000013')
        $Seeded.Protect("contoso-finance ($($script:Finance)) [22222222]") | Should -BeExactly 'prod_12340000-0000-4000-8000-000000000012 (12340000-0000-4000-8000-000000000012) [12340000]'
        $Seeded.Protect('Contoso Retail (EU).') | Should -BeExactly 'prod_12340000-0000-4000-8000-000000000013.'
        $Seeded.Protect("$($script:FinanceToken) (8d40f2b6-0000-4000-8000-000000000002)") | Should -BeExactly "$($script:FinanceToken) (8d40f2b6-0000-4000-8000-000000000002)"
    }

    It 'masks a group and a resource with one name each in its own place in an id' {
        $Id = "/subscriptions/$($script:Retail)/resourcegroups/shopapp/providers/microsoft.web/sites/shopapp"
        $Both = script:New-Screen -Resources @{ $Id = 'prod_77770000-0000-4000-8000-000000000010' } -Groups @{ 'shopapp' = 'prod_77770000-0000-4000-8000-000000000011' }
        $Both.Protect($Id) | Should -BeExactly "/subscriptions/$($script:RetailToken)/resourcegroups/prod_77770000-0000-4000-8000-000000000011/providers/microsoft.web/sites/prod_77770000-0000-4000-8000-000000000010"
        $Both.Protect('shopapp was slow') | Should -Match '^name_'
    }

    It 'finds a name that starts or ends with another sign' {
        $Odd = script:New-Screen
        $Odd.AddSubscription('55555555-aaaa-bbbb-cccc-555555555555', '(EU) Tailspin -', 'prod_55550000-0000-4000-8000-000000000008')
        $Odd.Protect('subscription (EU) Tailspin - is done') | Should -BeExactly 'subscription prod_55550000-0000-4000-8000-000000000008 is done'
    }

    It 'masks its own answer to the same text: <Text>' -ForEach @(
        @{ Text = "Contoso Retail (EU) at 'https://acct77.blob.core.windows.net/x' by anna.berg@contoso.example" }
        @{ Text = "Run 'Connect-AzAccount -Tenant 99999999-1111-2222-3333-444444444444' first; the disk 'orphan-77' of object 77777777-1111-2222-3333-444444444444" }
        @{ Text = "RunAll_20261225_prod_5c1e7a90-0000-4000-8000-000000000001.log" }
    ) {
        $Once = $script:Screen.Protect($Text)
        $script:Screen.Protect($Once) | Should -BeExactly $Once
    }
}

Describe 'Protect: a name that is also a word of the tool' {

    BeforeAll { $script:Screen = script:New-Screen }

    It 'masks it where a name stands: <Text>' -ForEach @(
        @{ Text = '[stream-0] done: prod - Resources collected: 2'; Out = '[stream-0] done: {0} - Resources collected: 2' }
        @{ Text = 'Completed subscription: prod'; Out = 'Completed subscription: {0}' }
        @{ Text = "collects 'prod' again"; Out = "collects '{0}' again" }
        @{ Text = '  - prod (33333333-aaaa-bbbb-cccc-333333333333)'; Out = '  - {0} (a27b9e14-0000-4000-8000-000000000003)' }
        @{ Text = 'Consumption query failed for prod: no answer'; Out = 'Consumption query failed for {0}: no answer' }
        @{ Text = 'Virtual Machines/prod/Percentage CPU'; Out = 'Virtual Machines/{0}/Percentage CPU' }
        @{ Text = 'Stopped By Network:      1 (prod) - Azure'; Out = 'Stopped By Network:      1 ({0}) - Azure' }
    ) {
        $script:Screen.Protect($Text) | Should -BeExactly ($Out -f $script:PlainToken)
    }

    It 'leaves it inside a sentence: <Text>' -ForEach @(
        @{ Text = 'The prod metrics are collected' }
        @{ Text = 'a pair such as test/prod stays' }
    ) {
        $script:Screen.Protect($Text) | Should -BeExactly $Text
    }

    It 'does not take a name of digits for a number in a line' {
        $Digits = script:New-Screen
        $Digits.AddSubscription('66666666-aaaa-bbbb-cccc-666666666666', '10', 'prod_66660000-0000-4000-8000-000000000009')
        $Digits.Protect('for 10 minutes (10)') | Should -BeExactly 'for 10 minutes (10)'
        $Digits.Protect("'10'") | Should -BeExactly "'prod_66660000-0000-4000-8000-000000000009'"
    }
}

Describe 'Protect: what no list holds' {

    BeforeAll { $script:Screen = script:New-Screen }

    It 'gives <What> a token, the same one each time' -ForEach @(
        @{ What = 'a mail address'; Text = 'The client {0} has no access'; Value = 'anna.berg@contoso.example'; Token = 'user_' }
        @{ What = 'a guest account'; Text = 'The client {0} has no access'; Value = 'anna_berg.example#EXT#@contoso.onmicrosoft.com'; Token = 'user_' }
        @{ What = 'a web host'; Text = 'No such host ({0}:443)'; Value = 'acct77.blob.core.windows.net'; Token = 'host_' }
        @{ What = 'the host in an address'; Text = 'GET https://{0}/x'; Value = 'acct77.vault.azure.net'; Token = 'host_' }
        @{ What = 'a quoted name'; Text = "The disk '{0}' was not found"; Value = 'disk-orphan-77'; Token = 'name_' }
        @{ What = 'a name in a JSON answer'; Text = '{{"name":"{0}"}}'; Value = 'Payroll reader'; Token = 'name_' }
        @{ What = 'a name after its resource type'; Text = "The Resource 'Microsoft.Compute/disks/{0}' was not found"; Value = 'disk-orphan-78'; Token = 'name_' }
        @{ What = 'a child name after its resource type'; Text = 'Microsoft.Sql/servers/srv-a/firewallRules/{0}'; Value = 'office-berlin'; Token = 'name_' }
    ) {
        $First = $script:Screen.Protect(($Text -f $Value))
        $First | Should -Not -Match ([regex]::Escape($Value))
        $First | Should -Match ($Token + $script:Guid)
        $script:Screen.Protect(($Text -f $Value)) | Should -BeExactly $First
    }

    It 'gives an unknown id a bare id' {
        $Text = $script:Screen.Protect("with object id '77777777-1111-2222-3333-444444444444'")
        $Text | Should -Match ("^with object id '" + $script:Guid + "'$")
        $Text | Should -Not -Match '77777777'
    }

    It 'masks the group, the machine and the subscription of an Azure id it has never seen' {
        $Text = $script:Screen.Protect('/subscriptions/77777777-1111-2222-3333-444444444444/resourceGroups/rg(west)/providers/Microsoft.Compute/disks/data-1/x')
        $Text | Should -Not -Match '77777777|rg\(west|data-1'
        $Text | Should -Match ('^/subscriptions/id_' + $script:Guid + '/resourceGroups/name_' + $script:Guid + '/providers/Microsoft.Compute/disks/name_' + $script:Guid + '/x$')
    }

    It 'gives a resource of a subscription collected before the token its report has, by its id and by its name' {
        $Id = $script:VmId
        $Known = script:New-Screen
        $null = $Known.Protect("$Id was read in group 'rg-payroll'")
        # The next subscription's lists take the place of this one's.
        $Known.SetResources([System.Collections.Generic.Dictionary[string, string]]::new(), @{})
        $Known.Protect($Id) | Should -BeExactly "/subscriptions/$($script:RetailToken)/resourcegroups/$($script:GroupToken)/providers/microsoft.compute/virtualmachines/$($script:VmToken)"
        $Known.Protect("the group 'rg-payroll'") | Should -BeExactly "the group '$($script:GroupToken)'"
        # A name that two of them have says nothing of which one is meant.
        $Other = "/subscriptions/$($script:Finance)/resourcegroups/rg-payroll/providers/microsoft.compute/virtualmachines/vm-other"
        $ById = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $ById[$Other] = 'prod_77770000-0000-4000-8000-000000000010'
        $Known.SetResources($ById, @{ 'rg-payroll' = 'prod_77770000-0000-4000-8000-000000000011' })
        $null = $Known.Protect($Other)
        $Known.SetResources([System.Collections.Generic.Dictionary[string, string]]::new(), @{})
        $Known.Protect("the group 'rg-payroll'") | Should -Match "^the group 'name_"
        $Known.Protect($Id) | Should -Match ('/' + $script:GroupToken + '/')
        $Known.Protect($Other) | Should -Match '/prod_77770000-0000-4000-8000-000000000011/'
    }

    It 'masks a name of an earlier subscription in the id of another one by its own path' {
        $Other = "/subscriptions/$($script:Finance)/resourcegroups/rg-payroll/providers/microsoft.compute/virtualmachines/vm-payroll-01"
        $Two = script:New-Screen -Resources @{ $script:VmId = $script:VmToken; $Other = 'prod_77770000-0000-4000-8000-000000000010' }
        $Two.Protect($Other) | Should -Match '/prod_77770000-0000-4000-8000-000000000010$'
        $Two.Protect($script:VmId) | Should -Match ('/' + $script:VmToken + '$')
    }
}

Describe 'Protect: what stays as it is' {

    BeforeAll { $script:Screen = script:New-Screen }

    It 'leaves <What>' -ForEach @(
        @{ What = 'the number Azure gave a request'; Text = '(Request id bbbbbbbb-1111-2222-3333-444444444444)' }
        @{ What = 'the number in a JSON answer'; Text = '"x-ms-correlation-request-id": "bbbbbbbb-1111-2222-3333-444444444445"' }
        @{ What = 'the tool''s own resource types'; Text = 'type in (''microsoft.compute/virtualmachines'',''microsoft.sql/servers/databases'')' }
        @{ What = 'an action'; Text = 'does not have authorization to perform action ''Microsoft.Network/virtualNetworks/subnets/join/action''' }
        @{ What = 'an address of Azure the tool calls'; Text = 'Azure (management.azure.com) could not be reached' }
        @{ What = 'a help link'; Text = 'see https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-linux.' }
        @{ What = 'a help link with the name of a module in it'; Text = '(https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_redirection)' }
        @{ What = 'a type name of .NET'; Text = 'System.Net.Http.HttpRequestException: System.Net' }
        @{ What = 'a file of the tool'; Text = 'at /opt/contoso/tool/Run-AllSubscriptions.ps1: line 12' }
        @{ What = 'a word in quotes of the tool'; Text = "the metrics namespace 'network'" }
        @{ What = 'an empty line'; Text = '' }
    ) {
        $script:Screen.Protect($Text) | Should -BeExactly $Text
    }

    It 'shows the home folder as ~ and keeps the rest of the tool''s own path' {
        $script:Screen.Protect('Wrapper transcript: /home/ola/InventoryReports/RunAll_2026.txt') | Should -BeExactly 'Wrapper transcript: ~/InventoryReports/RunAll_2026.txt'
        $script:Screen.Protect('/home/olaf/x and /srv/home/ola2') | Should -BeExactly '/home/olaf/x and /srv/home/ola2'
    }

    It 'does not put a token in a command of the Az module, which knows none' {
        $script:Screen.Protect("Run 'Connect-AzAccount -Tenant $($script:TenantId)' before the run") | Should -BeExactly "Run 'Connect-AzAccount -Tenant <your tenant id>' before the run"
        $script:Screen.Protect("'Get-AzSubscription -TenantId $($script:TenantId)' lists them") | Should -BeExactly "'Get-AzSubscription -TenantId <your tenant id>' lists them"
        $script:Screen.Protect("-TenantID $($script:TenantId) -Resume") | Should -BeExactly '-TenantID c3d9b1f7-0000-4000-8000-000000000004 -Resume'
    }
}

Describe 'A line the filter fails on' {

    It 'comes out as the fixed text, never as the line, and is counted' {
        # The same type with a fault planted for one word.
        $Source = $script:MaskedScreenTypeSource.Replace('namespace RdaMaskedScreen', 'namespace RdaMaskedScreenFault').Replace('Work work = new Work(WithoutHome(text));', 'if (text.Contains("PLANTED")) { throw new InvalidOperationException(text); } Work work = new Work(WithoutHome(text));')
        if (-not ('RdaMaskedScreenFault.ScreenV1' -as [type])) { Add-Type -TypeDefinition $Source }
        $Broken = [RdaMaskedScreenFault.ScreenV1]::new('/home/ola', [string[]]@(), [string[]]@(), [string[]]@(), [string[]]@())
        $File = Join-Path $script:Base 'fault.txt'
        $Broken.OpenTranscript($File)
        $Broken.Line('before') | Should -BeExactly 'before'
        $Broken.Line('PLANTED Contoso Retail') | Should -BeExactly 'a line could not be masked and is left out'
        $Broken.Line('after') | Should -BeExactly 'after'
        $Broken.Failed | Should -Be 1
        $null = $Broken.CloseTranscript()
        $Lines = @(Get-Content -LiteralPath $File)
        $Lines | Should -Contain 'a line could not be masked and is left out'
        ($Lines -join "`n") | Should -Not -Match 'Contoso'
        $Lines | Should -Contain 'after'
    }
}

Describe 'The transcript a masked run writes' {

    It 'has every line on disk before the next one' {
        $Screen = script:New-Screen
        $File = Join-Path $script:Base 'flush.txt'
        $Screen.OpenTranscript($File)
        foreach ($N in 1..5)
        {
            $null = $Screen.Line("line $N of contoso-finance")
            # Read while it is open, as after a kill.
            @(Get-Content -LiteralPath $File)[-1] | Should -BeExactly "line $N of $($script:FinanceToken)"
        }
        $Screen.CloseTranscript() | Should -BeTrue
        $Screen.CloseTranscript() | Should -BeFalse
    }

    It 'starts and ends as Start-Transcript -UseMinimalHeader does' {
        $Screen = script:New-Screen
        $Own = Join-Path $script:Base 'own.txt'
        $Shell = Join-Path $script:Base 'shell.txt'
        $Screen.OpenTranscript($Own)
        $null = $Screen.Line('hello')
        $null = $Screen.CloseTranscript()
        $Script = Join-Path $script:Base 'shell.ps1'
        Set-Content -LiteralPath $Script -Value 'param($File) Start-Transcript -LiteralPath $File -UseMinimalHeader | Out-Null; Write-Host "hello"; Stop-Transcript | Out-Null'
        & (Join-Path $PSHOME 'pwsh') -NoLogo -NoProfile -NonInteractive -File $Script $Shell | Out-Null
        $Clean = { param($Path) (Get-Content -LiteralPath $Path -Raw) -replace '[0-9]{14}', '<time>' }
        (& $Clean $Own) | Should -BeExactly (& $Clean $Shell)
        [System.IO.File]::ReadAllBytes($Own)[0] | Should -Be ([System.IO.File]::ReadAllBytes($Shell)[0])
    }

    It 'writes to each open transcript, the inner one inside the outer one' {
        $Screen = script:New-Screen
        $Outer = Join-Path $script:Base 'outer.txt'; $Inner = Join-Path $script:Base 'inner.txt'
        $Screen.OpenTranscript($Outer)
        $Screen.OpenTranscript($Inner)
        $null = $Screen.Line('both')
        $null = $Screen.CloseTranscript()
        $null = $Screen.Line('outer only')
        $null = $Screen.CloseTranscript()
        @(Get-Content -LiteralPath $Outer) | Should -Contain 'both'
        @(Get-Content -LiteralPath $Inner) | Should -Contain 'both'
        @(Get-Content -LiteralPath $Inner) | Should -Not -Contain 'outer only'
    }
}

Describe 'The names file' {

    BeforeEach {
        $script:Root = Join-Path $script:Base ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Root | Out-Null
        $Global:RdaMaskedScreen = script:New-Screen
        $script:RunId = '3f9a1c2e-0000-4000-8000-000000000000'
    }

    It 'holds a row for each token shown, before the line is given back, and only its owner can read it' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        Split-Path $Names.Path -Leaf | Should -BeExactly 'PrivateNames_3f9a1c2e.csv'
        $Names.OwnerOnly | Should -BeTrue
        if (-not $IsWindows) { (Get-Item -LiteralPath $Names.Path).UnixMode | Should -BeExactly '-rw-------' }
        $Line = Protect-RdaText -Text "vm-payroll-01 of contoso-finance for anna.berg@contoso.example, disk 'orphan-77', object 77777777-1111-2222-3333-444444444444"
        $Rows = @(Import-Csv -LiteralPath $Names.Path)
        foreach ($Match in [regex]::Matches($Line, $script:Guid)) { @($Rows | Where-Object Token -like ('*' + $Match.Value)).Count | Should -Be 1 -Because $Line }
        @($Rows | Where-Object Token -eq $script:VmToken)[0].Name | Should -BeExactly 'vm-payroll-01'
        @($Rows | Where-Object Name -eq 'anna.berg@contoso.example').Count | Should -Be 1
        @($Rows | Where-Object Id -eq '77777777-1111-2222-3333-444444444444').Count | Should -Be 1
        # A resource that no line named has no row.
        @($Rows | Where-Object Name -eq 'rg-payroll').Count | Should -Be 0
    }

    It 'says once at the end when real names could not be written to it, in a stream too' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        @(Write-RdaMaskFaultCount 6>&1).Count | Should -Be 0
        Remove-Item -LiteralPath $Names.Path
        $null = Protect-RdaText -Text 'mail anna.berg@contoso.example'
        $Total = Get-RdaMaskTotal
        $Total.Unsaved | Should -BeTrue
        $Want = 'WARNING: some tokens of this run lead back to no name: their real names could not be written to {0}.' -f $Names.Path
        @(Write-RdaMaskFaultCount 6>&1 | ForEach-Object { [string]$_ }) | Should -Be @($Want)
        @(Write-RdaMaskFaultCount 6>&1).Count | Should -Be 0
        # The run that started a stream says it for the stream.
        $Global:RdaMaskedScreen = script:New-Screen
        $null = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        Add-RdaStreamMaskTotal -Summary ([pscustomobject]@{ Masked = $Total })
        @(Write-RdaMaskFaultCount 6>&1 | ForEach-Object { [string]$_ }) | Should -Be @($Want)
    }

    It 'writes at the end of a run and of a stream what it could not write while another program had it open' {
        $Path = (Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId).Path
        foreach ($End in { @(Write-RdaMaskFaultCount 6>&1).Count }, { [int](Get-RdaMaskTotal).Unsaved })
        {
            $Mail = 'anna.{0}@contoso.example' -f [guid]::NewGuid().ToString('N')
            $Held = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            try
            {
                Protect-RdaText -Text "mail $Mail" | Should -Match ('^mail user_' + $script:Guid + '$')
                $Global:RdaMaskedScreen.Unsaved | Should -BeTrue
            }
            finally { $Held.Dispose() }
            & $End | Should -Be 0
            @(Import-Csv -LiteralPath $Path | Where-Object Name -EQ $Mail).Count | Should -Be 1
        }
    }

    It 'holds the computer of another run, whose name stays a plain word in every other line' {
        $Path = (Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId).Path
        $Token = $Global:RdaMaskedScreen.Machine('web')
        $Token | Should -Match ('^host_' + $script:Guid + '$')
        $Global:RdaMaskedScreen.Machine('WEB') | Should -BeExactly $Token
        @(Import-Csv -LiteralPath $Path | Where-Object { $_.Token -ceq $Token -and $_.Kind -eq 'Host' -and $_.Name -ceq 'web' }).Count | Should -Be 1
        Protect-RdaText -Text "the web app is busy on $Token" | Should -BeExactly "the web app is busy on $Token"
    }

    It 'waits a second for a file in use once, not for each new token' {
        $Path = (Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId).Path
        $Held = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try
        {
            $Clock = [System.Diagnostics.Stopwatch]::StartNew()
            foreach ($N in 1..30) { $null = Protect-RdaText -Text "mail user$N@contoso.example" }
            $Clock.Elapsed.TotalSeconds | Should -BeLessThan 15
        }
        finally { $Held.Dispose() }
        # Once it is free, the next new token takes the waiting ones along.
        $null = Protect-RdaText -Text 'mail last@contoso.example'
        @(Import-Csv -LiteralPath $Path | Where-Object Kind -EQ 'User').Count | Should -Be 31
    }

    It 'is read when it cannot be written: a run that goes on knows its names and says why it cannot save new ones (<Kind>)' -ForEach @(@{ Kind = 'read-only' }, @{ Kind = 'in use' }) {
        if ($Kind -eq 'read-only' -and -not $IsWindows -and (& id -u) -eq '0') { Set-ItResult -Skipped -Because 'this user can write a read-only file'; return }
        $Path = (Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId).Path
        $Line = Protect-RdaText -Text 'Contoso Retail (EU): vm-payroll-01 is busy'
        $Global:RdaMaskedScreen = script:New-Screen -NoNames
        $Held = $null
        try
        {
            if ($Kind -eq 'in use') { $Held = [System.IO.FileStream]::new($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read) }
            else { Set-ItemProperty -LiteralPath $Path -Name IsReadOnly -Value $true }
            $Shown = @(Start-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId 6>&1 | ForEach-Object { [string]$_ })
            @($Shown | Where-Object { $_ -match '^WARNING: the file with the real names cannot be written: .+[^.]\. The run goes on and shows tokens\. It tries again until its end: close the file in other programs, and make it writable, or the tokens that are new in this run lead back to no name\.$' }).Count | Should -Be 1 -Because ($Shown -join "`n")
            Protect-RdaText -Text 'Contoso Retail (EU): vm-payroll-01 is busy' | Should -BeExactly $Line
            # A token a person types is found in it too.
            (Resolve-RdaTypedToken -Value $script:RetailToken -InventoryRoot $script:Root).Value | Should -BeExactly $script:Retail
        }
        finally { if ($null -ne $Held) { $Held.Dispose() } else { Set-ItemProperty -LiteralPath $Path -Name IsReadOnly -Value $false } }
    }

    It 'keeps showing tokens when the file reaches the size limit of the process, and says why it cannot be written' -Skip:(-not $IsLinux -or -not (Get-Command -Name prlimit -CommandType Application -ErrorAction Ignore)) {
        $Path = (Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId).Path
        $Script = Join-Path $script:Base 'size-limit.ps1'
        Set-Content -LiteralPath $Script -Value @(
            'param($Tool, $Path)'
            '. (Join-Path $Tool "Functions/Common.Functions.ps1")'
            '. (Join-Path $Tool "Functions/MaskedScreen.Functions.ps1")'
            'Start-RdaMaskedScreen -ToolFolder $Tool -KeepPath (Split-Path -Path $Path)'
            '$RdaMaskedScreen.OpenNames($Path)'
            '$null = & prlimit --pid $PID ("--fsize={0}:" -f (Get-Item -LiteralPath $Path).Length)'
            'foreach ($N in "anna", "bert") { "shown: " + $RdaMaskedScreen.Protect("mail $N.berg@contoso.example") }'
            '"unsaved: {0}, problem told: {1}, left out: {2}" -f $RdaMaskedScreen.Unsaved, (-not [string]::IsNullOrEmpty($RdaMaskedScreen.NamesProblem)), $RdaMaskedScreen.Failed'
            '$null = & prlimit --pid $PID "--fsize=unlimited:"'
            '$RdaMaskedScreen.SaveNames()'
            '"unsaved: {0}" -f $RdaMaskedScreen.Unsaved'
        )
        # A process over its file size limit is ended by a signal unless it ignores it.
        $Out = @(& bash -c 'trap "" XFSZ; exec "$@"' run (Join-Path $PSHOME 'pwsh') -NoLogo -NoProfile -NonInteractive -File $Script $script:RepoRoot $Path 2>&1 | ForEach-Object { [string]$_ })
        @($Out | Where-Object { $_ -match ('^shown: mail user_' + $script:Guid + '$') }).Count | Should -Be 2 -Because ($Out -join "`n")
        $Out | Should -Contain 'unsaved: True, problem told: True, left out: 0'
        $Out[-1] | Should -Be 'unsaved: False'
        @(Import-Csv -LiteralPath $Path | Where-Object Kind -EQ 'User').Count | Should -Be 2
    }

    It 'gets no second row for what a run knew before it opened the file' {
        $Path = (Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId).Path
        $Before = Get-Content -LiteralPath $Path -Raw
        $Global:RdaMaskedScreen = script:New-Screen
        $null = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        Get-Content -LiteralPath $Path -Raw | Should -BeExactly $Before
    }

    It 'takes the rights of others off a file that was made with them, before it writes a name' -Skip:$IsWindows {
        $Path = Join-Path $script:Root 'PrivateNames_3f9a1c2e.csv'
        New-Item -ItemType File -Path $Path | Out-Null
        chmod 644 $Path
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $Names.OwnerOnly | Should -BeTrue
        (Get-Item -LiteralPath $Path).UnixMode | Should -BeExactly '-rw-------'
    }

    It 'says so when the rights cannot be set' -Skip:$IsWindows {
        function chmod { }
        $Path = Join-Path $script:Root 'PrivateNames_3f9a1c2e.csv'
        New-Item -ItemType File -Path $Path | Out-Null
        & (Get-Command -Name 'chmod' -CommandType Application | Select-Object -First 1) 644 $Path
        $Shown = @(Start-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId 6>&1 | ForEach-Object { [string]$_ })
        $Shown -join "`n" | Should -Match 'WARNING: other users of this machine may be able to read .*PrivateNames_3f9a1c2e\.csv'
    }

    It 'gives the end of a run the tokens another stream gave the resources it collected' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $Wrapper = script:New-Screen -Resources @{} -Groups @{}
        $Wrapper.OpenNames($Names.Path)
        $Line = Protect-RdaText -Text "$($script:VmId) failed"
        $Wrapper.Protect("$($script:VmId) failed") | Should -BeExactly $Line
    }

    It 'gives a run that goes on the same tokens' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $Before = Protect-RdaText -Text "Contoso Retail (EU) and anna.berg@contoso.example"
        $Global:RdaMaskedScreen = script:New-Screen -NoNames
        $null = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        Protect-RdaText -Text "Contoso Retail (EU) and anna.berg@contoso.example" | Should -BeExactly $Before
        Add-RdaMaskedSubscription -Subscriptions @([pscustomobject]@{ Id = $script:Retail; Name = 'Contoso Retail (EU)' }, [pscustomobject]@{ Id = '88888888-aaaa-bbbb-cccc-888888888888'; Name = 'shop-dev' })
        $Global:RdaMaskedScreen.TokenOf($script:Retail) | Should -BeExactly $script:RetailToken
        $Global:RdaMaskedScreen.TokenOf('88888888-aaaa-bbbb-cccc-888888888888') | Should -Match '^nonprod_'
        @(Import-Csv -LiteralPath $Names.Path | Where-Object Name -eq 'shop-dev').Count | Should -Be 1
    }

    It 'never writes a new run into the file of another run' {
        $First = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $Held = Get-Content -LiteralPath $First.Path -Raw
        $Global:RdaMaskedScreen = script:New-Screen -NoNames
        $Second = Open-RdaPrivateName -InventoryRoot $script:Root -RunId 'aaaa1111-0000-4000-8000-000000000000'
        $null = Protect-RdaText -Text 'by someone@contoso.example'
        $Second.Path | Should -Not -Be $First.Path
        Get-Content -LiteralPath $First.Path -Raw | Should -BeExactly $Held
    }

    It 'shares the token of an unknown value between two runs that write at the same time' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $Other = script:New-Screen
        $Other.OpenNames($Names.Path)
        $First = Protect-RdaText -Text 'by someone@contoso.example with object 77777777-1111-2222-3333-444444444444'
        $Other.Protect('by someone@contoso.example with object 77777777-1111-2222-3333-444444444444') | Should -BeExactly $First
        # And a line that already holds the other one's tokens stays as it is.
        $Other.Protect($First) | Should -BeExactly $First
        @(Import-Csv -LiteralPath $Names.Path | Where-Object Name -eq 'someone@contoso.example').Count | Should -Be 1
    }

    It 'loses no row when streams write together' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $Source = $script:MaskedScreenTypeSource
        1..4 | ForEach-Object -ThrottleLimit 4 -Parallel {
            $One = [RdaMaskedScreen.ScreenV1]::new('/home/ola', [string[]]@(), [string[]]@(), [string[]]@(), [string[]]@())
            $One.OpenNames($using:Names.Path)
            foreach ($N in 1..50) { $null = $One.Protect("by user$_-$N@contoso.example") }
        }
        $Rows = @(Import-Csv -LiteralPath $Names.Path | Where-Object Kind -eq 'User')
        $Rows.Count | Should -Be 200
        @($Rows.Token | Select-Object -Unique).Count | Should -Be 200
        $Source | Should -Not -BeNullOrEmpty
    }

    It 'goes on after a row that a killed run left half written' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        [System.IO.File]::AppendAllText($Names.Path, '"user_12345678-00')
        $Global:RdaMaskedScreen = script:New-Screen -NoNames
        $null = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $null = Protect-RdaText -Text 'by someone@contoso.example'
        $Rows = @(Import-Csv -LiteralPath $Names.Path)
        @($Rows | Where-Object Name -eq 'someone@contoso.example').Count | Should -Be 1
        @($Rows | Where-Object { $_.Token -like 'user_12345678*' }).Count | Should -Be 0
    }

    It 'keeps a name with quotes and commas whole' {
        $Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId $script:RunId
        $Global:RdaMaskedScreen.AddSubscription('88888888-aaaa-bbbb-cccc-888888888888', 'A "big", old one', 'prod_88880000-0000-4000-8000-000000000011')
        @(Import-Csv -LiteralPath $Names.Path | Where-Object Token -like '*88880000*')[0].Name | Should -BeExactly 'A "big", old one'
    }
}

Describe 'A token a person types' {

    BeforeEach {
        $script:Root = Join-Path $script:Base ([guid]::NewGuid().ToString().Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Root | Out-Null
        $Global:RdaMaskedScreen = script:New-Screen
        $script:Names = Open-RdaPrivateName -InventoryRoot $script:Root -RunId '3f9a1c2e-0000-4000-8000-000000000000'
    }

    It 'is the real subscription, with or without the start of the token' {
        foreach ($Typed in $script:RetailToken, '5c1e7a90-0000-4000-8000-000000000001', " $($script:RetailToken.ToUpperInvariant()) ", $script:Retail)
        {
            $Answer = Resolve-RdaTypedToken -Value $Typed -InventoryRoot $script:Root
            $Answer.Value | Should -BeExactly $script:Retail
            $Answer.Token | Should -BeExactly $script:RetailToken
            $Answer.Known | Should -BeTrue
            $Answer.Name | Should -BeExactly 'Contoso Retail (EU)'
            $Answer.IsToken | Should -Be ($Typed -ne $script:Retail)
            $Answer.Problem | Should -BeNullOrEmpty
        }
    }

    It 'gives a run its typed token, and a run given the real id a new one' {
        foreach ($Typed in $script:RetailToken, $script:Retail)
        {
            $Answer = Resolve-RdaTypedToken -Value $Typed -InventoryRoot $script:Root
            $Global:RdaMaskedScreen = script:New-Screen -NoNames
            Add-RdaMaskedSubscription -Subscriptions @([pscustomobject]@{ Id = $script:Retail; Name = 'Contoso Retail (EU)' }) -Typed $Answer
            ($Global:RdaMaskedScreen.TokenOf($script:Retail) -ceq $script:RetailToken) | Should -Be ($Typed -ne $script:Retail)
        }
    }

    It 'keeps the id part of an id a line showed before its name was known, and takes the start from the name' {
        $Id = '88888888-aaaa-bbbb-cccc-888888888888'
        $Global:RdaMaskedScreen.AddId($Id)
        $Early = Protect-RdaText -Text $Id
        $Early | Should -Not -Be $Id
        # The start of the line that Write-Log puts there.
        Protect-RdaText -Text '[88888888] Checking Version' | Should -BeExactly ('[{0}] Checking Version' -f $Early.Substring(0, 8))
        Add-RdaMaskedSubscription -Subscriptions @([pscustomobject]@{ Id = $Id; Name = 'shop-dev' })
        $Global:RdaMaskedScreen.TokenOf($Id) | Should -BeExactly ('nonprod_' + $Early)
        Protect-RdaText -Text '[88888888] Done' | Should -BeExactly ('[{0}] Done' -f $Early.Substring(0, 8))
        # Both rows are in the file; the typed token leads to the one with the name.
        (Resolve-RdaTypedToken -Value $Early -InventoryRoot $script:Root).Name | Should -BeExactly 'shop-dev'
    }

    It 'is the real tenant only where a tenant is typed' {
        (Resolve-RdaTypedToken -Value $script:TenantToken -InventoryRoot $script:Root -Kind 'Tenant', 'Host').Value | Should -BeExactly $script:TenantId
        (Resolve-RdaTypedToken -Value $script:TenantToken -InventoryRoot $script:Root).Problem | Should -Not -BeNullOrEmpty
    }

    It 'stops for a token form that no file holds, also with the file gone' {
        Remove-Item -LiteralPath $script:Names.Path
        $Answer = Resolve-RdaTypedToken -Value $script:RetailToken -InventoryRoot $script:Root
        $Answer.Problem | Should -Match 'it is a token of a masked run, and no PrivateNames_\*\.csv file in .* holds it'
        $Answer.Known | Should -BeFalse
    }

    It 'names a file that could not be read when no other holds the token' -Skip:$IsWindows {
        if ((& id -u) -eq '0') { Set-ItResult -Skipped -Because 'this user can read any file'; return }
        chmod 000 $script:Names.Path
        try { $Answer = Resolve-RdaTypedToken -Value $script:RetailToken -InventoryRoot $script:Root }
        finally { chmod 600 $script:Names.Path }
        $Answer.Problem | Should -Match ('holds it \({0} could not be read\)$' -f [regex]::Escape((Split-Path -Path $script:Names.Path -Leaf)))
    }

    It 'goes to Azure as typed when it is an id no file holds, and the refusal then names the token' {
        Remove-Item -LiteralPath $script:Names.Path
        $Answer = Resolve-RdaTypedToken -Value '5c1e7a90-0000-4000-8000-000000000001' -InventoryRoot $script:Root
        $Answer.Value | Should -BeExactly '5c1e7a90-0000-4000-8000-000000000001'
        $Answer.Problem | Should -BeNullOrEmpty
        [string](Write-RdaTypedTokenLine -Parameter '-SubscriptionID' -Typed $Answer -Obfuscate $true -InventoryRoot $script:Root 6>&1) | Should -Match 'it is a token of that run, not an Azure id'
        # A plain run in a folder that never had a masked run says nothing of tokens.
        [string](Write-RdaTypedTokenLine -Parameter '-SubscriptionID' -Typed $Answer -Obfuscate $false -InventoryRoot $script:Root 6>&1) | Should -BeNullOrEmpty
    }

    It 'leaves any other text as it is' {
        foreach ($Typed in 'contoso.onmicrosoft.com', '77777777-1111-2222-3333-444444444444', '', $null)
        {
            $Answer = Resolve-RdaTypedToken -Value $Typed -InventoryRoot $script:Root
            [string]$Answer.Value | Should -BeExactly ([string]$Typed)
            $Answer.Problem | Should -BeNullOrEmpty
        }
    }
}

Describe 'The command that finds a name' {

    It 'works as printed, in a folder whose name has a space' {
        $HomeFolder = Join-Path $script:Base 'my home'
        $Root = Join-Path $HomeFolder 'My Reports'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        $Global:RdaMaskedScreen = script:New-Screen -HomeFolder $HomeFolder
        $null = Open-RdaPrivateName -InventoryRoot $Root -RunId '3f9a1c2e-0000-4000-8000-000000000000'
        $Line = Get-RdaFindNameLine -Token $script:RetailToken
        $Line | Should -Match "^To see which subscription a token is: Import-Csv ~[/\\]'My Reports[/\\]PrivateNames_3f9a1c2e\.csv' \| Where-Object Token -like '\*5c1e7a90\*'$"
        $Command = $Line -replace '^To see which subscription a token is: ', ''
        $Script = Join-Path $script:Base 'find.ps1'
        Set-Content -LiteralPath $Script -Value ('(' + $Command + ').Name')
        $Was = @($env:HOME, $env:USERPROFILE)
        try
        {
            $env:HOME = $HomeFolder; $env:USERPROFILE = $HomeFolder
            & (Join-Path $PSHOME 'pwsh') -NoLogo -NoProfile -NonInteractive -File $Script | Should -BeExactly 'Contoso Retail (EU)'
        }
        finally { $env:HOME, $env:USERPROFILE = $Was }
    }
}

Describe 'The tokens of the report and of the screen' {

    It 'gives the report the screen''s subscription tokens, and takes over one a dictionary gave' {
        $RdaMaskedScreen = script:New-Screen
        $Lookup = @{ $script:Finance = 'prod_12340000-0000-4000-8000-000000000012' }
        Sync-RdaMaskedSubscription -Lookup $Lookup -Subscriptions @([pscustomobject]@{ Id = $script:Finance; Name = 'contoso-finance' })
        $Lookup[$script:Retail] | Should -BeExactly $script:RetailToken
        $Lookup[$script:Finance] | Should -BeExactly 'prod_12340000-0000-4000-8000-000000000012'
        $RdaMaskedScreen.Protect('contoso-finance') | Should -BeExactly 'prod_12340000-0000-4000-8000-000000000012'
    }

    It 'starts a token as ResourceInventory.ps1 does: <Name>' -ForEach @(
        @{ Name = 'Contoso Retail' }, @{ Name = 'shop-dev' }, @{ Name = 'shop_test_eu' }, @{ Name = 'Developers' }, @{ Name = 'd-shop' }, @{ Name = 'UAT (old)' }, @{ Name = 'non-prod' }, @{ Name = '' }
    ) {
        $Tokens = $null; $Problems = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'ResourceInventory.ps1'), [ref]$Tokens, [ref]$Problems)
        $Rule = @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Node.Name -eq 'Get-ObfuscationPrefix' }, $false))[0].Body.GetScriptBlock()
        Get-RdaTokenPrefix -Name $Name | Should -BeExactly (& $Rule $Name)
    }
}

Describe 'The print commands of a masked run' {

    BeforeAll {
        # A script as a person starts it: it starts the masked screen, prints in every way
        # the tool prints, and ends in the way asked for.
        $script:Demo = Join-Path $script:Base 'demo.ps1'
        Set-Content -LiteralPath $script:Demo -Value @(
            'param($Tool, $Root, $Masked, $End)'
            '. (Join-Path $Tool "Functions/RunAllSubscriptions.Functions.ps1")'
            '. (Join-Path $Tool "Functions/Common.Functions.ps1")'
            '. (Join-Path $Tool "Functions/MaskedScreen.Functions.ps1")'
            '$script:RdaMaskedScreen = $null'
            'if ($Masked -eq "yes") { Start-RdaMaskedScreen -ToolFolder $Tool -KeepPath $Root; Add-RdaMaskedSubscription -Subscriptions ([pscustomobject]@{ Id = "11111111-aaaa-bbbb-cccc-111111111111"; Name = "Contoso Retail" }) }'
            'Start-Transcript -LiteralPath (Join-Path $Root "run.txt") -UseMinimalHeader | Out-Null'
            '$VerbosePreference = "Continue"'
            '[int]"Contoso Retail"'
            'try'
            '{'
            '    Write-Host "host Contoso Retail" -ForegroundColor Green'
            '    Write-Host "two " -NoNewline; Write-Host "parts"'
            '    Write-Warning "warning Contoso Retail"'
            '    Write-Verbose "verbose Contoso Retail"'
            '    Write-Error "error Contoso Retail"'
            '    try { Get-Item -LiteralPath "/nope/Contoso Retail" -ErrorAction Stop } catch { Write-Host "caught" }'
            '    if ($End -eq "throw") { throw "thrown Contoso Retail" }'
            '    if ($End -eq "proxy") { Write-Error "written: the proxy http://proxyuser:proxysecret@127.0.0.1:9 refused it"; throw "thrown: the proxy http://proxyuser:proxysecret@127.0.0.1:9 refused it" }'
            '    if ($End -eq "exit") { exit 7 }'
            '    if ($End -eq "wait") { Write-Host "ready"; while ($true) { [System.Threading.Thread]::Sleep(50) } }'
            '}'
            'finally { Write-Host "last line of Contoso Retail"; Stop-Transcript | Out-Null }'
        )
        function script:Invoke-Demo
        {
            param([string]$Masked, [string]$End)
            $Root = Join-Path $script:Base ('demo-' + $Masked + '-' + $End)
            New-Item -ItemType Directory -Path $Root -Force | Out-Null
            $Out = & (Join-Path $PSHOME 'pwsh') -NoLogo -NoProfile -NonInteractive -File $script:Demo $script:RepoRoot $Root $Masked $End 2>&1
            $Code = $LASTEXITCODE
            $Plain = { param($Lines) @($Lines | ForEach-Object { ([string]$_ -replace '\e\[[0-9;]*m', '') -split '\r?\n' } | Where-Object { $_.Trim() }) }
            return [pscustomobject]@{ Code = $Code; Screen = (& $Plain $Out); File = (& $Plain (Get-Content -LiteralPath (Join-Path $Root 'run.txt'))); Root = $Root }
        }
    }

    It 'shows no real name in any way of printing, keeps the exit code, and the file holds what the screen shows (<End>)' -ForEach @(@{ End = 'none' }, @{ End = 'throw' }, @{ End = 'exit' }) {
        $Masked = script:Invoke-Demo -Masked 'yes' -End $End
        $Plain = script:Invoke-Demo -Masked 'no' -End $End
        ($Plain.Screen -join "`n") | Should -Match 'Contoso Retail'
        $Masked.Code | Should -Be $Plain.Code
        ($Masked.Screen + $Masked.File) -join "`n" | Should -Not -Match 'Contoso'
        foreach ($Start in 'host prod_', 'two parts', 'WARNING: warning prod_', 'VERBOSE: verbose prod_', 'Write-Error: error prod_', 'caught', 'last line of prod_') { @($Masked.Screen | Where-Object { $_.StartsWith($Start) }).Count | Should -Be 1 -Because $Start }
        # Line by line, in the same order; an error that ends the script is shown after the file closed.
        $Body = @($Masked.File | Where-Object { $_ -notmatch '^(\*{22}|PowerShell transcript|Start time|End time)' })
        $Body | Should -Be @($Masked.Screen | Where-Object { $_ -notmatch '^RuntimeException: thrown|thrown prod_' })
        if ($End -eq 'throw') { ($Masked.Screen -join "`n") | Should -Match 'thrown prod_' }
        # The names file is made at the end when the run had no time to make it.
        @(Get-ChildItem -LiteralPath $Masked.Root -Filter 'PrivateNames_*.csv').Count | Should -Be 1
    }

    It 'shows no sign-in of a proxy in an error that is written or that nothing takes' {
        $Run = script:Invoke-Demo -Masked 'yes' -End 'proxy'
        $Text = ($Run.Screen + $Run.File) -join "`n"
        $Text | Should -Not -Match 'proxyuser|proxysecret'
        foreach ($Start in 'written', 'thrown') { @($Run.Screen | Where-Object { $_ -match ($Start + ': the proxy http://\*\*\*@') }).Count | Should -Be 1 -Because $Text }
    }

    It 'leaves the caller''s session its own commands and settings, also in strict mode and after an error' {
        $Script = Join-Path $script:Base 'caller.ps1'
        $Root = Join-Path $script:Base 'caller'
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        Set-Content -LiteralPath $Script -Value @(
            'param($Demo, $Tool, $Root)'
            'Set-StrictMode -Version Latest'
            'function Show-State { "{0}|{1}|{2}" -f (Get-Command Write-Host).CommandType, $ErrorView, ($null -eq (Get-Variable -Name RdaMaskedScreen -ValueOnly -ErrorAction Ignore)) }'
            'Show-State'
            'foreach ($End in "none", "throw", "exit") { try { & $Demo $Tool $Root "yes" $End *>&1 | Out-Null } catch { $null = $_ }; Show-State; (Get-Command Get-Error).CommandType; (Get-Command Start-Transcript).CommandType }'
            '& $Demo $Tool $Root "no" "none" *>&1 | Where-Object { "$_" -like "host*" } | ForEach-Object { "$_" }'
        )
        $Out = @(& (Join-Path $PSHOME 'pwsh') -NoLogo -NoProfile -NonInteractive -File $Script $script:Demo $script:RepoRoot $Root 2>&1 | ForEach-Object { [string]$_ })
        $Out[0..9] | Should -Be @('Cmdlet|ConciseView|True', 'Cmdlet|ConciseView|True', 'Cmdlet', 'Cmdlet', 'Cmdlet|ConciseView|True', 'Cmdlet', 'Cmdlet', 'Cmdlet|ConciseView|True', 'Cmdlet', 'Cmdlet')
        $Out[10] | Should -BeExactly 'host Contoso Retail'
    }

    It 'masks and keeps the last lines after Ctrl+C, and the session of a killed run keeps every line up to the kill' -Skip:$IsWindows {
        foreach ($Signal in 'INT', 'KILL')
        {
            $Root = Join-Path $script:Base ('stop-' + $Signal)
            New-Item -ItemType Directory -Path $Root -Force | Out-Null
            $File = Join-Path $Root 'run.txt'
            $Screen = Join-Path $Root 'screen.out'
            # bash keeps SIGINT ignored in a background job; a process of its own does not.
            $Info = [System.Diagnostics.ProcessStartInfo]::new('/bin/bash')
            foreach ($Part in '-c', 'exec "$0" -NoLogo -NoProfile -NonInteractive -File "$1" "$2" "$3" yes wait > "$4" 2>&1', (Join-Path $PSHOME 'pwsh'), $script:Demo, $script:RepoRoot, $Root, $Screen) { $Info.ArgumentList.Add($Part) }
            $Run = [System.Diagnostics.Process]::Start($Info)
            $Until = [datetime]::UtcNow.AddSeconds(60)
            while ([datetime]::UtcNow -lt $Until -and -not ((Test-Path -LiteralPath $File) -and (Get-Content -LiteralPath $File -Raw) -match '(?m)^ready')) { Start-Sleep -Milliseconds 100 }
            & kill "-$Signal" $Run.Id
            $Run.WaitForExit(30000) | Should -BeTrue
            $Text = Get-Content -LiteralPath $File -Raw
            $Text | Should -Match '(?m)^ready'
            $Text | Should -Not -Match 'Contoso'
            Get-Content -LiteralPath $Screen -Raw | Should -Not -Match 'Contoso'
            if ($Signal -eq 'INT')
            {
                $Text | Should -Match '(?m)^last line of prod_'
                $Text | Should -Match 'PowerShell transcript end'
                Get-Content -LiteralPath $Screen -Raw | Should -Match '(?m)last line of prod_'
            }
        }
    }

    It 'says at the end how many lines were left out' {
        $script:RdaMaskedScreen = script:New-Screen
        try
        {
            $null = $script:RdaMaskedScreen.Fault()
            $null = $script:RdaMaskedScreen.Fault()
            $First = @(Write-RdaMaskFaultCount 6>&1 | ForEach-Object { [string]$_ })
            $First | Should -Be @('WARNING: 2 line(s) of this run could not be masked and are left out of the screen and the logs.')
            @(Write-RdaMaskFaultCount 6>&1).Count | Should -Be 0
        }
        finally { $script:RdaMaskedScreen = $null }
    }

    It 'counts the lines of the streams with its own, and a stream says nothing itself' {
        try
        {
            $script:RdaMaskedScreen = script:New-Screen
            $script:RdaMaskedScreen.HandsOver = $true
            foreach ($Line in 1..3) { $null = $script:RdaMaskedScreen.Fault() }
            @(Write-RdaMaskFaultCount 6>&1).Count | Should -Be 0
            # As the stream's summary file gives it to the run that started the stream.
            $Summary = [pscustomobject]@{ Masked = Get-RdaMaskTotal } | ConvertTo-Json -Depth 6 | ConvertFrom-Json
            $script:RdaMaskedScreen = script:New-Screen
            $null = $script:RdaMaskedScreen.Fault()
            Add-RdaStreamMaskTotal -Summary $Summary
            Add-RdaStreamMaskTotal -Summary $Summary
            # A summary without it, or with something else in its place, adds nothing.
            foreach ($Other in $null, [pscustomobject]@{ Id = 1 }, [pscustomobject]@{ Masked = $null }, [pscustomobject]@{ Masked = [pscustomobject]@{ LeftOut = 'x'; Unsaved = 'x' } }) { Add-RdaStreamMaskTotal -Summary $Other }
            @(Write-RdaMaskFaultCount 6>&1 | ForEach-Object { [string]$_ }) | Should -Be @('WARNING: 7 line(s) of this run could not be masked and are left out of the screen and the logs.')
        }
        finally { $script:RdaMaskedScreen = $null }
        Get-RdaMaskTotal | Should -BeNullOrEmpty
    }

    It 'shows the warnings of a person''s sign-in with tokens, the device code among them, no list of subscriptions, and passes its error on' {
        $script:Settings = [System.Collections.Generic.List[string]]::new()
        $script:Session = $null
        $script:NoSetting = $false
        function Get-AzConfig { [CmdletBinding()] param([switch]$LoginExperienceV2, [string]$Scope) $null = $LoginExperienceV2, $Scope; if ($script:NoSetting) { throw 'stand-in: no such setting' }; if ($script:Session) { [pscustomobject]@{ Value = $script:Session } } }
        function Update-AzConfig { [CmdletBinding()] param([string]$LoginExperienceV2, [string]$Scope) $Scope | Should -Be 'Process'; $script:Session = $LoginExperienceV2; $script:Settings.Add($LoginExperienceV2); [pscustomobject]@{ Value = $LoginExperienceV2 } }
        function Clear-AzConfig { [CmdletBinding()] param([switch]$LoginExperienceV2, [string]$Scope) $null = $LoginExperienceV2; $Scope | Should -Be 'Process'; $script:Session = $null; $script:Settings.Add('cleared') }
        function Connect-AzAccount
        {
            [CmdletBinding()] param($Tenant, [switch]$UseDeviceAuthentication)
            # The list of subscriptions, which the setting turns off, and a line with no address.
            if ($script:Session -ne 'Off') { $PSCmdlet.WriteInformation('[1] contoso-finance Contoso Retail', [string[]]@('PSHOST')) }
            $PSCmdlet.WriteInformation('Retrieving the subscriptions of Fabrikam Holding...', [string[]]@('PSHOST'))
            # As a cmdlet does: not through a Write-Warning of this session.
            $PSCmdlet.WriteWarning("open https://microsoft.com/devicelogin and enter the code FKQ7XWPL3 for $Tenant contoso-finance")
            if (-not $UseDeviceAuthentication) { throw [System.InvalidOperationException]::new('the sign-in was cancelled') }
            [pscustomobject]@{ Account = 'kept back' }
        }
        $script:RdaMaskedScreen = script:New-Screen
        try
        {
            Enable-RdaMaskedCommand
            $Out = @(Invoke-RdaPersonSignIn -Parameters @{ Tenant = 'T'; UseDeviceAuthentication = $true } 3>&1 6>&1 | ForEach-Object { [string]$_ })
            $Out | Should -Be @("open https://microsoft.com/devicelogin and enter the code FKQ7XWPL3 for T $($script:FinanceToken)")
            # The setting of the caller's session: not set, then set.
            $script:Settings | Should -Be @('Off', 'cleared')
            $script:Session = 'On'
            $null = Invoke-RdaPersonSignIn -Parameters @{ Tenant = 'T'; UseDeviceAuthentication = $true } 3>&1 6>&1
            $script:Settings | Should -Be @('Off', 'cleared', 'Off', 'On')
            # An Az.Accounts without that setting has no list.
            $script:NoSetting = $true
            @(Invoke-RdaPersonSignIn -Parameters @{ Tenant = 'T'; UseDeviceAuthentication = $true } 3>&1 6>&1).Count | Should -Be 1
            $script:NoSetting = $false
            $Caught = try { Invoke-RdaPersonSignIn -Parameters @{ Tenant = 'T' } 3>$null; $null } catch { $_.Exception }
            $Caught | Should -BeOfType [System.InvalidOperationException]
        }
        finally
        {
            foreach ($Name in 'Write-Host', 'Write-Warning', 'Write-Verbose', 'Write-Debug', 'Write-Error', 'Write-Progress', 'Read-Host', 'Get-Error', 'Start-Transcript', 'Stop-Transcript') { Remove-Item -LiteralPath ('Function:' + $Name) -ErrorAction SilentlyContinue }
            $script:RdaMaskedScreen = $null
        }
        # Without -Obfuscate every line is Az's own, as it is, and no setting is touched.
        $script:Settings.Clear()
        $script:Session = $null
        @(Invoke-RdaPersonSignIn -Parameters @{ Tenant = 'T'; UseDeviceAuthentication = $true } 3>&1 6>&1 | ForEach-Object { [string]$_ }) | Should -Be @('[1] contoso-finance Contoso Retail', 'Retrieving the subscriptions of Fabrikam Holding...', 'open https://microsoft.com/devicelogin and enter the code FKQ7XWPL3 for T contoso-finance')
        $script:Settings.Count | Should -Be 0
    }

    It 'shows the device code when Az gives it as an information record, whole and in its colours' {
        $Code = "$([char]27)[1;36m[Login to Azure]$([char]27)[0m To sign in, use a web browser to open the page $([char]27)[4mhttps://microsoft.com/devicelogin$([char]27)[0m and enter the code FKQ7XWPL3 to authenticate."
        function Get-AzConfig { throw 'stand-in: no such setting' }
        function Connect-AzAccount { [CmdletBinding()] param() $PSCmdlet.WriteInformation($Code, [string[]]@('PSHOST')); $PSCmdlet.WriteInformation('[2] contoso-finance', [string[]]@('PSHOST')) }
        $script:RdaMaskedScreen = script:New-Screen
        try
        {
            Enable-RdaMaskedCommand
            @(Invoke-RdaPersonSignIn -Parameters @{} 6>&1 | ForEach-Object { [string]$_ }) | Should -Be @($Code)
        }
        finally
        {
            foreach ($Name in 'Write-Host', 'Write-Warning', 'Write-Verbose', 'Write-Debug', 'Write-Error', 'Write-Progress', 'Read-Host', 'Get-Error', 'Start-Transcript', 'Stop-Transcript') { Remove-Item -LiteralPath ('Function:' + $Name) -ErrorAction SilentlyContinue }
            $script:RdaMaskedScreen = $null
        }
    }

    It 'puts a token in place of the name of a tenant that Entra gives in an error: <Text>' -ForEach @(
        @{ Text = "AADSTS50020: User account '{EmailHidden}' from identity provider 'https://sts.windows.net/' does not exist in tenant 'Zephyr Holding' and cannot access the application."; Name = 'Zephyr Holding' }
        @{ Text = "AADSTS700016: Application with identifier 'x' was not found in the directory 'Orchard & O'Neil A/S'. This can happen if the application has not been installed."; Name = "Orchard & O'Neil A/S" }
        @{ Text = '{"error":"invalid","tenant":"Zephyr Holding","code":1}'; Name = 'Zephyr Holding' }
    ) {
        $script:RdaMaskedScreen = script:New-Screen
        try
        {
            $Shown = Protect-RdaText -Text $Text
            $Shown | Should -Match '(?:tenant|directory)[^\w]{2,4}name_[0-9a-f-]{36}[\x27"]'
            foreach ($Word in $Name -split "[ &'/]+" | Where-Object { $_.Length -gt 1 }) { $Shown | Should -Not -Match ('(?-i)' + $Word) }
            # The rest of the line is the same.
            (($Shown -replace 'name_[0-9a-f-]{36}', $Name) -replace 'host_[0-9a-f-]{36}', 'sts.windows.net') | Should -BeExactly $Text
        }
        finally { $script:RdaMaskedScreen = $null }
    }

    It 'leaves a line of the tool whole that names no tenant after these words: <_>' -ForEach @(
        "Could not read the directory '~/InventoryReports/out': access denied"
        "No usable sign-in for tenant '(none given)'. Run 'Connect-AzAccount' yourself."
        "Get-AzSubscription -TenantId <tenant>: use 'Connect-AzAccount -Tenant <tenant>' for a tenant 'common' cannot reach"
        "the tenant's key names this tenant's files in the inventory folder"
    ) {
        $script:RdaMaskedScreen = script:New-Screen
        try { Protect-RdaText -Text $_ | Should -BeExactly $_ }
        finally { $script:RdaMaskedScreen = $null }
    }

    It 'relays the output of a stream and the warnings of a cmdlet through the same commands' {
        $script:RdaMaskedScreen = script:New-Screen
        try
        {
            Enable-RdaMaskedCommand
            $Out = @(& { Write-Host 'host contoso-finance' -ForegroundColor Green; Write-Warning 'warning contoso-finance'; 'text contoso-finance' } *>&1 | Write-RdaRelayed 6>&1 3>&1 | ForEach-Object { [string]$_ })
            $Out | Should -Be @("host $($script:FinanceToken)", "warning $($script:FinanceToken)", "text $($script:FinanceToken)")
            $Out = @(& { Write-Host 'one ' -NoNewline -ForegroundColor Green } *>&1 | Write-RdaRelayed 6>&1)
            $Out[0].MessageData.ForegroundColor | Should -Be ([System.ConsoleColor]::Green)
            $Out[0].MessageData.NoNewLine | Should -BeTrue
            # From a real background job: Receive-Job prints its Write-Host lines and warnings
            # itself, so they are not printed again; the transcript holds every line once.
            $Job = Start-Job -ScriptBlock { Write-Host 'from the job'; Write-Host 'one ' -NoNewline -ForegroundColor Green; Write-Host 'line'; Write-Warning 'warning contoso-finance'; 'text contoso-finance' }
            $null = Wait-Job -Job $Job
            $File = Join-Path $script:Base 'relay.txt'
            $script:RdaMaskedScreen.OpenTranscript($File)
            $Out = @(foreach ($Drain in 1, 2) { Add-RdaJobWarning -Jobs $Job; Receive-Job -Job $Job *>&1 | Write-RdaRelayed -FromJob 6>&1 3>&1 })
            Remove-Job -Job $Job
            $null = $script:RdaMaskedScreen.CloseTranscript()
            @($Out | ForEach-Object { [string]$_ }) | Should -Be @("text $($script:FinanceToken)")
            $Kept = [string[]]@(Get-Content -LiteralPath $File)
            foreach ($Want in 'from the job', 'one line', "WARNING: warning $($script:FinanceToken)", "text $($script:FinanceToken)") { @($Kept -ceq $Want).Count | Should -Be 1 -Because $Want }
            $Kept = @(& { [pscustomobject]@{ Account = 'kept' }; Write-Warning 'x' } 3>&1 | Write-RdaRelayed -PassThru 3>$null)
            $Kept.Count | Should -Be 1
            $Kept[0].Account | Should -BeExactly 'kept'
        }
        finally
        {
            $script:RdaMaskedScreen = $null
            foreach ($Name in 'Write-Host', 'Write-Warning', 'Write-Verbose', 'Write-Debug', 'Write-Error', 'Write-Progress', 'Read-Host', 'Get-Error', 'Start-Transcript', 'Stop-Transcript') { Remove-Item -LiteralPath ('Function:' + $Name) -ErrorAction SilentlyContinue }
        }
        (Get-Command -Name 'Write-Host').CommandType | Should -Be 'Cmdlet'
    }
}

Describe 'Without a masked run' {

    It 'every function gives the text back as it is' {
        $Global:RdaMaskedScreen = $null
        Protect-RdaText -Text 'Contoso Retail (EU)' | Should -BeExactly 'Contoso Retail (EU)'
        Get-RdaScreenLine -Text 'Contoso Retail (EU)' | Should -BeExactly 'Contoso Retail (EU)'
    }
}
