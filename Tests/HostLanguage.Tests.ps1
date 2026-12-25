# The same report and the same logs on a computer in any language
# Run with: Invoke-Pester ./Tests/HostLanguage.Tests.ps1 -Output Detailed
#
# WHY THIS TEST EXISTS
# --------------------
# PowerShell formats dates, compares letters and sorts names by the language of
# the computer. Thai writes the year 2569 for 2026, Arabic 1448 and Finnish
# '10.30' for the time 10:30. Turkish takes i and I for two letters. Lithuanian
# sorts y beside i, and Danish sorts aa after z. A report, a log line and the
# name of a resume state file must not change with that.
# https://learn.microsoft.com/dotnet/standard/base-types/standard-date-and-time-format-strings
# https://learn.microsoft.com/dotnet/standard/base-types/regular-expression-options
#
# Each language is one new pwsh that sets it on its first line, runs the real
# code on made-up data, and gives its results back as JSON. No Azure.

BeforeDiscovery {
    $script:Languages = @(
        @{ Culture = 'en-US' }
        @{ Culture = 'th-TH' }
        @{ Culture = 'ar-SA' }
        @{ Culture = 'fi-FI' }
        @{ Culture = 'tr-TR' }
        @{ Culture = 'lt-LT' }
        @{ Culture = 'da-DK' }
    )
}

BeforeAll {
    $script:Root = Split-Path -Path $PSScriptRoot -Parent
    $script:Child = Join-Path $TestDrive 'child.ps1'
    Set-Content -LiteralPath $script:Child -Encoding utf8 -Value @'
param([string]$Culture, [string]$Root, [string]$Work, [string]$Loop)
[System.Globalization.CultureInfo]::CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
[System.Globalization.CultureInfo]::CurrentUICulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
$ErrorActionPreference = 'Stop'
$Give = [ordered]@{}
. (Join-Path $Root 'Functions/Common.Functions.ps1')
. (Join-Path $Root 'Functions/ResourceInventory.Functions.ps1')
. (Join-Path $Root 'Functions/RunAllSubscriptions.Functions.ps1')
. (Join-Path $Root 'Functions/AllSubHtmlSummary.Functions.ps1')
$Tokens = $null; $Faults = $null
$RunAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'ResourceInventory.ps1'), [ref]$Tokens, [ref]$Faults)
$Function = { param($Name) @($RunAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq $Name }, $true))[0].Extent.Text }

# --- Dates ---
$Global:DebugLogFile = Join-Path $Work 'debug.log'
$Global:ErrorLogFile = Join-Path $Work 'error.log'
Write-Log -Message 'one line' -Severity 'Info' -NoConsole -ToDebugLog
$Give.LogLine = [string]@(Get-Content -LiteralPath $Global:DebugLogFile)[0]
$Beat = Join-Path $Work 'beat.log'
Write-RdaProgress -Activity 'Step' -CurrentItem 'item' -Index 1 -Total 2 -HeartbeatLogFile $Beat -BarOnly
Write-RdaProgress -Activity 'Step' -Total 2 -HeartbeatLogFile $Beat -Completed
$Give.BeatLines = @(Get-Content -LiteralPath $Beat | ForEach-Object { [string]$_ })
. ([scriptblock]::Create((& $Function 'Get-RdaObfuscationDictionary')))
$Give.Dictionary = [string](Get-RdaObfuscationDictionary).GeneratedAt
$Diagnostics = Write-RdaShareableDiagnosticsLog -DefaultPath ($Work + [System.IO.Path]::DirectorySeparatorChar) -ReportName 'R' -RunDateTime '1' -Version '1'
$Give.Diagnostics = [string]@(Get-Content -LiteralPath ([string]$Diagnostics) | Where-Object { $_ -clike 'Generated (UTC)*' })[0]
$Give.Summary = @(Get-RunSummaryLogContent -StartTime ([datetime]::new(2026, 3, 4, 5, 6, 7)) -EndTime ([datetime]::new(2026, 3, 4, 6, 7, 8)) | Where-Object { $_ -clike 'Generated (UTC)*' -or $_ -clike 'Run *' } | ForEach-Object { [string]$_ })

# --- The two report pages ---
$Folder = Join-Path $Work 'run/ResourcesReport_1'
$null = New-Item -ItemType Directory -Path $Folder -Force
$Json = Join-Path $Folder 'Inventory_1.json'
$Row = [ordered]@{ Name = 'st1'; zone = '1'; SystemData = 'x'; StorageProfile = 'y'; aaVersion = '2'; Identity = 'z' }
[ordered]@{ StorageAcc = @($Row); VirtualMachines = @(@{ Name = 'vm1'; PowerState = 'VM RUNNING' }) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Json -Encoding utf8
$Csv = Join-Path $Work 'bill.csv'
Set-Content -LiteralPath $Csv -Encoding utf8 -Value @('"MeterCategory","ResourceId"', '"Storage","/subscriptions/s/resourcegroups/rg/providers/microsoft.storage/storageaccounts/st1"')
$Failed = @([pscustomobject]@{ Module = 'SynapseWorkspace' }, [pscustomobject]@{ Module = 'StorageAcc' }, [pscustomobject]@{ Module = 'Sykes'; Incomplete = $true }, [pscustomobject]@{ Module = 'Sile'; Incomplete = $true })
$Page = Join-Path $Work 'page.html'
& (Join-Path $Root 'Extension/Summary.ps1') -JsonFile $Json -HtmlFile $Page -ConsumptionFile $Csv -CollectorFailures $Failed *> $null
$PageText = [System.IO.File]::ReadAllText($Page)
$Give.PageDate = [regex]::Match($PageText, '<b>Generated:</b> ([^<]*)').Groups[1].Value
$Table = $PageText.Substring($PageText.IndexOf('id="svc-storageacc"', [System.StringComparison]::Ordinal))
$Table = $Table.Substring(0, $Table.IndexOf('</table>', [System.StringComparison]::Ordinal))
$Give.Columns = @([regex]::Matches($Table, '<th data-col="([^"]*)">') | ForEach-Object { $_.Groups[1].Value }) -join ','
$Give.Failed = @([regex]::Matches($PageText, '<code>([^<-][^<]*)</code>') | ForEach-Object { $_.Groups[1].Value }) -join ','
$Give.VmGap = $PageText.Contains('1 running VMs were discovered in the inventory', [System.StringComparison]::Ordinal)
$Main = Join-Path $Work 'main.html'
New-RdaAllSubHtmlSummary -RunOutputDirectory (Join-Path $Work 'run') -HtmlFile $Main *> $null
$Give.MainDate = [regex]::Match([System.IO.File]::ReadAllText($Main), '<b>Generated:</b> ([^<]*)').Groups[1].Value

# --- Words ---
$Give.SignIn = [string](Get-ConsumptionErrorKind -Exception ([System.Exception]::new('InvalidAuthenticationToken')))
$Global:FreeTextDictionary = @{}
$Give.FreeText = ([string](Protect-FreeTextValue 'STAGING')).Split('_')[0]
$Give.Prefixes = @(foreach ($File in 'ResourceInventory.ps1', 'Functions/ResourceInventory.Functions.ps1')
    {
        $Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $File), [ref]$Tokens, [ref]$Faults)
        foreach ($Text in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $N.Value.Contains('sandbox|sbx') }, $true)) { 'STAGING' -match $Text.Value }
    })
$AskAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'Invoke-RdaBeforeAfter.ps1'), [ref]$Tokens, [ref]$Faults)
$Ask = @($AskAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Test-RdaInteractiveHost' }, $true))[0]
$Check = @($Ask.FindAll({ param($N) $N -is [System.Management.Automation.Language.ForEachStatementAst] }, $true))[0].Body.Find({ param($N) $N -is [System.Management.Automation.Language.IfStatementAst] }, $true)
$A = '-NonInteractive'
$null = $A
$Give.NonInteractive = [bool](. ([scriptblock]::Create($Check.Clauses[0].Item1.Extent.Text)))

# --- Order ---
$Give.Scope = [string](Get-ResumeStateScope -Tenant 't' -Service @('MySQLflexible', 'MySQL', 'AAA', 'Zed', 'mysql'))
# The names of all collectors, sorted by the language of the computer: the key of an unfinished
# run of an older version on an English computer.
$AllNames = @(Get-ChildItem -LiteralPath (Join-Path $Root 'Services') -Filter '*.ps1' -Recurse -File | ForEach-Object { $_.BaseName.ToLowerInvariant() })
$Give.ScopeByLanguage = 't/service/' + (@($AllNames | Sort-Object -Unique) -join ',')
$Give.ScopeOfAll = [string](Get-ResumeStateScope -Tenant 't' -Service $AllNames)
$LoopScript = Join-Path $Loop 'order.ps1'
Set-Content -LiteralPath $LoopScript -Encoding utf8 -Value @(
    'function Write-Log { param($Message, $Severity, [switch]$NoConsole, [switch]$ToDebugLog) $null = $Message, $Severity, $NoConsole, $ToDebugLog }'
    'function Write-RdaProgress { param($Activity, $CurrentItem, $Index, $Total, [switch]$BarOnly, [switch]$Completed) $null = $Activity, $CurrentItem, $Index, $Total, $BarOnly, $Completed }'
    '$ErrorActionPreference = ''SilentlyContinue'''
    '$Service = $null; $SubscriptionID = $null; $Subscriptions = @(); $Resources = @(); $Obfuscate = [switch]$false; $ResourceIdDictionary = $null'
    (& $Function 'CreateResourceJobs')
    'CreateResourceJobs *> $null'
    '$Global:SmaResources.PSObject.Properties.Name'
)
$Give.Sections = @(& $LoopScript) -join ','
# The files as Get-ChildItem lists them in this language, each with its folder.
$Give.Listed = @(Get-ChildItem -LiteralPath (Join-Path $Loop 'Services') -Filter '*.ps1' -Recurse | ForEach-Object { '{0}/{1}' -f $_.Directory.Name, $_.BaseName })
'RESULT:' + ($Give | ConvertTo-Json -Depth 5 -Compress)
'@

    # One copy of the collectors for all languages: a file system can list the folders of another copy in another order.
    $script:Loop = Join-Path $TestDrive 'loop'
    $null = New-Item -ItemType Directory -Path $script:Loop -Force
    Copy-Item -LiteralPath (Join-Path $script:Root 'Services') -Destination (Join-Path $script:Loop 'Services') -Recurse

    $script:Ran = @{}
    # What the child gives back for one language. Each language runs once.
    function Get-LanguageResult
    {
        param([string]$Culture)
        if (-not $script:Ran.ContainsKey($Culture))
        {
            $Work = Join-Path $TestDrive ('w-' + $Culture)
            $null = New-Item -ItemType Directory -Path $Work -Force
            $Before = [datetime]::UtcNow
            $Out = @(& (Join-Path $PSHOME 'pwsh') -NoProfile -NonInteractive -File $script:Child -Culture $Culture -Root $script:Root -Work $Work -Loop $script:Loop 2>&1 | ForEach-Object { [string]$_ })
            $Line = @($Out | Where-Object { $_.StartsWith('RESULT:', [System.StringComparison]::Ordinal) })
            if ($Line.Count -ne 1) { throw ('No result under {0}: {1}' -f $Culture, ($Out -join ' ')) }
            $script:Ran[$Culture] = [pscustomobject]@{ Value = ($Line[0].Substring(7) | ConvertFrom-Json); Before = $Before; After = [datetime]::UtcNow }
        }
        return $script:Ran[$Culture]
    }

    # $Text holds a date of the run in $Form, in the western calendar with ':' in the time.
    function Assert-RunDate
    {
        param([string]$Text, [string]$Form, $Run, [switch]$Utc)
        $When = [datetime]::MinValue
        [datetime]::TryParseExact($Text, $Form, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$When) | Should -BeTrue -Because $Text
        $From = if ($Utc) { $Run.Before } else { $Run.Before.ToLocalTime() }
        $To = if ($Utc) { $Run.After } else { $Run.After.ToLocalTime() }
        $When | Should -BeGreaterOrEqual $From.AddSeconds(-2)
        $When | Should -BeLessOrEqual $To.AddSeconds(2)
    }
}

Describe 'Dates on a computer set to <Culture>' -ForEach $script:Languages {
    BeforeAll {
        $script:Run = Get-LanguageResult -Culture $Culture
        $script:Value = $script:Run.Value
    }

    It 'stamps the log lines with the western year' {
        foreach ($Line in @($script:Value.LogLine) + @($script:Value.BeatLines))
        {
            Assert-RunDate -Text $Line.Substring(0, 21) -Form '[dd-MM-yyyy HH:mm:ss]' -Run $script:Run
        }
        $script:Value.LogLine | Should -BeLike '* one line'
        $script:Value.BeatLines[1] | Should -BeLike '* Step: complete (2 item(s))'
    }

    It 'writes the western year in the diagnostics log and in the run summary' {
        foreach ($Line in @($script:Value.Diagnostics, $script:Value.Summary[0]))
        {
            Assert-RunDate -Text $Line -Form "'Generated (UTC) : 'yyyy-MM-dd'T'HH:mm:ss'Z'" -Run $script:Run -Utc
        }
        $script:Value.Summary[1] | Should -BeExactly 'Run started     : 2026-03-04 05:06:07'
        $script:Value.Summary[2] | Should -BeExactly 'Run finished    : 2026-03-04 06:07:08'
    }

    It 'writes the western year in the private dictionary' {
        Assert-RunDate -Text $script:Value.Dictionary -Form 'yyyy-MM-dd HH:mm:ss' -Run $script:Run
    }

    It 'writes the western year on both report pages' {
        foreach ($Text in @($script:Value.PageDate, $script:Value.MainDate))
        {
            $Text | Should -Match '^.{19} [+-]\d\d:\d\d$'
            Assert-RunDate -Text $Text.Substring(0, 19) -Form 'yyyy-MM-dd HH:mm:ss' -Run $script:Run
        }
    }
}

Describe 'Words in capital letters on a computer set to <Culture>' -ForEach $script:Languages {
    BeforeAll {
        $script:Value = (Get-LanguageResult -Culture $Culture).Value
    }

    It 'takes InvalidAuthenticationToken for an ended sign-in' {
        $script:Value.SignIn | Should -BeExactly 'Permanent'
    }

    It 'gives STAGING the nonprod word at every place that makes a token' {
        $script:Value.FreeText | Should -BeExactly 'nonprod'
        @($script:Value.Prefixes).Count | Should -BeGreaterThan 1
        @($script:Value.Prefixes) | Should -Not -Contain $false
    }

    It 'sees -NonInteractive on the command line' {
        $script:Value.NonInteractive | Should -BeTrue
    }

    It 'counts a VM in the state VM RUNNING as running' {
        $script:Value.VmGap | Should -BeTrue
    }
}

Describe 'Order on a computer set to <Culture>' -ForEach $script:Languages {
    BeforeAll {
        $script:Value = (Get-LanguageResult -Culture $Culture).Value
    }

    It 'orders the columns of a report table by name' {
        $script:Value.Columns | Should -BeExactly 'Name,aaVersion,Identity,StorageProfile,SystemData,zone'
    }

    It 'orders the names of failed collectors' {
        $script:Value.Failed | Should -BeExactly 'StorageAcc,SynapseWorkspace,Sile,Sykes'
    }

    It 'orders the sections of the inventory file as on an English computer' {
        $Sections = @($script:Value.Sections.Split(','))
        $Files = @(Get-ChildItem -LiteralPath (Join-Path $script:Root 'Services') -Filter '*.ps1' -Recurse -File)
        $Sections.Count | Should -Be $Files.Count
        [array]::IndexOf($Sections, 'MySQL') | Should -BeLessThan ([array]::IndexOf($Sections, 'MySQLflexible'))
        $script:Value.Sections | Should -BeExactly (Get-LanguageResult -Culture 'en-US').Value.Sections
    }

    It 'keeps the folder order of Get-ChildItem and orders the files of each folder letter by letter' {
        $Folders = [ordered]@{}
        foreach ($Listed in $script:Value.Listed)
        {
            $Folder, $Name = $Listed.Split('/')
            if (-not $Folders.Contains($Folder)) { $Folders[$Folder] = [System.Collections.Generic.List[string]]::new() }
            $Folders[$Folder].Add($Name)
        }
        $Folders.Count | Should -BeGreaterThan 5
        $Wanted = @(foreach ($Names in $Folders.Values)
            {
                $Names.Sort([System.StringComparer]::OrdinalIgnoreCase)
                $Names
            })
        $script:Value.Sections | Should -BeExactly ($Wanted -join ',')
    }

    It 'gives a run with -Service the same resume key, so another computer can go on with it' {
        $script:Value.Scope | Should -BeExactly 't/service/aaa,mysql,mysqlflexible,zed'
        $script:Value.ScopeOfAll | Should -BeExactly (Get-LanguageResult -Culture 'en-US').Value.ScopeByLanguage
    }
}

Describe 'Order of the sections on an English computer' {
    It 'is the order in which Get-ChildItem lists the collectors' {
        $Value = (Get-LanguageResult -Culture 'en-US').Value
        $Value.Sections | Should -BeExactly (@($Value.Listed | ForEach-Object { $_.Split('/')[1] }) -join ',')
    }
}
