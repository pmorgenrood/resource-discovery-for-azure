# Requires -Modules Pester
# =============================================================================
# MaskedRunTyped.Tests.ps1
#
# What a person types is known to a -Obfuscate run from its first line: the
# resource group and the app id of a direct run show as tokens, the group with the
# token the report has. Each command a -Obfuscate run prints works as it is typed,
# with its tokens, on the machine of that run. A token that no names file holds
# stops the run before it writes anything.
#
# The seam: the whole tool as its own pwsh process against stand-in Azure
# (Tests/Helpers/WholeRunHarness.ps1). The wrapper, and a direct run with no
# -OutputDirectory, write to C:\InventoryReports on Windows, so these tests do not
# run there. Made-up names and placeholder ids only.
#
# Run with:
#   Invoke-Pester ./Tests/MaskedRunTyped.Tests.ps1 -Output Detailed
# =============================================================================

BeforeAll {
    $TmpBase = if ($env:TMPDIR) { $env:TMPDIR } elseif ($env:TEMP) { $env:TEMP } else { '/tmp' }
    $script:TestBase = Join-Path $TmpBase ('MaskedRunTyped_' + [guid]::NewGuid().ToString().Substring(0, 8))
    New-Item -ItemType Directory -Path $script:TestBase -Force | Out-Null
    . (Join-Path $PSScriptRoot 'Helpers/WrapperProcessHarness.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/WholeRunHarness.ps1')
    $script:Tenant = '12345678-1234-1234-1234-123456789012'
    $script:Alder = '11111111-aaaa-bbbb-cccc-111111111111'
    $script:Birch = '22222222-aaaa-bbbb-cccc-222222222222'
    $script:App = '77777777-aaaa-bbbb-cccc-777777777777'
    $script:Guid = '[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}'
    if (-not $IsWindows) { $script:Tool = New-RdaWholeRunTool -TestBase $script:TestBase }

    # The case folder and its scenario file: the first subscription's usage cannot be read, so a run of it names the command that collects it again.
    function script:New-Case
    {
        param([string]$Case, [switch]$StopSecond, [string]$Group = 'rg-heron-a')
        $CaseHome = Join-Path $script:TestBase $Case
        New-Item -ItemType Directory -Path $CaseHome -Force | Out-Null
        $File = Join-Path $CaseHome 'scenario.json'
        $ScenarioJson = [pscustomobject]@{
            Tenant        = $script:Tenant
            Subscriptions = @([pscustomobject]@{ Id = $script:Alder; Name = 'Alder Retail'; Vm = 'kestrel-a-01'; Rg = $Group }, [pscustomobject]@{ Id = $script:Birch; Name = 'Birch Payroll'; Vm = 'kestrel-b-02'; Rg = 'rg-heron-b' })
            UsageFaults   = [pscustomobject]@{ $script:Alder = 'stand-in: the usage cannot be read' }
            StopFaults    = if ($StopSecond) { [pscustomobject]@{ $script:Birch = 'Machine {1} gave no answer' } } else { [pscustomobject]@{} }
        } | ConvertTo-Json -Depth 5
        Set-Content -LiteralPath $File -Value ([string]$ScenarioJson) -Encoding utf8
        return [pscustomobject]@{ Home = $CaseHome; Scenario = $File; Root = (Join-Path $CaseHome 'InventoryReports'); SignedIn = (Join-Path $CaseHome 'signed-in.txt') }
    }

    function script:Invoke-Typed
    {
        param([object]$Case, [string]$Text)
        # What a person answers where the command asks for the secret.
        $Run = Invoke-RdaWholeDirectRun -Tool $script:Tool -CaseHome $Case.Home -Scenario $Case.Scenario -ArgumentText $Text.Replace('(Read-Host -AsSecureString)', '([securestring]::new())') -TimeoutSeconds 240
        $Run | Add-Member -NotePropertyName Why -NotePropertyValue ("$Text`n" + ([string[]]$Run.Text -join "`n") + "`n" + $Run.Error)
        return $Run
    }

    # Each command of the tool a run printed, once.
    function script:Get-PrintedCommand
    {
        param([object]$Run)
        return @([string[]]$Run.Text | ForEach-Object { if ($_ -match '(?:^\s*|: )(\./(?:ResourceInventory|Run-AllSubscriptions)\.ps1 .*)$') { $Matches[1].Trim() } } | Sort-Object -Unique)
    }

    # Each line of the screen and of the text files that holds a real value.
    function script:Get-RealText
    {
        param([object]$Case, [object]$Run)
        $Real = 'alder', 'birch', 'kestrel', 'heron', "gr`u{00FC}n", '11111111', '22222222', '77777777', $script:Tenant, $Case.Home
        $Lines = @($Run.Text) + $Run.Error + @(Get-ChildItem -LiteralPath $Case.Home -Recurse -File -Force | Where-Object { $_.Extension -in '.txt', '.log' -and $_.Name -notlike '.*' -and $_.Name -ne 'signed-in.txt' } | ForEach-Object { Get-Content -LiteralPath $_.FullName })
        foreach ($Line in $Lines) { foreach ($Value in $Real) { if (([string]$Line).IndexOf($Value, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { [string]$Line; break } } }
    }

    function script:Get-NameRow
    {
        param([string]$Folder, [string]$Name)
        return @(Get-ChildItem -LiteralPath $Folder -Filter 'PrivateNames_*.csv' -File | ForEach-Object { Import-Csv -LiteralPath $_.FullName } | Where-Object { $_.Name -eq $Name -or $_.Id -eq $Name })
    }
}

AfterAll {
    if ($script:TestBase -and (Test-Path -LiteralPath $script:TestBase)) { Remove-Item -LiteralPath $script:TestBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Describe 'A direct -Obfuscate run with -ResourceGroup and -Appid' -Skip:$IsWindows {

    It 'shows one token for the group, the one of the report, and its printed command collects the same group again (<What>)' -ForEach @(
        @{ What = 'the default folder'; Out = ''; Group = 'rg-heron-a' }
        @{ What = 'a folder of its own'; Out = 'my reports'; Group = 'rg-heron-a' }
        @{ What = 'a name with other letters than a to z'; Out = ''; Group = "gr`u{00FC}n-heron-(1)" }
    ) {
        $Case = script:New-Case -Case ('direct-' + $Out.Replace(' ', '-') + $Group.Length) -Group $Group
        $Folder = if ($Out) { Join-Path $Case.Home $Out } else { $Case.Root }
        $OutText = if ($Out) { " -OutputDirectory '$Folder'" } else { '' }
        $Run = script:Invoke-Typed -Case $Case -Text "-TenantID $($script:Tenant) -SubscriptionID $($script:Alder) -ResourceGroup '$($Group.ToUpperInvariant())' -Appid $($script:App) -Secret (Read-Host -AsSecureString) -Obfuscate$OutText"
        $Run.ExitCode | Should -Be 3 -Because $Run.Why
        script:Get-RealText -Case $Case -Run $Run | Should -BeNullOrEmpty
        $Token = @(script:Get-NameRow -Folder $Folder -Name $Group | ForEach-Object Token | Sort-Object -Unique)
        $Token.Count | Should -Be 1 -Because $Run.Why
        [string[]]$Run.Text -join "`n" | Should -Match ('And from Resource Group: ' + $Token[0])
        $Dictionary = @(Get-ChildItem -LiteralPath $Folder -Recurse -Filter 'ObfuscationDictionary_*.json' -File)
        $Dictionary.Count | Should -Be 1
        (Get-Content -LiteralPath $Dictionary[0].FullName -Raw).Contains($Token[0]) | Should -BeTrue
        [string[]]$Run.Text -join "`n" | Should -Match 'Resources collected: 2 '

        $Commands = @(script:Get-PrintedCommand -Run $Run)
        $Commands.Count | Should -BeGreaterThan 0 -Because $Run.Why
        foreach ($Command in $Commands)
        {
            $Command | Should -Match ("-ResourceGroup '{0}' -Appid '{1}'" -f $Token[0], $script:Guid)
            Remove-Item -LiteralPath $Case.SignedIn
            $Again = script:Invoke-Typed -Case $Case -Text $Command
            $Again.ExitCode | Should -Be 3 -Because $Again.Why
            [string[]]$Again.Text -join "`n" | Should -Match 'Resources collected: 2 ' -Because 'the query names the real group'
            [string[]]$Again.Text -join "`n" | Should -Match ('And from Resource Group: ' + $Token[0]) -Because 'a run keeps the token it was given'
            Get-Content -LiteralPath $Case.SignedIn | Should -Contain ('{0} {1}' -f $script:App, $script:Tenant)
            script:Get-RealText -Case $Case -Run $Again | Should -BeNullOrEmpty
            # Its own printed command is the same one.
            @(script:Get-PrintedCommand -Run $Again) | Should -Contain $Command
        }
    }

    It 'takes the token of the dictionary for the group, and its printed command names that dictionary' {
        $Case = script:New-Case -Case 'seeded'
        $First = script:Invoke-Typed -Case $Case -Text "-TenantID $($script:Tenant) -SubscriptionID $($script:Alder) -Obfuscate"
        $First.ExitCode | Should -Be 3 -Because $First.Why
        $Dictionary = @(Get-ChildItem -LiteralPath $Case.Root -Recurse -Filter 'ObfuscationDictionary_*.json' -File)[0].FullName
        $Seeded = [string]@((Get-Content -LiteralPath $Dictionary -Raw) -split '"' | Where-Object { $_ -match "/resourcegroups/((?:prod|nonprod)_$($script:Guid))" } | ForEach-Object { $null = $_ -match "/resourcegroups/((?:prod|nonprod)_$($script:Guid))"; $Matches[1] })[0]
        $Seeded | Should -Not -BeNullOrEmpty
        $Run = script:Invoke-Typed -Case $Case -Text "-TenantID $($script:Tenant) -SubscriptionID $($script:Alder) -ResourceGroup rg-heron-a -Obfuscate -ObfuscationDictionary '$Dictionary'"
        $Run.ExitCode | Should -Be 3 -Because $Run.Why
        script:Get-RealText -Case $Case -Run $Run | Should -BeNullOrEmpty
        $Command = @(script:Get-PrintedCommand -Run $Run)
        $Command.Count | Should -BeGreaterThan 0
        $Command[0] | Should -Match ("-ResourceGroup '{0}'" -f $Seeded)
        $Again = script:Invoke-Typed -Case $Case -Text $Command[0]
        $Again.ExitCode | Should -Be 3 -Because $Again.Why
        [string[]]$Again.Text -join "`n" | Should -Match 'Resources collected: 2 '
        [string[]]$Again.Text -join "`n" | Should -Match ('And from Resource Group: ' + $Seeded)
    }

    It 'stops before it writes anything for a token of <Name> that no names file holds (<Kind>)' -ForEach @(
        @{ Name = 'ResourceGroup'; Kind = 'masked'; Value = 'prod_5c1e7a90-0000-4000-8000-000000000001'; What = 'name'; Switch = ' -Obfuscate' }
        @{ Name = 'ResourceGroup'; Kind = 'plain'; Value = 'name_5c1e7a90-0000-4000-8000-000000000001'; What = 'name'; Switch = '' }
        @{ Name = 'Appid'; Kind = 'masked'; Value = 'id_5c1e7a90-0000-4000-8000-000000000001'; What = 'id'; Switch = ' -Obfuscate' }
        @{ Name = 'SubscriptionID'; Kind = 'masked'; Value = 'prod_5c1e7a90-0000-4000-8000-000000000001'; What = 'id'; Switch = ' -Obfuscate' }
    ) {
        $Case = script:New-Case -Case ('unknown-{0}-{1}' -f $Name, $Kind)
        $Rest = if ($Name -eq 'SubscriptionID') { '' } else { " -SubscriptionID $($script:Alder)" }
        $Run = script:Invoke-Typed -Case $Case -Text "-TenantID $($script:Tenant)$Rest -$Name $Value$Switch"
        $Run.ExitCode | Should -Be 1 -Because $Run.Why
        $Text = [string[]]$Run.Text -join "`n"
        $Text | Should -Match ("ERROR: -{0} '{1}' cannot be used: it is a token of a masked run, and no PrivateNames_\*\.csv file in .* holds it\. The run stopped before creating or writing any file \(exit 1\)\." -f $Name, $Value)
        $Text | Should -Match ('Next: use the machine of that masked run, or pass the real {0}\.' -f $What)
        $Text | Should -Not -Match 'safe to share'
        Test-Path -LiteralPath $Case.Root | Should -BeFalse
    }
}

Describe 'The commands a -Obfuscate run of the wrapper prints' -Skip:$IsWindows {

    It 'work as printed' {
        $Case = script:New-Case -Case 'wrapper' -StopSecond
        $Run = script:Invoke-Typed -Case $Case -Text "./Run-AllSubscriptions.ps1 -TenantID $($script:Tenant) -ParallelStreams 1 -Obfuscate"
        $Run.ExitCode | Should -Not -Be 0 -Because $Run.Why
        script:Get-RealText -Case $Case -Run $Run | Should -BeNullOrEmpty
        $Commands = @(script:Get-PrintedCommand -Run $Run)
        $Commands.Count | Should -BeGreaterThan 0 -Because $Run.Why
        foreach ($Command in $Commands)
        {
            $Again = script:Invoke-Typed -Case $Case -Text $Command
            $Again.ExitCode | Should -Be $Run.ExitCode -Because $Again.Why
            [string[]]$Again.Text -join "`n" | Should -Match '(?m)^Subscriptions to process: 2$' -Because 'it finds the tenant and collects'
            script:Get-RealText -Case $Case -Run $Again | Should -BeNullOrEmpty
        }
    }
}

Describe 'A resource group typed as a token' {

    BeforeAll {
        $script:RepoRoot = Split-Path $PSScriptRoot -Parent
        . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
        . (Join-Path $script:RepoRoot 'Functions/MaskedScreen.Functions.ps1')
        Initialize-RdaMaskedScreenType
        $script:Files = Join-Path $script:TestBase 'files'
        New-Item -ItemType Directory -Path $script:Files | Out-Null
        $Rows = @('"Token","Kind","Name","Id"'
            ('"prod_aaaa0000-0000-4000-8000-000000000001","Resource group","rg-heron","/subscriptions/{0}/resourcegroups/rg-heron"' -f $script:Alder)
            ('"prod_aaaa0000-0000-4000-8000-000000000001","Resource group","RG-Heron","/subscriptions/{0}/resourcegroups/RG-Heron"' -f $script:Birch)
            ('"prod_aaaa0000-0000-4000-8000-000000000002","Resource","vm-1","/subscriptions/{0}/resourcegroups/rg-heron/providers/x/y/vm-1"' -f $script:Alder)
            '"name_aaaa0000-0000-4000-8000-000000000003","Name","rg-owl",""'
            ('"prod_aaaa0000-0000-4000-8000-000000000004","Resource group","rg-käse","/subscriptions/{0}/resourcegroups/rg-käse"' -f $script:Alder)
            ('"prod_aaaa0000-0000-4000-8000-000000000005","Resource group","rg-heron.","/subscriptions/{0}/resourcegroups/rg-heron."' -f $script:Alder))
        Set-Content -LiteralPath (Join-Path $script:Files 'PrivateNames_aaaa0000.csv') -Value $Rows -Encoding utf8
    }

    It 'is the group of the subscription of the run' {
        (Resolve-RdaTypedGroup -Value 'prod_aaaa0000-0000-4000-8000-000000000001' -SubscriptionID $script:Alder -InventoryRoot $script:Files).Value | Should -BeExactly 'rg-heron'
        (Resolve-RdaTypedGroup -Value 'prod_aaaa0000-0000-4000-8000-000000000001' -SubscriptionID $script:Birch -InventoryRoot $script:Files).Value | Should -BeExactly 'RG-Heron'
        (Resolve-RdaTypedGroup -Value 'name_aaaa0000-0000-4000-8000-000000000003' -SubscriptionID $script:Birch -InventoryRoot $script:Files).Value | Should -BeExactly 'rg-owl'
        (Resolve-RdaTypedGroup -Value 'prod_aaaa0000-0000-4000-8000-000000000004' -SubscriptionID $script:Alder -InventoryRoot $script:Files).Value | Should -BeExactly 'rg-käse'
    }

    It 'is looked up in the exact form of a token only: <Text>' -ForEach @(@{ Text = 'rg-heron' }, @{ Text = 'aaaa0000-0000-4000-8000-000000000001' }, @{ Text = 'prod_aaaa0000' }, @{ Text = 'my_prod_aaaa0000-0000-4000-8000-000000000001' }, @{ Text = '' }) {
        $Got = Resolve-RdaTypedGroup -Value $Text -SubscriptionID $script:Alder -InventoryRoot $script:Files
        $Got.Value | Should -BeExactly $Text
        $Got.Known | Should -BeFalse
        $Got.Problem | Should -BeNullOrEmpty
    }

    It 'is refused when it is no group of a file, or a name the parameter does not take' {
        (Resolve-RdaTypedGroup -Value 'prod_aaaa0000-0000-4000-8000-000000000002' -SubscriptionID $script:Alder -InventoryRoot $script:Files).Problem | Should -Match 'no PrivateNames_\*\.csv file'
        (Resolve-RdaTypedGroup -Value 'prod_aaaa0000-0000-4000-8000-000000000005' -SubscriptionID $script:Alder -InventoryRoot $script:Files).Problem | Should -BeExactly 'the name behind this token has signs that -ResourceGroup does not take'
    }

    It 'gives the tenant one token when it is typed as a domain name, with any ending' {
        try
        {
            $script:RdaMaskedScreen = [RdaMaskedScreen.ScreenV1]::new('/home/ola', [string[]]@(), [string[]]@('tenant'), [string[]]@(), [string[]]@())
            Add-RdaMaskedTenant -TenantID 'heron-bank.se' -InventoryRoot $script:Files
            Protect-RdaText -Text 'tenant heron-bank.se, heron-bank.se' | Should -Match ('^tenant (tenant_' + $script:Guid + '), \1$')
        }
        finally { $script:RdaMaskedScreen = $null }
    }
}
