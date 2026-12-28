# What Windows PowerShell 5.1 reads of a script before the script's own version check
# Run with: Invoke-Pester ./Tests/WindowsPowerShellStart.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# Many Windows computers open Windows PowerShell 5.1 first. A script started
# there must say which PowerShell it needs. Before the first line of a script
# runs, 5.1 parses the whole file and builds its parameters, so one attribute
# value, type or operator that only a later PowerShell has ends the script with
# an error about that, and its version check never runs.
#
# There is no Windows PowerShell 5.1 on Linux, so the files are read here and
# held against what 5.1 has:
#   - The attributes with the values that can be set by name, and the short type
#     names: the list of Windows PowerShell 5.1.17763.316 that PSScriptAnalyzer
#     ships (compatibility_profiles/win-8_x64_10.0.17763.0_5.1.17763.316_x64_4.0.30319.42000_framework.json,
#     https://github.com/PowerShell/PSScriptAnalyzer). ErrorMessage came with PowerShell 6:
#     https://learn.microsoft.com/powershell/module/microsoft.powershell.core/about/about_functions_advanced_parameters
#   - The .NET types: those these scripts use there, each one in .NET Framework 4.5
#     (the "Applies to" part of its page, https://learn.microsoft.com/dotnet/api/).
#   - The operators and signs that came later:
#     https://learn.microsoft.com/powershell/scripting/whats-new/differences-from-windows-powershell
#
# A script with a #Requires line needs only a file that 5.1 can parse: 5.1 then
# prints its own message about that line, before it builds the parameters.

BeforeDiscovery {
    $script:AllScripts = @(Get-ChildItem -LiteralPath (Split-Path $PSScriptRoot -Parent) -Filter '*.ps1' -File | ForEach-Object { $_.Name })
    $script:OwnCheck = @($script:AllScripts | Where-Object { -not (Select-String -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) $_) -Pattern '^\s*#Requires\s+-Version' -Quiet) })
}

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent

    # Attribute = the values 5.1 lets a script set by name.
    $script:Attributes = @{
        Alias = @(); AllowEmptyCollection = @(); AllowEmptyString = @(); AllowNull = @(); ArgumentCompleter = @(); Credential = @(); PSTypeName = @(); SupportsWildcards = @()
        CmdletBinding = @('ConfirmImpact', 'DefaultParameterSetName', 'HelpUri', 'PositionalBinding', 'RemotingCapability', 'SupportsPaging', 'SupportsShouldProcess', 'SupportsTransactions')
        OutputType = @('ParameterSetName', 'ProviderCmdlet')
        Parameter = @('DontShow', 'HelpMessage', 'HelpMessageBaseName', 'HelpMessageResourceId', 'Mandatory', 'ParameterSetName', 'Position', 'ValueFromPipeline', 'ValueFromPipelineByPropertyName', 'ValueFromRemainingArguments')
        PSDefaultValue = @('Help', 'Value')
        ValidateCount = @(); ValidateDrive = @(); ValidateLength = @(); ValidateNotNull = @(); ValidateNotNullOrEmpty = @(); ValidateRange = @(); ValidateScript = @(); ValidateUserDrive = @()
        ValidatePattern = @('Options')
        ValidateSet = @('IgnoreCase')
        'Diagnostics.CodeAnalysis.SuppressMessage' = @('Category', 'CheckId', 'Justification', 'MessageId', 'Scope', 'Target')
    }
    $script:Types = @(
        'adsi', 'adsisearcher', 'array', 'bigint', 'bool', 'byte', 'char', 'cimclass', 'cimconverter', 'ciminstance', 'CimSession', 'cimtype', 'cultureinfo', 'datetime', 'decimal', 'double', 'float', 'guid', 'hashtable'
        'initialsessionstate', 'int', 'int16', 'int32', 'int64', 'ipaddress', 'IPEndpoint', 'long', 'mailaddress', 'NullString', 'ObjectSecurity', 'PhysicalAddress', 'powershell', 'psaliasproperty', 'pscredential', 'pscustomobject'
        'pslistmodifier', 'psmoduleinfo', 'psnoteproperty', 'psobject', 'psprimitivedictionary', 'psscriptmethod', 'psscriptproperty', 'psvariable', 'psvariableproperty', 'ref', 'regex', 'runspace', 'runspacefactory', 'sbyte'
        'scriptblock', 'securestring', 'single', 'string', 'switch', 'timespan', 'type', 'uint16', 'uint32', 'uint64', 'uri', 'version', 'void', 'WildcardPattern', 'wmi', 'wmiclass', 'wmisearcher', 'X500DistinguishedName', 'X509Certificate', 'xml'
        # .NET Framework types by their own name.
        'Nullable', 'Environment', 'Console', 'Collections.IDictionary', 'Diagnostics.Process', 'Management.Automation.SwitchParameter', 'Security.Principal.WindowsIdentity', 'Security.Principal.WindowsBuiltInRole'
    )
    $script:NewSigns = @('QuestionMark', 'QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'AndAnd', 'OrOr', 'Clean')

    # A type name in its parts: [Nullable[datetime]] is Nullable and datetime.
    function Get-TypePart
    {
        param($TypeName)
        if ($TypeName -is [System.Management.Automation.Language.ArrayTypeName]) { Get-TypePart $TypeName.ElementType }
        elseif ($TypeName -is [System.Management.Automation.Language.GenericTypeName]) { Get-TypePart $TypeName.TypeName; foreach ($Inner in $TypeName.GenericArguments) { Get-TypePart $Inner } }
        else { $TypeName.FullName -replace '^System\.' }
    }

    # What 5.1 cannot parse anywhere in a file.
    function Get-UnreadableSyntax
    {
        param([string]$Text)
        $Tokens = $null
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$Tokens, [ref]$null)
        $LastLine = 0
        foreach ($Token in $Tokens)
        {
            if ($script:NewSigns -contains [string]$Token.Kind) { 'line {0}: {1}' -f $Token.Extent.StartLineNumber, $Token.Text }
            if ($Token.Kind -eq 'Pipe' -and $Token.Extent.StartLineNumber -ne $LastLine) { 'line {0}: a line that starts with |' -f $Token.Extent.StartLineNumber }
            if ($Token.Kind -eq 'Number' -and $Token.Text -match '^(0b[01]|[0-9.]+(e[+-]?[0-9]+)?(u|y|s|n|uy|us|ul)([kmgtp]b)?$)') { 'line {0}: {1}' -f $Token.Extent.StartLineNumber, $Token.Text }
            if ($Token.Kind -notin 'NewLine', 'Comment') { $LastLine = $Token.Extent.EndLineNumber }
        }
        foreach ($Pipeline in $Ast.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.PipelineAst] -and $Node.Background }, $true)) { 'line {0}: & at the end' -f $Pipeline.Extent.StartLineNumber }
    }

    # Signs outside ASCII that 5.1 meets outside a comment. Without a byte order
    # mark it reads the file in the computer's own code page, so such a sign
    # becomes others, some of them quotation marks.
    function Get-UnreadableSign
    {
        param([byte[]]$Bytes)
        if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { return }
        $Text = [System.Text.Encoding]::UTF8.GetString($Bytes)
        $Tokens = $null
        $null = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$Tokens, [ref]$null)
        $Comments = @($Tokens | Where-Object { $_.Kind -eq 'Comment' })
        foreach ($Match in [regex]::Matches($Text, '[^\x00-\x7F]'))
        {
            if (-not @($Comments | Where-Object { $_.Extent.StartOffset -le $Match.Index -and $_.Extent.EndOffset -gt $Match.Index }).Count) { 'U+{0:X4} at {1}' -f [int]$Match.Value[0], $Match.Index }
        }
    }

    # The attributes, values set by name and types that 5.1 does not have, in the
    # param block and in each statement up to and with the version check.
    function Get-UnknownName
    {
        param([string]$Text)
        $Ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $Checks = @($Ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -match '(\$PSVersionTable\.PSVersion\.Minor|\$script:ThisPowerShell) -lt ' })
        if ($Checks.Count -ne 1) { return ('{0} version checks, not 1' -f $Checks.Count) }
        foreach ($Part in @($Ast.ParamBlock) + @($Ast.EndBlock.Statements | Where-Object { $_.Extent.StartOffset -le $Checks[0].Extent.StartOffset }))
        {
            foreach ($Node in $Part.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.AttributeBaseAst] -or $Node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true))
            {
                $Line = $Node.Extent.StartLineNumber
                if ($Node -isnot [System.Management.Automation.Language.AttributeAst])
                {
                    foreach ($Type in Get-TypePart $Node.TypeName) { if ($script:Types -notcontains $Type) { 'line {0}: type {1}' -f $Line, $Type } }
                    continue
                }
                $Name = $Node.TypeName.FullName -replace '^System\.(Management\.Automation\.)?' -replace 'Attribute$'
                if (-not $script:Attributes.ContainsKey($Name)) { 'line {0}: attribute {1}' -f $Line, $Name; continue }
                foreach ($Set in $Node.NamedArguments) { if ($script:Attributes[$Name] -notcontains $Set.ArgumentName) { 'line {0}: {1} of {2}' -f $Line, $Set.ArgumentName, $Name } }
                # 5.1 takes a lowest and a highest value, not a word such as 'Positive'.
                if ($Name -eq 'ValidateRange' -and $Node.PositionalArguments.Count -ne 2) { 'line {0}: ValidateRange with {1} value(s)' -f $Line, $Node.PositionalArguments.Count }
            }
        }
    }
}

Describe 'A script started in Windows PowerShell 5.1' {
    It '<_> has only syntax that 5.1 can parse' -ForEach $script:AllScripts {
        @(Get-UnreadableSyntax -Text ([System.IO.File]::ReadAllText((Join-Path $script:Root $_)))) | Should -BeNullOrEmpty
    }

    It '<_> has no sign outside ASCII, but for comments, unless it has a byte order mark' -ForEach $script:AllScripts {
        @(Get-UnreadableSign -Bytes ([System.IO.File]::ReadAllBytes((Join-Path $script:Root $_)))) | Should -BeNullOrEmpty
    }

    It '<_> has only attributes, their values and types that 5.1 has, up to its version check' -ForEach $script:OwnCheck {
        @(Get-UnknownName -Text ([System.IO.File]::ReadAllText((Join-Path $script:Root $_)))) | Should -BeNullOrEmpty
    }

    It 'reads the start of both scripts that start a run' -ForEach @(@{ Read = $script:OwnCheck }) {
        $Read | Should -Contain 'ResourceInventory.ps1'
        $Read | Should -Contain 'Run-AllSubscriptions.ps1'
    }
}

Describe 'What this test finds' {
    It 'finds <Case>' -ForEach @(
        @{ Case = 'ErrorMessage of ValidatePattern'; Param = "[ValidatePattern('a', ErrorMessage = 'b')][string]`$A"; Before = ''; Found = 'line 1: ErrorMessage of ValidatePattern' }
        @{ Case = 'a later attribute'; Param = '[ValidateNotNullOrWhiteSpace()][string]$A'; Before = ''; Found = 'line 1: attribute ValidateNotNullOrWhiteSpace' }
        @{ Case = 'a range given as a word'; Param = "[ValidateRange('Positive')][int]`$A"; Before = ''; Found = 'line 1: ValidateRange with 1 value(s)' }
        @{ Case = 'a later type inside another one'; Param = '[Nullable[semver]]$A'; Before = ''; Found = 'line 1: type semver' }
        @{ Case = 'a later type before the check'; Param = '$A'; Before = '$B = [semver]''7.2.0'''; Found = 'line 2: type semver' }
        @{ Case = 'nothing in what 5.1 has'; Param = "[Parameter(Mandatory)][ValidateSet('a', IgnoreCase = `$true)][string[]]`$A"; Before = '$B = [version]''7.2'''; Found = '' }
    ) {
        $Text = "param($Param)`n$Before`nif (`$PSVersionTable.PSVersion.Minor -lt 2) { exit 1 }`n`$C = [semver]'7.2.0'"
        @(Get-UnknownName -Text $Text) -join '; ' | Should -BeExactly $Found
    }

    It 'finds <_> as syntax' -ForEach @('$A ?? 1', '$A ??= 1', '${A}?.B', '${A}?[0]', '$A ? 1 : 2', 'a && b', 'a || b', "a`n  | b", 'a &', '0b11', '10u') {
        @(Get-UnreadableSyntax -Text $_) | Should -HaveCount 1
    }

    It 'finds no syntax in <_>' -ForEach @("a |`n  b", '& a', "a | ? { `$_ }", '0x1F; 10; 1.5; 1e3; 10kb; 5l; 5d', "'a && b' # ??") {
        @(Get-UnreadableSyntax -Text $_) | Should -BeNullOrEmpty
    }

    It 'finds a sign outside ASCII in a text, not in a comment and not after a byte order mark' {
        $InText = [System.Text.Encoding]::UTF8.GetBytes("'a `u{2014} b' # c `u{2014}")
        @(Get-UnreadableSign -Bytes $InText) | Should -Be @('U+2014 at 3')
        @(Get-UnreadableSign -Bytes ([byte[]]@(0xEF, 0xBB, 0xBF) + $InText)) | Should -BeNullOrEmpty
    }
}

Describe 'The values ResourceInventory.ps1 refuses at its start' {
    It 'refuses <Name> <Case> and says why' -ForEach @(
        @{ Name = 'SubscriptionID'; Case = 'that is no GUID'; Value = 'my-subscription' }
        @{ Name = 'SubscriptionID'; Case = 'that is empty'; Value = '' }
        @{ Name = 'SubscriptionID'; Case = 'with a sign after the GUID'; Value = '12345678-1234-1234-1234-123456789012x' }
        @{ Name = 'ResourceGroup'; Case = 'with a space'; Value = 'my group' }
        @{ Name = 'ResourceGroup'; Case = 'that is empty'; Value = '' }
        @{ Name = 'ResourceGroup'; Case = 'with a line break at the end'; Value = "rg`n" }
    ) {
        $Words = @{
            SubscriptionID = 'Invalid SubscriptionID; must be a GUID'
            ResourceGroup  = 'Invalid resource group name; Azure allows 1 to 90 letters (of any language), digits, underscores, hyphens, periods and parentheses, with no period at the end'
        }
        $Given = @{ $Name = $Value }
        $Refused = { & (Join-Path $script:Root 'ResourceInventory.ps1') @Given } | Should -Throw -PassThru
        $Refused.Exception.Message | Should -BeExactly ("Cannot validate argument on parameter '{0}'. {1}" -f $Name, $Words[$Name])
        $Refused.FullyQualifiedErrorId | Should -BeExactly 'ParameterArgumentValidationError,ResourceInventory.ps1'
    }

    It 'takes a -SubscriptionID that is <Case>' -ForEach @(
        @{ Case = 'a GUID'; Value = '12345678-1234-1234-1234-123456789012' }
        @{ Case = 'a token of an earlier masked run'; Value = 'prod_12345678-ABCD-abcd-1234-123456789012' }
    ) {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Root 'ResourceInventory.ps1'), [ref]$null, [ref]$null)
        $Declared = @($Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'SubscriptionID' })[0].Extent.Text
        & ([scriptblock]::Create("param($Declared) `$SubscriptionID")) -SubscriptionID $Value | Should -BeExactly $Value
    }
}
