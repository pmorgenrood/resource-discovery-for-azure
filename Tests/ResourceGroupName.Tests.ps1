# The names -ResourceGroup of ResourceInventory.ps1 takes
# Run with: Invoke-Pester ./Tests/ResourceGroupName.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Azure allows letters and digits of every language in the name of a resource
# group, with underscores, hyphens, periods (not at the end) and parentheses,
# 1 to 90 characters:
# https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/resource-name-rules
# A pattern of a to z alone keeps those resource groups from being collected.
# The name is typed by a person and is put inside the quotes of Resource Graph
# queries, in the path of a role check and in printed commands, so everything
# that is no such name is refused before a query or a path is built.
#
# The seams: the parameter as ResourceInventory.ps1 declares it (read from the
# script, and the script itself for refused names), the resource count query of
# Functions/Common.Functions.ps1, the role check's path, and the two compares
# that say whether a scope or a usage row belongs to the resource group. No
# live Azure. Characters outside ASCII are written by their code.

BeforeDiscovery {
    $script:Allowed = @(
        @{ Case = 'letters, digits and each allowed sign'; Name = 'Rg_1-a.b(c)' }
        @{ Case = 'German'; Name = "gr`u{00FC}n-stra`u{00DF}e" }
        @{ Case = 'Turkish'; Name = "`u{0130}stanbul-`u{0131}" }
        @{ Case = 'Cyrillic'; Name = "`u{0413}`u{0440}`u{0443}`u{043F}`u{043F}`u{0430}" }
        @{ Case = 'Chinese'; Name = "`u{8D44}`u{6E90}`u{7EC4}-1" }
        @{ Case = 'Japanese'; Name = "`u{30EA}`u{30BD}`u{30FC}`u{30B9}" }
        @{ Case = 'Arabic letters and digits'; Name = "`u{0645}`u{0648}`u{0631}`u{062F}-`u{0661}`u{0662}" }
        @{ Case = 'a period at the start'; Name = '.rg' }
        @{ Case = '90 characters'; Name = "`u{00FC}" * 90 }
    )
    $script:Refused = @(
        @{ Case = 'a single quote'; Name = "rg'" }
        @{ Case = 'a query after a quote'; Name = "rg' or 1==1 //" }
        @{ Case = 'a double quote'; Name = 'rg"' }
        @{ Case = 'a typographic quote'; Name = "rg`u{2019}" }
        @{ Case = 'a wide quote'; Name = "rg`u{FF07}" }
        @{ Case = 'a square bracket'; Name = 'rg[1]' }
        @{ Case = 'a curly bracket'; Name = 'rg{0}' }
        @{ Case = 'a line break at the end'; Name = "rg`n" }
        @{ Case = 'a line break inside'; Name = "rg`nrg" }
        @{ Case = 'a carriage return'; Name = "rg`r" }
        @{ Case = 'a line separator'; Name = "rg`u{2028}" }
        @{ Case = 'a tab'; Name = "r`tg" }
        @{ Case = 'a space'; Name = 'r g' }
        @{ Case = 'a star'; Name = 'rg*' }
        @{ Case = 'a question mark'; Name = 'rg?' }
        @{ Case = 'a slash'; Name = 'rg/providers' }
        @{ Case = 'a backslash'; Name = 'rg\x' }
        @{ Case = 'a percent sign'; Name = 'rg%2F' }
        @{ Case = 'a hash'; Name = 'rg#x' }
        @{ Case = 'a pipe'; Name = 'rg|x' }
        @{ Case = 'a dollar sign'; Name = 'rg$x' }
        @{ Case = 'a period at the end'; Name = 'rg.' }
        @{ Case = 'the folder above'; Name = '..' }
        @{ Case = 'an emoji'; Name = "rg`u{1F600}" }
        @{ Case = 'a letter and a separate accent'; Name = "e`u{0301}" }
        @{ Case = 'a character of no width'; Name = "r`u{200B}g" }
        @{ Case = '91 characters'; Name = 'a' * 91 }
    )
}

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    $script:Main = Join-Path $script:RepoRoot 'ResourceInventory.ps1'
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')

    # A function with the parameter as the script declares it.
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:Main, [ref]$null, [ref]$null)
    $Declared = @($Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'ResourceGroup' })
    $Declared | Should -HaveCount 1
    . ([scriptblock]::Create('function Get-GivenResourceGroup { param({0}) $ResourceGroup }'.Replace('{0}', $Declared[0].Extent.Text)))

    # Not mocked by name alone: the bounded call runs the command it is given in this session.
    function Invoke-AzRestMethod { param($Method, $Path, $Uri, $Payload) }
}

Describe 'The names -ResourceGroup takes' {
    It 'takes a name with <Case>' -ForEach $script:Allowed {
        Get-GivenResourceGroup -ResourceGroup $Name | Should -BeExactly $Name
    }

    It 'refuses a name with <Case>, at the start of the script and before the count query' -ForEach $script:Refused {
        { Get-GivenResourceGroup -ResourceGroup $Name } | Should -Throw '*Invalid resource group name*'
        { & $script:Main -ResourceGroup $Name } | Should -Throw '*Invalid resource group name*'
        Mock Invoke-RdaBoundedCommand { throw 'no query expected' }
        (Get-SubscriptionResourceCounts -SubscriptionIds @('sub-a') -ResourceGroup $Name).Count | Should -Be 0
        Should -Invoke Invoke-RdaBoundedCommand -Times 0 -Exactly
    }

    It 'takes a character when Char.IsLetterOrDigit does, or it is one of the four signs, and no other' {
        $Wrong = [System.Collections.Generic.List[string]]::new()
        $Pattern = @($Declared[0].Attributes | Where-Object { $_.TypeName.Name -eq 'ValidatePattern' })[0].PositionalArguments[0].Value
        $Rule = [regex]::new($Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        for ($i = 0; $i -le 0xFFFF; $i++)
        {
            $Char = [char]$i
            $Azure = [char]::IsLetterOrDigit($Char) -or '_-.()'.Contains($Char)
            if ($Rule.IsMatch($Char + 'a') -ne $Azure) { $Wrong.Add('{0:X4}' -f $i) }
        }
        $Wrong -join ' ' | Should -BeNullOrEmpty
    }

    It 'has one pattern for the parameter and for the count query' {
        $Pattern = @($Declared[0].Attributes | Where-Object { $_.TypeName.Name -eq 'ValidatePattern' })[0].PositionalArguments[0].Value
        (Get-Command Get-SubscriptionResourceCounts).Definition.Contains("-notmatch '$Pattern'") | Should -BeTrue
    }
}

Describe 'What a name becomes in a query, a path and a printed command' {
    It 'stays inside the two quotes of the count query, and the request body is ASCII, for a name with <Case>' -ForEach $script:Allowed {
        $script:Bodies = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-RdaBoundedCommand { $script:Bodies.Add([string]$Parameters.Payload); [pscustomobject]@{ StatusCode = 200; Content = '{"data":[{"subscriptionId":"sub-a","ResourceCount":3}]}' } }
        $Counts = Get-SubscriptionResourceCounts -SubscriptionIds @('sub-a') -ResourceGroup $Name
        $Counts['sub-a'] | Should -Be 3
        $script:Bodies | Should -HaveCount 1
        $script:Bodies[0] | Should -Match '\A[\x20-\x7E]+\z'
        ($script:Bodies[0] | ConvertFrom-Json).query | Should -BeExactly ("resources | where resourceGroup == '{0}' | summarize ResourceCount = count() by subscriptionId" -f $Name.ToLowerInvariant())
    }

    It 'is one segment of the role check''s path for a name with <Case>' -ForEach $script:Allowed {
        $script:Paths = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-RoleCheckGet { $script:Paths.Add($Path); [pscustomobject]@{ Status = 200; Items = @(); Body = $null; Error = $null } }
        $null = Get-SubscriptionRoleAccess -Item ([pscustomobject]@{ Id = 'sub-a'; Name = 'Sub A' }) -ResourceGroup $Name -CallerObjectId 'caller-oid'
        $OnGroup = @($script:Paths | Where-Object { $_ -like '*/resourceGroups/*' })
        $OnGroup | Should -HaveCount 1
        $Uri = [uri]::new([uri]'https://management.azure.com', $OnGroup[0])
        $Uri.Segments | Should -HaveCount 8 -Because $Uri.AbsoluteUri
        [uri]::UnescapeDataString($Uri.Segments[4].TrimEnd('/')) | Should -BeExactly $Name
        $Uri.Query | Should -Be '?api-version=2022-04-01'
    }

    It 'is one quoted value of the printed command for a name with <Case>' -ForEach $script:Allowed {
        $Command = Get-DirectRunRetryCommand -TenantID '12345678-1234-1234-1234-123456789012' -SubscriptionID '12345678-1234-1234-1234-123456789012' -ResourceGroup $Name -Settings @{}
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$null, [ref]$null)
        @($Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $Node.Value -ceq $Name }, $true)) | Should -HaveCount 1
    }
}

Describe 'Whether a scope or a usage row is of the resource group' {
    It 'tells <Name> from <Other>: <Same>' -ForEach @(
        @{ Name = 'RG-one'; Other = 'rg-ONE'; Same = $true }
        @{ Name = "GR`u{00DC}N"; Other = "gr`u{00FC}n"; Same = $true }
        @{ Name = "`u{0413}`u{0420}"; Other = "`u{0433}`u{0440}"; Same = $true }
        @{ Name = "stra`u{00DF}e"; Other = 'strasse'; Same = $false }
        @{ Name = 'strasse'; Other = "stra`u{00DF}e"; Same = $false }
        @{ Name = "`u{FF52}`u{FF47}"; Other = 'rg'; Same = $false }
        @{ Name = "`u{FB01}n"; Other = 'fin'; Same = $false }
        @{ Name = "`u{00E6}"; Other = 'ae'; Same = $false }
        @{ Name = "gr`u{00FC}n"; Other = 'grun'; Same = $false }
    ) {
        $Row = '/subscriptions/sub-a/resourceGroups/{0}/providers/Microsoft.Compute/disks/d1' -f $Other
        Test-ConsumptionResourceUriInResourceGroup -ResourceUri $Row -ResourceGroup $Name | Should -Be $Same
        $Kind = if ($Same) { 'target resource group' } else { 'resource group' }
        Get-RoleAssignmentScopeKind -Scope ('/subscriptions/sub-a/resourceGroups/{0}' -f $Other) -SubscriptionId 'sub-a' -ResourceGroup $Name | Should -Be $Kind
    }
}
