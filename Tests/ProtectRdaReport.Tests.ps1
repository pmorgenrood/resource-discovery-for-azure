#Requires -Version 7.0
# Protect-RdaReport.ps1: mask a finished plain report offline the way a live
# -Obfuscate run masks it. The proof here: the field rules cover every field a
# collector masks; the pieces it reads back (JSON, run summary, diagnostics log)
# come back as written; on the synthetic estate the offline mask of the plain run
# equals the live -Obfuscate run, value for value once each side is turned back
# with its own dictionary, with the same token shapes; Reveal maps it back; and
# it refuses an already-masked report, a cut-off file, a file it does not know
# and a real value left in the output.

BeforeAll {
    $script:RepoRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:Pwsh = (Get-Process -Id $PID).Path
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/AllSubHtmlSummary.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
    . (Join-Path $script:RepoRoot 'Functions/InventoryJson.Functions.ps1')
    foreach ($Block in (Get-RdaLiveMaskFunction -RepoRoot $script:RepoRoot)) { . $Block }

    # -Environment: variables the child pwsh gets beside this process's own (LANG
    # and LC_ALL set the culture .NET starts with on Linux).
    function script:Invoke-Protect([string]$Path, [string]$Out, [hashtable]$Environment = @{})
    {
        $Saved = @{}
        foreach ($Name in $Environment.Keys) { $Saved[$Name] = [Environment]::GetEnvironmentVariable($Name); [Environment]::SetEnvironmentVariable($Name, $Environment[$Name]) }
        try { $Text = & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Protect-RdaReport.ps1') -Path $Path -OutputDirectory $Out 2>&1 | ForEach-Object { [string]$_ } }
        finally { foreach ($Name in $Saved.Keys) { [Environment]::SetEnvironmentVariable($Name, $Saved[$Name]) } }
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = @($Text) }
    }

    function script:Read-Zip([string]$Zip)
    {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $Archive = [System.IO.Compression.ZipFile]::OpenRead($Zip)
        try
        {
            $Out = [ordered]@{}
            foreach ($E in $Archive.Entries)
            {
                $Reader = [System.IO.StreamReader]::new($E.Open())
                try { $Out[$E.FullName] = $Reader.ReadToEnd() } finally { $Reader.Dispose() }
            }
            return $Out
        }
        finally { $Archive.Dispose() }
    }

    # A masked report turned back with its own dictionary, value by value, into
    # a form two masked runs of the same data share: each token or masked id
    # becomes the real value it stands for (a name token its resource id), and
    # keeps its prefix and hint, so a different prefix or hint shows too.
    function script:ConvertTo-Unmasked($Value, $Dict)
    {
        if ($Value -is [string])
        {
            $Shape = if ($Value -match '^((?:non)?prod_(?:databricks_|aks_|vmss_)?)[0-9a-f]{8}-') { $Matches[1] } else { '' }
            foreach ($Map in 'ResourceIdMap', 'ResourceNameMap', 'TagMap', 'FreeTextMap', 'SubscriptionNameMap')
            {
                if ($null -ne $Dict.$Map -and $Dict.$Map.ContainsKey($Value)) { return ('{0}:{1}:{2}' -f $Map, $Shape, $Dict.$Map[$Value]) }
            }
            if ($null -ne $Dict.ResourceGroupMap -and $Dict.ResourceGroupMap.ContainsKey($Value) -and $Dict.ResourceGroupMap[$Value] -match '(?i)/resourcegroups/([^/]+)') { return ('rg:{0}:{1}' -f $Shape, $Matches[1].ToLowerInvariant()) }
            if ($null -ne $Dict.SubscriptionMap -and $Dict.SubscriptionMap.ContainsKey($Value) -and $Dict.SubscriptionMap[$Value] -match '(?i)^/subscriptions/([^/]+)') { return ('sub:{0}:{1}' -f $Shape, $Matches[1]) }
            # Free-text tokens inside a text masked part by part (an app's siteProperties).
            if ($null -ne $Dict.FreeTextMap)
            {
                $Map = $Dict.FreeTextMap
                return [regex]::Replace($Value, '(?:non)?prod_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', { param($M) if ($Map.ContainsKey($M.Value)) { '<{0}{1}>' -f ($M.Value -replace '_.*$', ''), $Map[$M.Value] } else { $M.Value } })
            }
            return $Value
        }
        if ($Value -is [hashtable])
        {
            $Out = @{}
            foreach ($K in $Value.Keys) { $Out[$K] = script:ConvertTo-Unmasked $Value[$K] $Dict }
            return $Out
        }
        if ($Value -is [array]) { return , @($Value | ForEach-Object { script:ConvertTo-Unmasked $_ $Dict }) }
        return $Value
    }

    # A plain or revealed report (no dictionary) is read the same way, its values as they are.
    function script:Get-UnmaskedReportFromPlain([string]$Zip) { script:Get-UnmaskedReport $Zip $null }

    function script:Get-UnmaskedReport([string]$Zip, [string]$DictPath)
    {
        $Dict = if ($DictPath) { Read-RdaJsonFile -Path $DictPath } else { @{} }
        $Members = script:Read-Zip $Zip
        $Out = [ordered]@{}
        foreach ($Name in $Members.Keys)
        {
            $Kind = ($Name -split '_')[0]
            if ($Name -like '*.json')
            {
                $Data = ConvertFrom-RdaJsonText -Text $Members[$Name]
                $Out[$Kind + ($Name -replace '^.*?(__\d+)?\.json$', '$1')] = script:ConvertTo-Unmasked $Data $Dict
            }
            elseif ($Name -like 'Consumption_*.csv')
            {
                $Rows = @($Members[$Name] | ConvertFrom-Csv)
                $Out['Consumption'] = @($Rows | ForEach-Object {
                        $R = @{}
                        foreach ($P in $_.PSObject.Properties) { $R[$P.Name] = if ($P.Name -eq 'InstanceData') { script:ConvertTo-Unmasked (ConvertFrom-RdaJsonText -Text $P.Value) $Dict } else { script:ConvertTo-Unmasked $P.Value $Dict } }
                        $R
                    })
            }
        }
        return $Out
    }

    # JSON with every object's keys sorted, so two equal values give the same text
    # whatever order their hashtables enumerate in.
    function script:ConvertTo-SortedJson($Value)
    {
        $Sort = {
            param($V)
            if ($V -is [System.Collections.IDictionary]) { $O = [ordered]@{}; foreach ($K in @($V.Keys | Sort-Object)) { $O[$K] = & $Sort $V[$K] }; return $O }
            if ($V -is [array]) { return , @($V | ForEach-Object { & $Sort $_ }) }
            return $V
        }
        ConvertTo-Json -InputObject (& $Sort $Value) -Depth 20 -Compress
    }

    # The differences between two unmasked reports, by section and field (never a value).
    function script:Compare-Unmasked($A, $B, [string[]]$SkipField = @())
    {
        $Diff = [System.Collections.Generic.List[string]]::new()
        foreach ($Kind in @($A.Keys + $B.Keys | Select-Object -Unique))
        {
            $X = $A[$Kind]; $Y = $B[$Kind]
            if ($Kind -eq 'Inventory')
            {
                foreach ($S in @($X.Keys + $Y.Keys | Select-Object -Unique))
                {
                    if ($S -eq 'Version') { if ($X[$S] -ne $Y[$S]) { $Diff.Add('Version') }; continue }
                    $Rx = @($X[$S]); $Ry = @($Y[$S])
                    if ($Rx.Count -ne $Ry.Count) { $Diff.Add("$S rows"); continue }
                    for ($i = 0; $i -lt $Rx.Count; $i++)
                    {
                        foreach ($F in @($Rx[$i].Keys + $Ry[$i].Keys | Select-Object -Unique))
                        {
                            if ($SkipField -contains "$S.$F") { continue }
                            $Vx = $Rx[$i][$F]; $Vy = $Ry[$i][$F]
                            if ($F -eq 'Tags') { $Vx = @($Vx | Sort-Object { $_.Name }); $Vy = @($Vy | Sort-Object { $_.Name }) }
                            if ((script:ConvertTo-SortedJson $Vx) -cne (script:ConvertTo-SortedJson $Vy)) { $Diff.Add("$S.$F") }
                        }
                    }
                }
                continue
            }
            $Sx = @($X | ForEach-Object { script:ConvertTo-SortedJson $_ } | Sort-Object)
            $Sy = @($Y | ForEach-Object { script:ConvertTo-SortedJson $_ } | Sort-Object)
            if ($Kind -like 'Metrics*') { $Sx = @($X.Metrics | ForEach-Object { script:ConvertTo-SortedJson $_ } | Sort-Object); $Sy = @($Y.Metrics | ForEach-Object { script:ConvertTo-SortedJson $_ } | Sort-Object) }
            if (($Sx -join "`n") -cne ($Sy -join "`n")) { $Diff.Add($Kind) }
        }
        return @($Diff | Select-Object -Unique)
    }

    # A FabricCapacities section as its collector writes it (Services/Analytics/FabricCapacities.ps1), in the
    # synthetic estate's subscription and group: Airflow job lists of fixed words and whole numbers, of two
    # jobs, of one, and of none, each job's keys in the collector's order.
    $script:FabricJobLists = @(
        '[{"NodeSize":"Large","ShutdownPolicy":"AlwaysOn","MinNodeCount":5,"MaxNodeCount":8},{"NodeSize":"Small","ShutdownPolicy":"OneHourInactivity","MinNodeCount":null,"MaxNodeCount":5}]'
        '[{"NodeSize":null,"ShutdownPolicy":null,"MinNodeCount":0,"MaxNodeCount":null}]'
        '[]'
    )
    # Name, State, ActiveHours, ActiveHoursSource and AirflowStatus of each row, whose jobs are the list of its place.
    $FabricRows = @(
        @('fabcapdemo01', 'Active', '700', 'ActivityLog', 'Collected'),
        @('fabcapdemo02', 'Active', '720', 'ActivityLog', 'Partial'),
        @('fabcapdemo03', 'Paused', 'null', 'Unavailable', 'NoFabricAccess'))
    $script:FabricSectionJson = '[' + ((0..2 | ForEach-Object {
                '{{"ID":"/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-demo/providers/microsoft.fabric/capacities/{0}","Subscription":"Demo Subscription","ResourceGroup":"rg-demo","Name":"{0}","Location":"eastus","SKU":"F2","State":"{1}","WindowStart":"2026-11-12T00:00:00Z","WindowEnd":"2026-12-12T00:00:00Z","WindowHours":720,"ActiveHours":{2},"ActiveHoursSource":"{3}","AirflowStatus":"{4}","AirflowJobs":{5}}}' -f $FabricRows[$_][0], $FabricRows[$_][1], $FabricRows[$_][2], $FabricRows[$_][3], $FabricRows[$_][4], $script:FabricJobLists[$_]
            }) -join ',') + ']'
    # The plain inventory text with that section in place of its empty one (or added when it has none).
    function script:Add-RdaTestFabricSection([string]$Text, [string]$Section)
    {
        if ($Text.Contains('"FabricCapacities":[]')) { return $Text.Replace('"FabricCapacities":[]', ('"FabricCapacities":' + $Section)) }
        return ('{"FabricCapacities":' + $Section + ',' + $Text.Substring(1))
    }
}

Describe 'The offline field rules name every field a collector masks' {
    It 'finds, in each collector, every output field whose value depends on the obfuscation dictionaries, and the rules name exactly those' {
        $Markers = '\$ResourceIdDictionary|\$Global:ResourceNameDictionary|Protect-FreeTextValue|Protect-SitePropertiesValue'
        $Masked = [System.Collections.Generic.List[string]]::new()
        foreach ($File in Get-ChildItem -LiteralPath (Join-Path $script:RepoRoot 'Services') -Recurse -Filter '*.ps1')
        {
            $Ast = [System.Management.Automation.Language.Parser]::ParseFile($File.FullName, [ref]$null, [ref]$null)
            # A variable is tainted when one of its assignments reads a marker or a tainted variable.
            $Assignments = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.AssignmentStatementAst] -and $N.Left -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))
            $Tainted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            do
            {
                $Grew = $false
                foreach ($A in $Assignments)
                {
                    $Name = $A.Left.VariablePath.UserPath
                    if ($Tainted.Contains($Name)) { continue }
                    $Right = $A.Right.Extent.Text
                    $Reads = @($A.Right.FindAll({ param($N) $N -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.VariablePath.UserPath })
                    if ($Right -match $Markers -or @($Reads | Where-Object { $Tainted.Contains($_) }).Count -gt 0) { [void]$Tainted.Add($Name); $Grew = $true }
                }
            } while ($Grew)
            # The dictionary itself and the collector's own parameters are not output values.
            [void]$Tainted.Remove('ResourceIdDictionary')
            foreach ($H in $Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.HashtableAst] }, $true))
            {
                foreach ($Pair in $H.KeyValuePairs)
                {
                    $Key = $Pair.Item1.Extent.Text.Trim("'", '"')
                    if ($Key -in 'ID', 'Name', 'Subscription', 'ResourceGroup', 'Tags') { continue }
                    $ValueText = $Pair.Item2.Extent.Text
                    $Reads = @($Pair.Item2.FindAll({ param($N) $N -is [System.Management.Automation.Language.VariableExpressionAst] }, $true) | ForEach-Object { $_.VariablePath.UserPath })
                    if ($ValueText -match $Markers -or @($Reads | Where-Object { $Tainted.Contains($_) }).Count -gt 0) { $Masked.Add(('{0}.{1}' -f $File.BaseName, $Key)) }
                }
            }
        }
        $Ruled = @(Get-RdaOfflineFieldRule | ForEach-Object { '{0}.{1}' -f $_.Section, $_.Field } | Sort-Object -Unique)
        @($Masked | Sort-Object -Unique) | Should -Be $Ruled
    }
}

Describe 'Test-RdaMaskedOutputLeak' {
    It 'finds a real value as each kind of file writes it, and not a value the plain report holds where no one masks' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaLeak_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        try
        {
            $Real = 'Ops "blue" & team-01'
            $Files = @{
                'a.json' = (ConvertTo-Json -InputObject @{ D = $Real } -Compress)
                'b.csv'  = ('"x","{0}"' -f $Real.Replace('"', '""'))
                'c.html' = [System.Net.WebUtility]::HtmlEncode($Real)
                'd.txt'  = 'location eastus2 only'
            }
            foreach ($K in $Files.Keys) { Set-Content -LiteralPath (Join-Path $Dir $K) -Value $Files[$K] -NoNewline }
            foreach ($K in 'a.json', 'b.csv', 'c.html') { @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir $K) -RealValue @($Real)).Count | Should -Be 1 -Because $K }
            # A real value of digits only (a tag value '4500123') is still looked for.
            Set-Content -LiteralPath (Join-Path $Dir 'e.csv') -Value '"Tag"\n"4500123"' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'e.csv') -RealValue @('4500123')).Count | Should -Be 1
            # ...but not inside Azure's own numbers (a quantity '0.4500123', '1,4500123.5').
            Set-Content -LiteralPath (Join-Path $Dir 'q.csv') -Value '"Quantity"\n"0.4500123"\n"1,4500123.5"\n"4500123.25"' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'q.csv') -RealValue @('4500123')).Count | Should -Be 0
            Add-Content -LiteralPath (Join-Path $Dir 'q.csv') -Value '\n"4500123"' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'q.csv') -RealValue @('4500123')).Count | Should -Be 1
            # A capital letter outside the Basic Multilingual Plane (Adlam) reads as the file holds it.
            $Adlam = [char]::ConvertFromUtf32(0x1E900) + 'team-77'
            Set-Content -LiteralPath (Join-Path $Dir 'w.txt') -Value ('x ' + $Adlam + ' y') -NoNewline -Encoding utf8
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'w.txt') -RealValue @($Adlam)).Count | Should -Be 1
            # A real part right after a URL escape (%2F, %252F) is a whole word.
            foreach ($Esc in '%2F', '%252F', '%2f', '%25252F', '%2525252f')
            {
                Set-Content -LiteralPath (Join-Path $Dir 'u.txt') -Value ('https://h/x?id=' + $Esc + 'resourcegroups' + $Esc + 'rg-foreign-77' + $Esc + 'providers') -NoNewline
                @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u.txt') -RealValue @('rg-foreign-77')).Count | Should -Be 1 -Because $Esc
            }
            # A UTF-8 character escaped (in either case), a real value after a '%' that is text, and a value holding a literal escape.
            foreach ($Case in @(@('caf%C3%A9-01', [string]('caf' + [char]0xE9 + '-01')), @('caf%c3%a9-01', [string]('caf' + [char]0xE9 + '-01')), @('cpu 90%1a-web01', '1a-web01'), @('x%42web-01 y', '42web-01'), @('x %2541beta1 y', '%2541beta1'), @('caf%25C3%25A9-01', [string]('caf' + [char]0xE9 + '-01')), @('caf%C3%25A9-01', [string]('caf' + [char]0xE9 + '-01'))))
            {
                Set-Content -LiteralPath (Join-Path $Dir 'u5.txt') -Value $Case[0] -NoNewline -Encoding utf8
                @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u5.txt') -RealValue @($Case[1])).Count | Should -Be 1 -Because $Case[0]
            }
            # A value that reads plain at one level only (after a literal '%', in text encoded once) is found.
            Set-Content -LiteralPath (Join-Path $Dir 'u9.txt') -Value 'cpu%2090%251a-web01%20high x team-%2541 y' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u9.txt') -RealValue @('1a-web01')).Count | Should -Be 1
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u9.txt') -RealValue @('team-a')).Count | Should -Be 1
            # A new level starts from the run as it stood before the escape: a number run with a letter is still
            # found, and a word or Azure number cut by no replay is not a false hit.
            Initialize-RdaOfflineType
            $Lv = [RdaOfflineLeakScan]::new([string[]]@('4500123', 'team-a'))
            $Lv.CountText('a' + ('1.' * 100) + '1%252E4500123.5') | Should -BeGreaterThan 0
            $Lv.CountText('abcteam-a  x%2541') | Should -Be 0
            $Lv.CountText('0.4500123  x%2541') | Should -Be 0
            $Lv.CountText('x %zz team-a %4z') | Should -BeGreaterThan 0
            # A literal '%' early in a large text does not make every later character go through every level.
            Initialize-RdaOfflineType
            $Scan = [RdaOfflineLeakScan]::new([string[]]@('rg-secret-01'))
            $Watch = [System.Diagnostics.Stopwatch]::StartNew()
            $null = $Scan.CountText('90% ' + ('"vm","1.25","eastus" ' * 100000))
            $Watch.Elapsed.TotalSeconds | Should -BeLessThan 4
            # A space written as '+'; a value with a line break as ConvertTo-Json writes it.
            Set-Content -LiteralPath (Join-Path $Dir 'u7.txt') -Value 'x team+alpha-2 y' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u7.txt') -RealValue @('team alpha-2')).Count | Should -Be 1
            $Multi = "owner team-a1`nline two"
            Set-Content -LiteralPath (Join-Path $Dir 'u8.json') -Value (ConvertTo-Json -InputObject @{ x = $Multi } -Compress) -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u8.json') -RealValue @($Multi)).Count | Should -Be 1
            # A malformed UTF-8 escape (overlong) stays as written: it is not read as U+FFFD.
            Set-Content -LiteralPath (Join-Path $Dir 'u6.txt') -Value 'foo%E0%80%80-01' -NoNewline
            $Bad = 'foo' + [string][char]0xFFFD + [char]0xFFFD + [char]0xFFFD + '-01'
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u6.txt') -RealValue @($Bad)).Count | Should -Be 0
            # A URL-encoded name with parentheses, and a value next to a symbol outside the Basic Multilingual Plane.
            Set-Content -LiteralPath (Join-Path $Dir 'u3.txt') -Value 'id=%2Fresourcegroups%2Frg%281%29%2Fproviders' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u3.txt') -RealValue @('rg(1)')).Count | Should -Be 1
            $Smile = [char]::ConvertFromUtf32(0x1F600)
            foreach ($Near in ('x team-alpha' + $Smile + ' y'), ('x ' + $Smile + 'team-alpha y'))
            {
                Set-Content -LiteralPath (Join-Path $Dir 'u4.txt') -Value $Near -NoNewline -Encoding utf8
                @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u4.txt') -RealValue @('team-alpha')).Count | Should -Be 1 -Because $Near
            }
            # A letter outside the Basic Multilingual Plane is a letter: the digits after it are not Azure's number.
            Set-Content -LiteralPath (Join-Path $Dir 'u2.txt') -Value ('x ' + [char]::ConvertFromUtf32(0x10428) + '1.4500123 y') -NoNewline -Encoding utf8
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'u2.txt') -RealValue @('4500123')).Count | Should -Be 1
            # ...and in any case: as written, lower-cased and upper-cased as a whole string.
            $Deseret = [char]::ConvertFromUtf32(0x10400) + 'teamalphabeta'
            foreach ($Form in $Deseret, $Deseret.ToLowerInvariant(), $Deseret.ToUpperInvariant())
            {
                Set-Content -LiteralPath (Join-Path $Dir 'w2.txt') -Value ('x ' + $Form + ' y') -NoNewline -Encoding utf8
                @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'w2.txt') -RealValue @($Deseret)).Count | Should -Be 1 -Because $Form
                @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'w2.txt') -RealValue @($Deseret.ToLowerInvariant())).Count | Should -Be 1 -Because $Form
            }
            # Beside a '.' or ',' that is not part of a number it is found.
            foreach ($Near in '4500123.blob.core.windows.net', 'account 4500123, failed', 'ended 4500123.', 'x.4500123', 'storage1.4500123.blob.core.windows.net', '4500123.25abc', 'v1.4500123', '0.4500123.a')
            {
                Set-Content -LiteralPath (Join-Path $Dir 'n.txt') -Value $Near -NoNewline
                @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'n.txt') -RealValue @('4500123')).Count | Should -Be 1 -Because $Near
            }
            $Exempt = [System.Collections.Generic.HashSet[string]]::new([string[]]@('eastus2'), [System.StringComparer]::OrdinalIgnoreCase)
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'd.txt') -RealValue @('eastus2') -Exempt $Exempt).Count | Should -Be 0
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'd.txt') -RealValue @('eastus2')).Count | Should -Be 1
            # Only a whole word counts: a short real name is not found inside a GUID.
            Set-Content -LiteralPath (Join-Path $Dir 'e.txt') -Value ((1..4000 | ForEach-Object { [guid]::NewGuid().ToString() }) -join ' ') -NoNewline
            Add-Content -LiteralPath (Join-Path $Dir 'e.txt') -Value ' 0a1dc-01b2c3-dd-ee' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'e.txt') -RealValue @('dc-01', 'db-01', 'ad-02', 'fe-01')).Count | Should -Be 0
            Add-Content -LiteralPath (Join-Path $Dir 'e.txt') -Value ' host dc-01.' -NoNewline
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'e.txt') -RealValue @('dc-01')).Count | Should -Be 1
            # A real value inside an Azure word the plain report holds where no one masks is Azure's there.
            Set-Content -LiteralPath (Join-Path $Dir 'f.txt') -Value 'image sql2019-ws2019' -NoNewline
            $Words = [System.Collections.Generic.HashSet[string]]::new([string[]]@('sql2019-ws2019'), [System.StringComparer]::OrdinalIgnoreCase)
            @(Test-RdaMaskedOutputLeak -Path (Join-Path $Dir 'f.txt') -RealValue @('ws2019') -Exempt $Words).Count | Should -Be 0
        }
        finally { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'The masked-field check, the real values and the exempt words' {
    It 'finds a real part of a shape-kept name in a masked field, and passes a masked id' {
        $Real = [System.Collections.Generic.HashSet[string]]::new([string[]]@('contoso', 'rg-app-01'), [System.StringComparer]::OrdinalIgnoreCase)
        $Tok = 'prod_11111111-1111-1111-1111-111111111111'
        Test-RdaMaskedSlot -Row @{ Name = "aks-contoso-$Tok-vmss" } -Field 'Name' -RealValue $Real | Should -Be @('Name')
        Test-RdaMaskedSlot -Row @{ Name = "aks-$Tok-$Tok-vmss" } -Field 'Name' -RealValue $Real | Should -BeNullOrEmpty
        Test-RdaMaskedSlot -Row @{ ID = "/subscriptions/$Tok/resourcegroups/$Tok/providers/microsoft.compute/virtualmachines/$Tok/extensions/$Tok" } -Field 'ID' -RealValue $Real | Should -BeNullOrEmpty
        Test-RdaMaskedSlot -Row @{ ID = "/subscriptions/$Tok/resourcegroups/rg-app-01/providers/microsoft.compute/virtualmachines/$Tok" } -Field 'ID' -RealValue $Real | Should -Be @('ID')
    }

    It 'takes the subscription, group and name parts of a full id given as a real value' {
        $Global:ResourceIdDictionary = $null; $Global:ResourceNameDictionary = $null; $Global:ResourceSubscriptionDictionary = $null; $Global:ResourceResourceGroupDictionary = $null
        $Global:ObfuscationSubscriptionTokens = $null; $Global:ObfuscationResourceGroupTokens = $null; $Global:TagValueDictionary = $null; $Global:FreeTextDictionary = $null
        $Set = Get-RdaRealValueSet -ExtraValue '/subscriptions/33333333-3333-3333-3333-333333333333/resourcegroups/rg-far-01/providers/microsoft.web/serverfarms/plan-far-01'
        foreach ($V in '33333333-3333-3333-3333-333333333333', 'rg-far-01', 'plan-far-01') { $Set.Contains($V) | Should -BeTrue -Because $V }
        $Set.Contains('serverfarms') | Should -BeFalse
    }

    It 'takes the name $system in an id as a real value, so a masked field that holds it is found' {
        foreach ($Map in 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary', 'ObfuscationSubscriptionTokens', 'ObfuscationResourceGroupTokens', 'TagValueDictionary', 'FreeTextDictionary') { Set-Variable -Name $Map -Scope Global -Value $null }
        $Set = Get-RdaRealValueSet -ExtraValue '/subscriptions/33333333-3333-3333-3333-333333333333/resourcegroups/rg-far-01/providers/microsoft.servicebus/namespaces/$system/topics/t-far-01'
        foreach ($V in '$system', 't-far-01') { $Set.Contains($V) | Should -BeTrue -Because $V }
        $Tok = 'prod_11111111-1111-1111-1111-111111111111'
        Test-RdaMaskedSlot -Row @{ ID = "/subscriptions/$Tok/resourcegroups/$Tok/providers/microsoft.servicebus/namespaces/`$system/topics/$Tok" } -Field 'ID' -RealValue $Set | Should -Be @('ID')
        Test-RdaMaskedSlot -Row @{ ID = "/subscriptions/$Tok/resourcegroups/$Tok/providers/microsoft.servicebus/namespaces/$Tok/topics/$Tok" } -Field 'ID' -RealValue $Set | Should -BeNullOrEmpty
    }

    It 'takes the name of a Defender plan as Azure''s word, not a real value, from <Source> with the id <Case>' -ForEach @(
        foreach ($Source in 'the ids of the run', 'a value of the report')
        {
            @{ Source = $Source; Case = 'as Azure writes it'; Plan = 'providers/Microsoft.Security/pricings/VirtualMachines' }
            @{ Source = $Source; Case = 'in lower case'; Plan = 'providers/microsoft.security/pricings/virtualmachines' }
            @{ Source = $Source; Case = 'in upper case'; Plan = 'PROVIDERS/MICROSOFT.SECURITY/PRICINGS/VIRTUALMACHINES' }
        }
    ) {
        $Sub = '/subscriptions/33333333-3333-3333-3333-333333333333'
        # The plan of the subscription, and the plan of one VM (an id with two 'providers').
        $Ids = @("$Sub/$Plan", "$Sub/resourcegroups/rg-far-01/providers/microsoft.compute/virtualmachines/vm-far-01/$Plan")
        foreach ($Map in 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary', 'ObfuscationSubscriptionTokens', 'ObfuscationResourceGroupTokens', 'TagValueDictionary', 'FreeTextDictionary') { Set-Variable -Name $Map -Scope Global -Value $null }
        try
        {
            if ($Source -eq 'a value of the report') { $Set = Get-RdaRealValueSet -ExtraValue $Ids }
            else
            {
                $Global:ResourceIdDictionary = @{ $Ids[0] = 't0'; $Ids[1] = 't1' }
                $Global:ResourceNameDictionary = @{ $Ids[0] = 't2'; $Ids[1] = 't3' }
                $Set = Get-RdaRealValueSet
            }
            foreach ($V in '33333333-3333-3333-3333-333333333333', 'rg-far-01', 'vm-far-01') { @($Set) -contains $V | Should -BeTrue -Because $V }
            @($Set) -contains 'VirtualMachines' | Should -BeFalse -Because 'Azure names the plan'
        }
        finally { $Global:ResourceIdDictionary = $null; $Global:ResourceNameDictionary = $null }
    }

    It 'takes no type or namespace for a real name in an id that does not read as a resource id: <Tail>' -ForEach @(
        @{ Tail = 'resourcegroups/rg-far-01/providers//microsoft.compute/virtualmachines/vm-far-01' }
        @{ Tail = 'resourcegroups/rg-far-01//providers/microsoft.compute/virtualmachines/vm-far-01' }
        @{ Tail = 'resourcegroups/rg-far-01/providers/microsoft.compute/virtualmachines/vm-far-01/' }
        @{ Tail = 'resourcegroups/providers/microsoft.compute/virtualmachines/vm-far-01/rg-far-01' }
    ) {
        $Id = "/subscriptions/33333333-3333-3333-3333-333333333333/$Tail"
        $Set = Get-RdaRealValueSet -ExtraValue $Id
        foreach ($V in $Id, '33333333-3333-3333-3333-333333333333', 'rg-far-01', 'vm-far-01') { @($Set) -contains $V | Should -BeTrue -Because $V }
        foreach ($V in 'virtualmachines', 'microsoft.compute', 'resourcegroups', '') { @($Set) -contains $V | Should -BeFalse -Because "'$V' is Azure's" }
    }

    It 'takes the word VirtualMachines as a real value from <Source> when it is <Case>, beside an id of that Defender plan' -ForEach @(
        foreach ($Source in 'the ids of the run', 'a value of the report')
        {
            @{ Source = $Source; Case = 'the name of a VM'; Id = 'resourcegroups/rg-far-01/providers/microsoft.compute/virtualmachines/VirtualMachines'; Name = @() }
            @{ Source = $Source; Case = 'the name of a resource of another Microsoft.Security type'; Id = 'resourcegroups/rg-far-01/providers/microsoft.security/automations/VirtualMachines'; Name = @() }
            @{ Source = $Source; Case = 'the name of a pricings resource of another provider'; Id = 'providers/Microsoft.Insights/pricings/VirtualMachines'; Name = @() }
            @{ Source = $Source; Case = 'followed by more parts in the id'; Id = 'providers/Microsoft.Security/pricings/VirtualMachines/securityOperators/operator-far-01'; Name = @('operator-far-01') }
        }
    ) {
        $Sub = '/subscriptions/33333333-3333-3333-3333-333333333333'
        $Ids = @("$Sub/providers/Microsoft.Security/pricings/VirtualMachines", "$Sub/$Id")
        foreach ($Map in 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary', 'ObfuscationSubscriptionTokens', 'ObfuscationResourceGroupTokens', 'TagValueDictionary', 'FreeTextDictionary') { Set-Variable -Name $Map -Scope Global -Value $null }
        try
        {
            if ($Source -eq 'a value of the report') { $Set = Get-RdaRealValueSet -ExtraValue $Ids }
            else { $Global:ResourceIdDictionary = @{ $Ids[0] = 't0'; $Ids[1] = 't1' }; $Set = Get-RdaRealValueSet }
            foreach ($V in @('VirtualMachines') + $Name) { @($Set) -contains $V | Should -BeTrue -Because $V }
        }
        finally { $Global:ResourceIdDictionary = $null }
    }

    It 'finds a VM''s name of letters only that is left in a masked file (<Name>), beside an id of a Defender plan' -ForEach @(
        @{ Name = 'paymentsgateway'; Text = '"Name","paymentsgateway"' }
        @{ Name = 'storageaccounts'; Text = '"Name","StorageAccounts"' }
    ) {
        foreach ($Map in 'ResourceIdDictionary', 'ResourceNameDictionary', 'ResourceSubscriptionDictionary', 'ResourceResourceGroupDictionary', 'ObfuscationSubscriptionTokens', 'ObfuscationResourceGroupTokens', 'TagValueDictionary', 'FreeTextDictionary') { Set-Variable -Name $Map -Scope Global -Value $null }
        $Sub = '/subscriptions/33333333-3333-3333-3333-333333333333'
        $File = Join-Path $TestDrive "$Name.csv"
        Set-Content -LiteralPath $File -Value $Text -NoNewline
        $Real = Get-RdaRealValueSet -ExtraValue @("$Sub/providers/Microsoft.Security/pricings/StorageAccounts", "$Sub/resourcegroups/rg-far-01/providers/microsoft.compute/virtualmachines/$Name")
        @(Test-RdaMaskedOutputLeak -Path $File -RealValue $Real).Count | Should -Be 1
    }

    It 'takes no value of a list a rule masks inside (a cloud service''s Roles) as an Azure word' {
        $Exempt = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $Rows = @{ CloudServices = @(@{ ID = 'x'; Name = 'n'; Location = 'eastus'; Roles = @(@{ RoleName = 'contoso-api-web'; SkuName = 'standard_d2' }) }) }
        Add-RdaExemptValue -Rows $Rows -Metrics @() -Rules @(Get-RdaOfflineFieldRule) -Exempt $Exempt
        $Exempt.Contains('contoso-api-web') | Should -BeFalse
        $Exempt.Contains('standard_d2') | Should -BeFalse
        $Exempt.Contains('eastus') | Should -BeTrue
    }

    It 'takes no value of a plain list as an Azure word, so a real name in one is still looked for' {
        $Exempt = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $Rows = @{ VirtualMachines = @(@{ ID = 'x'; Name = 'vm-app-01'; Location = 'eastus'; Size = @('vm-app-01') }) }
        Add-RdaExemptValue -Rows $Rows -Metrics @() -Rules @(Get-RdaOfflineFieldRule) -Exempt $Exempt
        $Exempt.Contains('vm-app-01') | Should -BeFalse
        $Exempt.Contains('eastus') | Should -BeTrue
    }

    It 'takes no value of an object as Azure gave it as an Azure word' {
        $Exempt = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $Rows = @{ AppServices = @(@{ ID = 'x'; Name = 'app-web-01'; Location = 'eastus'; SiteProperties = @{ properties = @(@{ name = 'LinuxFxVersion'; value = 'docker|app-web-01:1' }) } }) }
        Add-RdaExemptValue -Rows $Rows -Metrics @() -Rules @(Get-RdaOfflineFieldRule) -Exempt $Exempt
        $Exempt.Contains('docker|app-web-01:1') | Should -BeFalse
        $Exempt.Contains('LinuxFxVersion') | Should -BeFalse
    }
}

Describe 'ConvertFrom-RdaDiagnosticsText reads only what the writer writes' {
    It 'writes no message text, so no free-text value or number of it reaches the shareable log' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaDiagNum_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        $Saved = @{ F = $Global:FreeTextDictionary; C = $Global:CollectorFailures; M = $Global:MetricsFailedSubs; U = $Global:ConsumptionFailedSubs }
        try
        {
            $Global:FreeTextDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
            $Global:FreeTextDictionary['1'] = 'prod_88888888-0000-0000-0000-000000000001'
            $Global:FreeTextDictionary['450012'] = 'prod_88888888-0000-0000-0000-000000000003'
            $Global:FreeTextDictionary['secret-77'] = 'prod_88888888-0000-0000-0000-000000000002'
            $Global:CollectorFailures = @([pscustomobject]@{ Id = '11111111-2222-3333-4444-555555555555'; Module = 'VMSS'; Message = 'HTTP 410 on secret-77 account 450012' })
            $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @()
            Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings ([ordered]@{}) -Obfuscated *> $null
            $Text = Get-Content -Raw -LiteralPath (@(Get-ChildItem -LiteralPath $Dir -Filter 'Diagnostics_*.log')[0].FullName)
            # The message is not written at all: no number, free-text value or word of it.
            $Text | Should -Match '(?m)^  \[sub <guid>\] VMSS: \(message not kept\)\r?$'
            $Text | Should -Not -Match 'secret-77|450012|HTTP|410'
        }
        finally
        {
            $Global:FreeTextDictionary = $Saved.F; $Global:CollectorFailures = $Saved.C; $Global:MetricsFailedSubs = $Saved.M; $Global:ConsumptionFailedSubs = $Saved.U
            Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses a head line or a subscription label the writer does not write there' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaDiag_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        try
        {
            $Global:CollectorFailures = @([pscustomobject]@{ Id = '11111111-2222-3333-4444-555555555555'; Module = 'VMSS'; Message = 'x' })
            $Global:MetricsFailedSubs = @([pscustomobject]@{ Id = '(unknown)'; Message = 'a' }, [pscustomobject]@{ Id = '11111111-2222-3333-4444-555555555555'; Message = 'b'; Complete = $false })
            $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Id = '(auth)'; Message = 'c' })
            $Saved = [cultureinfo]::CurrentCulture
            # Written on a host whose culture writes the time with '.'.
            try { [cultureinfo]::CurrentCulture = 'fi-FI'; Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings ([ordered]@{}) *> $null }
            finally { [cultureinfo]::CurrentCulture = $Saved }
            $File = @(Get-ChildItem -LiteralPath $Dir -Filter 'Diagnostics_*.log')[0].FullName
            $Lines = @(Get-Content -LiteralPath $File)
            { ConvertFrom-RdaDiagnosticsText -Lines $Lines -ReportFolder 'f' } | Should -Not -Throw
            # A head line added, or the time line taken out.
            $At = [array]::IndexOf($Lines, ($Lines | Where-Object { $_ -like 'Tool version*' } | Select-Object -First 1))
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines[0..$At] + 'Operator        : contoso-secret' + $Lines[($At + 1)..($Lines.Count - 1)]) -ReportFolder 'f' } | Should -Throw '*head*'
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines | Where-Object { $_ -notlike 'Generated (UTC)*' }) -ReportFolder 'f' } | Should -Throw '*head*'
            # A label in a section whose writers do not give it.
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines -replace '^  \[sub <guid>\] VMSS', '  [sub (auth)] VMSS') -ReportFolder 'f' } | Should -Throw '*names a subscription*'
            # The first line under a section's header, given another label.
            $Relabel = { param([string]$Header, [string]$Label) $Copy = @($Lines); $Copy[[array]::IndexOf($Lines, $Header) + 1] = '  [sub ' + $Label + '] (message not kept)'; , $Copy }
            { ConvertFrom-RdaDiagnosticsText -Lines (& $Relabel 'Metrics incomplete subscriptions: 1' '(unknown)') -ReportFolder 'f' } | Should -Throw '*names a subscription*'
            { ConvertFrom-RdaDiagnosticsText -Lines (& $Relabel 'Consumption failed/incomplete subscriptions: 1' '(unknown)') -ReportFolder 'f' } | Should -Throw '*names a subscription*'
            # The phase block as the writer writes it: '(none recorded)' alone, each phase once, seconds 00-59.
            $None = [array]::IndexOf($Lines, '  (none recorded)')
            $None | Should -BeGreaterThan 0
            $Row = '  Metrics collection (Azure Monitor): 0min 02 sec'
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines[0..$None] + $Row + $Lines[($None + 1)..($Lines.Count - 1)]) -ReportFolder 'f' } | Should -Throw '*phase time line*'
            $Two = @($Lines[0..($None - 1)] + $Row + $Row + $Lines[($None + 1)..($Lines.Count - 1)])
            { ConvertFrom-RdaDiagnosticsText -Lines $Two -ReportFolder 'f' } | Should -Throw '*phase time line*'
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines[0..($None - 1)] + '  Metrics collection (Azure Monitor): 0min 75 sec' + $Lines[($None + 1)..($Lines.Count - 1)]) -ReportFolder 'f' } | Should -Throw '*phase time line*'
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines[0..($None - 1)] + $Row + $Lines[($None + 1)..($Lines.Count - 1)]) -ReportFolder 'f' } | Should -Not -Throw
        }
        finally
        {
            $Global:CollectorFailures = $null; $Global:MetricsFailedSubs = $null; $Global:ConsumptionFailedSubs = $null
            Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'Names and types are kept as a run writes them' {
    BeforeAll { $script:Shape = Get-RdaReportShape -RepoRoot $script:RepoRoot }

    It 'refuses a section, field, tag key, nested key or metric key in another case, and an id, name or SKU not as text' {
        $Id = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/vm-a'
        $Good = @{ VirtualMachines = @(@{ ID = $Id; Name = 'vm-a'; Tags = @(@{ Name = 'env'; Value = 'x' }) }) }
        Get-RdaUnknownInventoryShape -Rows $Good -Shape $script:Shape | Should -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = '' }) } -Shape $script:Shape | Should -Match 'an id'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = $null; Name = 'x' }) } -Shape $script:Shape | Should -Match 'an id'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ Name = 'x' }) } -Shape $script:Shape | Should -Match 'an id'
        Get-RdaUnknownInventoryShape -Rows @{ virtualmachines = @(@{ ID = $Id }) } -Shape $script:Shape | Should -Not -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ id = $Id }) } -Shape $script:Shape | Should -Not -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = $Id; Tags = @(@{ name = 'env'; Value = 'x' }) }) } -Shape $script:Shape | Should -Not -BeNullOrEmpty
        $Role = @($script:Shape.Nested['CloudServices']['Roles'])[0]
        $Role | Should -Not -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = $Id; Roles = @(@{ $Role = 'x' }) }) } -Shape $script:Shape | Should -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = $Id; Roles = @(@{ $Role.ToLowerInvariant() = 'x' }) }) } -Shape $script:Shape | Should -Not -BeNullOrEmpty
        # A field the collector adds records to holds records only: not plain text, nor a list of it.
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = $Id; Roles = @('contoso-secret') }) } -Shape $script:Shape | Should -Match 'nested field'
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = $Id; Roles = 'contoso-secret' }) } -Shape $script:Shape | Should -Match 'nested field'
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = $Id; Roles = @() }) } -Shape $script:Shape | Should -BeNullOrEmpty
        # Any other field holds one value; a list only of numbers (a SQL server's zones), never in a field that holds one value.
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = $Id; CPU = @([long]1, [long]2) }) } -Shape $script:Shape | Should -Match 'a list in a field'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = $Id; Size = @('contoso-secret') }) } -Shape $script:Shape | Should -Match 'a list in a field'
        $SqlField = @($script:Shape.Sections['SQLSERVER'] | Where-Object { $_ -ceq 'ZoneRedundant' })[0]
        $SqlField | Should -Be 'ZoneRedundant'
        Get-RdaUnknownInventoryShape -Rows @{ SQLSERVER = @(@{ ID = $Id; ZoneRedundant = @('1', '2') }) } -Shape $script:Shape | Should -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ SQLSERVER = @(@{ ID = $Id; ZoneRedundant = @([long]1, [long]2) }) } -Shape $script:Shape | Should -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ SQLSERVER = @(@{ ID = $Id; ZoneRedundant = @(('{0}' -f [char]0x0661)) }) } -Shape $script:Shape | Should -Match 'a list in a field' -Because 'zones are ASCII digits'
        Get-RdaUnknownInventoryShape -Rows @{ SQLSERVER = @(@{ ID = $Id; ZoneRedundant = @('contoso-secret') }) } -Shape $script:Shape | Should -Match 'a list in a field'
        $Other = @($script:Shape.Sections['VirtualMachines'] | Where-Object { $_ -cnotin 'ID', 'Name', 'ResourceGroup', 'Subscription', 'SKU', 'Location', 'Tags', 'CPU', 'Size' } | Sort-Object)[0]
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = $Id; $Other = @([long]1) }) } -Shape $script:Shape | Should -Match 'a list in a field' -Because $Other
        # An object as Azure gave it, where the collector copies the field straight from Azure (an app's siteProperties).
        $Site = @{ metadata = $null; properties = @(@{ name = 'LinuxFxVersion'; value = 'DOTNETCORE|8.0' }, @{ name = 'WindowsFxVersion'; value = $null }); appSettings = $null }
        Get-RdaUnknownInventoryShape -Rows @{ AppServices = @(@{ ID = $Id; SiteProperties = $Site }) } -Shape $script:Shape | Should -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ AppServices = @(@{ ID = $Id; State = $Site }) } -Shape $script:Shape | Should -Match 'nested field' -Because 'State holds one value'
        Get-RdaUnknownInventoryShape -Rows @{ AppServices = @(@{ ID = $Id; ServerFarmId = $Site }) } -Shape $script:Shape | Should -Match 'nested field' -Because 'the collector builds ServerFarmId itself'
        # A deeper path from Azure ($Data.storageProfile.osDisk.osType) is a leaf value, never an object.
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = $Id; OSType = $Site }) } -Shape $script:Shape | Should -Match 'nested field' -Because 'Azure gives OSType as text'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = 5 }) } -Shape $script:Shape | Should -Match 'that is not text'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = $Id; Name = 7 }) } -Shape $script:Shape | Should -Match 'that is not text'
        Get-RdaUnknownInventoryShape -Rows @{ VMDisk = @(@{ ID = $Id; SKU = 3 }) } -Shape $script:Shape | Should -Match 'that is not text'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = 'vm-a' }) } -Shape $script:Shape | Should -Match 'not an Azure resource id'
        # A row the pull kept as Azure wrote it (its lower-cased text did not parse) keeps Azure's case.
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = '/subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/RG-A/providers/Microsoft.Compute/virtualMachines/VM-A' }) } -Shape $script:Shape | Should -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = '/subscriptions/12345678-1234-1234-1234-123456789012/vm-a' }) } -Shape $script:Shape | Should -Match 'not an Azure resource id'
        # A segment past a name would be kept by the id masking as a type word.
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = ($Id + '/contoso-secret-01') }) } -Shape $script:Shape | Should -Match 'not an Azure resource id'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = ($Id + '/extensions/ext-a') }) } -Shape $script:Shape | Should -BeNullOrEmpty
        # Provider and type words are kept by the id masking: only words in Azure's form.
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = '/subscriptions/s/resourcegroups/g/providers/contoso-secret-01/virtualmachines/vm-a' }) } -Shape $script:Shape | Should -Match 'not an Azure resource id'
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = '/subscriptions/s/resourcegroups/g/providers/microsoft.compute/contoso-secret/vm-a' }) } -Shape $script:Shape | Should -Match 'not an Azure resource id'
        Test-RdaIdPathMaskable -ResourceId '/subscriptions/s/resourcegroups/g/providers/Microsoft.Compute/virtualMachines/vm-a/providers/Microsoft.Insights/diagnosticSettings/d-1' | Should -BeTrue
        Test-RdaIdPathMaskable -ResourceId '/subscriptions/s/resourcegroups/g/providers/microsoft.compute/virtualmachines/vm-a/providers/contoso_secret/x/y' | Should -BeFalse
        Test-RdaIdPathMaskable -ResourceId '/providers/microsoft.capacity/reservationorders/r-1/reservations/r-2' | Should -BeTrue
        # A word the id masking would keep, or a part too many, that a real name can be.
        Test-RdaIdPathMaskable -ResourceId '/subscriptions/s/resourcegroups/g/real-word/providers/microsoft.compute/t/n' | Should -BeFalse
        Test-RdaIdPathMaskable -ResourceId '/subscriptions/s/real-word/x' | Should -BeFalse
        Test-RdaIdPathMaskable -ResourceId '/subscriptions/s/resourcegroups/g/providers/microsoft.compute/virtualmachines/vm-a/contoso-secret' | Should -BeFalse
        # A group named providers, and a namespace that starts with a digit, are Azure's.
        Test-RdaIdPathMaskable -ResourceId '/subscriptions/s/resourcegroups/providers/providers/microsoft.compute/virtualmachines/v' | Should -BeTrue
        Test-RdaIdPathMaskable -ResourceId '/subscriptions/s/resourcegroups/g/providers/84codes.CloudAMQP/servers/x' | Should -BeTrue
        # A key twice, in any case, is refused, not merged.
        { ConvertFrom-RdaJsonText -Text '{"VirtualMachines":[{"Name":"a","name":"b"}]}' } | Should -Throw '*key twice*'
        { ConvertFrom-RdaJsonText -Text '{"VirtualMachines":[],"virtualmachines":[]}' -OrderedRoot } | Should -Throw '*key twice*'
        { ConvertFrom-RdaJsonText -Text '{"A":{"b":1,"B":2}}' -AsObject } | Should -Throw '*key twice*'
        { ConvertFrom-RdaJsonText -Text '{"VirtualMachines":[{"Name":"a","Name":"b"}]}' } | Should -Throw
        { ConvertFrom-RdaJsonText -Text '{"Metrics":[],"Metrics":[]}' -OrderedRoot } | Should -Throw
        # Only strict JSON, as ConvertTo-Json writes it.
        foreach ($Loose in '{"A":NaN}', '{"A":Infinity}', '{"A":1 /* x */}', '{"A":1} // x', "{'A':1}", '{A:1}', '{"A":[1,],}')
        {
            { ConvertFrom-RdaJsonText -Text $Loose } | Should -Throw -Because $Loose
        }
        (ConvertFrom-RdaJsonText -Text '{"A":[1,2.5,"x",null,true]}')['A'].Count | Should -Be 5
        $Rec = @{}; foreach ($K in $script:Shape.MetricFields) { $Rec[$K] = $null }
        foreach ($K in 'MetricCount', 'MetricValue', 'MetricPercentile', 'MetricTotalCount', 'MetricSeries') { $Rec[$K] = [long]0 }
        $Rec['MetricError'] = $false
        $Rec['ID'] = $Id
        Test-RdaMetricRecordShape -Record $Rec -Shape $script:Shape | Should -BeTrue
        # A number written as text is not a number, and a null is not one, in each of the four number fields.
        foreach ($K in 'MetricCount', 'MetricValue', 'MetricPercentile', 'MetricTotalCount')
        {
            $Copy = $Rec.Clone(); $Copy[$K] = '12'
            Test-RdaMetricRecordShape -Record $Copy -Shape $script:Shape | Should -BeFalse -Because "$K is the text 12"
            $Copy = $Rec.Clone(); $Copy[$K] = $null
            Test-RdaMetricRecordShape -Record $Copy -Shape $script:Shape | Should -BeFalse -Because "$K is null"
        }
        # A metric id that is not a pulled resource's ARM id (empty, a name, a short path) is not a run's.
        foreach ($BadId in $null, '', 'vm-a', '/subscriptions/12345678-1234-1234-1234-123456789012/vm-a', ($Id + '/contoso-secret-01'), $Id.Replace('microsoft.compute', 'contoso-secret-01'))
        {
            $Copy = $Rec.Clone(); $Copy['ID'] = $BadId
            Test-RdaMetricRecordShape -Record $Copy -Shape $script:Shape | Should -BeFalse -Because ([string]$BadId)
        }
        $Copy = $Rec.Clone(); $Copy['ID'] = $Id.Replace('resourcegroups', 'resourceGroups')
        Test-RdaMetricRecordShape -Record $Copy -Shape $script:Shape | Should -BeTrue -Because 'the pull may keep Azure''s case'
        $Bad = @{}; foreach ($K in $Rec.Keys) { $Bad[$(if ($K -eq 'MetricCount') { 'metriccount' } else { $K })] = $Rec[$K] }
        Test-RdaMetricRecordShape -Record $Bad -Shape $script:Shape | Should -BeFalse
    }

    It 'takes a null series only on a record whose MetricError is true, as a run writes a call that failed' {
        $Rec = @{}; foreach ($K in $script:Shape.MetricFields) { $Rec[$K] = $null }
        foreach ($K in 'MetricCount', 'MetricValue', 'MetricPercentile', 'MetricTotalCount') { $Rec[$K] = [long]0 }
        $Rec['ID'] = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-demo/providers/microsoft.compute/virtualmachines/vm-a'
        $Rec['MetricSeries'] = $null
        $Rec['MetricError'] = $true
        Test-RdaMetricRecordShape -Record $Rec -Shape $script:Shape | Should -BeTrue -Because 'a failed call writes a null series'
        # On that record a null is taken in the series only: in each of the four number fields it is refused.
        foreach ($K in 'MetricCount', 'MetricValue', 'MetricPercentile', 'MetricTotalCount')
        {
            $Copy = $Rec.Clone(); $Copy[$K] = $null
            Test-RdaMetricRecordShape -Record $Copy -Shape $script:Shape | Should -BeFalse -Because "$K is null on a record of a failed call"
        }
        $Rec['MetricError'] = $false
        Test-RdaMetricRecordShape -Record $Rec -Shape $script:Shape | Should -BeFalse -Because 'a null series with no error is not a record a run writes'
        $Rec['MetricError'] = $true
        foreach ($Series in '1,2', '12', '-1', '1.5', @('1,2'), @([long]1, $null), @([long]1, 'x'), $true)
        {
            $Rec['MetricSeries'] = $Series
            Test-RdaMetricRecordShape -Record $Rec -Shape $script:Shape | Should -BeFalse -Because "series $($Series -join ',') is not a number or a list of numbers"
        }
        $Rec['MetricSeries'] = @([long]1, 2.5)
        Test-RdaMetricRecordShape -Record $Rec -Shape $script:Shape | Should -BeTrue
    }

    It 'reads a Fabric capacity''s Airflow job list as its collector builds it, and takes there only the collector''s fixed words and whole numbers' {
        $Jobs = $script:Shape.FixedLists['FabricCapacities']['AirflowJobs']
        @($Jobs.Keys) | Should -BeExactly @('NodeSize', 'ShutdownPolicy', 'MinNodeCount', 'MaxNodeCount') -Because 'the collector writes a job''s keys in this order'
        @($Jobs['NodeSize']) | Should -BeExactly @('Small', 'Large')
        @($Jobs['ShutdownPolicy']) | Should -BeExactly @('AlwaysOn', 'OneHourInactivity')
        $null -eq $Jobs['MinNodeCount'] | Should -BeTrue -Because 'a node count is a whole number, read through no list of words'
        $null -eq $Jobs['MaxNodeCount'] | Should -BeTrue -Because 'a node count is a whole number, read through no list of words'
        @($script:Shape.Nested['FabricCapacities']['AirflowJobs'] | Sort-Object) | Should -BeExactly @('MaxNodeCount', 'MinNodeCount', 'NodeSize', 'ShutdownPolicy')
        @($script:Shape.FixedLists.Keys | Where-Object { $script:Shape.FixedLists[$_].Count -gt 0 }) | Should -BeExactly @('FabricCapacities') -Because 'no other collector builds such a list'
        $Id = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-a/providers/microsoft.fabric/capacities/cap-a'
        $Check = { param($List) Get-RdaUnknownInventoryShape -Rows @{ FabricCapacities = @(@{ ID = $Id; Name = 'cap-a'; AirflowStatus = 'Collected'; AirflowJobs = $List }) } -Shape $script:Shape }
        $Good = @{ NodeSize = 'Large'; ShutdownPolicy = 'AlwaysOn'; MinNodeCount = [long]5; MaxNodeCount = [long]8 }
        & $Check @() | Should -BeNullOrEmpty -Because 'a capacity with no job read writes an empty list'
        & $Check $null | Should -BeNullOrEmpty -Because 'a null holds nothing to mask, in this field as in any other'
        & $Check @($Good) | Should -BeNullOrEmpty
        & $Check @($Good, @{ NodeSize = $null; ShutdownPolicy = 'OneHourInactivity'; MinNodeCount = [long]0; MaxNodeCount = $null }) | Should -BeNullOrEmpty -Because 'a word or count the collector could not read is null'
        # A value no run of the collector writes: text that is not one of the key's words (a name, an e-mail
        # address, a word in another case), a number where a word is, and a count below 0, not whole, or not a number.
        foreach ($Bad in @(
                @{ NodeSize = 'ops.admin@contoso-corp.com' }, @{ NodeSize = 'capdatadev01' }, @{ NodeSize = 'Medium' }, @{ NodeSize = 'large' }, @{ NodeSize = [long]1 },
                @{ ShutdownPolicy = 'Small' }, @{ MinNodeCount = [long]-1 }, @{ MinNodeCount = '5' }, @{ MaxNodeCount = 2.5 }, @{ MaxNodeCount = $true }, @{ MaxNodeCount = 'Large' }
            ))
        {
            $Job = $Good.Clone(); foreach ($K in $Bad.Keys) { $Job[$K] = $Bad[$K] }
            & $Check @($Job) | Should -BeExactly 'a nested value the FabricCapacities collector does not write' -Because ('{0} = {1}' -f @($Bad.Keys)[0], @($Bad.Values)[0])
        }
        # Only a job's keys, in their case, holding plain values; the list holds jobs only.
        $Extra = $Good.Clone(); $Extra['Owner'] = 'ops.admin@contoso-corp.com'
        $Lower = @{}; foreach ($K in $Good.Keys) { $Lower[$K.ToLowerInvariant()] = $Good[$K] }
        $Deep = $Good.Clone(); $Deep['NodeSize'] = @{ Name = 'Large' }
        & $Check @($Extra) | Should -BeExactly 'a nested field the FabricCapacities collector does not write' -Because 'a job has no Owner key'
        & $Check @($Lower) | Should -BeExactly 'a nested field the FabricCapacities collector does not write' -Because 'a job''s keys are in the collector''s case'
        & $Check @($Deep) | Should -BeExactly 'a nested field the FabricCapacities collector does not write' -Because 'a job holds plain values'
        & $Check @('contoso-secret') | Should -BeExactly 'a nested field the FabricCapacities collector does not write' -Because 'the list holds jobs only'
        & $Check 'contoso-secret' | Should -BeExactly 'a nested field the FabricCapacities collector does not write' -Because 'the field holds a list of jobs'
        # The collector's words are Azure's there: a report value equal to one is not looked for in the list.
        $Exempt = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        Add-RdaExemptValue -Rows @{ FabricCapacities = @(@{ ID = $Id; AirflowJobs = @($Good) }) } -Metrics @() -Rules @() -Exempt $Exempt -FixedLists $script:Shape.FixedLists
        @($Exempt | Sort-Object) | Should -BeExactly @('AlwaysOn', 'Large')
    }

    It 'takes a record list key''s words only from a variable its collector sets to text constants, and reads any other key as a whole number' {
        # A collector of its own, beside the run's own files the shape reads.
        $Root = Join-Path ([IO.Path]::GetTempPath()) ('RdaShape_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try
        {
            New-Item -ItemType Directory -Path (Join-Path $Root 'Services/Test'), (Join-Path $Root 'Extension') | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'ResourceInventory.ps1') -Destination $Root
            Copy-Item -LiteralPath (Join-Path $script:RepoRoot 'Extension/Metrics.ps1') -Destination (Join-Path $Root 'Extension')
            Set-Content -LiteralPath (Join-Path $Root 'Services/Test/Fake.ps1') -Value @'
param($Resources, $Picked)
$Ways = @('Up', 'Down')
$Copy = $Ways
$Read = Get-Way
foreach ($1 in $Resources)
{
    $List = @()
    foreach ($2 in $1.items) { $List += [ordered]@{ 'Way' = Get-Word $2.way $Ways; 'Size' = Get-Count $1.size; 'Copy' = Get-Word $2.copy $Copy; 'Read' = Get-Word $2.read $Read; 'Pick' = Get-Word $2.pick $Picked } }
    $Obj = @{ 'ID' = $1.id; 'Items' = @($List); 'Zones' = @($Ways) }
}
'@
            $Lists = (Get-RdaReportShape -RepoRoot $Root).FixedLists['Fake']
            @($Lists.Keys) | Should -BeExactly @('Items') -Because 'a list of text holds no records'
            @($Lists['Items'].Keys) | Should -BeExactly @('Way', 'Size', 'Copy', 'Read', 'Pick')
            @($Lists['Items']['Way']) | Should -BeExactly @('Up', 'Down')
            # A loop variable, a variable set from another or from a command, a parameter.
            foreach ($K in 'Size', 'Copy', 'Read', 'Pick') { $null -eq $Lists['Items'][$K] | Should -BeTrue -Because "$K is read through no variable set to text constants only" }
        }
        finally { Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Get-RdaReportWord' {
    BeforeAll { $script:Words = Get-RdaReportWord -Shape (Get-RdaReportShape -RepoRoot $script:RepoRoot) }

    It 'holds the word <Word>, which every report holds as <What>' -ForEach @(
        @{ Word = 'VirtualMachines'; What = 'a section and a type' }
        @{ Word = 'virtualmachinescalesets'; What = 'a type' }
        @{ Word = 'microsoft.containerservice'; What = 'a provider' }
        @{ Word = 'capacitypools'; What = 'a child type' }
        @{ Word = 'ResourceGroup'; What = 'a field' }
        @{ Word = 'MetricPercentile'; What = 'a metric field' }
        @{ Word = 'MeterSubCategory'; What = 'a column of the bill' }
    ) {
        $script:Words.Contains($Word) | Should -BeTrue
    }

    It 'holds no word of a longer text of the code, and none that is no name of a section, field, column, provider or type' {
        foreach ($Word in 'subscriptions', 'resourcegroups', 'vm01', 'contoso', 'web-prod-01', 'obfuscated', '') { $script:Words.Contains($Word) | Should -BeFalse -Because "'$Word' is no such word" }
        @($script:Words | Where-Object { $_ -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[a-z]+)*\z' }) | Should -BeNullOrEmpty
    }

    It 'leaves a real name that only holds such a word (<Name>) to be found in a masked file' -ForEach @(
        @{ Name = 'VirtualMachinesEast' }
        @{ Name = 'my-virtualmachines' }
        @{ Name = 'virtualmachines-01' }
    ) {
        $File = Join-Path $TestDrive ('left-' + [guid]::NewGuid().ToString('N') + '.html')
        $Clean = Join-Path $TestDrive ('clean-' + [guid]::NewGuid().ToString('N') + '.html')
        [System.IO.File]::WriteAllText($File, "<td>$Name</td><td>/virtualmachines/</td>")
        [System.IO.File]::WriteAllText($Clean, '<td>x</td><td>/virtualmachines/</td>')
        $Real = Get-RdaRealValueSet -ExtraValue @("/subscriptions/0/resourcegroups/rg-far-01/providers/microsoft.compute/virtualmachines/$Name", '/subscriptions/0/resourcegroups/rg-far-01/providers/microsoft.compute/virtualmachines/VirtualMachines')
        @(Test-RdaMaskedOutputLeak -Path $File, $Clean -RealValue $Real -Exempt $script:Words).File | Should -Be @(Split-Path -Path $File -Leaf)
    }
}

Describe 'Get-RdaReportMaskedSign' {
    BeforeDiscovery {
        $Tok = 'prod_11111111-1111-1111-1111-111111111111'
        $Sub = '/subscriptions/12345678-1234-1234-1234-123456789012'
        $Vm = 'providers/microsoft.compute/virtualmachines'
        $script:PlainRows = @(
            @{ Case = 'a VM named obfuscated'; Row = @{ ID = "$Sub/resourcegroups/rg-a/$Vm/obfuscated"; Name = 'obfuscated'; ResourceGroup = 'rg-a'; Subscription = 'Sample' } }
            @{ Case = 'a VM named like a token'; Row = @{ ID = "$Sub/resourcegroups/rg-a/$Vm/$Tok"; Name = $Tok; ResourceGroup = 'rg-a'; Subscription = 'Sample' } }
            @{ Case = 'a VM and its group named like tokens'; Row = @{ ID = "$Sub/resourcegroups/$Tok/$Vm/$Tok"; Name = $Tok; ResourceGroup = $Tok; Subscription = 'Sample' } }
            @{ Case = 'a subscription named like a token'; Row = @{ ID = "$Sub/resourcegroups/rg-a/$Vm/vm-a"; Name = 'vm-a'; ResourceGroup = 'rg-a'; Subscription = $Tok } }
        )
        $script:MaskedRows = @(
            @{ Case = 'a masked id'; Row = @{ ID = "/subscriptions/$Tok/resourcegroups/$Tok/$Vm/$Tok"; Name = $Tok; ResourceGroup = $Tok; Subscription = $Tok } }
            @{ Case = 'a masked id and no other field'; Row = @{ ID = "/subscriptions/$Tok/resourcegroups/$Tok/$Vm/$Tok" } }
            @{ Case = 'an id an older version masked with a word in its tokens'; Row = @{ ID = "/subscriptions/$($Tok -replace '_', '_sub_')/resourcegroups/$($Tok -replace '_', '_rg_mc_')/$Vm/$Tok" } }
            @{ Case = 'an id that is one token'; Row = @{ ID = $Tok } }
            @{ Case = 'an id written obfuscated'; Row = @{ ID = 'obfuscated' } }
            @{ Case = 'an id with no subscription and a masked name'; Row = @{ ID = "/providers/Microsoft.Capacity/reservationOrders/$Tok" } }
            @{ Case = 'a name, a group and a subscription that are tokens, and no id'; Row = @{ Name = $Tok; ResourceGroup = $Tok; Subscription = $Tok } }
            @{ Case = 'a name that is a token its own id does not hold'; Row = @{ ID = "$Sub/resourcegroups/rg-a/$Vm/vm-a"; Name = $Tok; ResourceGroup = 'rg-a'; Subscription = 'Sample' } }
            @{ Case = 'a group that is a token its own id does not hold'; Row = @{ ID = "$Sub/resourcegroups/rg-a/$Vm/vm-a"; Name = 'vm-a'; ResourceGroup = $Tok; Subscription = 'Sample' } }
        )
    }

    It 'reads a report with <Case> as plain' -ForEach $script:PlainRows {
        Get-RdaReportMaskedSign -Inventory @{ VirtualMachines = @(@{ ID = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/vm-b'; Name = 'vm-b'; ResourceGroup = 'rg-a'; Subscription = 'Sample' }, $Row) } | Should -BeExactly ''
    }

    It 'reads a report where more than half of the resources have a token as masked, and says so: <Case>' -ForEach $script:PlainRows[1..3] {
        $Plain = @{ ID = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/vm-b'; Name = 'vm-b'; ResourceGroup = 'rg-a'; Subscription = 'Sample' }
        Get-RdaReportMaskedSign -Inventory @{ VirtualMachines = @($Row) } | Should -BeExactly 'most'
        Get-RdaReportMaskedSign -Inventory @{ VirtualMachines = @($Plain, $Row); VMDisk = @($Row, $Plain, $Row) } | Should -BeExactly 'most'
        Get-RdaReportMaskedSign -Inventory @{ VirtualMachines = @($Plain, $Row); VMDisk = @($Row, $Plain) } | Should -BeExactly ''
        # A record with no id does not count.
        Get-RdaReportMaskedSign -Inventory @{ VirtualMachines = @($Row); AVDUsers = @(@{ Name = 'a' }, @{ Name = 'b' }) } | Should -BeExactly 'most'
    }

    It 'reads a report with <Case> as masked' -ForEach $script:MaskedRows {
        Get-RdaReportMaskedSign -Inventory @{ VirtualMachines = @(@{ ID = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/vm-b'; Name = 'vm-b'; ResourceGroup = 'rg-a'; Subscription = 'Sample' }, $Row) } | Should -BeExactly 'record'
    }
}

Describe 'Publish-RdaOfflineOutput' {
    It 'moves each item and records it, and on a name already there stops and removes nothing it did not move' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaPub_' + [guid]::NewGuid().ToString('N'))
        try
        {
            $From = Join-Path $Dir 'work'; $To = Join-Path $Dir 'out'
            New-Item -ItemType Directory -Path $From, $To | Out-Null
            'a' | Set-Content -LiteralPath (Join-Path $From 'a.zip'); 'b' | Set-Content -LiteralPath (Join-Path $From 'b.zip')
            function Stop-RdaOfflineMask([string]$Message) { throw $Message }
            $Published = [System.Collections.Generic.List[string]]::new()
            Publish-RdaOfflineOutput -From $From -To $To -Published $Published
            @($Published | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object) | Should -Be @('a.zip', 'b.zip')
            # Another process made the same name meanwhile.
            'c' | Set-Content -LiteralPath (Join-Path $From 'c.zip'); 'theirs' | Set-Content -LiteralPath (Join-Path $To 'c.zip')
            $Published.Clear()
            { Publish-RdaOfflineOutput -From $From -To $To -Published $Published } | Should -Throw '*written to while the mask ran*'
            $Published.Count | Should -Be 0
            Get-Content -LiteralPath (Join-Path $To 'c.zip') | Should -Be 'theirs'
            # A move that fails is not recorded.
            Remove-Item -LiteralPath (Join-Path $To 'c.zip')
            Mock Move-Item { throw 'move failed' }
            { Publish-RdaOfflineOutput -From $From -To $To -Published $Published } | Should -Throw '*move failed*'
            $Published.Count | Should -Be 0
        }
        finally { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Protect-SitePropertiesValue masks the real parts and keeps the shape' {
    It 'keeps keys, nulls, numbers, separators and fixed words, gives each real part one token, and leaves the object as is when not masking' {
        $Saved = $Global:FreeTextDictionary
        try
        {
            $Global:FreeTextDictionary = $null
            $Plain = [pscustomobject][ordered]@{ metadata = $null; properties = @([pscustomobject]@{ name = 'LinuxFxVersion'; value = 'DOCKER|myreg.azurecr.io/web:2' }) }
            (Protect-SitePropertiesValue $Plain) | ConvertTo-Json -Depth 5 -Compress | Should -Be ($Plain | ConvertTo-Json -Depth 5 -Compress)
            $Global:FreeTextDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
            $Value = [pscustomobject][ordered]@{
                metadata    = @([pscustomobject]@{ name = 'CURRENT_STACK'; value = 'dotnet' })
                properties  = @([pscustomobject]@{ name = 'LinuxFxVersion'; value = 'DOCKER|myreg.azurecr.io/web:2' }, [pscustomobject]@{ name = 'LinuxFxVersion'; value = 'JAVA|17-java17' }, [pscustomobject]@{ name = 'note'; value = 'myreg 11111111-2222-3333-4444-555555555555' })
                appSettings = $null
                count       = 3
            }
            $Masked = Protect-SitePropertiesValue $Value
            @($Masked.PSObject.Properties.Name) | Should -Be @('metadata', 'properties', 'appSettings', 'count')
            $Masked.metadata[0].value | Should -Be 'dotnet'
            $Masked.metadata[0].name | Should -Be 'CURRENT_STACK'
            $Masked.properties[1].value | Should -Be 'JAVA|17-java17'
            $Reg = $Global:FreeTextDictionary['myreg']
            $Masked.properties[0].value | Should -Be ('DOCKER|{0}.azurecr.io/{1}:2' -f $Reg, $Global:FreeTextDictionary['web'])
            $Masked.properties[2].name | Should -Be $Global:FreeTextDictionary['note']
            $Masked.properties[2].value | Should -Be ('{0} {1}' -f $Reg, $Global:FreeTextDictionary['11111111-2222-3333-4444-555555555555'])
            $Masked.properties.Count | Should -Be 3
            $Masked.appSettings | Should -BeNullOrEmpty
            $Masked.count | Should -Be 3
            Test-RdaSitePropertiesMasked $Masked | Should -BeTrue
            Test-RdaSitePropertiesMasked $Value | Should -BeFalse
            # A list of one stays a list; a hashtable (as the offline mask reads it) is walked the same way.
            (Protect-SitePropertiesValue @{ properties = @(@{ value = 'web' }) })['properties'].GetType().IsArray | Should -BeTrue
            # An Azure word kept only in its place: a real name equal to one is masked elsewhere.
            $T = '(?:non)?prod_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
            Protect-SitePropertiesValue 'DOCKER|private.azurecr.io/custom123' | Should -Match ('^DOCKER\|{0}\.azurecr\.io/{0}$' -f $T)
            Protect-SitePropertiesValue 'DOCKER|r.azurecr.io/node:latest' | Should -Match ('^DOCKER\|{0}\.azurecr\.io/{0}:latest$' -f $T)
            Protect-SitePropertiesValue 'DOCKER|r.azurecr.io/web:v2-prod' | Should -Match ('^DOCKER\|{0}\.azurecr\.io/{0}:{0}-{0}$' -f $T)
            Protect-SitePropertiesValue 'NODE|18-lts' | Should -Be 'NODE|18-lts'
            Protect-SitePropertiesValue 'custom' | Should -Match ('^{0}$' -f $T)
            # Letters of any script are a real part.
            $Name = -join [char[]](0x9867, 0x5BA2, 0x540D)
            $Out = Protect-SitePropertiesValue ('DOTNETCORE|8.0 ' + $Name)
            $Out.Contains($Name) | Should -BeFalse
            Test-RdaSitePropertiesMasked $Out | Should -BeTrue
            Test-RdaSitePropertiesMasked ('DOTNETCORE|8.0 ' + $Name) | Should -BeFalse
            Test-RdaSitePropertiesMasked 'DOCKER|private.azurecr.io/custom123' | Should -BeFalse
            # A long number (an account id) is masked; a GUID run into letters is one part, not a GUID and a word.
            Protect-SitePropertiesValue 'DOCKER|123456789012.dkr.ecr.eu-west-1.amazonaws.com/web:1' | Should -Not -Match '123456789012'
            # A token is random hex, which can hold the digits looked for: the real parts are
            # looked for with the tokens taken out. This token holds them on purpose.
            $Global:FreeTextDictionary['x'] = 'prod_22223333-4444-4000-8000-555555555555'
            $Glued = Protect-SitePropertiesValue 'x 11111111-2222-3333-4444-555555555555ab'
            Test-RdaSitePropertiesMasked $Glued | Should -BeTrue
            ($Glued -replace $T, '') | Should -Not -Match '555555555555ab|2222|3333|4444'
            # A time is kept as it is.
            Protect-SitePropertiesValue '2026-11-15T09:00:00Z' | Should -Be '2026-11-15T09:00:00Z'
            # A time only when it is a real time.
            Protect-SitePropertiesValue '9999-99-99T99:99:99Z' | Should -Not -Be '9999-99-99T99:99:99Z'
            Test-RdaSitePropertiesMasked '9999-99-99T99:99:99Z' | Should -BeFalse
            # A registry host's numbers (an IP) are masked; its port stays.
            $Ip = Protect-SitePropertiesValue 'DOCKER|10.23.45.67:5000/team/image:1'
            $Ip | Should -Not -Match '\b(10|23|45|67)\b'
            $Ip | Should -Match (':5000/{0}/{0}:1$' -f $T)
            # A character outside the Basic Multilingual Plane is a real part, not a separator.
            $Wide = [char]::ConvertFromUtf32(0x1D41A) + [char]::ConvertFromUtf32(0x1D429)
            (Protect-SitePropertiesValue ('DOTNETCORE|8.0 ' + $Wide)).Contains($Wide) | Should -BeFalse
            Test-RdaSitePropertiesMasked ('DOTNETCORE|8.0 ' + $Wide) | Should -BeFalse
            # The masked check reads parts by their place: a list word out of its place fails it.
            Test-RdaSitePropertiesMasked 'DOCKER|r.azurecr.io/node/python' | Should -BeFalse
            Test-RdaSitePropertiesMasked (Protect-SitePropertiesValue 'DOCKER|r.azurecr.io/node:latest') | Should -BeTrue
            Test-RdaSitePropertiesMasked 'go' | Should -BeTrue
            Test-RdaSitePropertiesMasked 'NODE|18-io' | Should -BeFalse
            # An IP is one real part anywhere; a bracketed IPv6 registry host is masked, its port kept.
            Protect-SitePropertiesValue 'note 10.1.2.3 end' | Should -Not -Match '10\.1\.2\.3|\b(10|1|2|3)\b'
            # With the tokens taken out, as above; this token holds the digits on purpose.
            $Global:FreeTextDictionary['team'] = 'prod_56789012-5678-4000-8000-901256789012'
            $V6 = Protect-SitePropertiesValue 'DOCKER|[1234:5678:9012:3456:7890:1234:5678:9012]:5000/team/image:1'
            ($V6 -replace $T, '') | Should -Not -Match '5678|9012'
            $V6 | Should -Match (':5000/{0}/{0}:1$' -f $T)
            # A bare IPv6 address, and an IP run into letters, are one real part too.
            Protect-SitePropertiesValue 'conn 2001:db8::8a2e:370:7334 ok' | Should -Match ('^{0} {0} {0}$' -f $T)
            Protect-SitePropertiesValue 'host10.20.30.40 x' | Should -Match ('^{0} {0}$' -f $T)
            Protect-SitePropertiesValue 'at 10.1.2.3abc' | Should -Match ('^{0} {0}$' -f $T)
            # An IPv6 address with an IPv4 tail, or run into letters, is one part too.
            Protect-SitePropertiesValue 'a ::ffff:192.0.2.128 b' | Should -Match ('^{0} {0} {0}$' -f $T)
            Protect-SitePropertiesValue 'host2001:db8::1 x' | Should -Match ('^{0} {0}$' -f $T)
            Test-RdaSitePropertiesMasked 'DOTNETCORE|8.0 x::ffff:192.0.2.128' | Should -BeFalse
            # However many letters run into it.
            Protect-SitePropertiesValue (('q' * 300) + 'fd00:1234:5678::1') | Should -Match ('^{0}$' -f $T)
            # A long run of hex letters costs one pass (no IPv6 search from every place in it).
            $Watch = [System.Diagnostics.Stopwatch]::StartNew()
            $null = Protect-SitePropertiesValue ('abcde12345' * 3200)
            $Watch.Elapsed.TotalSeconds | Should -BeLessThan 2
            # A separator run that starts with '[' stays a separator.
            Protect-SitePropertiesValue '[Prod] a' | Should -Match ('^\[{0}\] {0}$' -f $T)
            Protect-SitePropertiesValue 'Foo :: Bar' | Should -Match ('^{0} :: {0}$' -f $T)
            # Brackets around a word or a number are separators, not an IPv6 address.
            Protect-SitePropertiesValue '[dead] a' | Should -Match ('^\[{0}\] {0}$' -f $T)
            Protect-SitePropertiesValue '[1234]' | Should -Match ('^\[{0}\]$' -f $T)
            # A number is kept only where Azure writes one (a version, a tag, a port), not in an app setting's value.
            $Setting = Protect-SitePropertiesValue @{ name = 'CustomerAccountCode'; value = '450012' }
            $Setting['value'] | Should -Match ('^{0}$' -f $T)
            Test-RdaSitePropertiesMasked @{ name = 'CustomerAccountCode'; value = '450012' } | Should -BeFalse
            Protect-SitePropertiesValue 'DOCKER|r.azurecr.io:5000/team2/web:42' | Should -Match ('^DOCKER\|{0}\.azurecr\.io:5000/{0}/{0}:42$' -f $T)
            Protect-SitePropertiesValue 'DOTNETCORE|8.0' | Should -Be 'DOTNETCORE|8.0'
            # A value with a '|' whose head is no stack word is the customer's, version and all.
            Protect-SitePropertiesValue 'acct|450012' | Should -Match ('^{0}\|{0}$' -f $T)
            Protect-SitePropertiesValue 'CustomerCode|450012-77' | Should -Match ('^{0}\|{0}-{0}$' -f $T)
            # Azure's words stay only as the value of a setting Azure names, not in another object.
            $Secret = Protect-SitePropertiesValue @{ name = 'CustomerSecret'; value = 'docker' }
            $Secret['value'] | Should -Match ('^{0}$' -f $T)
            $Secret['name'] | Should -Match ('^{0}$' -f $T)
            Test-RdaSitePropertiesMasked @{ name = 'CustomerSecret'; value = 'docker' } | Should -BeFalse
            $Fx = Protect-SitePropertiesValue @{ name = 'LinuxFxVersion'; value = 'NODE|18-lts' }
            $Fx['name'] | Should -Be 'LinuxFxVersion'
            $Fx['value'] | Should -Be 'NODE|18-lts'
            (Protect-SitePropertiesValue @{ other = 'LinuxFxVersion' })['other'] | Should -Match ('^{0}$' -f $T)
            # A setting only in the 'properties' or 'metadata' list Azure writes; elsewhere (an app setting) it is
            # the customer's, and so are an app setting dictionary's keys.
            $Nested = Protect-SitePropertiesValue @{ appSettings = @(@{ name = 'LinuxFxVersion'; value = 'PYTHON|450012' }); properties = @(@{ name = 'LinuxFxVersion'; value = 'PYTHON|3.11' }) }
            (ConvertTo-Json -InputObject $Nested['appSettings'] -Compress -Depth 5) | Should -Not -Match '450012|LinuxFxVersion|PYTHON'
            $Nested['properties'][0]['value'] | Should -Be 'PYTHON|3.11'
            $Keys = Protect-SitePropertiesValue @{ appSettings = @{ CustomerKey = 'v1' } }
            @($Keys['appSettings'].Keys) | Should -Match ('^{0}$' -f $T)
            Test-RdaSitePropertiesMasked $Keys | Should -BeTrue
            Test-RdaSitePropertiesMasked @{ appSettings = @{ CustomerKey = 'v1' } } | Should -BeFalse
            # Two masked keys of one object are two entries: a plain value under either is found.
            $Two = Protect-SitePropertiesValue @{ appSettings = @(@{ name = 'CustomerSecret'; value = 'acme-payroll' }) }
            $Item = $Two['appSettings'][0]
            foreach ($K in @($Item.Keys))
            {
                $Planted = @{ appSettings = @(@{}) }
                foreach ($K2 in @($Item.Keys)) { $Planted['appSettings'][0][$K2] = $(if ($K2 -eq $K) { 'acmepayroll' } else { $Item[$K2] }) }
                Test-RdaSitePropertiesMasked $Planted | Should -BeFalse -Because $K
            }
            Test-RdaSitePropertiesMasked $Two | Should -BeTrue
            # Plain letters glued to a token are not a mark word.
            $Tok = $Global:FreeTextDictionary['custom']
            Test-RdaSitePropertiesMasked ('DOTNETCORE|8.0 ' + $Tok + 'jazz') | Should -BeFalse
            Test-RdaSitePropertiesMasked @{ other = @{ ($Tok + 'buzz') = $Tok } } | Should -BeFalse
            # A plain value can never equal a mark word: the marks are made for each value checked.
            Test-RdaSitePropertiesMasked @{ appSettings = @{ $Tok = 'zzrdatokenmarkazz'; $Global:FreeTextDictionary['web'] = 'zzrdatokenmarkzz' } } | Should -BeFalse
            # Two tokens that touch still read as masked.
            Test-RdaSitePropertiesMasked ('DOTNETCORE|8.0 ' + $Global:FreeTextDictionary['custom'] + $Global:FreeTextDictionary['custom']) | Should -BeTrue
            # A time as the pull writes it, lower-cased, is a time.
            Protect-SitePropertiesValue '2026-11-15t09:00:00z' | Should -Be '2026-11-15t09:00:00z'
            # A masked number alone is not a real value the leak scan looks for; a masked word is.
            $Global:FreeTextDictionary['1234567'] = 'prod_00000000-0000-0000-0000-000000000001'
            $Set = Get-RdaRealValueSet
            $Set.Contains('1234567') | Should -BeFalse
            $Set.Contains('myreg') | Should -BeTrue
            # An isolated Functions stack is Azure's word.
            Protect-SitePropertiesValue 'DOTNET-ISOLATED|8.0' | Should -Be 'DOTNET-ISOLATED|8.0'
        }
        finally { $Global:FreeTextDictionary = $Saved }
    }

    It 'masks an image the same on a host set to Thai (th-TH), whose text rules skip marks such as / and :' {
        $Saved = $Global:FreeTextDictionary
        $SavedCulture = [cultureinfo]::CurrentCulture
        try
        {
            $Global:FreeTextDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
            $Values = @('DOCKER|myreg.azurecr.io/web:2', 'DOCKER|r.azurecr.io:5000/team2/web:42')
            $Default = @($Values | ForEach-Object { Protect-SitePropertiesValue $_ })
            $Default[0] | Should -Be ('DOCKER|{0}.azurecr.io/{1}:2' -f $Global:FreeTextDictionary['myreg'], $Global:FreeTextDictionary['web'])
            [cultureinfo]::CurrentCulture = [cultureinfo]::new('th-TH')
            @($Values | ForEach-Object { Protect-SitePropertiesValue $_ }) | Should -Be $Default
        }
        finally
        {
            [cultureinfo]::CurrentCulture = $SavedCulture
            $Global:FreeTextDictionary = $Saved
        }
    }
}

Describe 'Get-RdaPageFailedCollector' {
    It 'reads the collectors a page names, and refuses a cut page or a banner that lists fewer than it counts' {
        $Banner = '<div class="coverage-banner"><span class="coverage-icon">&#9888;</span><div><b>Incomplete collection:</b> 2 resource type(s) could not be collected and are MISSING from this report - not empty because there are none, but because the collector errored: <code>VMSS</code>, <code>(unnamed collector)</code>. See the Diagnostics log in this bundle for the underlying error, then re-run.</div></div>'
        $Page = "<html><body>$Banner<p>x</p><script>`n</script>`n</body>`n</html>`n"
        @(Get-RdaPageFailedCollector -Html $Page) | Should -Be @('VMSS', '(unnamed collector)')
        @(Get-RdaPageFailedCollector -Html ($Page -replace [regex]::Escape($Banner), '')).Count | Should -Be 0
        { Get-RdaPageFailedCollector -Html $Page.Substring(0, $Page.IndexOf('<p>')) } | Should -Throw '*cut off*'
        { Get-RdaPageFailedCollector -Html ($Page -replace '<code>VMSS</code>, ', '') } | Should -Throw '*fewer*'
        { Get-RdaPageFailedCollector -Html ($Page -replace '\. See the Diagnostics.*?</div></div>', '') } | Should -Throw '*banner is cut off*'
    }
}

Describe 'Get-RdaPagePartialCollector' {
    It 'reads the collectors a page names as partly collected, and refuses a banner that is cut or lists fewer than it counts' {
        $Banner = '<div class="coverage-banner"><span class="coverage-icon">&#9888;</span><div><b>Partly collected:</b> 1 collector(s) could not read all of their rows after their retries (throttling, a timeout, a server error or a partial answer): <code>AVDUsers</code>. The rows they read are in the inventory file of this report (Inventory_*.json); collect the subscription again for the rest.</div></div>'
        $Page = "<html><body>$Banner<p>x</p><script>`n</script>`n</body>`n</html>`n"
        @(Get-RdaPagePartialCollector -Html $Page) | Should -Be @('AVDUsers')
        @(Get-RdaPageFailedCollector -Html $Page).Count | Should -Be 0
        @(Get-RdaPagePartialCollector -Html ($Page -replace [regex]::Escape($Banner), '')).Count | Should -Be 0
        { Get-RdaPagePartialCollector -Html ($Page -replace '<code>AVDUsers</code>', '') } | Should -Throw '*fewer*'
        { Get-RdaPagePartialCollector -Html ($Page -replace '\. The rows they read.*?</div></div>', '') } | Should -Throw '*banner is cut off*'
    }
}

Describe 'ConvertFrom-RdaRunSummaryText detail lists' {
    BeforeAll {
        # As the wrapper writes it (Out-File) and the mask reads it (Get-Content): a message
        # over several lines is several lines.
        function script:Get-RoundTrip([string[]]$Lines)
        {
            $F = Join-Path ([IO.Path]::GetTempPath()) ('RdaRs_' + [guid]::NewGuid().ToString('N') + '.log')
            try { $Lines | Out-File -FilePath $F -Encoding utf8; return @(Get-Content -LiteralPath $F) }
            finally { Remove-Item -LiteralPath $F -Force -ErrorAction SilentlyContinue }
        }
        $script:RsArgs = @{ InvocationParameters = ([ordered]@{}); Version = '3.2.3'; StartTime = ([datetime]'2026-11-13 08:00:00'); EndTime = ([datetime]'2026-11-13 09:00:00'); Visible = 3; Eligible = 3; Processed = 3 }
        # The splat with its own -InvocationParameters (PowerShell 7.0 refuses a parameter both splatted and named).
        function script:Get-RsArgs($Invocation) { $A = @{} + $script:RsArgs; $A['InvocationParameters'] = $Invocation; $A }
        $script:Guid = '12345678-1234-1234-1234-123456789012'
        # The three times of a run summary as an earlier version wrote them: in the culture of the computer.
        function script:Get-EarlierTimes([string[]]$Lines, [cultureinfo]$Culture)
        {
            foreach ($Line in $Lines)
            {
                $Found = [regex]::Match($Line, '^(Generated \(UTC\) : |Run started     : |Run finished    : )(\d{4}-\d{2}-\d{2})([T ])(\d{2}:\d{2}:\d{2})(Z?)$')
                if (-not $Found.Success) { $Line; continue }
                $At = [datetime]::ParseExact(($Found.Groups[2].Value + ' ' + $Found.Groups[4].Value), 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
                $Found.Groups[1].Value + $At.ToString(('yyyy-MM-dd{0}HH:mm:ss{1}' -f $Found.Groups[3].Value, $Found.Groups[5].Value), $Culture)
            }
        }
    }

    It 'gives the times of a run summary back as they were, on a computer set to <Reader>' -ForEach @(
        @{ Reader = 'en-US' }, @{ Reader = 'fi-FI' }, @{ Reader = 'th-TH' }, @{ Reader = 'ar-SA' }, @{ Reader = 'fa-IR' }
    ) {
        $Written = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs)
        @($Written | Where-Object { $_ -like 'Run started*' }) | Should -Be 'Run started     : 2026-11-13 08:00:00'
        $Saved = [cultureinfo]::CurrentCulture
        foreach ($Writer in '', 'fi-FI', 'th-TH', 'ar-SA', 'fa-IR')
        {
            $Lines = @(script:Get-EarlierTimes $Written ([cultureinfo]::GetCultureInfo($Writer)))
            try
            {
                [cultureinfo]::CurrentCulture = $Reader
                $Back = (ConvertFrom-RdaRunSummaryText -Lines $Lines).Arguments
                $Again = @(Get-RunSummaryLogContent @Back)
            }
            finally { [cultureinfo]::CurrentCulture = $Saved }
            $Back.StartTime | Should -Be $script:RsArgs.StartTime -Because "the log was written on a computer set to '$Writer'"
            $Back.EndTime | Should -Be $script:RsArgs.EndTime -Because "the log was written on a computer set to '$Writer'"
            @($Again | Where-Object { $_ -like 'Run started*' }) | Should -Be 'Run started     : 2026-11-13 08:00:00'
        }
        # A computer with a wrong clock: no calendar gives a year of this century, and the log is read as the run writes it.
        foreach ($Year in 1970, 1999, 2060, 2099)
        {
            $Wrong = @($Written -replace '^(Run (?:started |finished)    : )2026', ('${1}' + $Year))
            try
            {
                [cultureinfo]::CurrentCulture = $Reader
                $Back = (ConvertFrom-RdaRunSummaryText -Lines $Wrong).Arguments
            }
            finally { [cultureinfo]::CurrentCulture = $Saved }
            $Back.StartTime | Should -Be ([datetime]::new($Year, 11, 13, 8, 0, 0)) -Because "the clock said $Year"
            $Back.EndTime | Should -Be ([datetime]::new($Year, 11, 13, 9, 0, 0)) -Because "the clock said $Year"
        }
    }

    It 'names no cause and no command for a subscription with no access, and reads the head of that list in both formats' {
        $Lines = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -EmptyNoAccess @([pscustomobject]@{ Name = 'Sub C'; Id = $script:Guid }))
        $Head = '0-resource subscriptions with no access (detail):'
        $Lines | Should -Contain $Head
        ($Lines -join "`n") | Should -Not -Match 'grant Reader'
        # The head of the legacy format the mask still reads.
        $Legacy = @($Lines | ForEach-Object { $_ -replace ('^' + [regex]::Escape($Head) + '\z'), '0-resource subscriptions with NO ACCESS (grant Reader, re-run -Resume):' })
        $Legacy | Should -Not -Contain $Head
        foreach ($Log in @($Lines, $Legacy))
        {
            @((ConvertFrom-RdaRunSummaryText -Lines $Log).Arguments.EmptyNoAccess).Count | Should -Be 1
            { ConvertFrom-RdaRunSummaryText -Lines @($Log | Where-Object { $_ -notlike '  - Sub C*' }) } | Should -Throw '*detail list*'
        }
    }

    It 'reads messages and reasons that run over lines, and still counts each list' {
        $Coverage = @('3 subscription(s) in this run (3 visible to the tenant), 1 report(s) in this zip.', '2 subscription(s) without a report in this zip:', ("  - Sub B ($script:Guid): collection failed: Operation returned an invalid status code 'Forbidden'`nPlease provide below info when asking for support: x`n`n  more: not collected by this run"), "  - Sub C ($script:Guid): not collected by this run (for example an interrupted run; the next run collects it)")
        $Failures = @([pscustomobject]@{ Id = $script:Guid; Module = 'VMSS'; Message = "line one`nPlease provide below info when asking for support:`nHealth:" }, [pscustomobject]@{ Id = $script:Guid; Module = 'AKS'; Message = 'x' })
        $Lines = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines $Coverage -CollectorFailures $Failures)
        $S = ConvertFrom-RdaRunSummaryText -Lines $Lines
        @($S.CoverageLines) | Should -Be @('3 subscription(s) in this run (3 visible to the tenant), 1 report(s) in this zip.', '2 subscription(s) without a report in this zip:', '  - 1 collection failed', '  - 1 not collected')
        @($S.Arguments.CollectorFailures).Count | Should -Be 2
    }

    It 'keeps each reason a run words itself for a subscription without a report, and of any other text only its kind' {
        $Sub = { param($N, $State = 'Enabled') [pscustomobject]@{ Id = ('{0}2345678-1234-1234-1234-123456789012' -f $N); Name = ('Sub {0} (a: b)' -f $N); State = $State } }
        foreach ($Mode in @{}, @{ FreshOnly = $true }, @{ ResumeFailedOnly = $true })
        {
            $Visible = @(1..7 | ForEach-Object { & $Sub $_ $(if ($_ -eq 5) { 'Warned' } else { 'Enabled' }) })
            $Limited = @([pscustomobject]@{ Id = $Visible[0].Id; Name = 'x'; Attempts = 4; Reason = 'raw' })
            $Coverage = Get-RunReportCoverage @Mode -Visible $Visible -RunIds @($Visible | Where-Object State -EQ 'Enabled' | ForEach-Object Id) -RetryLimited $Limited -MissingReports @($Visible[1]) -MissingReportCount 2 `
                -NotReadableIds @($Visible[2].Id) -CompletedEarlierIds @($Visible[3].Id) -FailedAttempts @([pscustomobject]@{ Id = $Visible[5].Id; Attempts = 1; Reason = 'Forbidden for Contoso (state: x)' })
            $Lines = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines @(Get-RunReportCoverageLines -Coverage $Coverage))
            $Read = (ConvertFrom-RdaRunSummaryText -Lines $Lines).Coverage
            $Read.InRun | Should -Be $Coverage.InRun
            $Read.UnnamedMissing | Should -Be 1
            foreach ($Want in $Coverage.WithoutReport)
            {
                $Got = @($Read.WithoutReport | Where-Object Name -EQ $Want.Name)
                $Got.Count | Should -Be 1 -Because $Want.Name
                $Got[0].Kind | Should -BeExactly $Want.Kind
                $Got[0].Reason | Should -BeExactly $(if ($Want.Kind -eq 'collection failed') { 'collection failed' } else { $Want.Reason })
                if ($Want.Kind -ne 'skipped by the role check') { $Got[0].Id | Should -BeExactly $Want.Id }
            }
        }
        Test-RdaCoverageReason -Reason 'not enabled or excluded (state: Contoso Retail)' | Should -BeFalse
        Test-RdaCoverageReason -Reason "not enabled or excluded (state: Warned)`n" | Should -BeFalse
    }

    It 'refuses a run summary cut before or inside a detail list a count above 0 adds' {
        $Cases = @(
            @{ CollectorFailures = @([pscustomobject]@{ Id = $script:Guid; Module = 'VMSS'; Message = "a`nb" }, [pscustomobject]@{ Id = $script:Guid; Module = 'AKS'; Message = 'x' }) }
            @{ RetryLimited = @([pscustomobject]@{ Name = 'Sub B'; Id = $script:Guid; Attempts = 3; Reason = 'x' }) }
            @{ EmptyNoAccess = @([pscustomobject]@{ Name = 'Sub C'; Id = $script:Guid }) }
            @{ FailedSubscriptions = @('Sub D (stream-1: x)') }
            @{ MetricsFailedSubs = @([pscustomobject]@{ Name = 'Sub E'; Id = $script:Guid; Message = 'auth' }) }
            @{ MetricsFailedSubs = @([pscustomobject]@{ Name = 'Sub F'; Id = $script:Guid; Message = 'x'; Complete = $false }) }
            @{ ConsumptionFailedSubs = @([pscustomobject]@{ Name = 'Sub G'; Id = $script:Guid; Message = 'x' }) }
            @{ RetryLimited = @([pscustomobject]@{ Name = 'Sub H'; Id = $script:Guid; Attempts = 3; Reason = 'x' }); MissingReports = @([pscustomobject]@{ Name = 'Sub H'; Id = $script:Guid }); MissingReportCount = 1 }
        )
        foreach ($Case in $Cases)
        {
            $Lines = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs @Case)
            { ConvertFrom-RdaRunSummaryText -Lines $Lines } | Should -Not -Throw -Because ($Case.Keys -join ',')
            $Health = [array]::IndexOf($Lines, 'Health:')
            # Cut right after the last Health line (the line before the blank that ends the section).
            $HealthLast = $Health; while ($HealthLast + 1 -lt $Lines.Count -and $Lines[$HealthLast + 1] -ne '') { $HealthLast++ }
            { ConvertFrom-RdaRunSummaryText -Lines $Lines[0..$HealthLast] } | Should -Throw '*detail list*' -Because ($Case.Keys -join ',')
            { ConvertFrom-RdaRunSummaryText -Lines $Lines[0..($Lines.Count - 2)] } | Should -Throw '*detail list*' -Because ($Case.Keys -join ',')
        }
    }

    It 'reads the subscriptions a run turned the metrics off for as a count, writes them masked as that count, and refuses their list cut short' {
        $Off = @([pscustomobject]@{ Name = 'Sub C'; Id = $script:Guid }, [pscustomobject]@{ Name = 'Sub D'; Id = '22345678-1234-1234-1234-123456789012' })
        $Lines = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -MetricsOffSubs $Off)
        $Lines | Should -Contain '  Metrics turned off subs       : 2'
        $Head = [array]::IndexOf($Lines, 'Metrics turned off subscriptions (detail; -SkipMetrics part way through the run, so their reports have no metrics; the others keep theirs):')
        @($Lines[($Head + 1)..($Head + 2)]) | Should -Be @("  - Sub C ($script:Guid)", '  - Sub D (22345678-1234-1234-1234-123456789012)')
        $S = ConvertFrom-RdaRunSummaryText -Lines $Lines
        @($S.Arguments.MetricsOffSubs).Count | Should -Be 2
        $RsArgs = $S.Arguments
        $Masked = @(Get-RunSummaryLogContent @RsArgs -Obfuscated)
        $Masked | Should -Contain '  Metrics turned off subs       : 2'
        ($Masked -join "`n") | Should -Not -Match 'Sub C|Sub D|12345678-1234|Metrics turned off subscriptions'
        { ConvertFrom-RdaRunSummaryText -Lines $Lines[0..($Lines.Count - 2)] } | Should -Throw '*detail list*'
        # A run with none writes no such line, and its log reads back with none.
        $None = ConvertFrom-RdaRunSummaryText -Lines (script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs))
        @($None.Arguments.MetricsOffSubs) | Should -BeNullOrEmpty
        $NoneArgs = $None.Arguments
        @(Get-RunSummaryLogContent @NoneArgs -Obfuscated | Where-Object { $_ -like '*Metrics turned off*' }) | Should -BeNullOrEmpty
    }

    It 'reads the subscriptions without their Marketplace usage, keeps them masked, and refuses their list cut short' {
        $Why = 'Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports'
        $Without = @([pscustomobject]@{ Name = 'Sub C'; Id = $script:Guid }, [pscustomobject]@{ Name = 'Sub D'; Id = '22345678-1234-1234-1234-123456789012' })
        $Lines = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -NoMarketplaceSubs $Without)
        $Lines | Should -Contain '  Marketplace not included subs : 2'
        $Head = [array]::IndexOf($Lines, "Marketplace not included subscriptions (detail; $Why):")
        @($Lines[($Head + 1)..($Head + 2)]) | Should -Be @("  - Sub C ($script:Guid)", '  - Sub D (22345678-1234-1234-1234-123456789012)')
        $S = ConvertFrom-RdaRunSummaryText -Lines $Lines
        @($S.Lists.NoMarketplace | ForEach-Object { '{0} ({1})' -f $_.Name, $_.Id }) | Should -Be @("Sub C ($script:Guid)", 'Sub D (22345678-1234-1234-1234-123456789012)')
        $RsArgs = $S.Arguments
        $Masked = @(Get-RunSummaryLogContent @RsArgs -Obfuscated)
        $Masked | Should -Contain '  Marketplace not included subs : 2'
        ($Masked -join "`n") | Should -Not -Match 'Sub C|Sub D|12345678-1234'
        { ConvertFrom-RdaRunSummaryText -Lines $Lines[0..($Lines.Count - 2)] } | Should -Throw '*detail list*'
        $None = @(Get-RunSummaryLogContent @script:RsArgs)
        @($None | Where-Object { $_ -like '*Marketplace*' }) | Should -BeNullOrEmpty
        @((ConvertFrom-RdaRunSummaryText -Lines (script:Get-RoundTrip $None)).Arguments.NoMarketplaceSubs) | Should -BeNullOrEmpty
    }

    It 'says the legacy log format by what it is in its comments, not by the builds that wrote it' {
        $Tokens = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$Tokens, [ref]$null)
        $Said = ((@($Tokens | Where-Object { $_.Kind -eq 'Comment' } | ForEach-Object { $_.Text -replace '^#\s?', '' })) -join ' ') -replace '\s+', ' '
        $Said | Should -Not -Match 'fork main|the build before this one|an earlier build wrote'
        $Said.Contains('A log in the legacy format the mask still reads') | Should -BeTrue
    }

    It 'reads the retry-limit detail lists under the heads an earlier build wrote' {
        $Case = @{ RetryLimited = @([pscustomobject]@{ Name = 'Sub H'; Id = $script:Guid; Attempts = 3; Reason = 'x' }); MissingReports = @([pscustomobject]@{ Name = 'Sub H'; Id = $script:Guid }); MissingReportCount = 1 }
        $Lines = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs @Case)
        $Way = 'run the same command with -Resume -RetryLimitReached in place of -Fresh or -ResumeFailedOnly (it keeps what the unfinished run completed), or start a new run with -Fresh'
        # A log in the legacy format the mask still reads: its two list heads and its count line name the way on
        # in full, where the current format points at the guide.
        $Tally = '  Report missing, retry limit reached : 1 (not in this zip; a run that continues this one does not collect these without -RetryLimitReached; to try them again, see Which flag to use below)'
        $EarlierTally = '  Report missing, retry limit reached : 1 (not in this zip; a run that continues this one does not collect these without -RetryLimitReached; to try them again, {0})' -f $Way
        $Lines | Should -Contain $Tally
        $Earlier = @($Lines | ForEach-Object { $_.Replace('to try them again, see Which flag to use above):', ('to try them again, {0}):' -f $Way)).Replace($Tally, $EarlierTally) })
        @($Earlier | Where-Object { $_ -like "*$Way*" }) | Should -HaveCount 3
        $Earlier | Should -Contain $EarlierTally
        $S = ConvertFrom-RdaRunSummaryText -Lines $Earlier
        @($S.Arguments.RetryLimited).Count | Should -Be 1
        # The mask writes this build's lines from it.
        $RsArgs = $S.Arguments
        $Masked = @(Get-RunSummaryLogContent @RsArgs -Obfuscated)
        $Masked | Should -Contain $Tally
        @($Masked | Where-Object { $_ -like "*$Way*" }) | Should -BeNullOrEmpty
        # Still read as list heads: the lists hold their entries.
        { ConvertFrom-RdaRunSummaryText -Lines @($Earlier | Where-Object { $_ -notlike '  - Sub H*' }) } | Should -Throw '*detail list*'
        # Only that exact line is read as this build's: any other text there is refused.
        { ConvertFrom-RdaRunSummaryText -Lines @($Earlier | ForEach-Object { $_.Replace($EarlierTally, $EarlierTally.Replace('-Fresh)', '-Fresh again)')) }) } | Should -Throw '*not as the run writes it*'
    }

    It 'keeps a reason''s own bullet line in its entry, and refuses a reason line that reads as a section, or a coverage line not as the run writes it' {
        $Head = '2 subscription(s) in this run (2 visible to the tenant), 1 report(s) in this zip.'
        $Bullet = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines @($Head, '1 subscription(s) without a report in this zip:', "  - Sub B ($script:Guid): collection failed: Forbidden`n    - check the role`n    - then retry"))
        @((ConvertFrom-RdaRunSummaryText -Lines $Bullet).CoverageLines) | Should -Be @($Head, '1 subscription(s) without a report in this zip:', '  - 1 collection failed')
        $Section = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines @($Head, '1 subscription(s) without a report in this zip:', "  - Sub B ($script:Guid): collection failed: x`nSubscriptions:`n  Failed    : 0"))
        { ConvertFrom-RdaRunSummaryText -Lines $Section } | Should -Throw '*out of order*'
        # A header seen first but later than the writer writes it.
        $Late = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -HostVCpu 4)
        $HostAt = [array]::IndexOf($Late, 'Host / parallelism:')
        $SubAt = [array]::IndexOf($Late, 'Subscriptions:')
        $Moved = @($Late[0..($HostAt - 1)]) + @($Late[$SubAt..($Late.Count - 1)] | Select-Object -First 1) + @('  Visible   : 2') + @('', 'Host / parallelism:', '  Host vCPU         : 4')
        { ConvertFrom-RdaRunSummaryText -Lines $Moved } | Should -Throw '*out of order*'
        # The coverage section without its count line, or entries without their heading.
        $Full = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines @($Head, '1 subscription(s) without a report in this zip:', "  - Sub B ($script:Guid): not collected by this run (x)"))
        { ConvertFrom-RdaRunSummaryText -Lines $Full } | Should -Not -Throw
        { ConvertFrom-RdaRunSummaryText -Lines @($Full | Where-Object { $_ -ne "  $Head" }) } | Should -Throw
        { ConvertFrom-RdaRunSummaryText -Lines @($Full | Where-Object { $_ -ne '  1 subscription(s) without a report in this zip:' }) } | Should -Throw '*coverage line*'
        $NoCount = @($Full | Where-Object { $_ -ne "  $Head" -and $_ -ne '  1 subscription(s) without a report in this zip:' -and $_ -notlike '    - Sub B*' })
        { ConvertFrom-RdaRunSummaryText -Lines $NoCount } | Should -Throw '*no count line*'
        # Copied-on text only in the writer's forms: a parameter of the wrapper, the tuning
        # numbers as numbers, the tool version's three numbers, a source word of the wrapper.
        # The splat with its own -InvocationParameters (PowerShell 7.0 refuses a parameter both splatted and named).
        $WithStreams = @{} + $script:RsArgs
        $WithStreams['InvocationParameters'] = [ordered]@{ ParallelStreams = 2 }
        $Plain = script:Get-RoundTrip @(Get-RunSummaryLogContent @WithStreams -HostVCpu 4 -Streams 2 -StreamsSource 'auto')
        { ConvertFrom-RdaRunSummaryText -Lines $Plain } | Should -Not -Throw
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '^  -ParallelStreams 2$', '  -ContosoSecret 2') } | Should -Throw '*parameter the wrapper does not have*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '^  -ParallelStreams 2$', '  -ParallelStreams contoso-secret') } | Should -Throw '*not a number*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '^Tool version    : 3\.2\.3$', 'Tool version    : contoso-secret') } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '\(auto\)$', '(contoso-secret)') } | Should -Throw
        # The tool version once; no -WhatIf (the wrapper does not support ShouldProcess).
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain | Where-Object { $_ -notlike 'Tool version*' }) } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain | ForEach-Object { $_; if ($_ -like 'Tool version*') { $_ } }) } | Should -Throw '*head of the run summary*'
        # The head holds the writer's lines only, each once.
        $Timed = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs)
        { ConvertFrom-RdaRunSummaryText -Lines $Timed } | Should -Not -Throw
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed | ForEach-Object { $_; if ($_ -like 'Run started*') { $_ } }) } | Should -Throw '*head of the run summary*'
        # In the writer's order, Generated required, the duration only from both times and equal to them.
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed | Where-Object { $_ -notlike 'Generated*' }) } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed | Where-Object { $_ -notlike 'Run started*' }) } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed -replace '^Total duration  : .*$', 'Total duration  : 9m 00s') } | Should -Throw '*head of the run summary*'
        # The writer takes the duration from the full times, the printed ones cut to the second.
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed -replace '^Total duration  : .*$', 'Total duration  : 59m 59s') } | Should -Not -Throw
        $Started = [array]::IndexOf($Timed, ($Timed | Where-Object { $_ -like 'Run started*' } | Select-Object -First 1))
        $Swapped = @($Timed); $Swapped[$Started], $Swapped[$Started + 1] = $Swapped[$Started + 1], $Swapped[$Started]
        { ConvertFrom-RdaRunSummaryText -Lines $Swapped } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed | ForEach-Object { if ($_ -like 'Parameters:') { '' }; $_ }) } | Should -Throw '*head of the run summary*'
        # A log of an earlier version from a host whose culture writes the time with '.' (fi-FI, da-DK), and a 7.4 run's -ProgressAction.
        $Saved = [cultureinfo]::CurrentCulture
        $Sp = script:Get-RsArgs ([ordered]@{ ProgressAction = 'SilentlyContinue' })
        $Finnish = @(script:Get-EarlierTimes (script:Get-RoundTrip @(Get-RunSummaryLogContent @Sp)) ([cultureinfo]'fi-FI'))
        @($Finnish | Where-Object { $_ -like 'Run started*' })[0] | Should -Match '\d{2}\.\d{2}\.\d{2}$'
        (ConvertFrom-RdaRunSummaryText -Lines $Finnish).Arguments.StartTime | Should -Be ([datetime]'2026-11-13 08:00:00')
        # A host whose calendar is not Gregorian (fa-IR), over a month end of that calendar.
        $Persian = @{} + $script:RsArgs; $Persian.HostRamGB = 15.6; $Persian.StartTime = [datetime]'2026-09-22 20:00:00'; $Persian.EndTime = [datetime]'2026-09-23 04:30:00'
        try { [cultureinfo]::CurrentCulture = 'fa-IR'; $FaLines = script:Get-RoundTrip @(Get-RunSummaryLogContent @Persian) }
        finally { [cultureinfo]::CurrentCulture = $Saved }
        $FaLines = @(script:Get-EarlierTimes $FaLines ([cultureinfo]'fa-IR'))
        # The date as this runtime's fa-IR writes it (.NET 5+: the Persian calendar, 1405-06-31; .NET Core 3.1: Gregorian).
        $FaDate = $Persian.StartTime.ToString('yyyy-MM-dd', [cultureinfo]'fa-IR')
        @($FaLines | Where-Object { $_ -like 'Run started*' })[0] | Should -Match ('^Run started     : ' + [regex]::Escape($FaDate))
        $FaBack = (ConvertFrom-RdaRunSummaryText -Lines $FaLines).Arguments
        $FaBack.StartTime | Should -Be $Persian.StartTime
        $FaBack.EndTime | Should -Be $Persian.EndTime
        # fa-IR writes the RAM figure with its own decimal mark (U+066B).
        @($FaLines | Where-Object { $_ -like '  Host RAM*' })[0] | Should -Match ('15[{0}/]6$' -f [char]0x066B) -Because 'ICU writes U+066B, Windows NLS writes /'
        $FaBack.HostRamGB | Should -Be 15.6
        # A Gregorian date on a Persian host is a date of the Persian calendar too: it is read as written.
        $InMonth = @{} + $script:RsArgs; $InMonth.StartTime = [datetime]'2026-09-06 08:00:00'; $InMonth.EndTime = [datetime]'2026-09-06 09:00:00'
        try
        {
            [cultureinfo]::CurrentCulture = 'fa-IR'
            $InLines = script:Get-RoundTrip @(Get-RunSummaryLogContent @InMonth)
            $InBack = (ConvertFrom-RdaRunSummaryText -Lines $InLines).Arguments
        }
        finally { [cultureinfo]::CurrentCulture = $Saved }
        $InBack.StartTime | Should -Be $InMonth.StartTime
        $InBack.EndTime | Should -Be $InMonth.EndTime
        # A Thai host whose user chose the Gregorian calendar writes Gregorian dates: read as written.
        $ThaiGregorian = ([cultureinfo]'th-TH').Clone(); $ThaiGregorian.DateTimeFormat.Calendar = [System.Globalization.GregorianCalendar]::new()
        try
        {
            [cultureinfo]::CurrentCulture = $ThaiGregorian
            $ThLines = script:Get-RoundTrip @(Get-RunSummaryLogContent @InMonth)
            $ThBack = (ConvertFrom-RdaRunSummaryText -Lines $ThLines).Arguments
        }
        finally { [cultureinfo]::CurrentCulture = $Saved }
        @($ThLines | Where-Object { $_ -like 'Run started*' })[0] | Should -Match '^Run started     : 2026-09-06'
        $ThBack.StartTime | Should -Be $InMonth.StartTime
        $ThBack.EndTime | Should -Be $InMonth.EndTime
        # A host in invariant globalization mode builds none of the other cultures: it still reads a run summary.
        $Pwsh = (Get-Process -Id $PID).Path
        $Script = ". '{0}'; . '{1}'; . '{2}'; `$L = @(Get-RunSummaryLogContent -InvocationParameters @{{}} -Version '3.2.3' -Visible 1 -Eligible 1 -Processed 1 -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00')); (ConvertFrom-RdaRunSummaryText -Lines `$L).Arguments.StartTime.ToString('s')" -f (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1'), (Join-Path $script:RepoRoot 'Functions/RunAllSubscriptions.Functions.ps1'), (Join-Path $script:RepoRoot 'Functions/OfflineObfuscation.Functions.ps1')
        $SavedInvariant = $Env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT
        $Env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = '1'
        try { $Out = & $Pwsh -NoProfile -NonInteractive -Command $Script 2>&1 } finally { $Env:DOTNET_SYSTEM_GLOBALIZATION_INVARIANT = $SavedInvariant }
        ($Out | Select-Object -Last 1) | Should -Be '2026-11-13T08:00:00'
        # One culture wrote the generated time and both run times: one separator.
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed -replace '^(Generated \(UTC\) : \S+T\d{2}):(\d{2}):(\d{2})Z$', '$1.$2.$3Z') } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Finnish -replace '^(Generated \(UTC\) : \S+T\d{2})\.(\d{2})\.(\d{2})Z$', '$1:$2:$3Z') } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed -replace '^(Run finished    : \S+ \d{2}):(\d{2}):(\d{2})$', '$1.$2.$3') } | Should -Throw '*head of the run summary*'
        # The duration only in the writer's form, and one time separator through a time.
        foreach ($Off in '60m 00s', '0h 05m 00s', '1h 00m 60s', '059m 59s')
        {
            { ConvertFrom-RdaRunSummaryText -Lines @($Timed -replace '^Total duration  : .*$', ('Total duration  : ' + $Off)) } | Should -Throw '*head of the run summary*' -Because $Off
        }
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed -replace '^(Run started     : \S+ \d{2}):(\d{2}):', '$1:$2.') } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Timed | ForEach-Object { $_; if ($_ -like 'Tool version*') { 'Operator  : contoso-secret' } }) } | Should -Throw '*head of the run summary*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '^  -ParallelStreams 2$', '  -WhatIf') } | Should -Throw '*parameter the wrapper does not have*'
        # Each section line for line as the writer writes it: a line twice, out of order, a value
        # on a switch, a switch with no value, a word or tail the writer does not write.
        $Sp = script:Get-RsArgs ([ordered]@{ ConcurrencyLimit = 4; ParallelStreams = 2; SkipMetrics = [switch]::Present })
        $Many = script:Get-RoundTrip @(Get-RunSummaryLogContent @Sp -HostVCpu 4)
        { ConvertFrom-RdaRunSummaryText -Lines $Many } | Should -Not -Throw
        $SectionCases = @(
            @($Many | ForEach-Object { $_; if ($_ -eq '  -ParallelStreams 2') { $_ } })
            @($Many | ForEach-Object { if ($_ -eq '  -ConcurrencyLimit 4') { '  -ParallelStreams 2' } elseif ($_ -eq '  -ParallelStreams 2') { '  -ConcurrencyLimit 4' } else { $_ } })
            @($Many -replace '^  -SkipMetrics$', '  -SkipMetrics yes')
            @($Many -replace '^  -ParallelStreams 2$', '  -ParallelStreams')
            @($Many | ForEach-Object { $_; if ($_ -like '  Host vCPU*') { $_ } })
            @($Many -replace '^(  Excluded  : 0) \(non-Enabled\)$', '$1 (contoso-secret)')
            @($Many | ForEach-Object { $_; if ($_ -like '  Collector failures*') { '  Operator failures             : 0' } })
            @($Many | ForEach-Object { $_; if ($_ -eq '  -ConcurrencyLimit 4') { '  (defaults - no switches or values passed)' } })
        )
        $Ram = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -HostVCpu 4 -HostRamGB 15.6)
        { ConvertFrom-RdaRunSummaryText -Lines $Ram } | Should -Not -Throw
        $SectionCases += , @($Ram | ForEach-Object { $_; if ($_ -like '  Host RAM*') { $_ } })
        foreach ($Case in $SectionCases)
        {
            { ConvertFrom-RdaRunSummaryText -Lines $Case } | Should -Throw
        }
        # The unnamed-missing line only in the writer's words; only its count is kept.
        $Unnamed = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines @('3 subscription(s) in this run (3 visible to the tenant), 1 report(s) in this zip.', '2 subscription(s) without a report in this zip:', '  - 2 report missing that could not be named (see Per-subscription output verification on the console)') -MissingReportCount 2)
        (ConvertFrom-RdaRunSummaryText -Lines $Unnamed).CoverageLines[-1] | Should -Be '  - 2 report missing that could not be named (see Per-subscription output verification on the console)'
        { ConvertFrom-RdaRunSummaryText -Lines @($Unnamed -replace '\(see Per-subscription output verification on the console\)$', '(contoso)') } | Should -Throw '*coverage line*'
        # PowerShell's common parameters are in $PSBoundParameters too, and the writer lists them.
        $Sp = script:Get-RsArgs ([ordered]@{ Debug = [switch]::Present; ErrorAction = 'Stop' })
        $Common = @(Get-RunSummaryLogContent @Sp)
        $Back = (ConvertFrom-RdaRunSummaryText -Lines (script:Get-RoundTrip $Common)).Arguments
        $Again = @(Get-RunSummaryLogContent @Back -Obfuscated | Where-Object { $_ -notlike 'Generated*' })
        $Sp = script:Get-RsArgs ([ordered]@{ Debug = [switch]::Present; ErrorAction = 'Stop'; Obfuscate = [switch]::Present })
        $Live = @(Get-RunSummaryLogContent @Sp -Obfuscated | Where-Object { $_ -notlike 'Generated*' })
        $Again | Should -Be $Live
        $Text = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines @('contoso-secret'))
        { ConvertFrom-RdaRunSummaryText -Lines $Text } | Should -Throw '*coverage line*'
        $Twice = script:Get-RoundTrip @(Get-RunSummaryLogContent @script:RsArgs -CoverageLines @($Head, '1 subscription(s) without a report in this zip:', "  - Sub ($script:Guid): not collected by this run ($script:Guid): collection failed: x"))
        { ConvertFrom-RdaRunSummaryText -Lines $Twice } | Should -Throw '*more than one way*'
    }
}

Describe 'ConvertFrom-RdaMainSummaryMark' {
    It 'reads back the counts and row marks of a plain main summary, so the -Obfuscated one shows the same' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaMain_' + [guid]::NewGuid().ToString('N'))
        try
        {
            $Folders = foreach ($S in '20261113080000000aaaa', '20261113080000000bbbb', '20261113080000000cccc')
            {
                $F = Join-Path $Dir ('ResourcesReport' + $S); New-Item -ItemType Directory -Path $F -Force | Out-Null
                '{"VirtualMachines":[],"Version":"3.2.3"}' | Set-Content -LiteralPath (Join-Path $F "Inventory_ResourcesReport_$S.json")
                '<html></html>' | Set-Content -LiteralPath (Join-Path $F "ResourcesReport_$S.html")
                'ResourcesReport' + $S
            }
            $Consumption = @([pscustomobject]@{ Name = 'Sub A'; Id = 'id-a'; Message = 'x'; ReportFolder = $Folders[0] }, [pscustomobject]@{ Name = 'Sub B'; Id = '(auth)'; Message = 'x'; ReportFolder = $Folders[1] })
            $Metrics = @([pscustomobject]@{ Name = 'Sub C'; Id = 'id-c'; Message = 'x'; ReportFolder = $Folders[2] }, [pscustomobject]@{ Name = 'Sub A'; Id = 'id-a'; Message = 'x'; Complete = $false; ReportFolder = $Folders[0] })
            $Html = { param($C, $M, [switch]$Obf) $Out = Join-Path $Dir ([guid]::NewGuid().ToString('N') + '.html'); New-RdaAllSubHtmlSummary -RunOutputDirectory $Dir -HtmlFile $Out -ReportFolders $Folders -ConsumptionFailedSubs $C -MetricsFailedSubs $M -Obfuscated:$Obf *> $null; (Get-Content -LiteralPath $Out -Raw) -replace '<b>Generated:</b>[^<]*', '' }
            $Marks = ConvertFrom-RdaMainSummaryMark -Html (& $Html $Consumption $Metrics)
            (& $Html $Marks.ConsumptionFailedSubs $Marks.MetricsFailedSubs -Obf) | Should -Be (& $Html $Consumption $Metrics -Obf)
        }
        finally { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'shows the subscriptions a run turned the metrics off for by name, and by count only under -Obfuscated; the mark reader takes the page' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaMain_' + [guid]::NewGuid().ToString('N'))
        try
        {
            $Folders = foreach ($S in '20261113080000000aaaa', '20261113080000000bbbb')
            {
                $F = Join-Path $Dir ('ResourcesReport' + $S); New-Item -ItemType Directory -Path $F -Force | Out-Null
                '{"VirtualMachines":[],"Version":"3.2.3"}' | Set-Content -LiteralPath (Join-Path $F "Inventory_ResourcesReport_$S.json")
                '<html></html>' | Set-Content -LiteralPath (Join-Path $F "ResourcesReport_$S.html")
                'ResourcesReport' + $S
            }
            $Off = @([pscustomobject]@{ Name = 'Sub <C>'; Id = 'id-c' }, [pscustomobject]@{ Name = 'Sub D'; Id = 'id-d' })
            $Html = { param($O, [switch]$Obf) $Out = Join-Path $Dir ([guid]::NewGuid().ToString('N') + '.html'); New-RdaAllSubHtmlSummary -RunOutputDirectory $Dir -HtmlFile $Out -ReportFolders $Folders -MetricsOffSubs $O -Obfuscated:$Obf *> $null; Get-Content -LiteralPath $Out -Raw }
            $Plain = & $Html $Off
            $Plain | Should -BeLike '*<div class="banner warn"><b>Metrics turned off: 2 subscription(s).</b> -SkipMetrics turned the metrics off part way through the run, so the reports of these subscriptions have no metrics; the others keep theirs: Sub &lt;C&gt;, Sub D</div>*'
            $Masked = & $Html $Off -Obf
            $Masked | Should -BeLike '*<div class="banner warn"><b>Metrics turned off: 2 subscription(s).</b> -SkipMetrics turned the metrics off part way through the run, so the reports of those subscriptions have no metrics; the others keep theirs.</div>*'
            $Masked | Should -Not -BeLike '*Sub D*'
            (& $Html @()) | Should -Not -BeLike '*Metrics turned off*'
            { ConvertFrom-RdaMainSummaryMark -Html $Plain } | Should -Not -Throw
        }
        finally { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'counts distinct incomplete entries, keeps a row a repeated entry marks, and reads a Windows link' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaMain_' + [guid]::NewGuid().ToString('N'))
        try
        {
            $Folders = foreach ($S in '20261113080000000aaaa', '20261113080000000bbbb', '20261113080000000cccc', '20261113080000000dddd')
            {
                $F = Join-Path $Dir ('ResourcesReport' + $S); New-Item -ItemType Directory -Path $F -Force | Out-Null
                '{"VirtualMachines":[],"Version":"3.2.3"}' | Set-Content -LiteralPath (Join-Path $F "Inventory_ResourcesReport_$S.json")
                '<html></html>' | Set-Content -LiteralPath (Join-Path $F "ResourcesReport_$S.html")
                'ResourcesReport' + $S
            }
            # One sign-in skip, two incomplete subscriptions, and the first of them again on another row.
            $Metrics = @(
                [pscustomobject]@{ Name = 'Sub C'; Id = 'id-c'; Message = 'x'; ReportFolder = $Folders[2] },
                [pscustomobject]@{ Name = 'Sub A'; Id = 'id-a'; Message = 'x'; Complete = $false; ReportFolder = $Folders[0] },
                [pscustomobject]@{ Name = 'Sub B'; Id = 'id-b'; Message = 'x'; Complete = $false; ReportFolder = $Folders[1] },
                [pscustomobject]@{ Name = 'Sub A'; Id = 'id-a'; Message = 'x'; Complete = $false; ReportFolder = $Folders[3] })
            $Html = { param($M, [switch]$Obf) $Out = Join-Path $Dir ([guid]::NewGuid().ToString('N') + '.html'); New-RdaAllSubHtmlSummary -RunOutputDirectory $Dir -HtmlFile $Out -ReportFolders $Folders -MetricsFailedSubs $M -Obfuscated:$Obf *> $null; (Get-Content -LiteralPath $Out -Raw) -replace '<b>Generated:</b>[^<]*', '' }
            $Plain = & $Html $Metrics
            $Plain | Should -Match 'Metrics incomplete: 2 subscription'
            # Join-Path writes the link with '\' on Windows.
            $WindowsPlain = $Plain -replace '(href="ResourcesReport[^/"]+)/', '$1\'
            $Marks = ConvertFrom-RdaMainSummaryMark -Html $WindowsPlain
            (& $Html $Marks.MetricsFailedSubs -Obf) | Should -Be (& $Html $Metrics -Obf)
        }
        finally { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'refuses a cut-off page, and one that shows more or fewer failures than the run summary counts' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaMain_' + [guid]::NewGuid().ToString('N'))
        try
        {
            $S = '20261113080000000aaaa'
            $F = Join-Path $Dir ('ResourcesReport' + $S); New-Item -ItemType Directory -Path $F -Force | Out-Null
            '{"VirtualMachines":[],"Version":"3.2.3"}' | Set-Content -LiteralPath (Join-Path $F "Inventory_ResourcesReport_$S.json")
            '<html></html>' | Set-Content -LiteralPath (Join-Path $F "ResourcesReport_$S.html")
            $Consumption = @([pscustomobject]@{ Name = 'Sub A'; Id = 'id-a'; Message = 'x'; ReportFolder = 'ResourcesReport' + $S })
            $Out = Join-Path $Dir 'main.html'
            New-RdaAllSubHtmlSummary -RunOutputDirectory $Dir -HtmlFile $Out -ReportFolders @('ResourcesReport' + $S) -ConsumptionFailedSubs $Consumption *> $null
            $Plain = Get-Content -LiteralPath $Out -Raw
            # A count of 0 is read back from a run summary as $null.
            $Run = [pscustomobject]@{ ConsumptionFailedSubs = @('x'); MetricsFailedSubs = $null }
            { ConvertFrom-RdaMainSummaryMark -Html $Plain -RunSummary $Run } | Should -Not -Throw
            { ConvertFrom-RdaMainSummaryMark -Html ($Plain.Substring(0, $Plain.IndexOf('</tbody>'))) } | Should -Throw '*cut off*'
            { ConvertFrom-RdaMainSummaryMark -Html $Plain -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = @(); MetricsFailedSubs = @() }) } | Should -Throw '*run summary*'
            { ConvertFrom-RdaMainSummaryMark -Html $Plain -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = @('x'); MetricsFailedSubs = @('y') }) } | Should -Throw '*run summary*'
            # Cut before the table's first row.
            { ConvertFrom-RdaMainSummaryMark -Html ($Plain.Substring(0, $Plain.IndexOf('<tbody>'))) } | Should -Throw '*cut off*'
            # A consumption sign-in skip the run summary counts and the page neither counts nor marks.
            $NoConsump = Join-Path $Dir 'none.html'
            New-RdaAllSubHtmlSummary -RunOutputDirectory $Dir -HtmlFile $NoConsump -ReportFolders @('ResourcesReport' + $S) *> $null
            { ConvertFrom-RdaMainSummaryMark -Html (Get-Content -LiteralPath $NoConsump -Raw) -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = @('(auth)'); MetricsFailedSubs = $null }) } | Should -Not -Throw
            # Metrics: each kind must be the run summary's (a sign-in skip on the page, an incomplete one in the run summary).
            $Auth = Join-Path $Dir 'auth.html'
            New-RdaAllSubHtmlSummary -RunOutputDirectory $Dir -HtmlFile $Auth -ReportFolders @('ResourcesReport' + $S) -MetricsFailedSubs @([pscustomobject]@{ Name = 'Sub A'; Id = 'id-a'; Message = 'x'; ReportFolder = 'ResourcesReport' + $S }) *> $null
            $AuthHtml = Get-Content -LiteralPath $Auth -Raw
            { ConvertFrom-RdaMainSummaryMark -Html $AuthHtml -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = @([pscustomobject]@{ Name = 'e'; Id = 'm-0' }) }) } | Should -Not -Throw
            { ConvertFrom-RdaMainSummaryMark -Html $AuthHtml -RunSummary ([pscustomobject]@{ ConsumptionFailedSubs = $null; MetricsFailedSubs = @([pscustomobject]@{ Name = 'e'; Id = 'm-0'; Complete = $false }) }) } | Should -Throw '*run summary*'
            # A metrics row marked with no metrics count on the page.
            { ConvertFrom-RdaMainSummaryMark -Html ($AuthHtml -replace '<b>Metrics auth-skipped: 1 subscription\(s\)\.</b>', '') } | Should -Throw '*marks more metrics rows*'
        }
        finally { Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Read-RdaJsonFile keeps the text a run wrote' {
    It 'keeps date strings as text, whole numbers whole, other numbers as numbers and a list of one a list' {
        $V = ConvertFrom-RdaJsonText -Text '{"A":"2026-11-13T11:42:18.0000000Z","B":3,"C":3.0,"D":[{"x":1}],"E":null,"F":true}'
        $V['A'] | Should -BeOfType [string]
        $V['A'] | Should -BeExactly '2026-11-13T11:42:18.0000000Z'
        $V['B'] | Should -BeOfType [long]
        $V['C'] | Should -BeOfType [double]
        $V['D'].GetType().IsArray | Should -BeTrue
        @($V['D']).Count | Should -Be 1
        $V['E'] | Should -BeNullOrEmpty
        (ConvertTo-Json -InputObject $V['C'] -Compress) | Should -Be '3.0'
    }

    It 'refuses a cut-off file' {
        { ConvertFrom-RdaJsonText -Text '{"VirtualMachines":[{"ID":"/subscriptions/s"' } | Should -Throw
        { ConvertFrom-RdaJsonText -Text '{"A":1} {"B":2}' } | Should -Throw
    }
}

Describe 'Protect-RdaOfflineField masks a collector field from its plain value' {
    BeforeEach {
        $Global:ResourceIdDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        $Global:ResourceNameDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        $Global:FreeTextDictionary = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        $script:Vm1 = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/vm1'
        $script:Vm1b = '/subscriptions/s1/resourcegroups/rg-b/providers/microsoft.compute/virtualmachines/vm1'
        $Global:ResourceIdDictionary[$script:Vm1] = 'masked-vm1-a'
        $Global:ResourceIdDictionary[$script:Vm1b] = 'masked-vm1-b'
        $Global:ResourceNameDictionary[$script:Vm1] = 'name-vm1-a'
        $Global:ResourceIdDictionary['/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.sql/servers/srv'] = 'masked-srv'
        $Global:ResourceIdDictionary['/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.sql/servers/srv/elasticpools/pool1'] = 'masked-srv/elasticpools/token-pool'
        $Global:ResourceIdDictionary['/subscriptions/s1/resourcegroups/rg-d/providers/microsoft.compute/virtualmachines/vm2'] = 'masked-vm2'
        $Global:ResourceIdDictionary['/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/set1'] = 'masked-set1-vm'
        $Inventory = @{
            VirtualMachines = @(
                @{ ID = $script:Vm1; Name = 'vm1'; Subscription = 'Sub One'; ResourceGroup = 'rg-a' }
                @{ ID = $script:Vm1b; Name = 'vm1'; Subscription = 'Sub One'; ResourceGroup = 'rg-b' }
                @{ ID = '/subscriptions/s1/resourcegroups/rg-d/providers/microsoft.compute/virtualmachines/vm2'; Name = 'vm2'; Subscription = 'Sub One'; ResourceGroup = 'rg-d' }
                @{ ID = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/set1'; Name = 'set1'; Subscription = 'Sub One'; ResourceGroup = 'rg-a' }
            )
            VMSS = @(@{ ID = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachinescalesets/set1'; Name = 'set1'; Subscription = 'Sub One'; ResourceGroup = 'rg-a' })
        }
        $VmIndex = New-RdaNameIndex -Inventory $Inventory -Sections 'VirtualMachines'
        $script:Indexes = @{ 'VMSS.AKS' = $VmIndex; 'Databricks.StorageAccount' = @{}; 'MachineLearning.StorageAccount' = @{}; 'VMDisk.AssociatedResource' = $VmIndex; 'VMDisk.AssociatedResource.also' = (New-RdaNameIndex -Inventory $Inventory -Sections 'VMSS'); 'AvSet.VirtualMachines' = $VmIndex; 'PublicIP.AssociatedResource' = @{} }
        $script:Rules = @(Get-RdaOfflineFieldRule)
        $script:Mask = { param([string]$Section, [hashtable]$Row) Protect-RdaOfflineField -Row $Row -Rules @($script:Rules | Where-Object { $_.Section -eq $Section }) -NameIndexes $script:Indexes; $Row }
    }

    It 'links a disk to the one VM of its name in its subscription; two of that name, or a scale set of that name, is obfuscated' {
        # Two VMs named vm1 (groups rg-a and rg-b): a disk may sit in another group than its VM, so neither is taken.
        (& $script:Mask 'VMDisk' @{ ID = '/subscriptions/s1/resourcegroups/rg-b/providers/microsoft.compute/disks/d1'; Subscription = 'Sub One'; ResourceGroup = 'rg-b'; AssociatedResource = 'vm1' }).AssociatedResource | Should -Be 'obfuscated'
        (& $script:Mask 'VMDisk' @{ ID = '/subscriptions/s1/resourcegroups/rg-c/providers/microsoft.compute/disks/d1'; Subscription = 'Sub One'; ResourceGroup = 'rg-c'; AssociatedResource = 'vm1' }).AssociatedResource | Should -Be 'obfuscated'
        (& $script:Mask 'VMDisk' @{ ID = '/subscriptions/s1/resourcegroups/rg-c/providers/microsoft.compute/disks/d1'; Subscription = 'Sub One'; ResourceGroup = 'rg-c'; AssociatedResource = 'vm2' }).AssociatedResource | Should -Be 'masked-vm2'
        # A scale set instance's disk holds the set's name: a VM of that name is not its owner.
        (& $script:Mask 'VMDisk' @{ ID = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/disks/d1'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; AssociatedResource = 'set1' }).AssociatedResource | Should -Be 'obfuscated'
        # An availability set's VMs are in its group (Azure's rule), so the group decides there.
        (& $script:Mask 'AvSet' @{ ID = '/subscriptions/s1/resourcegroups/rg-b/providers/microsoft.compute/availabilitysets/as1'; Subscription = 'Sub One'; ResourceGroup = 'rg-b'; VirtualMachines = 'vm1' }).VirtualMachines | Should -Be 'masked-vm1-b'
        (& $script:Mask 'VMDisk' @{ ID = '/subscriptions/s2/resourcegroups/rg-a/providers/microsoft.compute/disks/d1'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; AssociatedResource = 'vm1' }).AssociatedResource | Should -Be 'obfuscated'
        # Two subscriptions can share a display name: the scope is the subscription id of the row's own id.
        (& $script:Mask 'VMDisk' @{ ID = '/subscriptions/s2/resourcegroups/rg-d/providers/microsoft.compute/disks/d2'; Subscription = 'Sub One'; ResourceGroup = 'rg-d'; AssociatedResource = 'vm2' }).AssociatedResource | Should -Be 'obfuscated'
        (& $script:Mask 'VMDisk' @{ ID = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/disks/d1'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; AssociatedResource = $null }).AssociatedResource | Should -BeNullOrEmpty
    }

    It 'masks a disk''s, an availability set''s and a public IP''s link that holds the whole id, as the run masks that id' {
        $Disk = '/subscriptions/s1/resourcegroups/rg-c/providers/microsoft.compute/disks/d1'
        # The id names one VM, though two VMs share its name.
        (& $script:Mask 'VMDisk' @{ ID = $Disk; Subscription = 'Sub One'; ResourceGroup = 'rg-c'; AssociatedResource = $script:Vm1b }).AssociatedResource | Should -BeExactly 'masked-vm1-b'
        (& $script:Mask 'VMDisk' @{ ID = $Disk; Subscription = 'Sub One'; ResourceGroup = 'rg-c'; AssociatedResource = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/gone' }).AssociatedResource | Should -BeExactly 'obfuscated'
        (& $script:Mask 'VMDisk' @{ ID = $Disk; Subscription = 'Sub One'; ResourceGroup = 'rg-c'; AssociatedResource = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachinescalesets/set1/virtualmachines/0' }).AssociatedResource | Should -BeExactly 'obfuscated'
        (& $script:Mask 'AvSet' @{ ID = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/availabilitysets/as1'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; VirtualMachines = $script:Vm1 }).VirtualMachines | Should -BeExactly 'masked-vm1-a'
        $Nat = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.network/natgateways/nat1'
        $Global:ResourceIdDictionary[$Nat] = 'masked-nat1'
        (& $script:Mask 'PublicIP' @{ ID = 'x'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; AssociatedResource = $Nat; AssociatedResourceType = 'natGateways' }).AssociatedResource | Should -BeExactly 'masked-nat1'
        (& $script:Mask 'PublicIP' @{ ID = 'x'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; AssociatedResource = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.network/natgateways/nat9'; AssociatedResourceType = 'natGateways' }).AssociatedResource | Should -BeExactly 'obfuscated'
        (& $script:Mask 'PublicIP' @{ ID = 'x'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; AssociatedResource = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.network/networkinterfaces/nic-1/ipconfigurations/ipconfig1'; AssociatedResourceType = 'networkInterfaces' }).AssociatedResource | Should -BeExactly 'obfuscated'
    }

    It 'masks a full id it knows and writes obfuscated for one it does not; an empty one stays' {
        (& $script:Mask 'VirtualMachines' @{ ID = 'x'; Set = $script:Vm1 }).Set | Should -Be 'masked-vm1-a'
        (& $script:Mask 'VirtualMachines' @{ ID = 'x'; Set = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachinescalesets/gone' }).Set | Should -Be 'obfuscated'
        (& $script:Mask 'VirtualMachines' @{ ID = 'x'; Set = $null }).Set | Should -BeNullOrEmpty
        (& $script:Mask 'SQLVM' @{ ID = 'x'; ParentVirtualMachine = 'None' }).ParentVirtualMachine | Should -BeExactly 'None'
    }

    It 'gives a database its server''s masked id and its pool''s name token from its own id; None stays None' {
        $Db = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.sql/servers/srv/databases/db1'
        $R = & $script:Mask 'SQLDB' @{ ID = $Db; DatabaseServer = 'srv'; ElasticPoolID = 'pool1' }
        $R.DatabaseServer | Should -Be 'masked-srv'
        $R.ElasticPoolID | Should -BeExactly 'token-pool'
        # The server as this build writes it (its whole id) and as an earlier build did (its name) give one value.
        (& $script:Mask 'SQLDB' @{ ID = $Db; DatabaseServer = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.sql/servers/srv'; ElasticPoolID = 'pool1' }).DatabaseServer | Should -BeExactly 'masked-srv'
        (& $script:Mask 'SQLDB' @{ ID = $Db; DatabaseServer = 'srv'; ElasticPoolID = 'None' }).ElasticPoolID | Should -Be 'None'
        (& $script:Mask 'SQLDB' @{ ID = $Db; DatabaseServer = 'srv'; ElasticPoolID = 'pool9' }).ElasticPoolID | Should -Be 'obfuscated'
        # 'None' is the word for no pool; a pool can be named 'none'.
        (& $script:Mask 'SQLDB' @{ ID = $Db; DatabaseServer = 'srv'; ElasticPoolID = 'none' }).ElasticPoolID | Should -BeExactly 'obfuscated'
        $Global:ResourceIdDictionary['/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.sql/servers/srv/elasticpools/none'] = 'masked-srv/elasticpools/token-none'
        (& $script:Mask 'SQLDB' @{ ID = $Db; DatabaseServer = 'srv'; ElasticPoolID = 'none' }).ElasticPoolID | Should -BeExactly 'token-none'
        # A server and an instance named 'databases': the last '/databases/' of the id is the database's.
        $Odd = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.sql/servers/databases'
        $Global:ResourceIdDictionary[$Odd] = 'masked-odd'
        $Global:ResourceIdDictionary["$Odd/elasticpools/pool1"] = 'masked-odd/elasticpools/token-odd'
        $R = & $script:Mask 'SQLDB' @{ ID = "$Odd/databases/db1"; DatabaseServer = $Odd; ElasticPoolID = 'pool1' }
        $R.DatabaseServer | Should -BeExactly 'masked-odd'
        $R.ElasticPoolID | Should -BeExactly 'token-odd'
        $Instance = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.sql/managedinstances/databases'
        $Global:ResourceIdDictionary[$Instance] = 'masked-instance'
        foreach ($Plain in $Instance, 'databases') { (& $script:Mask 'SQLMIDB' @{ ID = "$Instance/databases/db1"; ManagedInstance = $Plain }).ManagedInstance | Should -BeExactly 'masked-instance' }
    }

    It 'masks a workspace''s four links, a scale set''s cluster and a Front Door''s policies that hold whole ids; an empty one stays' {
        $Base = '/subscriptions/s1/resourcegroups/rg-a/providers'
        $Global:ResourceIdDictionary["$Base/microsoft.storage/storageaccounts/st1"] = 'masked-st1'
        $Global:ResourceIdDictionary["$Base/microsoft.keyvault/vaults/kv1"] = 'masked-kv1'
        $Global:ResourceIdDictionary["$Base/microsoft.insights/components/ai1"] = 'masked-ai1'
        $Global:ResourceIdDictionary["$Base/microsoft.containerregistry/registries/cr1"] = 'masked-cr1'
        $Global:ResourceIdDictionary["$Base/microsoft.containerservice/managedclusters/aks1"] = 'masked-aks1'
        $R = & $script:Mask 'MachineLearning' @{ ID = 'x'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; StorageAccount = "$Base/microsoft.storage/storageaccounts/st1"; KeyVault = "$Base/microsoft.keyvault/vaults/kv1"; ApplicationInsight = "$Base/microsoft.insights/components/ai1"; ContainerRegistry = "$Base/microsoft.containerregistry/registries/cr1" }
        $R.StorageAccount | Should -BeExactly 'masked-st1'
        $R.KeyVault | Should -BeExactly 'masked-kv1'
        $R.ApplicationInsight | Should -BeExactly 'masked-ai1'
        $R.ContainerRegistry | Should -BeExactly 'masked-cr1'
        $R = & $script:Mask 'MachineLearning' @{ ID = 'x'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; StorageAccount = "$Base/microsoft.storage/storageaccounts/gone"; KeyVault = $null; ApplicationInsight = $null; ContainerRegistry = $null }
        $R.StorageAccount | Should -BeExactly 'obfuscated'
        foreach ($Field in 'KeyVault', 'ApplicationInsight', 'ContainerRegistry') { $null -eq $R[$Field] | Should -BeTrue -Because "an empty $Field is empty in a masked report too" }
        # The id decides, in an AKS node group and outside one (a Service Fabric cluster is no row of the report).
        foreach ($Group in 'mc_rg-aks_aks1_eastus', 'rg-sf')
        {
            $Set = "/subscriptions/s1/resourcegroups/$Group/providers/microsoft.compute/virtualmachinescalesets/set2"
            (& $script:Mask 'VMSS' @{ ID = $Set; Subscription = 'Sub One'; ResourceGroup = $Group; AKS = "$Base/microsoft.containerservice/managedclusters/aks1" }).AKS | Should -BeExactly 'masked-aks1'
            (& $script:Mask 'VMSS' @{ ID = $Set; Subscription = 'Sub One'; ResourceGroup = $Group; AKS = "$Base/microsoft.servicefabric/clusters/sf1" }).AKS | Should -BeExactly 'obfuscated'
            $null -eq (& $script:Mask 'VMSS' @{ ID = $Set; Subscription = 'Sub One'; ResourceGroup = $Group; AKS = $null }).AKS | Should -BeTrue
        }
        $Waf = "$Base/microsoft.network/frontdoorwebapplicationfirewallpolicies"
        $Global:ResourceIdDictionary["$Waf/waf-one"] = 'masked-waf-one'
        (& $script:Mask 'Frontdoor' @{ ID = 'x'; WebApplicationFirewall = "$Waf/waf-one, $Waf/waf-two (1 of 3 endpoints without WAF)" }).WebApplicationFirewall | Should -BeExactly 'masked-waf-one, obfuscated (1 of 3 endpoints without WAF)'
        $null -eq (& $script:Mask 'Databricks' @{ ID = 'x'; StorageAccount = $null }).StorageAccount | Should -BeTrue
        (& $script:Mask 'Databricks' @{ ID = 'x'; StorageAccount = "$Base/microsoft.storage/storageaccounts/st1" }).StorageAccount | Should -BeExactly 'masked-st1'
        foreach ($Unknown in "$Base/microsoft.storage/storageaccounts/gone", 'dbstorage') { (& $script:Mask 'Databricks' @{ ID = 'x'; StorageAccount = $Unknown }).StorageAccount | Should -BeExactly 'obfuscated' }
    }

    It 'gives the id a link field points at, whole id or name, so a collector that failed is told apart from a resource that is gone' {
        $Base = '/subscriptions/s1/resourcegroups/rg-a/providers'
        $Rule = { param([string]$Section, [string]$Field) @($script:Rules | Where-Object { $_.Section -eq $Section -and $_.Field -eq $Field })[0] }
        Get-RdaReferencedId -Rule (& $Rule 'MachineLearning' 'KeyVault') -Row @{ ID = 'x'; KeyVault = "$Base/microsoft.keyvault/vaults/kv1" } | Should -BeExactly "$Base/microsoft.keyvault/vaults/kv1"
        Get-RdaReferencedId -Rule (& $Rule 'MachineLearning' 'KeyVault') -Row @{ ID = 'x'; KeyVault = 'kv1' } | Should -BeNullOrEmpty
        Get-RdaReferencedId -Rule (& $Rule 'VMSS' 'AKS') -Row @{ ID = 'x'; AKS = $null } | Should -BeNullOrEmpty
        Get-RdaReferencedId -Rule (& $Rule 'SQLVM' 'ParentVirtualMachine') -Row @{ ID = 'x'; ParentVirtualMachine = 'None' } | Should -BeNullOrEmpty
        $Db = "$Base/microsoft.sql/servers/databases/databases/db1"
        Get-RdaReferencedId -Rule (& $Rule 'SQLDB' 'DatabaseServer') -Row @{ ID = $Db; DatabaseServer = 'databases' } | Should -BeExactly "$Base/microsoft.sql/servers/databases"
        Get-RdaReferencedId -Rule (& $Rule 'SQLDB' 'ElasticPoolID') -Row @{ ID = $Db; ElasticPoolID = 'none' } | Should -BeExactly "$Base/microsoft.sql/servers/databases/elasticpools/none"
        Get-RdaReferencedId -Rule (& $Rule 'SQLDB' 'ElasticPoolID') -Row @{ ID = $Db; ElasticPoolID = 'None' } | Should -BeNullOrEmpty
    }

    It 'masks each role name of a cloud service, inside its Roles list' {
        $R = & $script:Mask 'CloudServices' @{ ID = 'x'; Roles = @(@{ RoleName = 'web-role-01'; SkuName = 'Standard_D2' }, @{ RoleName = 'worker-role-01'; SkuName = 'Standard_D2' }) }
        foreach ($Role in $R.Roles) { $Role.RoleName | Should -Match '^(non)?prod_[0-9a-f-]{36}$'; $Role.SkuName | Should -Be 'Standard_D2' }
        $Shape = Get-RdaReportShape -RepoRoot $script:RepoRoot
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = '/subscriptions/s/resourcegroups/g/providers/microsoft.compute/cloudservices/n'; Name = 'n'; Subscription = 's'; ResourceGroup = 'g'; Location = 'l'; Roles = @(@{ RoleName = 'r'; SkuName = 'k'; SkuTier = 't'; SkuCapacity = 1 }) }) } -Shape $Shape | Should -BeNullOrEmpty
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = '/subscriptions/s/resourcegroups/g/providers/microsoft.compute/cloudservices/n'; Name = 'n'; Subscription = 's'; ResourceGroup = 'g'; Location = 'l'; Roles = @(@{ RoleName = 'r'; Owner = 'someone' }) }) } -Shape $Shape | Should -Be 'a nested field the CloudServices collector does not write'
        # A key the record itself has (Name) is no key of a role.
        Get-RdaUnknownInventoryShape -Rows @{ CloudServices = @(@{ ID = '/subscriptions/s/resourcegroups/g/providers/microsoft.compute/cloudservices/n'; Name = 'n'; Subscription = 's'; ResourceGroup = 'g'; Location = 'l'; Roles = @(@{ RoleName = 'r'; Name = 'web-01' }) }) } -Shape $Shape | Should -Be 'a nested field the CloudServices collector does not write'
        # A record in a field where the collector adds none.
        Get-RdaUnknownInventoryShape -Rows @{ VirtualMachines = @(@{ ID = '/subscriptions/s/resourcegroups/g/providers/microsoft.compute/virtualmachines/n'; Name = 'n'; Subscription = 's'; ResourceGroup = 'g'; Size = @{ Owner = 'someone' } }) } -Shape $Shape | Should -Be 'a nested field the VirtualMachines collector does not write'
    }

    It 'writes obfuscated for a host id or name it does not know, and keeps an empty storage account of a workspace' {
        $Gone = '/subscriptions/s1/resourcegroups/rg-a/providers/microsoft.compute/virtualmachines/gone'
        $R = & $script:Mask 'AVD' @{ ID = 'x'; HostId = $Gone; Hostname = 'gone' }
        $R.HostId | Should -Be 'obfuscated'
        $R.Hostname | Should -Be 'obfuscated'
        (& $script:Mask 'MachineLearning' @{ ID = 'x'; Subscription = 'Sub One'; ResourceGroup = 'rg-a'; StorageAccount = $null }).StorageAccount | Should -BeNullOrEmpty
        # An insights name does not prove which resource it is (unique only in its group).
        (& $script:Mask 'MachineLearning' @{ ID = 'x'; ApplicationInsight = 'insights-01' }).ApplicationInsight | Should -Be 'obfuscated'
        # A scale set outside an AKS node group names a Service Fabric cluster, not an AKS one.
        (& $script:Mask 'VMSS' @{ ID = '/subscriptions/s1/resourcegroups/rg-sf/providers/microsoft.compute/virtualmachinescalesets/nt1'; AKS = 'vm2' }).AKS | Should -Be 'obfuscated'
    }

    It 'names an AVD host by its VM''s name token, from the plain host id' {
        $R = & $script:Mask 'AVD' @{ ID = 'x'; HostId = $script:Vm1; Hostname = 'vm1' }
        $R.HostId | Should -Be 'masked-vm1-a'
        $R.Hostname | Should -Be 'name-vm1-a'
        $R = & $script:Mask 'AVD' @{ ID = 'x'; HostId = $null; Hostname = $null }
        $R.Hostname | Should -BeNullOrEmpty
    }

    It 'writes the fixed values, free text tokens, the Front Door policy list and a public IP''s link as a run does' {
        # A row whose id the run did not mask gives no name token.
        (& $script:Mask 'NetApp' @{ ID = 'x'; NetAppAccount = 'acct'; CapacityPool = 'pool'; Volume = 'vol' }).Volume | Should -Be 'obfuscated'
        (& $script:Mask 'DataExplorerCluster' @{ ID = 'x'; StateReason = 'why' }).StateReason | Should -BeNullOrEmpty
        $Token = (& $script:Mask 'AKS' @{ ID = 'x'; NodePoolName = 'pool-dev' }).NodePoolName
        $Token | Should -Match '^nonprod_[0-9a-f-]{36}$'
        (& $script:Mask 'AKS' @{ ID = 'y'; NodePoolName = 'pool-dev' }).NodePoolName | Should -Be $Token -Because 'one real value has one token'
        (& $script:Mask 'Frontdoor' @{ ID = 'x'; WebApplicationFirewall = 'waf-one, waf-two (1 of 3 endpoints without WAF)' }).WebApplicationFirewall | Should -Be 'obfuscated, obfuscated (1 of 3 endpoints without WAF)'
        (& $script:Mask 'Frontdoor' @{ ID = 'x'; WebApplicationFirewall = 'Unknown' }).WebApplicationFirewall | Should -Be 'Unknown'
        (& $script:Mask 'PublicIP' @{ ID = 'x'; AssociatedResource = 'nic-1'; AssociatedResourceType = 'networkinterfaces' }).AssociatedResource | Should -Be 'obfuscated'
        (& $script:Mask 'PublicIP' @{ ID = 'x'; AssociatedResource = 'None'; AssociatedResourceType = 'None' }).AssociatedResource | Should -Be 'None'
    }
}

Describe 'The run summary and the diagnostics log read back write what a -Obfuscate run writes' {
    It 'refuses a run summary with a line it does not know, a coverage list shorter than it states, or a Host RAM line in either decimal mark' {
        $Lines = Get-RunSummaryLogContent -InvocationParameters @{} -Version '3.2.3' -Visible 2 -Eligible 2 -Processed 2 -CoverageLines @('2 subscription(s) in this run (2 visible to the tenant), 1 report(s) in this zip.', '1 subscription(s) without a report in this zip:', '  - Sub Q (00000000-0000-0000-0000-000000000001): report missing (collected, but its report zip was not written or is gone; the next run collects it)') -HostRamGB 15.6
        $Back = (ConvertFrom-RdaRunSummaryText -Lines $Lines).Arguments
        $Back.HostRamGB | Should -Be 15.6
        (ConvertFrom-RdaRunSummaryText -Lines ($Lines -replace '^  Host RAM \(GB\)     : 15\.6$', '  Host RAM (GB)     : 15,6')).Arguments.HostRamGB | Should -Be 15.6
        { ConvertFrom-RdaRunSummaryText -Lines (@($Lines) + 'a line no run writes') } | Should -Throw
        # A name holding a reason's words: the reason at the end of the line decides the kind.
        $Odd = @($Lines -replace '^    - Sub Q \(00000000-0000-0000-0000-000000000001\): report missing', '    - Q: retry limit reached (x) (00000000-0000-0000-0000-000000000001): report missing')
        (ConvertFrom-RdaRunSummaryText -Lines $Odd).CoverageLines[-1] | Should -Be '  - 1 report missing'
        { ConvertFrom-RdaRunSummaryText -Lines @($Lines | Where-Object { $_ -notlike '    - Sub Q*' }) } | Should -Throw -ExpectedMessage '*fewer subscriptions than it states*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Lines | Where-Object { $_ -notlike '  Metrics incomplete subs*' }) } | Should -Throw -ExpectedMessage '*cut off*'
        { ConvertFrom-RdaDiagnosticsText -Lines @() } | Should -Throw
    }

    It 'Get-RunSummaryLogContent: reads back the consumption sign-in skip count and the exit code section, and refuses an exit code line the wrapper does not write' {
        $RunArgs = @{
            InvocationParameters = [ordered]@{}
            Version = '3.2.3'; StartTime = [datetime]'2026-11-13 08:00:00'; EndTime = [datetime]'2026-11-13 09:00:00'
            Visible = 3; Eligible = 3; Processed = 3
            # Two sign-in skips of one subscription count once, and a billing failure of another.
            ConsumptionFailedSubs = @([pscustomobject]@{ Name = 'Sub C'; Id = 'id-cs'; Message = 'billing' }, [pscustomobject]@{ Name = 'Sub A'; Id = '(auth)'; SubscriptionId = 'id-a'; Message = 'auth' }, [pscustomobject]@{ Name = 'Sub A'; Id = '(auth)'; SubscriptionId = 'id-a'; Message = 'auth' }, [pscustomobject]@{ Name = 'Sub B'; Id = '(auth)'; SubscriptionId = 'id-b'; Message = 'auth' })
            ExitCodeLines = @(Get-WrapperExitCodeSummary -AuthSkipped $true -CollectorsFailed $false -SubscriptionsFailed $true -UnreadableStreams @([pscustomobject]@{ StreamId = 2; SubCount = 3; Reason = 'Missing' }) -OtherReasons @('a per-stream resume state file is kept (named above)') -ConsumptionFailed $true)
        }
        $Plain = @(Get-RunSummaryLogContent @RunArgs)
        $Plain | Should -Contain '  Consumption sign-in skipped   : 2 subscription(s)'
        $Plain | Should -Contain 'Exit code:'
        $RunArgs.InvocationParameters['Obfuscate'] = [switch]::Present
        # The masked log's guide keeps the plain run's commands (-Obfuscate off), which continue that run.
        $RunArgs.CommandSettings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -SubscriptionID ''
        $Expected = Get-RunSummaryLogContent @RunArgs -Obfuscated
        $Back = (ConvertFrom-RdaRunSummaryText -Lines $Plain).Arguments
        $Again = Get-RunSummaryLogContent @Back -Obfuscated
        @($Again | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -Be @($Expected | Where-Object { $_ -notlike 'Generated (UTC)*' })
        ($Again -join "`n") | Should -Not -Match 'Sub |id-'
        # An exit code line holding text the wrapper does not write, or a sign-in line not as the run writes it, is refused.
        $ExitAt = [array]::IndexOf([string[]]$Plain, 'Exit code:')
        $Odd = @($Plain[0..$ExitAt]) + '  Exit code 2: Contoso failed.' + @($Plain[($ExitAt + 1)..($Plain.Count - 1)])
        { ConvertFrom-RdaRunSummaryText -Lines $Odd } | Should -Throw '*exit code section*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '^  Consumption sign-in skipped   : 2 subscription\(s\)$', '  Consumption sign-in skipped   : 2') } | Should -Throw '*not as the run writes it*'
    }

    It 'Get-RunSummaryLogContent: names the subscriptions a stream left not confirmed, gives only their count under -Obfuscated, and reads the plain log back to the same count' {
        $RunArgs = @{
            InvocationParameters = [ordered]@{}
            Version = '3.2.3'; StartTime = [datetime]'2026-11-13 08:00:00'; EndTime = [datetime]'2026-11-13 09:00:00'
            Visible = 3; Eligible = 3; Processed = 3
            UnconfirmedSubs = @([pscustomobject]@{ StreamId = 0; Name = 'Sub A'; Id = 'id-a' }, [pscustomobject]@{ StreamId = 0; Name = 'Sub C'; Id = 'id-c' })
            ExitCodeLines = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -UnreadableStreams @([pscustomobject]@{ StreamId = 0; SubCount = 2; Reason = 'Missing' }))
        }
        $CountLine = '  Not confirmed : 2 (their stream left no summary that could be read; look for their reports in this zip)'
        $Plain = @(Get-RunSummaryLogContent @RunArgs)
        $Plain | Should -Contain $CountLine
        $Plain[-4..-1] | Should -Be @('', 'Not confirmed (detail):', '  - Sub A (id-a)', '  - Sub C (id-c)')
        $RunArgs.InvocationParameters['Obfuscate'] = [switch]::Present
        $Expected = @(Get-RunSummaryLogContent @RunArgs -Obfuscated)
        $Expected | Should -Contain $CountLine
        ($Expected -join "`n") | Should -Not -Match 'Sub |id-'
        $Back = (ConvertFrom-RdaRunSummaryText -Lines $Plain).Arguments
        @(Get-RunSummaryLogContent @Back -Obfuscated | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -Be @($Expected | Where-Object { $_ -notlike 'Generated (UTC)*' })
        # A log cut inside the list, and a list without its count line, are refused.
        { ConvertFrom-RdaRunSummaryText -Lines $Plain[0..($Plain.Count - 2)] } | Should -Throw '*a detail list holds fewer entries than its count*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain | Where-Object { $_ -cne $CountLine }) } | Should -Throw '*a detail list has no count line*'
        # A run with none writes no such line.
        $RunArgs.UnconfirmedSubs = @()
        (@(Get-RunSummaryLogContent @RunArgs) -join "`n") | Should -Not -MatchExactly 'Not confirmed'
    }

    It 'Get-RunSummaryLogContent: reads back the exit 0 line of a run that skipped subscriptions as not readable, and refuses one that is not as the wrapper writes it' {
        $Line = 'Exit code 0: completed; 2 subscription(s) skipped as not readable (listed above).'
        $RunArgs = @{
            InvocationParameters = [ordered]@{}
            Version = '3.2.3'; StartTime = [datetime]'2026-11-13 08:00:00'; EndTime = [datetime]'2026-11-13 09:00:00'
            Visible = 3; Eligible = 3; Processed = 3
            ExitCodeLines = @(Get-WrapperExitCodeSummary -AuthSkipped $false -CollectorsFailed $false -NotReadableSkipped 2)
        }
        $Plain = @(Get-RunSummaryLogContent @RunArgs)
        $ExitAt = [array]::IndexOf([string[]]$Plain, 'Exit code:')
        $ExitAt | Should -BeGreaterThan 0
        $Plain[$ExitAt + 1] | Should -BeExactly ('  ' + $Line)
        $RunArgs.InvocationParameters['Obfuscate'] = [switch]::Present
        $RunArgs.CommandSettings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -SubscriptionID ''
        $Expected = Get-RunSummaryLogContent @RunArgs -Obfuscated
        $Back = (ConvertFrom-RdaRunSummaryText -Lines $Plain).Arguments
        @($Back.ExitCodeLines).Count | Should -Be 1
        $Back.ExitCodeLines[0] | Should -BeExactly $Line
        $Again = Get-RunSummaryLogContent @Back -Obfuscated
        @($Again | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -Be @($Expected | Where-Object { $_ -notlike 'Generated (UTC)*' })
        @($Again | Where-Object { $_ -ceq ('  ' + $Line) }).Count | Should -Be 1
        # A count of 0 (the wrapper says clean run then), no count, or other words are refused.
        foreach ($Odd in 'Exit code 0: completed; 0 subscription(s) skipped as not readable (listed above).', 'Exit code 0: completed; subscription(s) skipped as not readable (listed above).', 'Exit code 0: completed; 2 subscription(s) skipped as not readable (Sub A, Sub B).')
        {
            { ConvertFrom-RdaRunSummaryText -Lines @($Plain -creplace '^  Exit code 0: completed; .*$', ('  ' + $Odd)) } | Should -Throw '*exit code section*'
        }
    }

    It 'Get-RunSummaryLogContent: reads back the exit 1 lines of a run whose per-stream state file could not be moved aside' {
        $Lines = @(
            'Exit code 1: a per-stream state file could not be moved aside (see the ERROR above); the rest of the run went as usual.'
            'Exit code 1 takes priority over exit code 3, which this run also has: Metrics and/or Consumption were skipped for a sign-in problem.'
        )
        $RunArgs = @{
            InvocationParameters = [ordered]@{}
            Version = '3.2.3'; StartTime = [datetime]'2026-11-13 08:00:00'; EndTime = [datetime]'2026-11-13 09:00:00'
            Visible = 3; Eligible = 3; Processed = 3
            ExitCodeLines = @(Get-WrapperExitCodeSummary -AuthSkipped $true -CollectorsFailed $false -StateFileNotMoved $true)
        }
        @($RunArgs.ExitCodeLines) | Should -Be $Lines
        $Plain = @(Get-RunSummaryLogContent @RunArgs)
        $RunArgs.InvocationParameters['Obfuscate'] = [switch]::Present
        $RunArgs.CommandSettings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -SubscriptionID ''
        $Expected = Get-RunSummaryLogContent @RunArgs -Obfuscated
        $Back = (ConvertFrom-RdaRunSummaryText -Lines $Plain).Arguments
        @($Back.ExitCodeLines) | Should -Be $Lines
        $Again = Get-RunSummaryLogContent @Back -Obfuscated
        @($Again | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -Be @($Expected | Where-Object { $_ -notlike 'Generated (UTC)*' })
    }

    It 'Get-RunSummaryLogContent: the plain log read back gives the -Obfuscated log of the same run' {
        $Without = @(
            [pscustomobject]@{ Name = 'Sub L'; Id = '00000000-0000-0000-0000-000000000002'; Kind = 'retry limit reached'; Reason = 'retry limit reached (failed 3 runs in a row; to try it again, start a new run with -Fresh)' }
            [pscustomobject]@{ Name = 'Sub R'; Id = '00000000-0000-0000-0000-000000000003'; Kind = 'report missing'; Reason = 'report missing (collected, but its report zip was not written or is gone; the next run collects it)' }
            [pscustomobject]@{ Name = 'Sub X: (odd)'; Id = '00000000-0000-0000-0000-000000000004'; Kind = 'not enabled or excluded'; Reason = 'not enabled or excluded (state: Disabled)' }
        )
        $RunArgs = @{
            InvocationParameters = [ordered]@{ ParallelStreams = 4; UseBatchMetrics = [switch]::Present; ResumeMaxAgeDays = 'Contoso'; SkipMetrics = [switch]::Present; DeviceLogin = [switch]::Present; SubscriptionID = '00000000-0000-0000-0000-00000000000f' }
            Version = '3.2.3'; StartTime = [datetime]'2026-11-13 08:00:00'; EndTime = [datetime]'2026-11-13 16:05:09'
            Visible = 5; Excluded = 1; Eligible = 4; Processed = 4; Skipped = 0
            EmptyNoAccess = @([pscustomobject]@{ Name = 'Sub NA'; Id = 'id-na' }); EmptyGenuinelyEmpty = @(); EmptyUndetermined = @()
            FailedSubscriptions = @('Sub F (stream-2: boom)')
            CollectorFailures = @([pscustomobject]@{ Id = 'id-c'; Module = 'VMSS'; Message = 'boom on vm-x' })
            MetricsFailedSubs = @([pscustomobject]@{ Name = 'Sub M'; Id = 'id-m'; Message = 'auth' }, [pscustomobject]@{ Name = 'Sub I'; Id = 'id-i'; Message = 'throttled'; Complete = $false })
            ConsumptionFailedSubs = @([pscustomobject]@{ Name = 'Sub C'; Id = 'id-cs'; Message = 'billing' })
            RetryLimited = @([pscustomobject]@{ Name = 'Sub L'; Id = '00000000-0000-0000-0000-000000000002'; Attempts = 3; Reason = 'x' })
            MissingReportCount = 2; MissingReports = @([pscustomobject]@{ Name = 'Sub L'; Id = '00000000-0000-0000-0000-000000000002' }, [pscustomobject]@{ Name = 'Sub R'; Id = '00000000-0000-0000-0000-000000000003' })
            CoverageLines = @(Get-RunReportCoverageLines -Coverage ([pscustomobject]@{ InRun = 4; Visible = 5; ReportsInZip = 2; UnnamedMissing = 1; WithoutReport = $Without }))
            ConsumptionRecordCount = 701; HostVCpu = 32; HostRamGB = 61.4; Streams = 6; StreamsSource = 'auto'; Concurrency = 16; ConcurrencySource = 'auto'
        }
        # The guide's commands carry the run's switches (-SkipMetrics, -DeviceLogin), in the masked log too: they continue
        # the plain run, whose settings a run that continues it must keep.
        $RunArgs.CommandSettings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $true -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $true -SubscriptionID '00000000-0000-0000-0000-00000000000f'
        $RunArgs.CommandSettings['UseBatchMetrics'] = $true
        $Plain = Get-RunSummaryLogContent @RunArgs
        $Plain | Should -Contain 'Which flag to use (this run is not complete):'
        # The same run as a copy of the tool that names the switch -UseMetricsBatch writes it: this writer, given that name.
        $OtherName = { param($Table) $Out = [ordered]@{}; foreach ($Key in @($Table.Keys)) { $Out[$(if ($Key -ceq 'UseBatchMetrics') { 'UseMetricsBatch' } else { $Key })] = $Table[$Key] }; $Out }
        $AliasArgs = @{} + $RunArgs
        $AliasArgs.InvocationParameters = & $OtherName $RunArgs.InvocationParameters
        $AliasArgs.CommandSettings = & $OtherName $RunArgs.CommandSettings
        $AliasLog = @(Get-RunSummaryLogContent @AliasArgs)
        $AliasFresh = @(Get-RunSummaryLogContent @AliasArgs -FreshOnly)
        $Kinds = @($Without | ForEach-Object { [pscustomobject]@{ Kind = $_.Kind } })
        $RunArgs.CoverageLines = @(Get-RunReportCoverageLines -Coverage ([pscustomobject]@{ InRun = 4; Visible = 5; ReportsInZip = 2; UnnamedMissing = 1; WithoutReport = $Kinds }) -Obfuscated)
        $RunArgs.InvocationParameters['Obfuscate'] = [switch]::Present
        $Expected = Get-RunSummaryLogContent @RunArgs -Obfuscated
        $Back = (ConvertFrom-RdaRunSummaryText -Lines $Plain).Arguments
        $Again = Get-RunSummaryLogContent @Back -Obfuscated
        @($Again | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -Be @($Expected | Where-Object { $_ -notlike 'Generated (UTC)*' })
        ($Again -join "`n") | Should -Not -Match 'Sub |id-|Contoso|boom'
        # The guide is read back as the run writes it, with the placeholders and the switches; a changed guide is refused.
        ($Again -join "`n") | Should -Match '-TenantID <tenant id> -SubscriptionID <subscription id> -Resume -SkipMetrics -DeviceLogin -UseBatchMetrics \(it continues'
        @($Again | Where-Object { $_ -match '\./Run-AllSubscriptions\.ps1 [^(]*-Obfuscate' }).Count | Should -Be 0
        $Again | Should -Contain '  Masked after the run: this run did not use -Obfuscate, and the commands above continue it as it ran. When it is complete, mask its consolidated zip again: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip>'
        ($Again -join "`n") | Should -Not -Match '00000000-0000-0000-0000-00000000000f'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '-Resume -SkipMetrics -DeviceLogin -UseBatchMetrics \(it continues', '-Resume -DeviceLogin -SkipMetrics -UseBatchMetrics (it continues') } | Should -Throw
        # A switch of the guide the run was not given, or one it was given that the guide leaves out, is refused.
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '-Resume -SkipMetrics -DeviceLogin -UseBatchMetrics \(it continues', '-Resume -SkipMetrics -DeviceLogin (it continues') } | Should -Throw '*does not carry the switches*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '-Resume -SkipMetrics -DeviceLogin -UseBatchMetrics \(it continues', '-Resume -DeviceLogin -UseBatchMetrics (it continues') } | Should -Throw '*does not carry the switches*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '-Resume -SkipMetrics -DeviceLogin -UseBatchMetrics \(it continues', '-Resume -SkipMetrics -SkipConsumption -DeviceLogin -UseBatchMetrics (it continues') } | Should -Throw '*does not carry the switches*'
        # A log that names the switch -UseMetricsBatch (written above by this writer, given that name): the name stands in
        # Parameters: and in each of the guide's four commands, and nothing else differs. It is read as -UseBatchMetrics,
        # and the masked log written from it says -UseBatchMetrics, as for a log that names the switch so.
        @($AliasLog | Where-Object { $_ -cmatch 'UseMetricsBatch' }).Count | Should -Be 5
        @($AliasLog | Where-Object { $_ -cmatch '\./Run-AllSubscriptions\.ps1 .*-UseMetricsBatch\b' }).Count | Should -Be 4
        @($AliasLog | Where-Object { $_ -cmatch 'UseBatchMetrics' }).Count | Should -Be 0
        @($AliasLog | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -BeExactly @($Plain -creplace 'UseBatchMetrics', 'UseMetricsBatch' | Where-Object { $_ -notlike 'Generated (UTC)*' })
        $FromAlias = (ConvertFrom-RdaRunSummaryText -Lines $AliasLog).Arguments
        $FromAlias.InvocationParameters.Contains('UseBatchMetrics') | Should -BeTrue
        $FromAlias.InvocationParameters.Contains('UseMetricsBatch') | Should -BeFalse
        $FromAlias.CommandSettings['UseBatchMetrics'] | Should -BeTrue
        $AgainFromAlias = Get-RunSummaryLogContent @FromAlias -Obfuscated
        @($AgainFromAlias | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -Be @($Expected | Where-Object { $_ -notlike 'Generated (UTC)*' })
        ($AgainFromAlias -join "`n") | Should -Not -Match 'UseMetricsBatch'
        # The same for a guide of one command (a run that can only start over): that command names the switch too.
        @($AliasFresh | Where-Object { $_ -cmatch '\./Run-AllSubscriptions\.ps1 .*-UseMetricsBatch\b' }).Count | Should -Be 1
        @($AliasFresh | Where-Object { $_ -cmatch 'UseBatchMetrics' }).Count | Should -Be 0
        $FromFresh = (ConvertFrom-RdaRunSummaryText -Lines $AliasFresh).Arguments
        $FromFresh.FreshOnly | Should -BeTrue
        $FromFresh.InvocationParameters.Contains('UseBatchMetrics') | Should -BeTrue
        $FromFresh.InvocationParameters.Contains('UseMetricsBatch') | Should -BeFalse
        $FromFresh.CommandSettings['UseBatchMetrics'] | Should -BeTrue
        $AgainFromFresh = @(Get-RunSummaryLogContent @FromFresh -Obfuscated)
        @($AgainFromFresh | Where-Object { $_ -cmatch '-Fresh .*-UseBatchMetrics\b' }).Count | Should -Be 1
        ($AgainFromFresh -join "`n") | Should -Not -Match 'UseMetricsBatch'
        # The other way round: a log that names a switch this copy does not have, as the log of a later copy can, is
        # refused, and the mask then stops and writes nothing. The mask's guide says which copy to use.
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -creplace '^  -UseBatchMetrics$', '  -UseBatchMetricsLater' -creplace ' -UseBatchMetrics(?=[ )]|$)', ' -UseBatchMetricsLater') } | Should -Throw '*parameter the wrapper does not have*'
        # A line of a failure message that equals a list header does not start the list over (it would drop the entries counted so far).
        $HeaderAt = [array]::IndexOf([string[]]@($Plain), 'Collector failures (detail):')
        $HeaderAt | Should -BeGreaterThan 0
        $Echo = @($Plain[0..($HeaderAt + 1)]) + 'Collector failures (detail):' + @($Plain[($HeaderAt + 2)..($Plain.Count - 1)])
        { ConvertFrom-RdaRunSummaryText -Lines $Echo } | Should -Not -Throw
        # A message line that is an earlier list's header, or a header in another case, is a message line too.
        foreach ($Fake in 'Failed subscriptions (detail):', 'collector failures (DETAIL):')
        {
            $Mixed = @($Plain[0..$HeaderAt]) + $Fake + @($Plain[($HeaderAt + 1)..($Plain.Count - 1)])
            { ConvertFrom-RdaRunSummaryText -Lines $Mixed } | Should -Not -Throw -Because $Fake
        }
        # A message line equal to a LATER list's header cannot be told from the header: the log is refused (never read wrong), by the count check.
        $LaterAt = [array]::IndexOf([string[]]@($Plain), 'Collector failures (detail):')
        $Later = @($Plain[0..$LaterAt]) + 'Consumption failed subscriptions (detail):' + @($Plain[($LaterAt + 1)..($Plain.Count - 1)])
        { ConvertFrom-RdaRunSummaryText -Lines $Later } | Should -Throw '*cut off*'
        # -Obfuscate in a plain log's guide is refused (a plain run's commands never carry it).
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace '-Resume -SkipMetrics -DeviceLogin -UseBatchMetrics \(it continues', '-Resume -Obfuscate -SkipMetrics -DeviceLogin -UseBatchMetrics (it continues') } | Should -Throw '*does not carry the switches*'
        # The guide is where the writer puts it: a copy of it inside a message below is not it. With the real guide cut out and a copy put in the detail lists, the log is refused.
        $GuideAt = [array]::IndexOf([string[]]@($Plain), 'Which flag to use (this run is not complete):')
        $GuideEnd = $GuideAt + 1; while ($Plain[$GuideEnd] -ne '') { $GuideEnd++ }
        $Copy = @($Plain[($GuideAt - 1)..($GuideEnd - 1)])
        $Cut = @($Plain[0..($GuideAt - 2)]) + @($Plain[$GuideEnd..($Plain.Count - 1)]) + $Copy
        { ConvertFrom-RdaRunSummaryText -Lines $Cut } | Should -Throw '*not as the run writes it*'
        { ConvertFrom-RdaRunSummaryText -Lines @($Plain -replace 'Past the retry limit \(3 failed runs in a row\)', 'Past the limit') } | Should -Throw '*not as the run writes it*'
    }

    It 'holds the guide''s sentence about a copy that does not know a switch against the words the mask writes (it reads three texts and runs no tool)' {
        # The guide's sentence, as one line of text.
        $Guide = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/offline-obfuscate.md') -Raw) -replace '\s+', ' '
        $Guide.Contains('Mask a report with the copy of the tool that made it, or a newer one: a copy that does not know a switch named in the run summary stops with "ERROR: RunSummary.log is cut off or not as a run writes it. Nothing was written."', [System.StringComparison]::Ordinal) | Should -BeTrue
        # It quotes the line the mask prints when its reader refuses the log: the words of that stop in the mask's
        # script, after the 'ERROR: ' the script writes before the words of every stop.
        $Mask = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Protect-RdaReport.ps1') -Raw
        $Mask.Contains("Stop-RdaOfflineMask 'RunSummary.log is cut off or not as a run writes it. Nothing was written.'", [System.StringComparison]::Ordinal) | Should -BeTrue
        $Mask.Contains('Write-Host ("ERROR: {0}" -f $Why)', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'Write-RdaShareableDiagnosticsLog: the plain log read back gives the -Obfuscated log, with no failure text and the facts kept' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaDiag_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        try
        {
            $Times = [ordered]@{ 'Metrics collection (Azure Monitor)' = [TimeSpan]::FromSeconds(125); 'Resource detail collection (service collectors)' = [TimeSpan]::FromSeconds(9) }
            $Global:ResourceIdDictionary = $null; $Global:ResourceNameDictionary = $null; $Global:ResourceSubscriptionDictionary = $null; $Global:ResourceResourceGroupDictionary = $null; $Global:TagValueDictionary = $null; $Global:FreeTextDictionary = $null
            $Sub = '11111111-2222-3333-4444-555555555555'
            $Global:CollectorFailures = @(
                [pscustomobject]@{ Id = $Sub; Module = 'VMSS'; Message = "boom on vm-secret-01`nsecond line"; Facts = 'exception=System.Net.WebException status=403 code=AuthorizationFailed' },
                [pscustomobject]@{ Id = $Sub; Module = 'AKS'; Message = "first`n`nafter a blank line" },
                [pscustomobject]@{ Id = $Sub; Module = 'SQL'; Message = "looks like a header:`nCollector failures: 0`nPhase timings:"; Facts = 'code=Contoso-Secret-Code' })
            $Global:MetricsFailedSubs = @([pscustomobject]@{ Id = $Sub; Message = 'auth on vm-secret-01' }, [pscustomobject]@{ Id = '(unknown)'; Message = 'no subscription' }, [pscustomobject]@{ Id = $Sub; Message = 'incomplete'; Complete = $false })
            $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Id = $Sub; Message = 'billing'; PageAtFailure = 3; RecordsCollected = 1200; Facts = 'status=429' })
            $PlainFile = Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $Times
            (Get-Content -LiteralPath $PlainFile -Raw) | Should -Not -Match 'vm-secret-01|boom|Contoso|looks like'
            $Parsed = ConvertFrom-RdaDiagnosticsText -Lines (Get-Content -LiteralPath $PlainFile) -ReportFolder 'ResourcesReport1'
            $Parsed.Obfuscated | Should -BeFalse
            $Parsed.CollectorFailures[0].Facts | Should -Be 'exception=System.Net.WebException status=403 code=AuthorizationFailed'
            $Parsed.CollectorFailures[1].Facts | Should -Be ''
            $Parsed.CollectorFailures[2].Facts | Should -Be ''
            $Parsed.ConsumptionFailedSubs[0].Facts | Should -Be 'status=429 page=3 records=1200'

            $ExpectedFile = Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'E' -RunDateTime '1' -Version '3.2.3' -PhaseTimings $Times -Obfuscated
            $Global:CollectorFailures = @($Parsed.CollectorFailures); $Global:MetricsFailedSubs = @($Parsed.MetricsFailedSubs); $Global:ConsumptionFailedSubs = @($Parsed.ConsumptionFailedSubs)
            $AgainFile = Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'A' -RunDateTime '1' -Version $Parsed.Version -PhaseTimings $Parsed.PhaseTimings -Obfuscated
            @(Get-Content -LiteralPath $AgainFile | Where-Object { $_ -notlike 'Generated (UTC)*' }) | Should -Be @(Get-Content -LiteralPath $ExpectedFile | Where-Object { $_ -notlike 'Generated (UTC)*' })
            (Get-Content -LiteralPath $AgainFile -Raw) | Should -Not -Match 'vm-secret-01|boom|Contoso'
            (ConvertFrom-RdaDiagnosticsText -Lines (Get-Content -LiteralPath $AgainFile)).Obfuscated | Should -BeTrue
        }
        finally
        {
            Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
            $Global:CollectorFailures = @(); $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @(); $Global:FreeTextDictionary = $null
        }
    }

    It 'names a collector that wrote some of its rows partly collected, never as a plain failure, in the plain diagnostics log, the masked one read back from it, and the run summary' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaDiagPartly_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        try
        {
            $Global:ResourceIdDictionary = $null; $Global:ResourceNameDictionary = $null; $Global:ResourceSubscriptionDictionary = $null; $Global:ResourceResourceGroupDictionary = $null; $Global:TagValueDictionary = $null; $Global:FreeTextDictionary = $null
            $Sub = '11111111-2222-3333-4444-555555555555'
            $Failures = @(
                [pscustomobject]@{ Id = $Sub; Module = 'AVDUsers'; Message = 'AVD user counts: 1 of 2 host pool(s) not read after their retries (Throttled).'; Facts = ''; Incomplete = $true },
                [pscustomobject]@{ Id = $Sub; Module = 'VMSS'; Message = 'boom'; Facts = '' })
            $Global:CollectorFailures = $Failures; $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @()
            $Partly = '^  \[sub [^\]]*\] AVDUsers \(partly collected\): '
            $Threw = '^  \[sub [^\]]*\] VMSS: '
            $Plain = @(Get-Content -LiteralPath (Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings ([ordered]@{})))
            @($Plain -cmatch $Partly).Count | Should -Be 1
            @($Plain -cmatch $Threw).Count | Should -Be 1
            @($Plain -cmatch '^  \[sub [^\]]*\] AVDUsers: ').Count | Should -Be 0
            $Parsed = ConvertFrom-RdaDiagnosticsText -Lines $Plain -ReportFolder 'ResourcesReport1'
            $Parsed.CollectorFailures[0].Module | Should -BeExactly 'AVDUsers'
            $Parsed.CollectorFailures[0].Incomplete | Should -BeTrue
            $Parsed.CollectorFailures[1].Module | Should -BeExactly 'VMSS'
            $Parsed.CollectorFailures[1].PSObject.Properties['Incomplete'] | Should -BeNullOrEmpty
            $Global:CollectorFailures = @($Parsed.CollectorFailures)
            $Masked = @(Get-Content -LiteralPath (Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'A' -RunDateTime '1' -Version $Parsed.Version -PhaseTimings $Parsed.PhaseTimings -Obfuscated))
            @($Masked -cmatch $Partly).Count | Should -Be 1
            @($Masked -cmatch $Threw).Count | Should -Be 1
            # The run summary's collector detail, written in a plain run only.
            $Summary = @(Get-RunSummaryLogContent -InvocationParameters @{} -Version '3.2.3' -Visible 1 -Eligible 1 -Processed 1 -CollectorFailures $Failures)
            @($Summary -clike "  - ``[sub $Sub``] AVDUsers (partly collected): AVD user counts: *").Count | Should -Be 1
            @($Summary -clike "  - ``[sub $Sub``] VMSS: boom").Count | Should -Be 1
        }
        finally
        {
            Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
            $Global:CollectorFailures = @(); $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @(); $Global:FreeTextDictionary = $null
        }
    }

    It 'reads no facts from a log that holds message text, and none outside the closed grammar' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaDiagOld_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        try
        {
            $Global:CollectorFailures = @([pscustomobject]@{ Id = '11111111-2222-3333-4444-555555555555'; Module = 'VMSS'; Message = 'x' })
            $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @()
            $File = Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings ([ordered]@{}) *> $null
            $File = @(Get-ChildItem -LiteralPath $Dir -Filter 'Diagnostics_*.log')[0].FullName
            $Lines = @(Get-Content -LiteralPath $File)
            foreach ($Text in 'boom on vm-secret-01 status=403', '(message not kept: code=Contoso-Secret-Code)', '(message not kept: ops.admin@contoso-corp.com)', '(message not kept: )', '(message not kept:  status=403)', '(message not kept: page=1 records=2)', '(message not kept: status=403code=BadRequest)')
            {
                $Edited = @($Lines | ForEach-Object { if ($_ -like '  [[]sub*VMSS:*') { '  [sub <guid>] VMSS: ' + $Text } else { $_ } })
                $Back = ConvertFrom-RdaDiagnosticsText -Lines $Edited -ReportFolder 'f'
                $Back.CollectorFailures[0].Facts | Should -Be '' -Because $Text

            }
        }
        finally
        {
            Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
            $Global:CollectorFailures = @(); $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @()
        }
    }

    It 'reads the diagnostics log case for case: a header, a section title or an entry marker in another case is refused' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaDiagCase_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        try
        {
            $Global:CollectorFailures = @([pscustomobject]@{ Id = '11111111-2222-3333-4444-555555555555'; Module = 'VMSS'; Message = 'x' })
            $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @()
            Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings ([ordered]@{}) *> $null
            $Lines = @(Get-Content -LiteralPath (@(Get-ChildItem -LiteralPath $Dir -Filter 'Diagnostics_*.log')[0].FullName))
            { ConvertFrom-RdaDiagnosticsText -Lines $Lines -ReportFolder 'f' } | Should -Not -Throw
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines[0].ToUpperInvariant()) + @($Lines[1..($Lines.Count - 1)]) -ReportFolder 'f' } | Should -Throw
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines | ForEach-Object { $_ -creplace '^Collector failures: ', 'collector failures: ' }) -ReportFolder 'f' } | Should -Throw
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines | ForEach-Object { $_ -creplace '^  \[sub ', '  [SUB ' }) -ReportFolder 'f' } | Should -Throw
            $Lines | Should -Contain '  (none recorded)'
            { ConvertFrom-RdaDiagnosticsText -Lines @($Lines | ForEach-Object { $_ -creplace '^  \(none recorded\)$', '  (None Recorded)' }) -ReportFolder 'f' } | Should -Throw
        }
        finally
        {
            Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
            $Global:CollectorFailures = @(); $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @()
        }
    }

    It 'reads page and record counts from a consumption line only, not from the metrics sections' {
        $Dir = Join-Path ([IO.Path]::GetTempPath()) ('RdaDiagSec_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Dir | Out-Null
        try
        {
            $Sub = '11111111-2222-3333-4444-555555555555'
            $Global:CollectorFailures = @()
            $Global:MetricsFailedSubs = @([pscustomobject]@{ Id = '(unknown)'; Message = 'a' }, [pscustomobject]@{ Id = $Sub; Message = 'b'; Complete = $false })
            $Global:ConsumptionFailedSubs = @([pscustomobject]@{ Id = $Sub; Message = 'c'; PageAtFailure = 2; RecordsCollected = 9 })
            Write-RdaShareableDiagnosticsLog -DefaultPath ($Dir + '/') -ReportName 'P' -RunDateTime '1' -Version '3.2.3' -PhaseTimings ([ordered]@{}) *> $null
            $Lines = @(Get-Content -LiteralPath (@(Get-ChildItem -LiteralPath $Dir -Filter 'Diagnostics_*.log')[0].FullName))
            $Edited = @($Lines | ForEach-Object { if ($_ -like '  [[]sub*(message not kept)') { $_ -replace '\(message not kept\)', '(message not kept: page=1 records=2)' } else { $_ } })
            $Back = ConvertFrom-RdaDiagnosticsText -Lines $Edited -ReportFolder 'f'
            @($Back.MetricsFailedSubs | ForEach-Object { $_.Facts }) | Should -Be @('', '')
            $Back.ConsumptionFailedSubs[0].Facts | Should -Be 'page=2 records=9'
        }
        finally
        {
            Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
            $Global:CollectorFailures = @(); $Global:MetricsFailedSubs = @(); $Global:ConsumptionFailedSubs = @()
        }
    }

    It 'removes the output folder it made when its work folder cannot be made' {
        # A 240-character folder name is allowed (255 at most); its work folder's name, 18 characters longer, is not.
        $Parent = Join-Path ([IO.Path]::GetTempPath()) ('RdaLong_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Parent | Out-Null
        try
        {
            $Out = Join-Path $Parent ('o' * 240)
            $Zip = Join-Path $Parent 'in.zip'
            [System.IO.File]::WriteAllBytes($Zip, [byte[]](80, 75, 5, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            # Skipped on a file system whose name limit is above 255 characters: there the long work folder can be made and nothing fails.
            $Probe = Join-Path $Parent (('o' * 240) + '.rda-work-00000000')
            $Allowed = $false
            try { New-Item -ItemType Directory -Path $Probe -ErrorAction Stop | Out-Null; Remove-Item -LiteralPath $Probe -Force; $Allowed = $true } catch { $Allowed = $false }
            if ($Allowed) { Set-ItResult -Skipped -Because 'this host allows the long work folder name'; return }
            $Run = Invoke-Protect -Path $Zip -Out $Out
            $Run.ExitCode | Should -Not -Be 0
            Test-Path -LiteralPath $Out | Should -BeFalse
            @(Get-ChildItem -LiteralPath $Parent -Force | Where-Object { $_.Name -ne 'in.zip' }).Count | Should -Be 0
        }
        finally { Remove-Item -LiteralPath $Parent -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Protect-RdaReport.ps1 on the synthetic estate' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        $script:PlainRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain
        $script:LiveRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtect_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        $script:Out = Join-Path $script:Work 'masked'
        $script:Run = script:Invoke-Protect -Path $script:PlainRun.ZipPath -Out $script:Out
        $script:Folder = @(Get-ChildItem -LiteralPath $script:Out -Directory)[0]
        $script:MaskedZip = @(Get-ChildItem -LiteralPath $script:Folder.FullName -Filter 'ResourcesReport_*.zip')[0].FullName
        $script:MaskedDict = @(Get-ChildItem -LiteralPath $script:Folder.FullName -Filter 'ObfuscationDictionary_*.json')[0].FullName
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainRun
        Remove-RdaTestReportZip $script:LiveRun
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'exits 0 and writes the report zip with the plain report''s members, and its dictionary beside it' {
        $script:PlainRun.Exit | Should -Be 0
        $script:LiveRun.Exit | Should -Be 0
        $script:Run.ExitCode | Should -Be 0
        $script:Folder.Name | Should -Be ((Split-Path -Leaf $script:PlainRun.ZipPath) -replace '^ResourcesReport_(.+)\.zip$', 'ResourcesReport$1')
        @((script:Read-Zip $script:MaskedZip).Keys) | Should -Be @((script:Read-Zip $script:PlainRun.ZipPath).Keys)
        Test-Path -LiteralPath $script:MaskedDict | Should -BeTrue
    }

    It 'writes what the live -Obfuscate run of the same estate writes, value for value through each side''s own dictionary, token prefixes and hints included' {
        $Offline = script:Get-UnmaskedReport $script:MaskedZip $script:MaskedDict
        $Live = script:Get-UnmaskedReport $script:LiveRun.ZipPath $script:LiveRun.DictionaryPath
        # shortcut: a Front Door policy is no inventory row, so the plain report does not show that a
        # run knew it: offline writes 'obfuscated' (a run's value for an id it does not know) where the
        # live run writes the policy's masked id.
        script:Compare-Unmasked $Live $Offline -SkipField 'Frontdoor.WebApplicationFirewall' | Should -BeNullOrEmpty
    }

    It 'masks every id, name, group, subscription and tag value, and leaves no real name of the estate in any file' {
        $Members = script:Read-Zip $script:MaskedZip
        $Inv = ConvertFrom-RdaJsonText -Text $Members[@($Members.Keys | Where-Object { $_ -like 'Inventory_*' })[0]]
        foreach ($S in @($Inv.Keys | Where-Object { $_ -ne 'Version' }))
        {
            foreach ($Row in @($Inv[$S]))
            {
                $Row.ID | Should -Match (Get-RdaObfuscatedIdPattern)
                foreach ($F in 'Name', 'ResourceGroup', 'Subscription') { $Row[$F] | Should -Match (Get-RdaTokenPattern) }
            }
        }
        $All = ($Members.Values -join "`n") + (Get-Content -LiteralPath (Join-Path $script:Folder.FullName ((Split-Path -Leaf $script:MaskedZip) -replace '\.zip$', '.html')) -Raw)
        foreach ($Real in 'rg-demo', 'rg-aks-demo', 'aks-demo', 'Demo Subscription', '12345678-1234-1234-1234-123456789012', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Microsoft.Compute/virtualMachines/')
        {
            $All.Contains($Real) | Should -BeFalse -Because "'$Real' is a real value of the plain report"
        }
    }

    It 'masks a usage row''s id that does not read as a resource id (<Case>) as one token, the same in each of its rows, in live and offline alike, and Reveal gives it back' -ForEach @(
        @{ Case = 'an empty part'; Category = 'Key Vault'; Count = 2 }
        @{ Case = 'a slash at the end'; Category = 'Logic Apps'; Count = 1 }
        @{ Case = 'an odd count of parts'; Category = 'Event Hubs'; Count = 1 }
        @{ Case = 'a double slash at the start'; Category = 'Load Balancer'; Count = 1 }
    ) {
        $Rows = { param([string]$Zip) $M = script:Read-Zip $Zip; @($M[@($M.Keys | Where-Object { $_ -like 'Consumption_*.csv' })[0]] | ConvertFrom-Csv | Where-Object { $_.MeterCategory -eq $Category }) }
        $Plain = @(& $Rows $script:PlainRun.ZipPath)
        $Plain.Count | Should -Be $Count
        foreach ($Pair in @(@($script:LiveRun.ZipPath, $script:LiveRun.DictionaryPath), @($script:MaskedZip, $script:MaskedDict)))
        {
            $Row = @(& $Rows $Pair[0])
            $Row.Count | Should -Be $Count -Because $Pair[0]
            $Row[0].ResourceId | Should -Match (Get-RdaTokenPattern) -Because $Pair[0]
            foreach ($R in $Row)
            {
                $R.ResourceId | Should -BeExactly $Row[0].ResourceId
                ($R.InstanceData | ConvertFrom-Json).'Microsoft.Resources'.resourceUri | Should -BeExactly $R.ResourceId
            }
            ((script:Read-Zip $Pair[0]).Values -join "`n") -match 'demo-odd|demoodd' | Should -BeFalse -Because $Pair[0]
            $Revealed = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
            & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InputZip $Pair[0] -DictionaryPath $Pair[1] -All -OutputZip $Revealed *> $null
            $Back = @(& $Rows $Revealed)
            $Back.ResourceId | Should -BeExactly $Plain.ResourceId
            @($Back | ForEach-Object { ($_.InstanceData | ConvertFrom-Json).'Microsoft.Resources'.resourceUri }) | Should -BeExactly $Plain.ResourceId
        }
    }

    It 'masks the topic named $system in a usage row, in ResourceId and InstanceData, in live and offline alike, and Reveal gives it back' {
        $Rows = { param([string]$Zip) $M = script:Read-Zip $Zip; @($M[@($M.Keys | Where-Object { $_ -like 'Consumption_*.csv' })[0]] | ConvertFrom-Csv | Where-Object { $_.MeterCategory -eq 'Service Bus' }) }
        $Tok = (Get-RdaTokenPattern).TrimStart('^').TrimEnd('$')
        foreach ($Pair in @(@($script:LiveRun.ZipPath, $script:LiveRun.DictionaryPath), @($script:MaskedZip, $script:MaskedDict)))
        {
            $Row = @(& $Rows $Pair[0])
            $Row.Count | Should -Be 1
            $Row[0].ResourceId | Should -Match ('^/subscriptions/{0}/resourcegroups/{0}/providers/microsoft\.servicebus/namespaces/{0}/topics/{0}$' -f $Tok) -Because $Pair[0]
            ($Row[0].InstanceData | ConvertFrom-Json).'Microsoft.Resources'.resourceUri | Should -BeExactly $Row[0].ResourceId
            ((script:Read-Zip $Pair[0]).Values -join "`n").Contains('$system') | Should -BeFalse -Because $Pair[0]
            $Revealed = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
            & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InputZip $Pair[0] -DictionaryPath $Pair[1] -All -OutputZip $Revealed *> $null
            @(& $Rows $Revealed)[0].ResourceId | Should -BeExactly @(& $Rows $script:PlainRun.ZipPath)[0].ResourceId
        }
    }

    It 'is mapped back by Reveal.ps1 to the plain values the live run maps back to' {
        $RevealOut = Join-Path $script:Work 'revealed.zip'
        & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InputZip $script:MaskedZip -DictionaryPath $script:MaskedDict -All -OutputZip $RevealOut *> $null
        $LiveOut = Join-Path $script:Work 'live-revealed.zip'
        & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InputZip $script:LiveRun.ZipPath -DictionaryPath $script:LiveRun.DictionaryPath -All -OutputZip $LiveOut *> $null
        $A = script:Get-UnmaskedReportFromPlain $RevealOut
        $B = script:Get-UnmaskedReportFromPlain $LiveOut
        script:Compare-Unmasked $B $A -SkipField 'Frontdoor.WebApplicationFirewall' | Should -BeNullOrEmpty
        $P = script:Get-UnmaskedReportFromPlain $script:PlainRun.ZipPath
        # Every field, a link to another resource included, comes back as the plain run wrote it,
        # but a value a masked run writes 'obfuscated' and keeps nowhere.
        script:Compare-Unmasked $P $A -SkipField 'Frontdoor.WebApplicationFirewall', 'Databricks.StorageAccount', 'PublicIP.AssociatedResource', 'SQLMI.InstancePoolName' | Should -BeNullOrEmpty
        script:Compare-Unmasked $P $B -SkipField 'Databricks.StorageAccount', 'PublicIP.AssociatedResource', 'SQLMI.InstancePoolName' | Should -BeNullOrEmpty -Because 'the live run knew the policy too'
    }

    It 'masks the real parts of an App Service''s siteProperties in live and offline alike, keeps its shape, and Reveal gives it back' {
        $Site = {
            param([string]$Zip)
            $M = script:Read-Zip $Zip
            $Inv = ConvertFrom-RdaJsonText -Text $M[@($M.Keys | Where-Object { $_ -like 'Inventory_*' })[0]]
            @($Inv['AppServices'])[0]['SiteProperties']
        }
        $PlainSite = & $Site $script:PlainRun.ZipPath
        $PlainSite['properties'][0]['value'] | Should -Be 'DOCKER|contosoregdemo.azurecr.io/teamdemo-api/webdemo:1.2.3'
        foreach ($Zip in $script:LiveRun.ZipPath, $script:MaskedZip)
        {
            $Masked = & $Site $Zip
            $Value = $Masked['properties'][0]['value']
            $T = (Get-RdaTokenPattern).TrimStart('^').TrimEnd('$')
            $Value | Should -Match ('^DOCKER\|{0}\.azurecr\.io/{0}-{0}/{0}:1\.2\.3$' -f $T) -Because $Zip
            $Masked['properties'][0]['name'] | Should -Be 'LinuxFxVersion'
            $Masked['properties'][1]['value'] | Should -BeNullOrEmpty
            $Masked.ContainsKey('appSettings') | Should -BeTrue
            foreach ($Real in 'contosoregdemo', 'teamdemo', 'webdemo') { ((script:Read-Zip $Zip).Values -join "`n").Contains($Real) | Should -BeFalse -Because "'$Real' is a real part ($Zip)" }
        }
        # Offline and live: the same real part has the same token within each report, and each
        # side's dictionary gives the plain value back.
        foreach ($Pair in @(@($script:MaskedZip, $script:MaskedDict), @($script:LiveRun.ZipPath, $script:LiveRun.DictionaryPath)))
        {
            $Revealed = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
            & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InputZip $Pair[0] -DictionaryPath $Pair[1] -All -OutputZip $Revealed *> $null
            (& $Site $Revealed)['properties'][0]['value'] | Should -Be 'DOCKER|contosoregdemo.azurecr.io/teamdemo-api/webdemo:1.2.3' -Because $Pair[0]
        }
    }
}

Describe 'Protect-RdaReport.ps1 refuses what it cannot mask fully' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        $script:PlainRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain
        $script:LiveRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectNo_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        # A copy of the plain report with one member changed by $Change (its text in, its text out).
        $script:Planted = {
            param([string]$Like, [scriptblock]$Change, [string]$AddName)
            $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
            Copy-Item -LiteralPath $script:PlainRun.ZipPath -Destination $Copy
            $Archive = [System.IO.Compression.ZipFile]::Open($Copy, 'Update')
            try
            {
                if ($AddName) { $E = $Archive.CreateEntry($AddName); $W = [IO.StreamWriter]::new($E.Open()); $W.Write('x'); $W.Dispose() }
                else
                {
                    $Entry = @($Archive.Entries | Where-Object { $_.Name -like $Like })[0]
                    $R = [IO.StreamReader]::new($Entry.Open()); $Text = $R.ReadToEnd(); $R.Dispose()
                    $Name = $Entry.FullName; $Entry.Delete()
                    $E = $Archive.CreateEntry($Name); $W = [IO.StreamWriter]::new($E.Open()); $W.Write((& $Change $Text)); $W.Dispose()
                }
            }
            finally { $Archive.Dispose() }
            return $Copy
        }
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainRun
        Remove-RdaTestReportZip $script:LiveRun
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'refuses <Case>, exit 1, leaving no output folder' -ForEach @(
        @{ Case = 'a report that is already masked'; Kind = 'masked'; Says = 'already masked' }
        @{ Case = 'a cut-off inventory file'; Kind = 'cut-inventory'; Says = 'cannot be read whole' }
        @{ Case = 'a cut-off consumption row'; Kind = 'cut-consumption'; Says = 'cannot be read' }
        @{ Case = 'a real id planted in a field no rule masks'; Kind = 'planted'; Says = 'real name or id is still in' }
        @{ Case = 'an id no row holds planted in a field no rule masks'; Kind = 'planted-foreign'; Says = 'real name or id is still in' }
        @{ Case = 'an id no row holds planted in a metric record'; Kind = 'planted-foreign-metric'; Says = 'real name or id is still in' }
        @{ Case = 'an id no row holds, URL-encoded, in a field no rule masks'; Kind = 'planted-encoded'; Says = 'real name or id is still in' }
        @{ Case = 'an id no row holds, URL-encoded three times, with parentheses in its group'; Kind = 'planted-encoded3'; Says = 'real name or id is still in' }
        @{ Case = 'records whose subscription the report does not name'; Kind = 'no-sub-name'; Says = 'subscription the report does not name' }
        @{ Case = 'a file it does not know'; Kind = 'unknown'; Says = 'does not know how to mask' }
        @{ Case = 'a record field no collector writes'; Kind = 'field'; Says = 'a field the VirtualMachines collector does not write' }
        @{ Case = 'a damaged zip member'; Kind = 'crc'; Says = 'cut off or damaged' }
        @{ Case = 'a cut-off zip'; Kind = 'cut-zip'; Says = 'cut off or damaged' }
        @{ Case = 'a cut-off diagnostics log'; Kind = 'cut-diag'; Says = 'diagnostics log is cut off' }
        @{ Case = 'a consumption row cut after its first cells'; Kind = 'cut-row'; Says = 'is cut off' }
        @{ Case = 'a collector''s working field in a record'; Kind = 'ram'; Says = 'a field the VirtualMachines collector does not write' }
        @{ Case = 'a hidden file in the report zip'; Kind = 'hidden'; Says = 'does not know how to mask' }
        @{ Case = 'a report file in a subfolder of the report zip'; Kind = 'nested-member'; Says = 'does not know how to mask' }
        @{ Case = 'an empty section no collector writes'; Kind = 'null-section'; Says = 'a section no collector writes' }
        @{ Case = 'a metric record without one of its fields'; Kind = 'metric-key'; Says = 'is not the shape a run writes' }
        @{ Case = 'a metric record with MetricError as text'; Kind = 'metric-type'; Says = 'is not the shape a run writes' }
        @{ Case = 'a metric record with MetricSeries as text'; Kind = 'metric-series-text'; Says = 'is not the shape a run writes' }
        @{ Case = 'a metric record of a failed call with MetricSeries as text'; Kind = 'metric-series-text-failed'; Says = 'is not the shape a run writes' }
        @{ Case = 'a metric record of a failed call whose MetricSeries list holds a null'; Kind = 'metric-series-null-in-list'; Says = 'is not the shape a run writes' }
        @{ Case = 'a metric record with a null MetricSeries and MetricError false'; Kind = 'metric-series-null-no-error'; Says = 'is not the shape a run writes' }
        @{ Case = 'a metric record with a null MetricSeries and MetricError false that is the last of its file'; Kind = 'metric-last'; Says = 'is not the shape a run writes' }
        @{ Case = 'an InstanceData value without one of main''s 18 fields'; Kind = 'info-key'; Says = 'not the shape a run writes' }
        @{ Case = 'usage of a subscription the report does not name'; Kind = 'other-sub'; Says = 'subscription the report does not name' }
        @{ Case = 'a real name in a Fabric capacity''s Airflow job list'; Kind = 'fabric-name'; Says = 'a nested value the FabricCapacities collector does not write' }
        @{ Case = 'an e-mail address in a Fabric capacity''s Airflow job list'; Kind = 'fabric-email'; Says = 'a nested value the FabricCapacities collector does not write' }
        @{ Case = 'a node count written as text in a Fabric capacity''s Airflow job list'; Kind = 'fabric-count-text'; Says = 'a nested value the FabricCapacities collector does not write' }
    ) {
        $In = switch ($Kind)
        {
            'masked' { $script:LiveRun.ZipPath }
            'cut-inventory' { & $script:Planted 'Inventory_*.json' { param($T) $T.Substring(0, [int]($T.Length / 2)) } }
            'cut-consumption' { & $script:Planted 'Consumption_*.csv' { param($T) $Lines = $T -split "`n"; ($Lines[0..1] -join "`n") + "`n" + $Lines[2].Substring(0, 40) } }
            'planted' { & $script:Planted 'Inventory_*.json' { param($T) $T -replace '"OSDisk":"[^"]*"', '"OSDisk":"/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-demo/providers/microsoft.compute/disks/vm-web-01-osdisk"' } }
            'planted-foreign' { & $script:Planted 'Inventory_*.json' { param($T) $T -replace '"OSDisk":"[^"]*"', '"OSDisk":"/subscriptions/0fa1c2d3-0000-4000-8000-00000000abcd/resourcegroups/rg-foreign-77/providers/microsoft.compute/disks/disk-foreign-77"' } }
            'planted-foreign-metric' { & $script:Planted 'Metrics_*.json' { param($T) $Mx = ConvertFrom-RdaJsonText -Text $T; $Mx['Metrics'][0]['Metric'] = 'see subscriptions/0fa1c2d3-0000-4000-8000-00000000abcd/resourcegroups/rg-foreign-78/providers/microsoft.compute/disks/disk-foreign-78?api-version=1'; ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress } }
            'planted-encoded' { & $script:Planted 'Inventory_*.json' { param($T) $T -replace '"OSDisk":"[^"]*"', ('"OSDisk":"https://h/x?id=' + [uri]::EscapeDataString('/subscriptions/0fa1c2d3-0000-4000-8000-00000000abcd/resourcegroups/rg-foreign-79/providers/microsoft.compute/disks/disk-foreign-79') + '"') } }
            'planted-encoded3'
            {
                # Every character escaped, then encoded three times more, so no part (the GUID neither) is plain.
                & $script:Planted 'Inventory_*.json' { param($T) $E = -join ('/subscriptions/0fa1c2d3-0000-4000-8000-00000000abcd/resourcegroups/rg(80)/providers/microsoft.compute/disks/disk(80)'.ToCharArray() | ForEach-Object { '%{0:X2}' -f [int]$_ }); for ($k = 0; $k -lt 3; $k++) { $E = [uri]::EscapeDataString($E) }; $T -replace '"OSDisk":"[^"]*"', ('"OSDisk":"https://h/x?id=' + $E + '"') }
            }
            'no-sub-name'
            {
                # No record names its subscription, and the usage file holds no row to take it from the page.
                $First = & $script:Planted 'Inventory_*.json' { param($T) $T -replace '"Subscription":"[^"]*"', '"Subscription":""' }
                $Archive = [System.IO.Compression.ZipFile]::Open($First, 'Update')
                try
                {
                    foreach ($Like in 'Metrics_*.json', 'Consumption_*.csv')
                    {
                        $Entry = @($Archive.Entries | Where-Object { $_.Name -like $Like })[0]
                        $R = [IO.StreamReader]::new($Entry.Open()); $Text = $R.ReadToEnd(); $R.Dispose()
                        $Name = $Entry.FullName; $Entry.Delete()
                        $Text = if ($Like -like 'Metrics*') { $Text -replace '"Subscription":"[^"]*"', '"Subscription":""' } else { (@($Text -split "`r?`n")[0] -replace '"', '') + "`n" }
                        $E = $Archive.CreateEntry($Name); $W = [IO.StreamWriter]::new($E.Open()); $W.Write($Text); $W.Dispose()
                    }
                }
                finally { $Archive.Dispose() }
                $First
            }
            'unknown' { & $script:Planted '' {} 'notes.txt' }
            'hidden' { & $script:Planted '' {} '.notes' }
            'nested-member' { & $script:Planted '' {} 'sub/Inventory_ResourcesReport_20261113080000000abcd.json' }
            'field' { & $script:Planted 'Inventory_*.json' { param($T) $T -replace '"OSDisk":', '"OwnerAlias":"someone","OSDisk":' } }
            'cut-diag' { & $script:Planted 'Diagnostics_*.log' { param($T) ($T -split "`n")[0..8] -join "`n" } }
            'ram' { & $script:Planted 'Inventory_*.json' { param($T) $T -replace '"OSDisk":', '"RAM":"vm-web-01","OSDisk":' } }
            'null-section' { & $script:Planted 'Inventory_*.json' { param($T) $T -replace '^\{', '{"Notes":null,' } }
            'metric-key' { & $script:Planted 'Metrics_*.json' { param($T) $Mx = ConvertFrom-RdaJsonText -Text $T; $Mx['Metrics'][0].Remove('MetricTotalCount'); ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress } }
            'metric-type' { & $script:Planted 'Metrics_*.json' { param($T) $Mx = ConvertFrom-RdaJsonText -Text $T; $Mx['Metrics'][0]['MetricError'] = 'false'; ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress } }
            # A series that is text, a list that holds a null, or a null with MetricError false is refused.
            { $_ -like 'metric-series-*' }
            {
                $script:SeriesSet = @{ 'metric-series-text' = @($false, '1,2'); 'metric-series-text-failed' = @($true, '1,2'); 'metric-series-null-in-list' = @($true, @(1, $null)); 'metric-series-null-no-error' = @($false, $null) }[$Kind]
                & $script:Planted 'Metrics_*.json' { param($T) $Mx = ConvertFrom-RdaJsonText -Text $T; $Mx['Metrics'][0]['MetricError'] = $script:SeriesSet[0]; $Mx['Metrics'][0]['MetricSeries'] = $script:SeriesSet[1]; ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress }
            }
            'metric-last' { & $script:Planted 'Metrics_*.json' { param($T) $Mx = ConvertFrom-RdaJsonText -Text $T; if (@($Mx['Metrics']).Count -lt 2) { throw 'the plain metrics file has fewer than two records' }; $Mx['Metrics'][-1]['MetricError'] = $false; $Mx['Metrics'][-1]['MetricSeries'] = $null; ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress } }
            'info-key' { & $script:Planted 'Consumption_*.csv' { param($T) $T -replace '""AHB"":""[^"]*"",', '' } }
            'cut-row' { & $script:Planted 'Consumption_*.csv' { param($T) $L = @($T.TrimEnd() -split "`r?`n"); $L[-1] = $L[-1] -replace '(,[^,]*){3}$', ''; ($L -join "`n") + "`n" } }
            'other-sub' { & $script:Planted 'Consumption_*.csv' { param($T) $L = @($T.TrimEnd() -split "`r?`n"); $L[-1] = $L[-1] -replace '12345678-1234-1234-1234-123456789012', '99999999-9999-9999-9999-999999999999'; ($L -join "`n") + "`n" } }
            # The Fabric section a run writes, with one job value no run of its collector writes: a VM's
            # name of the report, an e-mail address, a count as text.
            { $_ -like 'fabric-*' }
            {
                $script:FabricBad = @{ 'fabric-name' = @('"NodeSize":"Large"', '"NodeSize":"vm-web-01"'); 'fabric-email' = @('"NodeSize":"Large"', '"NodeSize":"ops.admin@contoso-corp.com"'); 'fabric-count-text' = @('"MinNodeCount":5', '"MinNodeCount":"5"') }[$Kind]
                $script:FabricSectionJson.Contains($script:FabricBad[0]) | Should -BeTrue -Because 'the change applies to the section'
                & $script:Planted 'Inventory_*.json' { param($T) script:Add-RdaTestFabricSection $T $script:FabricSectionJson.Replace($script:FabricBad[0], $script:FabricBad[1]) }
            }
            { $_ -in 'crc', 'cut-zip' }
            {
                $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
                $Bytes = [IO.File]::ReadAllBytes($script:PlainRun.ZipPath)
                if ($Kind -eq 'crc') { $At = [int]($Bytes.Length / 3); $Bytes[$At] = $Bytes[$At] -bxor 0xFF } else { $Bytes = $Bytes[0..([int]($Bytes.Length / 2))] }
                [IO.File]::WriteAllBytes($Copy, [byte[]]$Bytes)
                $Copy
            }
        }
        $Out = Join-Path $script:Work ('out-' + $Kind)
        $R = script:Invoke-Protect -Path $In -Out $Out
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match ([regex]::Escape($Says))
        Test-Path -LiteralPath $Out | Should -BeFalse
        # An empty folder given as -OutputDirectory is left there, empty.
        $Given = Join-Path $script:Work ('given-' + $Kind)
        New-Item -ItemType Directory -Path $Given | Out-Null
        (script:Invoke-Protect -Path $In -Out $Given).ExitCode | Should -Be 1
        @(Get-ChildItem -LiteralPath $Given -Force).Count | Should -Be 0
        ($R.Text -join "`n") | Should -Not -Match 'rg-demo|vm-web-01|12345678-1234' -Because 'the message names no real value'
    }
}

Describe 'Protect-RdaReport.ps1 takes a consolidated zip, an unzipped one, and a report with no record' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        $script:PlainRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectIn_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        $Inner = Split-Path -Leaf $script:PlainRun.ZipPath
        $Stamp = $Inner -replace '^ResourcesReport_(.+)\.zip$', '$1'
        # A consolidated zip as the wrapper writes one: the report zip, its page under
        # HTML<stamp>/, a main summary and a plain run summary.
        $script:Bundle = Join-Path $script:Work 'bundle'
        New-Item -ItemType Directory -Path (Join-Path $script:Bundle "HTML$Stamp") -Force | Out-Null
        Copy-Item -LiteralPath $script:PlainRun.ZipPath -Destination $script:Bundle
        $Page = (script:Read-Zip $script:PlainRun.ZipPath)["ResourcesReport_$Stamp.html"]
        Set-Content -LiteralPath (Join-Path $script:Bundle "HTML$Stamp/ResourcesReport_$Stamp.html") -Value $Page
        # The main summary as the wrapper writes it, from a run folder of the report.
        $RunDir = Join-Path $script:Work 'run'
        New-Item -ItemType Directory -Path (Join-Path $RunDir "ResourcesReport$Stamp") -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $RunDir "ResourcesReport$Stamp/ResourcesReport_$Stamp.html") -Value $Page
        (script:Read-Zip $script:PlainRun.ZipPath)["Inventory_ResourcesReport_$Stamp.json"] | Set-Content -LiteralPath (Join-Path $RunDir "ResourcesReport$Stamp/Inventory_ResourcesReport_$Stamp.json")
        New-RdaAllSubHtmlSummary -RunOutputDirectory $RunDir -HtmlFile (Join-Path $script:Bundle 'MainSummary.html') -ReportFolders @("ResourcesReport$Stamp") -MetricsFailedSubs @([pscustomobject]@{ Name = 'Demo Subscription'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'auth'; ReportFolder = "ResourcesReport$Stamp" }) *> $null
        (Get-Content -LiteralPath (Join-Path $script:Bundle 'MainSummary.html') -Raw) -replace 'href="ResourcesReport', 'href="HTML' | Set-Content -LiteralPath (Join-Path $script:Bundle 'MainSummary.html') -NoNewline
        $Lines = Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ ParallelStreams = 2 }) -Version '3.2.3' -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00') -Visible 1 -Eligible 1 -Processed 1 -CoverageLines @('1 subscription(s) in this run (1 visible to the tenant), 1 report(s) in this zip.') -ConsumptionRecordCount 7 -MetricsFailedSubs @([pscustomobject]@{ Name = 'Demo Subscription'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'auth' })
        $Lines | Set-Content -LiteralPath (Join-Path $script:Bundle 'RunSummary.log')
        # Named the way someone could rename it, with a real word in the name.
        $script:Outer = Join-Path $script:Work 'DemoSubscription-report.zip'
        Compress-Archive -Path (Join-Path $script:Bundle '*') -DestinationPath $script:Outer
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainRun
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'masks a consolidated zip into the wrapper''s layout, under a name a run gives, with an obfuscated run summary (<Folder>)' -ForEach @(@{ Folder = 'out-bundle' }, @{ Folder = 'out [1]' }) {
        $Out = Join-Path $script:Work $Folder
        $R = script:Invoke-Protect -Path $script:Outer -Out $Out
        $R.ExitCode | Should -Be 0
        $Zips = @(Get-ChildItem -LiteralPath $Out -Filter '*.zip' -File)
        $Zips.Count | Should -Be 1
        $Zips[0].Name | Should -Match '^AllSubscriptions_ResourcesReport_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.zip$' -Because 'a name someone gave the zip can hold real text'
        $Members = script:Read-Zip $Zips[0].FullName
        @($Members.Keys | Sort-Object) | Should -Be @(@((Split-Path -Leaf $script:PlainRun.ZipPath), 'MainSummary.html', 'RunSummary.log', ('HTML{0}/{1}' -f ((Split-Path -Leaf $script:PlainRun.ZipPath) -replace '^ResourcesReport_(.+)\.zip$', '$1'), ((Split-Path -Leaf $script:PlainRun.ZipPath) -replace '\.zip$', '.html'))) | Sort-Object)
        $Members['RunSummary.log'] | Should -Match 'Obfuscated run: subscription names/ids and raw error text are omitted'
        $Members['RunSummary.log'] | Should -Match '  -Obfuscate'
        $Members['MainSummary.html'] | Should -Match 'Metrics auth-skipped: 1 subscription'
        ($Members.Values -join "`n") | Should -Not -Match 'Demo Subscription|rg-demo'
    }

    It 'on a Linux host set to Thai (th_TH.UTF-8) names a renamed consolidated zip with the Gregorian date' -Skip:$IsWindows {
        # th-TH writes dates in the Thai Buddhist calendar (2026 is 2569). DateTime.Year is the Gregorian year.
        $Out = Join-Path $script:Work 'out-thai-name'
        $R = script:Invoke-Protect -Path $script:Outer -Out $Out -Environment @{ LANG = 'th_TH.UTF-8'; LC_ALL = 'th_TH.UTF-8' }
        $R.ExitCode | Should -Be 0 -Because ($R.Text -join "`n")
        $Zips = @(Get-ChildItem -LiteralPath $Out -Filter '*.zip' -File)
        $Zips.Count | Should -Be 1
        $Zips[0].Name | Should -Match '^AllSubscriptions_ResourcesReport_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.zip$'
        $Zips[0].Name.Substring('AllSubscriptions_ResourcesReport_'.Length, 4) | Should -BeIn @([string](Get-Date).Year, [string]((Get-Date).Year - 1)) -Because $Zips[0].Name
    }

    It 'leaves nothing in -OutputDirectory when it is killed part-way' {
        $Out = Join-Path $script:Work 'out-killed'
        $Info = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
        foreach ($A in '-NoProfile', '-NonInteractive', '-File', (Join-Path $script:RepoRoot 'Protect-RdaReport.ps1'), '-Path', $script:Outer, '-OutputDirectory', $Out) { $Info.ArgumentList.Add($A) }
        $Info.RedirectStandardOutput = $true
        $Proc = [System.Diagnostics.Process]::Start($Info)
        try
        {
            # Killed once the report is masked, before the last check and the move.
            while ($null -ne ($Line = $Proc.StandardOutput.ReadLine())) { if ($Line -like 'Masked ResourcesReport_*') { $Proc.Kill($true); break } }
            $Proc.WaitForExit()
        }
        finally { if (-not $Proc.HasExited) { $Proc.Kill($true) } }
        @(Get-ChildItem -LiteralPath $Out -Recurse -File -Force -ErrorAction SilentlyContinue).Count | Should -Be 0
        Get-ChildItem -LiteralPath $script:Work -Directory -Filter 'out-killed.rda-work-*' | Remove-Item -Recurse -Force
    }

    It 'refuses a file system root as -OutputDirectory (exit 2)' {
        $Root = [IO.Path]::GetPathRoot($script:Work)
        $R = script:Invoke-Protect -Path $script:Outer -Out $Root
        $R.ExitCode | Should -Be 2
        ($R.Text -join "`n") | Should -Match 'root'
    }

    It 'writes the consolidated zip with the streaming writer (folder entries first) and counts a failed collector its page names, with no diagnostics log' {
        $Copy = Join-Path $script:Work 'no-diag'
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $InnerZip = @(Get-ChildItem -LiteralPath $Copy -Filter 'ResourcesReport_*.zip')[0].FullName
        $Archive = [System.IO.Compression.ZipFile]::Open($InnerZip, 'Update')
        try
        {
            @($Archive.Entries | Where-Object { $_.Name -like 'Diagnostics_*' }) | ForEach-Object { $_.Delete() }
            $Page = @($Archive.Entries | Where-Object { $_.Name -like '*.html' })[0]
            $R = [IO.StreamReader]::new($Page.Open()); $T = $R.ReadToEnd(); $R.Dispose()
            $Name = $Page.FullName; $Page.Delete()
            $E = $Archive.CreateEntry($Name); $W = [IO.StreamWriter]::new($E.Open()); $W.Write(($T -replace '<body>', '<body><div class="coverage-banner"><span class="coverage-icon">&#9888;</span><div><b>Incomplete collection:</b> 1 resource type(s) could not be collected and are MISSING from this report - not empty because there are none, but because the collector errored: <code>VMSS</code>. See the Diagnostics log in this bundle for the underlying error, then re-run.</div></div>')); $W.Dispose()
        }
        finally { $Archive.Dispose() }
        $Out = Join-Path $script:Work 'out-no-diag'
        $Run = script:Invoke-Protect -Path $Copy -Out $Out
        $Run.ExitCode | Should -Be 0 -Because ($Run.Text -join ' | ')
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'AllSubscriptions_*.zip')[0].FullName
        $Read = [System.IO.Compression.ZipFile]::OpenRead($Zip)
        try { $Read.Entries[0].FullName | Should -BeLike 'HTML*/*' } finally { $Read.Dispose() }
        (script:Read-Zip $Zip)['MainSummary.html'] | Should -Match '1 collector failure'
    }

    It 'names by token the subscriptions a plain run summary names, keeps the reason in brackets, and writes a local file that says which they are' {
        $Stamp = (Split-Path -Leaf $script:PlainRun.ZipPath) -replace '^ResourcesReport_(.+)\.zip$', '$1'
        $Copy = Join-Path $script:Work 'named'
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $InZip = [pscustomobject]@{ Name = 'Demo Subscription'; Id = '12345678-1234-1234-1234-123456789012' }
        $Out1 = [pscustomobject]@{ Name = 'Contoso Finance'; Id = '22345678-1234-1234-1234-123456789012'; Kind = 'not enabled or excluded'; Reason = 'not enabled or excluded (state: Warned)' }
        $Out2 = [pscustomobject]@{ Name = 'Fabrikam Dev'; Id = '32345678-1234-1234-1234-123456789012'; Kind = 'skipped by the role check'; Reason = 'skipped by the up-front role check (not readable)' }
        $Gone = [pscustomobject]@{ Name = 'Tailspin Toys'; Id = '42345678-1234-1234-1234-123456789012' }
        $CoverageLines = @(Get-RunReportCoverageLines -Coverage ([pscustomobject]@{ InRun = 2; Visible = 3; ReportsInZip = 1; UnnamedMissing = 0; WithoutReport = @($Out1, $Out2) }))
        $MainFile = Join-Path $Copy 'MainSummary.html'
        New-RdaAllSubHtmlSummary -RunOutputDirectory (Join-Path $script:Work 'run') -HtmlFile $MainFile -ReportFolders @("ResourcesReport$Stamp") -MetricsOffSubs @($InZip) -CoverageLines $CoverageLines *> $null
        (Get-Content -LiteralPath $MainFile -Raw) -replace 'href="ResourcesReport', 'href="HTML' | Set-Content -LiteralPath $MainFile -NoNewline
        Get-RunSummaryLogContent -InvocationParameters ([ordered]@{}) -Version '3.2.3' -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00') -Visible 3 -Eligible 2 -Processed 1 -CoverageLines $CoverageLines `
            -MetricsOffSubs @($InZip) -NoMarketplaceSubs @($InZip) -RetryNotListed @($Gone) -WorkLeft -CommandSettings (Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -SubscriptionID '') |
            Set-Content -LiteralPath (Join-Path $Copy 'RunSummary.log')
        $Out = Join-Path $script:Work 'out-named'
        $Run = script:Invoke-Protect -Path $Copy -Out $Out
        $Run.ExitCode | Should -Be 0 -Because ($Run.Text -join ' | ')
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'AllSubscriptions_*.zip')[0]
        $Files = script:Read-Zip $Zip.FullName
        $Log = @(([string]$Files['RunSummary.log']) -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
        $Names = @(Get-ChildItem -LiteralPath $Out -Filter 'PrivateNames_*.csv' -File)
        $Names.Count | Should -Be 1
        $Names[0].BaseName | Should -BeExactly ('PrivateNames_' + $Zip.BaseName)
        ($Run.Text -join "`n") | Should -Match ('Real names of the tokens in RunSummary\.log \(keep local, do not share\): .*' + [regex]::Escape($Names[0].Name))
        if (-not $IsWindows) { $Names[0].UnixMode | Should -BeExactly '-rw-------' }
        $Rows = @(Import-Csv -LiteralPath $Names[0].FullName)
        $Token = @{}; foreach ($Row in $Rows) { $Token[$Row.Name] = $Row.Token }
        $Rows.Count | Should -Be 4
        $Log | Should -Contain ('    - {0}: not enabled or excluded (state: Warned)' -f $Token['Contoso Finance'])
        $Log | Should -Contain ('    - {0}: skipped by the up-front role check (not readable)' -f $Token['Fabrikam Dev'])
        $Token['Fabrikam Dev'] | Should -Match '^nonprod_'
        $Log[[array]::IndexOf($Log, 'Metrics turned off subscriptions (their reports have no metrics; the others keep theirs):') + 1] | Should -BeExactly ('  - ' + $Token['Demo Subscription'])
        $Log[[array]::IndexOf($Log, 'Marketplace not included subscriptions (Microsoft gives no Marketplace usage list for their plan, so their Marketplace usage is not in their reports):') + 1] | Should -BeExactly ('  - ' + $Token['Demo Subscription'])
        $Log[[array]::IndexOf($Log, 'Not Listed (by token):') + 1] | Should -BeExactly ('  - ' + $Token['Tailspin Toys'])
        # The subscription whose report is in the zip has the token of that report.
        $Dictionary = @(Get-ChildItem -LiteralPath $Out -Recurse -Filter 'ObfuscationDictionary_*.json')
        (Get-Content -LiteralPath $Dictionary[0].FullName -Raw).Contains($Token['Demo Subscription']) | Should -BeTrue
        $Files['MainSummary.html'] | Should -Match $Token['Contoso Finance']
        @($Files.Keys | Where-Object { $_ -match 'PrivateNames' }) | Should -BeNullOrEmpty
        foreach ($Key in $Files.Keys) { [string]$Files[$Key] | Should -Not -Match 'Contoso Finance|Fabrikam Dev|Tailspin Toys|[1234]2345678-1234-1234' -Because $Key }
    }

    It 'counts a collector its page names as partly collected as such in the main summary, never as a failure' {
        $Copy = Join-Path $script:Work 'partial'
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $InnerZip = @(Get-ChildItem -LiteralPath $Copy -Filter 'ResourcesReport_*.zip')[0].FullName
        $Archive = [System.IO.Compression.ZipFile]::Open($InnerZip, 'Update')
        try
        {
            @($Archive.Entries | Where-Object { $_.Name -like 'Diagnostics_*' }) | ForEach-Object { $_.Delete() }
            $Page = @($Archive.Entries | Where-Object { $_.Name -like '*.html' })[0]
            $R = [IO.StreamReader]::new($Page.Open()); $T = $R.ReadToEnd(); $R.Dispose()
            $Name = $Page.FullName; $Page.Delete()
            $E = $Archive.CreateEntry($Name); $W = [IO.StreamWriter]::new($E.Open()); $W.Write(($T -replace '<body>', '<body><div class="coverage-banner"><span class="coverage-icon">&#9888;</span><div><b>Partly collected:</b> 1 collector(s) could not read all of their rows after their retries (throttling, a timeout, a server error or a partial answer): <code>AVDUsers</code>. The rows they read are in the inventory file of this report (Inventory_*.json); collect the subscription again for the rest.</div></div>')); $W.Dispose()
        }
        finally { $Archive.Dispose() }
        $Out = Join-Path $script:Work 'out-partial'
        $Run = script:Invoke-Protect -Path $Copy -Out $Out
        $Run.ExitCode | Should -Be 0 -Because ($Run.Text -join ' | ')
        $Zip = @(Get-ChildItem -LiteralPath $Out -Filter 'AllSubscriptions_*.zip')[0].FullName
        $Files = script:Read-Zip $Zip
        $Files['MainSummary.html'] | Should -Match '<b>1 collector\(s\) partly collected</b>'
        $Files['MainSummary.html'] | Should -Not -Match 'collector failure'
    }

    It 'masks a plain -Service AVD bundle <Case>, and keeps its collectors in the main summary and the run summary' -ForEach @(
        @{ Case = 'whose run summary has the guide (work left)'; WorkLeft = $true }
        @{ Case = 'whose run summary has no guide'; WorkLeft = $false }
    ) {
        # Work left: a metrics sign-in skip, which keeps the subscription on the retry list. None: no failure at all,
        # so the run summary has no guide.
        $Skipped = @(if ($WorkLeft) { [pscustomobject]@{ Name = 'Demo Subscription'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'auth' } })
        # A plain -Service AVD run: its main summary names the collectors it covers, and its run summary the
        # -Service it was given, in the Parameters section and in every command of its guide.
        $Copy = Join-Path $script:Work ('service-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $Stamp = (Split-Path -Leaf $script:PlainRun.ZipPath) -replace '^ResourcesReport_(.+)\.zip$', '$1'
        New-RdaAllSubHtmlSummary -RunOutputDirectory (Join-Path $script:Work 'run') -HtmlFile (Join-Path $Copy 'MainSummary.html') -ReportFolders @("ResourcesReport$Stamp") -Service @('AVD', 'AVDUsers') -MetricsFailedSubs @($Skipped | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Id = $_.Id; Message = $_.Message; ReportFolder = "ResourcesReport$Stamp" } }) *> $null
        (Get-Content -LiteralPath (Join-Path $Copy 'MainSummary.html') -Raw) -replace 'href="ResourcesReport', 'href="HTML' | Set-Content -LiteralPath (Join-Path $Copy 'MainSummary.html') -NoNewline
        $Scope = 'This run collected only these collectors (-Service): AVD, AVDUsers.'
        (Get-Content -LiteralPath (Join-Path $Copy 'MainSummary.html') -Raw) | Should -Match ([regex]::Escape($Scope))
        $Settings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -Service @('AVD')
        $Lines = Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ ParallelStreams = 2; Service = [string[]]@('AVD') }) -CommandSettings $Settings -WorkLeft:$WorkLeft -Version '3.2.3' -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00') -Visible 1 -Eligible 1 -Processed 1 -CoverageLines @('1 subscription(s) in this run (1 visible to the tenant), 1 report(s) in this zip.') -ConsumptionRecordCount 7 -MetricsFailedSubs $Skipped
        @($Lines | Where-Object { $_ -like "*./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Service 'AVD' -Resume (it continues*" }).Count | Should -Be $(if ($WorkLeft) { 1 } else { 0 })
        $Lines | Set-Content -LiteralPath (Join-Path $Copy 'RunSummary.log')

        $Out = Join-Path $script:Work ('out-' + (Split-Path -Leaf $Copy))
        $Run = script:Invoke-Protect -Path $Copy -Out $Out
        $Run.ExitCode | Should -Be 0 -Because ($Run.Text -join ' | ')
        $Files = script:Read-Zip @(Get-ChildItem -LiteralPath $Out -Filter 'AllSubscriptions_*.zip')[0].FullName
        $Files['MainSummary.html'] | Should -Match ([regex]::Escape($Scope))
        $Files['MainSummary.html'] | Should -Match ([regex]::Escape('<div class="l">Total resources (AVD, AVDUsers only)</div>'))
        $Files['RunSummary.log'] | Should -Match '(?m)^  -Service <value omitted>\r?$'
        # The masked guide keeps the plain run's commands (a masked -Service run needs a dictionary this run had
        # not), and says to mask the finished run again.
        $Masked = @(([string]$Files['RunSummary.log']) -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
        @($Masked | Where-Object { $_ -like "*./Run-AllSubscriptions.ps1 -TenantID <tenant id> -Service 'AVD' -Resume (it continues*" }).Count | Should -Be $(if ($WorkLeft) { 1 } else { 0 })
        @($Masked | Where-Object { $_ -match '\./Run-AllSubscriptions\.ps1 [^(]*-Obfuscate' }).Count | Should -Be 0
        @($Masked | Where-Object { $_ -ceq '  Masked after the run: this run did not use -Obfuscate, and the commands above continue it as it ran. When it is complete, mask its consolidated zip again: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip>' }).Count | Should -Be $(if ($WorkLeft) { 1 } else { 0 })
    }

    It 'prints in the masked guide of a plain <Kind> only commands the wrapper takes, which continue that run (<Case>)' -ForEach @(
        @{ Kind = '-Service run'; Case = 'of every subscription'; SubscriptionID = ''; Service = @('AVD') }
        @{ Kind = '-Service run'; Case = 'of one subscription'; SubscriptionID = '12345678-1234-1234-1234-123456789012'; Service = @('AVD') }
        @{ Kind = 'run without -Service'; Case = 'of every subscription'; SubscriptionID = ''; Service = @() }
        @{ Kind = 'run without -Service'; Case = 'of one subscription'; SubscriptionID = '12345678-1234-1234-1234-123456789012'; Service = @() }
    ) {
        # The wrapper's own checks of its parameters, the ones it runs before PowerShell 7 is offered: its param
        # block and the statements from the first of them to that offer, run in a new pwsh (they exit). Past them,
        # the probe prints the parameters PowerShell bound for the command.
        $Wrapper = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Run-AllSubscriptions.ps1'), [ref]$null, [ref]$null)
        $Body = @($Wrapper.EndBlock.Statements)
        $From = @(0..($Body.Count - 1) | Where-Object { $Body[$_].Extent.Text.StartsWith('$EarlyServiceNamed = ', [System.StringComparison]::Ordinal) })
        $To = @(0..($Body.Count - 1) | Where-Object { $Body[$_] -is [System.Management.Automation.Language.IfStatementAst] -and $Body[$_].Clauses[0].Item1.Extent.Text -ceq '$PSVersionTable.PSVersion.Major -lt 7' })
        $From.Count | Should -Be 1
        $To.Count | Should -Be 1
        $Checks = @($Body[$From[0]..($To[0] - 1)] | ForEach-Object { $_.Extent.Text }) -join "`n"
        $Checks | Should -Match ([regex]::Escape('-Obfuscate with -Service needs -SubscriptionID and -ObfuscationDictionary'))
        $Probe = Join-Path $script:Work ('early-checks-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ps1')
        $Bound = 'Write-Output (''BOUND '' + (ConvertTo-Json -Compress -InputObject ([ordered]@{ Names = @($PSBoundParameters.Keys); TenantID = $TenantID; SubscriptionID = [string]$SubscriptionID; Service = @($Service) })))'
        Set-Content -LiteralPath $Probe -Value ($Wrapper.ParamBlock.Extent.Text + "`n" + $Checks + "`nWrite-Output 'PASSED'`n" + $Bound + "`n") -Encoding utf8
        # A printed command with its placeholders filled in, as the reader runs it, through those checks.
        $Check = {
            param([string]$Arguments)
            $Text = $Arguments.Replace('<tenant id>', '00000000-0000-0000-0000-0000000000aa').Replace('<subscription id>', '12345678-1234-1234-1234-123456789012').Replace('<dictionary file>', 'dictionary.json')
            $Ast = [System.Management.Automation.Language.Parser]::ParseInput(('x ' + $Text), [ref]$null, [ref]$null)
            $Argv = @(@($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] }, $true))[0].CommandElements | Select-Object -Skip 1 | ForEach-Object {
                    if ($_ -is [System.Management.Automation.Language.CommandParameterAst]) { '-' + $_.ParameterName }
                    elseif ($_ -is [System.Management.Automation.Language.ArrayLiteralAst]) { (@($_.Elements | ForEach-Object { $_.Value }) -join ',') }
                    else { [string]$_.Value } })
            $Out = @(& $script:Pwsh -NoProfile -NonInteractive -File $Probe @Argv 2>&1 | ForEach-Object { [string]$_ })
            [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $Out; Bound = @($Out | Where-Object { $_.StartsWith('BOUND ', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Substring(6) | ConvertFrom-Json }) }
        }
        # The probe refuses what the wrapper refuses: a masked -Service command with no dictionary.
        $Refused = & $Check "-TenantID <tenant id> -Service 'AVD' -Resume -Obfuscate"
        $Refused.ExitCode | Should -Be 1
        ($Refused.Text -join "`n") | Should -Match 'needs -SubscriptionID and -ObfuscationDictionary'

        # A plain run with work left (a metrics sign-in skip), as the test above builds it, with -IncludeDisabled
        # and -DeviceLogin, so its commands carry a run setting and a switch. A -Service AVD run's main summary
        # names its collectors; the main summary of a run without -Service is the bundle's own.
        $Skipped = @([pscustomobject]@{ Name = 'Demo Subscription'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'auth' })
        $Copy = Join-Path $script:Work ('plain-run-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $Stamp = (Split-Path -Leaf $script:PlainRun.ZipPath) -replace '^ResourcesReport_(.+)\.zip$', '$1'
        if ($Service.Count -gt 0)
        {
            New-RdaAllSubHtmlSummary -RunOutputDirectory (Join-Path $script:Work 'run') -HtmlFile (Join-Path $Copy 'MainSummary.html') -ReportFolders @("ResourcesReport$Stamp") -Service @('AVD', 'AVDUsers') -MetricsFailedSubs @($Skipped | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Id = $_.Id; Message = $_.Message; ReportFolder = "ResourcesReport$Stamp" } }) *> $null
            (Get-Content -LiteralPath (Join-Path $Copy 'MainSummary.html') -Raw) -replace 'href="ResourcesReport', 'href="HTML' | Set-Content -LiteralPath (Join-Path $Copy 'MainSummary.html') -NoNewline
        }
        $RunSet = Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $true -IncludeNetworkResources $false
        $Settings = Get-RetryCommandSettings -Settings $RunSet -DeviceLogin $true -SubscriptionID $SubscriptionID -Service $Service
        $Given = [ordered]@{ ParallelStreams = 2; IncludeDisabled = [switch]::Present; DeviceLogin = [switch]::Present }
        if ($Service.Count -gt 0) { $Given['Service'] = [string[]]$Service }
        $Lines = Get-RunSummaryLogContent -InvocationParameters $Given -CommandSettings $Settings -WorkLeft -Version '3.2.3' -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00') -Visible 1 -Eligible 1 -Processed 1 -CoverageLines @('1 subscription(s) in this run (1 visible to the tenant), 1 report(s) in this zip.') -ConsumptionRecordCount 7 -MetricsFailedSubs $Skipped
        $Lines | Set-Content -LiteralPath (Join-Path $Copy 'RunSummary.log')
        $Out = Join-Path $script:Work ('out-' + (Split-Path -Leaf $Copy))
        $Run = script:Invoke-Protect -Path $Copy -Out $Out
        $Run.ExitCode | Should -Be 0 -Because ($Run.Text -join ' | ')
        $Masked = @(([string](script:Read-Zip @(Get-ChildItem -LiteralPath $Out -Filter 'AllSubscriptions_*.zip')[0].FullName)['RunSummary.log']) -split "`n" | ForEach-Object { $_.TrimEnd("`r") })
        $Commands = @($Masked | ForEach-Object { [regex]::Match($_, '\./Run-AllSubscriptions\.ps1 (.+?) \(') } | Where-Object { $_.Success } | ForEach-Object { $_.Groups[1].Value })
        # Run stopped part way, Retry only the retry list, Past the retry limit, Start over.
        $Commands.Count | Should -Be 4

        # The unfinished plain run's resume state, under the key and the name the wrapper gives it
        # (Get-ResumeStateScope, Get-ResumeStatePath), with that run's settings.
        $Root = Join-Path $script:Work ('state-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $Root | Out-Null
        $StateScope = Get-ResumeStateScope -Tenant '00000000-0000-0000-0000-0000000000aa' -SubscriptionID $SubscriptionID -Service $Service
        $State = [ordered]@{ TenantID = $StateScope; CompletedSubscriptionIds = @(); FailedAttempts = @([ordered]@{ Id = '12345678-1234-1234-1234-123456789012'; Name = 'Demo Subscription'; Attempts = 1; LastFailedAt = '2026-11-13T09:00:00Z'; Reason = 'Metrics incomplete: auth' }) }
        $Record = New-ResumeRunInfo -StartedAt ([datetime]::UtcNow.AddHours(-1)) -Settings $RunSet -Window (Get-ConsumptionWindow)
        foreach ($Key in @($Record.Keys)) { $State[$Key] = $Record[$Key] }
        ConvertTo-Json -InputObject $State -Depth 5 | Set-Content -LiteralPath (Get-ResumeStatePath -InventoryRoot $Root -Tenant $StateScope)
        # How the wrapper starts from that state with the parameters bound for a command (Get-RunStartView, with the
        # settings, key and switches the wrapper takes from them).
        $Start = {
            param($Parsed)
            $On = { param([string]$Name) @($Parsed.Names) -contains $Name }
            $Scope = Get-ResumeStateScope -Tenant ([string]$Parsed.TenantID) -SubscriptionID $(if (& $On 'SubscriptionID') { [string]$Parsed.SubscriptionID } else { '' }) -Service @($Parsed.Service)
            $Set = Get-RunDataSettings -Obfuscate (& $On 'Obfuscate') -SkipMetrics (& $On 'SkipMetrics') -SkipConsumption (& $On 'SkipConsumption') -IncludeDisabled (& $On 'IncludeDisabled') -IncludeNetworkResources (& $On 'IncludeNetworkResources')
            (Get-RunStartView -InventoryRoot $Root -ResumeStateFile (Get-ResumeStatePath -InventoryRoot $Root -Tenant $Scope) -Key $Scope -Resume (& $On 'Resume') -ResumeFailedOnly (& $On 'ResumeFailedOnly') -Fresh (& $On 'Fresh') -Settings $Set -OneSubscription:(& $On 'SubscriptionID')).RunStart
        }
        foreach ($Command in $Commands)
        {
            $R = & $Check $Command
            $R.ExitCode | Should -Be 0 -Because ($Command + ': ' + ($R.Text -join ' | '))
            $R.Text | Should -Contain 'PASSED'
            $R.Bound.Count | Should -Be 1
            # The plain run's settings, so the command continues that run (a run with other settings stops), and
            # -Fresh starts a new one.
            $Go = & $Start $R.Bound[0]
            $Want = if (@($R.Bound[0].Names) -contains 'Fresh') { 'New fresh' } else { 'Continue continue' }
            ('{0} {1}' -f $Go.Mode, $Go.Reason) | Should -Be $Want -Because ($Command + ': ' + (@($Go.Lines | ForEach-Object { $_.Text }) -join ' | '))
            $Command | Should -Not -Match '-Obfuscate'
        }
        # The same check stops a command of that run with -Obfuscate: the resume state holds it off.
        $Masking = & $Check $Commands[0]
        $Masking.Bound[0].Names = @($Masking.Bound[0].Names) + 'Obfuscate'
        $Stop = & $Start $Masking.Bound[0]
        ('{0} {1} {2}' -f $Stop.Mode, $Stop.Reason, $Stop.ExitCode) | Should -Be 'Stop settings-differ 1'
        $Sub = if ($SubscriptionID) { ' -SubscriptionID <subscription id>' } else { '' }
        $Svc = if ($Service.Count -gt 0) { " -Service 'AVD'" } else { '' }
        $Commands[0] | Should -BeExactly ("-TenantID <tenant id>$Sub$Svc -Resume -IncludeDisabled -DeviceLogin")
        $Masked | Should -Contain '  Settings: a run that continues this one must use the settings of the unfinished run (-IncludeDisabled); the commands above carry them. To change them, start over with -Fresh.'
        $Masked | Should -Contain '  Masked after the run: this run did not use -Obfuscate, and the commands above continue it as it ran. When it is complete, mask its consolidated zip again: ./Protect-RdaReport.ps1 -Path <AllSubscriptions_ResourcesReport_*.zip>'
        ($Masked -join "`n") | Should -Not -Match '12345678-1234-1234-1234-123456789012|Demo Subscription'
        # The offline mask's guide says so.
        $Doc = (Get-Content -LiteralPath (Join-Path $script:RepoRoot 'docs/offline-obfuscate.md') -Raw) -replace '\s+', ' '
        $Doc.Contains('The `Which flag to use` guide in the masked `RunSummary.log` keeps the plain run''s own commands, without `-Obfuscate`, so they continue that run', [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'refuses a plain -Service bundle whose run summary names a collector this code does not have' {
        $Copy = Join-Path $script:Work ('service-x-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        # As the run writes it: the guide's commands carry the same -Service.
        $Settings = Get-RetryCommandSettings -Settings (Get-RunDataSettings -Obfuscate $false -SkipMetrics $false -SkipConsumption $false -IncludeDisabled $false -IncludeNetworkResources $false) -DeviceLogin $false -Service @('Avdx')
        $Lines = Get-RunSummaryLogContent -InvocationParameters ([ordered]@{ ParallelStreams = 2; Service = [string[]]@('Avdx') }) -CommandSettings $Settings -WorkLeft -Version '3.2.3' -StartTime ([datetime]'2026-11-13 08:00:00') -EndTime ([datetime]'2026-11-13 09:00:00') -Visible 1 -Eligible 1 -Processed 1 -CoverageLines @('1 subscription(s) in this run (1 visible to the tenant), 1 report(s) in this zip.') -ConsumptionRecordCount 7 -MetricsFailedSubs @([pscustomobject]@{ Name = 'Demo Subscription'; Id = '12345678-1234-1234-1234-123456789012'; Message = 'auth' })
        $Lines | Set-Content -LiteralPath (Join-Path $Copy 'RunSummary.log')
        $Out = Join-Path $script:Work ('out-' + (Split-Path -Leaf $Copy))
        $Run = script:Invoke-Protect -Path $Copy -Out $Out
        $Run.ExitCode | Should -Not -Be 0
        ($Run.Text -join "`n") | Should -Match 'RunSummary.log names a -Service collector this code does not have'
        @(Get-ChildItem -LiteralPath $Out -Recurse -File -Force -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It 'refuses an output folder that links into the report folder it masks (exit 2)' {
        $Link = Join-Path $script:Work 'out-link'
        New-Item -ItemType Directory -Path (Join-Path $script:Bundle 'inside') | Out-Null
        try
        {
            # A junction on Windows (no admin right needed), a symbolic link elsewhere.
            New-Item -ItemType $(if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }) -Path $Link -Target (Join-Path $script:Bundle 'inside') | Out-Null
            $R = script:Invoke-Protect -Path $script:Bundle -Out $Link
            $R.ExitCode | Should -Be 2
            ($R.Text -join "`n") | Should -Match 'inside -Path'
            @(Get-ChildItem -LiteralPath (Join-Path $script:Bundle 'inside') -Force).Count | Should -Be 0
            # A link to itself, past the hop limit: refused as a bad argument.
            $Loop = Join-Path $script:Work 'loop'
            if (-not $IsWindows)
            {
                New-Item -ItemType SymbolicLink -Path $Loop -Target $Loop | Out-Null
                $R = script:Invoke-Protect -Path $script:Bundle -Out (Join-Path $Loop 'out')
                $R.ExitCode | Should -Be 2
                ($R.Text -join "`n") | Should -Match 'too many links'
                Remove-Item -LiteralPath $Loop -Force
            }
        }
        finally
        {
            Remove-Item -LiteralPath $Link -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath (Join-Path $script:Bundle 'inside') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses an output folder inside the report folder it masks (exit 2)' {
        $R = script:Invoke-Protect -Path $script:Bundle -Out (Join-Path $script:Bundle 'masked')
        $R.ExitCode | Should -Be 2
        ($R.Text -join "`n") | Should -Match 'inside -Path'
        Test-Path -LiteralPath (Join-Path $script:Bundle 'masked') | Should -BeFalse
    }

    It 'masks an unzipped consolidated zip the same way' {
        $Out = Join-Path $script:Work 'out-folder'
        $R = script:Invoke-Protect -Path $script:Bundle -Out $Out
        $R.ExitCode | Should -Be 0
        @(Get-ChildItem -LiteralPath $Out -Filter 'AllSubscriptions_ResourcesReport_*.zip' -File).Count | Should -Be 1
    }

    It 'refuses a bundle file or report zip named in another case, and renames a consolidated zip named so' {
        foreach ($Pair in @(@('RunSummary.log', 'runsummary.log'), @('MainSummary.html', 'mainsummary.html')))
        {
            $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
            Rename-Item -LiteralPath (Join-Path $Copy $Pair[0]) -NewName $Pair[1]
            $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            $R = script:Invoke-Protect -Path $Copy -Out $Out
            $R.ExitCode | Should -Be 1 -Because $Pair[1]
            ($R.Text -join "`n") | Should -Match 'does not know how to mask'
        }
        $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $Inner = @(Get-ChildItem -LiteralPath $Copy -Filter 'ResourcesReport_*.zip')[0]
        Rename-Item -LiteralPath $Inner.FullName -NewName ('r' + $Inner.Name.Substring(1))
        $R = script:Invoke-Protect -Path $Copy -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
        $R.ExitCode | Should -Be 1 -Because 'a report zip named resourcesreport_'
        # A consolidated zip named in another case is renamed as a run names one.
        $Lower = Join-Path $script:Work 'allsubscriptions_resourcesreport_2026-11-13_08-00-00.zip'
        Copy-Item -LiteralPath $script:Outer -Destination $Lower
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        (script:Invoke-Protect -Path $Lower -Out $Out).ExitCode | Should -Be 0
        @(Get-ChildItem -LiteralPath $Out -File | ForEach-Object { $_.Name }) | Should -Not -Contain 'allsubscriptions_resourcesreport_2026-11-13_08-00-00.zip'
        @(Get-ChildItem -LiteralPath $Out -File | Where-Object { $_.Name -cmatch '^AllSubscriptions_ResourcesReport_' }).Count | Should -Be 1
    }

    It 'keeps the collecting host''s environment on the main summary, and refuses one holding a GUID' {
        foreach ($Os in 'Darwin 23.1.0 Darwin Kernel Version 23.1.0: Mon Oct  9 21:27:24 PDT 2023; root:xnu-10002.41.9~6/RELEASE_ARM64_T6000', 'Linux 6.5.0-1025-azure #26~22.04.1-Ubuntu SMP Thu Jul 11 22:33:04 UTC 2024')
        {
            $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
            $Main = Join-Path $Copy 'MainSummary.html'
            (Get-Content -LiteralPath $Main -Raw) -replace '<body>', ('<body><div><b>Environment:</b> {0}</div>' -f [System.Net.WebUtility]::HtmlEncode($Os)) | Set-Content -LiteralPath $Main -NoNewline
            $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            $R = script:Invoke-Protect -Path $Copy -Out $Out
            $R.ExitCode | Should -Be 0 -Because ($R.Text -join ' | ')
            (script:Read-Zip @(Get-ChildItem -LiteralPath $Out -Filter 'AllSubscriptions_*.zip')[0].FullName)['MainSummary.html'] | Should -Match ([regex]::Escape(('<b>Environment:</b> {0}' -f [System.Net.WebUtility]::HtmlEncode($Os))))
        }
        $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $Main = Join-Path $Copy 'MainSummary.html'
        (Get-Content -LiteralPath $Main -Raw) -replace '<body>', '<body><div><b>Environment:</b> Linux 12345678-1234-1234-1234-123456789012</div>' | Set-Content -LiteralPath $Main -NoNewline
        $R = script:Invoke-Protect -Path $Copy -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match 'not an OS name'
        # Two lines are not one OS string.
        $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $script:Bundle -Destination $Copy -Recurse
        $Main = Join-Path $Copy 'MainSummary.html'
        (Get-Content -LiteralPath $Main -Raw) -replace '<body>', ('<body><div><b>Environment:</b> Linux 6' + "`n" + '</div>') | Set-Content -LiteralPath $Main -NoNewline
        $R = script:Invoke-Protect -Path $Copy -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match 'not an OS name'
    }

    It 'refuses a page in the consolidated zip that is not a report''s own page' {
        $Extra = Join-Path $script:Work 'extra-page'
        Copy-Item -LiteralPath $script:Bundle -Destination $Extra -Recurse
        $Html = @(Get-ChildItem -LiteralPath $Extra -Recurse -Filter 'ResourcesReport_*.html')[0]
        New-Item -ItemType Directory -Path (Join-Path $Extra 'HTMLother') | Out-Null
        Copy-Item -LiteralPath $Html.FullName -Destination (Join-Path $Extra 'HTMLother/notes.html')
        $Out = Join-Path $script:Work 'out-extra-page'
        $R = script:Invoke-Protect -Path $Extra -Out $Out
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match 'does not know how to mask'
        Test-Path -LiteralPath $Out | Should -BeFalse
    }

    It 'refuses a cut-off run summary' {
        $Cut = Join-Path $script:Work 'cut-bundle'
        Copy-Item -LiteralPath $script:Bundle -Destination $Cut -Recurse
        (Get-Content -LiteralPath (Join-Path $Cut 'RunSummary.log'))[0..12] | Set-Content -LiteralPath (Join-Path $Cut 'RunSummary.log')
        $Out = Join-Path $script:Work 'out-cut'
        $R = script:Invoke-Protect -Path $Cut -Out $Out
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match 'RunSummary.log is cut off'
        Test-Path -LiteralPath $Out | Should -BeFalse
    }

    It 'takes the subscription of a report with no record from its page, so its token gets the prefix the run gives it' {
        # A subscription with only resources no collector reports: no inventory or metric record, usage rows only.
        $Dir = Join-Path $script:Work 'empty'
        New-Item -ItemType Directory -Path $Dir | Out-Null
        $Stamp = '20261113080000000abcd'
        $Sub = '22222222-2222-2222-2222-222222222222'
        '{"VirtualMachines":[],"Version":"3.2.3"}' | Set-Content -LiteralPath (Join-Path $Dir "Inventory_ResourcesReport_$Stamp.json") -NoNewline
        '{"Metrics":[]}' | Set-Content -LiteralPath (Join-Path $Dir "Metrics_ResourcesReport_$Stamp.json") -NoNewline
        '<html><body><b>Subscription:</b> Team Dev Sandbox<br><div><b>Setup and resource discovery:</b> 4 Seconds</div><script></script></body></html>' | Set-Content -LiteralPath (Join-Path $Dir "ResourcesReport_$Stamp.html")
        $Uri = "/subscriptions/$Sub/resourcegroups/rg-net-01/providers/microsoft.network/virtualnetworks/vnet-hub-01"
        $Instance = [pscustomobject]@{ 'Microsoft.Resources' = [pscustomobject]@{ ResourceUri = $Uri; Location = 'eastus'; additionalInfo = [pscustomobject][ordered]@{ ConsumptionMeter = ''; ImageType = ''; AHB = ''; vCores = 0; VCPUs = 0; ServiceType = ''; ResourceCategory = ''; Edition = ''; LicenseType = ''; HostLicenseType = ''; OS = ''; IsVM = ''; NumberOfCores = 0; NumberOfLogicalProcessors = 0; SLO = ''; ServerSku = ''; ServerEdition = ''; IsHAEnabled = '' } } } | ConvertTo-Json -Compress -Depth 5
        [pscustomobject][ordered]@{ InstanceData = $Instance; MeterCategory = 'Virtual Network'; MeterId = '33333333-3333-3333-3333-333333333333'; MeterName = 'Peering'; MeterRegion = 'US East'; MeterSubCategory = ''; Quantity = '1'; Unit = '1 GB'; UsageStartTime = '11/1/2026 12:00:00 AM'; UsageEndTime = '11/2/2026 12:00:00 AM'; ResourceId = $Uri; ResourceLocation = 'eastus'; ConsumptionMeter = ''; ReservationId = ''; ReservationOrderId = ''; Tags = $null; DeploymentSku = $null } | Export-Csv -LiteralPath (Join-Path $Dir "Consumption_ResourcesReport_$Stamp.csv") -NoTypeInformation -Encoding utf8
        $Zip = Join-Path $script:Work "ResourcesReport_$Stamp.zip"
        Compress-Archive -Path (Join-Path $Dir '*') -DestinationPath $Zip
        $Out = Join-Path $script:Work 'out-empty'
        $R = script:Invoke-Protect -Path $Zip -Out $Out
        $R.ExitCode | Should -Be 0
        $Dict = Read-RdaJsonFile -Path @(Get-ChildItem -LiteralPath $Out -Recurse -Filter 'ObfuscationDictionary_*.json')[0].FullName
        @($Dict.SubscriptionNameMap.Keys).Count | Should -Be 1
        $Token = @($Dict.SubscriptionNameMap.Keys)[0]
        $Dict.SubscriptionNameMap[$Token] | Should -Be 'Team Dev Sandbox'
        $Token | Should -Match '^nonprod_' -Because 'the run takes the prefix from the subscription''s name, which holds dev'
        $Csv = @(Import-Csv -LiteralPath @(Get-ChildItem -LiteralPath $Out -Recurse -Filter 'Consumption_*.csv')[0].FullName)
        $Csv[0].ResourceId | Should -Match ('^/subscriptions/{0}/' -f [regex]::Escape($Token))
    }
}

Describe 'Protect-RdaReport.ps1 masks what a plain report holds only in part as a run does' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        $script:PlainRun = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectPart_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        # A copy of the plain report with members changed: name pattern -> change of its text.
        $script:Change = {
            param([hashtable]$Changes)
            $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
            Copy-Item -LiteralPath $script:PlainRun.ZipPath -Destination $Copy
            $Archive = [System.IO.Compression.ZipFile]::Open($Copy, 'Update')
            try
            {
                foreach ($Like in $Changes.Keys)
                {
                    $Entry = @($Archive.Entries | Where-Object { $_.Name -like $Like })[0]
                    $R = [IO.StreamReader]::new($Entry.Open()); $Text = $R.ReadToEnd(); $R.Dispose()
                    $Name = $Entry.FullName; $Entry.Delete()
                    $E = $Archive.CreateEntry($Name); $W = [IO.StreamWriter]::new($E.Open()); $W.Write((& $Changes[$Like] $Text)); $W.Dispose()
                }
            }
            finally { $Archive.Dispose() }
            $Copy
        }
        $script:Masked = {
            param([string]$Zip)
            $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            $R = script:Invoke-Protect -Path $Zip -Out $Out
            $R.ExitCode | Should -Be 0 -Because ($R.Text -join ' | ')
            $Folder = @(Get-ChildItem -LiteralPath $Out -Directory)[0].FullName
            [pscustomobject]@{
                Members = script:Read-Zip @(Get-ChildItem -LiteralPath $Folder -Filter 'ResourcesReport_*.zip')[0].FullName
                Dict    = Read-RdaJsonFile -Path @(Get-ChildItem -LiteralPath $Folder -Filter 'ObfuscationDictionary_*.json')[0].FullName
            }
        }
        # The text of a report's metrics member. The report of these tests holds one.
        $script:MetricsText = {
            param($Members)
            $Key = @($Members.Keys | Where-Object { $_ -like 'Metrics_*' })
            $Key.Count | Should -Be 1 -Because 'the report holds one metrics member'
            $Members[$Key[0]]
        }
        # Each masked metric record against the plain one, in order: the id maps back with
        # the dictionary, the name, group and subscription are the masked id's own segments,
        # and every other field is the plain one, value for value (JSON text with sorted keys).
        $script:AssertMaskedMetric = {
            param([string]$PlainZip, $M)
            $PlainMembers = script:Read-Zip $PlainZip
            $In = @((ConvertFrom-RdaJsonText -Text (& $script:MetricsText $PlainMembers))['Metrics'])
            $Out = @((ConvertFrom-RdaJsonText -Text (& $script:MetricsText $M.Members))['Metrics'])
            $In.Count | Should -BeGreaterThan 0 -Because 'the plain report holds metric records to compare'
            $Out.Count | Should -Be $In.Count
            for ($i = 0; $i -lt $In.Count; $i++)
            {
                $P = $In[$i]; $O = $Out[$i]
                $M.Dict.ResourceIdMap[$O['ID']] | Should -BeExactly $P['ID'] -Because "record $i's masked id maps back to its plain id"
                $Parts = $O['ID'].Split('/')
                $O['Name'] | Should -BeExactly $Parts[-1]
                $O['ResourceGroup'] | Should -BeExactly $Parts[4]
                $O['Subscription'] | Should -BeExactly $Parts[2]
                $Keep = $P.Clone(); $Back = $O.Clone()
                foreach ($K in 'ID', 'Name', 'ResourceGroup', 'Subscription') { $Keep.Remove($K); $Back.Remove($K) }
                (script:ConvertTo-SortedJson $Back) | Should -BeExactly (script:ConvertTo-SortedJson $Keep) -Because "record $i keeps every other field as written"
            }
            return , $Out
        }
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainRun
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'keeps the partly collected banner of the plain page on the masked page, never as missing' {
        $Banner = '<div class="coverage-banner"><span class="coverage-icon">&#9888;</span><div><b>Partly collected:</b> 1 collector(s) could not read all of their rows after their retries (throttling, a timeout, a server error or a partial answer): <code>AVDUsers</code>. The rows they read are in the inventory file of this report (Inventory_*.json); collect the subscription again for the rest.</div></div>'
        $M = & $script:Masked (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<body>', ('<body>' + $Banner) }.GetNewClosure() })
        $Page = $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]]
        @(Get-RdaPagePartialCollector -Html $Page) | Should -Be @('AVDUsers')
        @(Get-RdaPageFailedCollector -Html $Page).Count | Should -Be 0
        $Page | Should -Not -MatchExactly 'MISSING'
    }

    # A run writes a null MetricSeries on a call that failed (Extension/Metrics.ps1,
    # MetricError true). The offline mask passes it through as written, null kept.
    It 'passes a metric record of a failed call (MetricError true, MetricSeries null) through as a run writes it, with only its id and names masked' {
        $Zip = & $script:Change @{ 'Metrics_*.json' = {
                param($T)
                $Mx = ConvertFrom-RdaJsonText -Text $T
                if (@($Mx['Metrics']).Count -lt 2) { throw 'the plain metrics file has fewer than two records' }
                # As Add-MetricRecord's catch writes a failed call.
                $R = $Mx['Metrics'][0]
                $R['MetricError'] = $true; $R['MetricSeries'] = $null
                foreach ($K in 'MetricPercentile', 'MetricValue', 'MetricCount', 'MetricTotalCount') { $R[$K] = 0 }
                ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress
            }
        }
        $M = & $script:Masked $Zip
        (& $script:MetricsText $M.Members) | Should -Match '"MetricSeries":null' -Because 'the null is kept as written'
        $Out = & $script:AssertMaskedMetric $Zip $M
        $Out[0].ContainsKey('MetricSeries') | Should -BeTrue
        $null -eq $Out[0]['MetricSeries'] | Should -BeTrue
        $Out[0]['MetricError'] | Should -BeTrue
    }

    # The record of a call that failed, made by the run's own writer: Add-MetricRecord, read from the text a run
    # defines it with (the one string of Extension/Metrics.ps1 that holds the function), is given a request that
    # did not succeed.
    It 'masks the record the run''s own writer makes for a call that failed: MetricError true, the four numbers 0, the series null' {
        $MetricsAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Extension/Metrics.ps1'), [ref]$null, [ref]$null)
        $Source = @($MetricsAst.FindAll({ param($Node) $Node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [regex]::IsMatch($Node.Value, '^\s*function\s+(?:\w+:)?Add-MetricRecord(?![\w.-])', 'IgnoreCase, Multiline, CultureInvariant') }, $true))
        $Source.Count | Should -Be 1 -Because 'Extension/Metrics.ps1 holds the text of the record writer once'
        . ([scriptblock]::Create($Source[0].Value))
        $Plain = script:Read-Zip $script:PlainRun.ZipPath
        $First = @((ConvertFrom-RdaJsonText -Text (& $script:MetricsText $Plain))['Metrics'])[0]
        $Def = [pscustomobject]@{ Id = $First['ID']; SubName = $First['Subscription']; ResourceGroup = $First['ResourceGroup']; Name = $First['Name']; Location = $First['Location']; Service = $First['Service']; MetricName = $First['Metric']; Aggregation = $First['MetricAggregate']; Interval = $First['MetricTimeGrain']; Measure = $First['MetricMeasure']; Series = 'true'; MetricIndex = 0 }
        # The writer adds its record to $MetricBag and its diagnostics line to $DiagBag.
        $DiagBag = [System.Collections.Generic.List[object]]@()
        $null = $DiagBag
        $MetricBag = [System.Collections.Generic.List[object]]@()
        Add-MetricRecord -Def $Def -Request ([pscustomobject]@{ Succeeded = $false; Outcome = 'Error'; ErrorMessage = 'the metric call failed'; Attempts = 1; NotFound = $false; Query = $null }) -MetricQuery $null
        $MetricBag.Count | Should -Be 1
        $script:WriterRecord = $MetricBag[0]
        $script:WriterRecord['MetricError'] | Should -BeTrue
        $script:WriterRecord.ContainsKey('MetricSeries') | Should -BeTrue
        $null -eq $script:WriterRecord['MetricSeries'] | Should -BeTrue -Because 'the writer gives a call that failed a null series'
        foreach ($K in 'MetricPercentile', 'MetricValue', 'MetricCount', 'MetricTotalCount') { $script:WriterRecord[$K] | Should -Be 0 -Because $K }
        # The writer's record takes the place of the first record of the plain metrics file.
        $Zip = & $script:Change @{ 'Metrics_*.json' = {
                param($T)
                $Mx = ConvertFrom-RdaJsonText -Text $T
                $Mx['Metrics'][0] = $script:WriterRecord
                ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress
            }
        }
        $M = & $script:Masked $Zip
        $Out = & $script:AssertMaskedMetric $Zip $M
        $Out[0].ContainsKey('MetricSeries') | Should -BeTrue
        $null -eq $Out[0]['MetricSeries'] | Should -BeTrue
        $Out[0]['MetricError'] | Should -BeTrue
    }

    # Mask then reveal a report that holds a failed record. Reveal gives that record back as the plain zip holds it.
    # Every other record and file equals the same report with no failed record, masked and revealed the same way.
    It 'reveals a masked failed metric record as the plain zip holds it, and changes no other record or file' {
        $Zip = & $script:Change @{ 'Metrics_*.json' = {
                param($T)
                $Mx = ConvertFrom-RdaJsonText -Text $T
                if (@($Mx['Metrics']).Count -lt 2) { throw 'the plain metrics file has fewer than two records' }
                $R = $Mx['Metrics'][0]
                $R['MetricError'] = $true; $R['MetricSeries'] = $null
                foreach ($K in 'MetricPercentile', 'MetricValue', 'MetricCount', 'MetricTotalCount') { $R[$K] = 0 }
                ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics']) }) -Depth 10 -Compress
            }
        }
        $Reveal = {
            param([string]$Path)
            $MaskedOut = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            $R = script:Invoke-Protect -Path $Path -Out $MaskedOut
            $R.ExitCode | Should -Be 0 -Because ($R.Text -join ' | ')
            $Folder = @(Get-ChildItem -LiteralPath $MaskedOut -Directory)[0].FullName
            $MZip = @(Get-ChildItem -LiteralPath $Folder -Filter 'ResourcesReport_*.zip')[0].FullName
            $DZip = @(Get-ChildItem -LiteralPath $Folder -Filter 'ObfuscationDictionary_*.json')[0].FullName
            $Out = Join-Path $MaskedOut 'revealed.zip'
            & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InputZip $MZip -DictionaryPath $DZip -All -OutputZip $Out *> $null
            $LASTEXITCODE | Should -Be 0 -Because 'Reveal ends with exit code 0'
            Test-Path -LiteralPath $Out | Should -BeTrue -Because 'Reveal wrote its zip'
            $Out
        }
        # Both masking runs lie between these two instants. The first is cut to its second, as a clock line is.
        $Start = [datetimeoffset]::UtcNow
        $Start = $Start.AddTicks(0 - ($Start.Ticks % [timespan]::TicksPerSecond))
        $WithFailed = & $Reveal $Zip
        $NoFailed = & $Reveal $script:PlainRun.ZipPath
        $End = [datetimeoffset]::UtcNow
        $A = script:Read-Zip $WithFailed
        $B = script:Read-Zip $NoFailed
        $P = script:Read-Zip $Zip
        $Names = @($P.Keys | Sort-Object)
        @($A.Keys | Sort-Object) | Should -BeExactly $Names -Because 'the zip revealed from the report with the failed record holds the members of the plain zip'
        @($B.Keys | Sort-Object) | Should -BeExactly $Names -Because 'the zip revealed from the report with no failed record holds the members of the plain zip'
        $RevM = @((ConvertFrom-RdaJsonText -Text (& $script:MetricsText $A))['Metrics'])
        $RevB = @((ConvertFrom-RdaJsonText -Text (& $script:MetricsText $B))['Metrics'])
        $PlainM = @((ConvertFrom-RdaJsonText -Text (& $script:MetricsText $P))['Metrics'])
        $PlainM.Count | Should -BeGreaterOrEqual 2
        $RevM.Count | Should -Be $PlainM.Count
        for ($i = 0; $i -lt $PlainM.Count; $i++)
        {
            (script:ConvertTo-SortedJson $RevM[$i]) | Should -BeExactly (script:ConvertTo-SortedJson $PlainM[$i]) -Because "record $i comes back as the plain zip holds it"
        }
        $null -eq $RevM[0]['MetricSeries'] | Should -BeTrue
        $RevM[0]['MetricError'] | Should -BeTrue
        for ($i = 1; $i -lt $PlainM.Count; $i++)
        {
            (script:ConvertTo-SortedJson $RevM[$i]) | Should -BeExactly (script:ConvertTo-SortedJson $RevB[$i]) -Because "record $i is not changed by a failed record"
        }
        # Two maskings of one report may differ in these places, each written by the masking run itself:
        #  - the text of the page's clock line, <div><b>Generated:</b> date time offset</div> (Extension/Summary.ps1,
        #    $Generated), and of the diagnostics log's clock line, Generated (UTC) : date and time;
        #  - the text of the page's own render-time line, a stopwatch of the masking run (Extension/Summary.ps1,
        #    $RenderBlock);
        #  - the page's cell that holds one tag alone: the page prints one object as @{Name=...; Value=...}
        #    (Extension/Summary.ps1, a cell value that is not a list), its two fields in the order of the masking
        #    process's hash table;
        #  - the order of the keys in a JSON member (the inventory and the metrics).
        # Each side holds exactly one line of each of three forms, matched whole and case for case: the page its clock
        # line and its render-time line, the log its clock line. The text of such a line is not compared.
        # Its place is: it stands at the same line number on both sides, the line after it is the line after it in the
        # plain zip, and as many lines follow it as in the plain zip. The date and time of a clock line lie between
        # this test's start and its end, to the second.
        # On the page a cell written @{Value=...; Name=...} is read as @{Name=...; Value=...}. A JSON member is
        # compared parsed, its keys in name order. Every other line of the page and the log, and every line of the
        # consumption file, is compared as written, but for its line end: a member is split into lines at CRLF or LF.
        $PageClock = '^<div><b>Generated:</b> (\d{4}-\d{2}-\d{2} \d{2}\D\d{2}\D\d{2} [+-]\d{2}\D\d{2})</div>\z'
        $PageRender = '^<div><b>Report generation \(HTML\):</b> (?:\d+ Seconds|\d+(?:\D\d{1,2})? Minutes)</div>\z'
        $LogClock = '^Generated \(UTC\) : (\d{4}-\d{2}-\d{2}T\d{2}\D\d{2}\D\d{2}Z)\z'
        # The format each clock line is written with (Extension/Summary.ps1, $Generated; the log's writer).
        $ClockFormat = @{ $PageClock = 'yyyy-MM-dd HH:mm:ss zzz'; $LogClock = 'yyyy-MM-ddTHH:mm:ssZ' }
        $LineOf = { param([string[]]$In, [string]$Form) for ($LineNo = 0; $LineNo -lt $In.Count; $LineNo++) { if ($In[$LineNo] -cmatch $Form) { $LineNo } } }
        $Norm = {
            param([string]$Name, [string]$Text)
            $Lines = @($Text -split "`r?`n")
            $Plain = @($P[$Name] -split "`r?`n")
            $Forms = @(if ($Name -like '*.html') { $PageClock; $PageRender } elseif ($Name -like '*.log') { $LogClock })
            foreach ($Form in $Forms)
            {
                $At = @(& $LineOf $Lines $Form)
                $At.Count | Should -Be 1 -Because "$Name holds one line of the form $Form"
                $PlainAt = @(& $LineOf $Plain $Form)
                $PlainAt.Count | Should -Be 1 -Because "$Name of the plain zip holds one line of the form $Form"
                $Lines[$At[0] + 1] | Should -BeExactly $Plain[$PlainAt[0] + 1] -Because "in $Name the line after the line of the form $Form is the line after it in the plain zip"
                ($Lines.Count - $At[0]) | Should -Be ($Plain.Count - $PlainAt[0]) -Because "in $Name as many lines follow the line of the form $Form as in the plain zip"
                if ($ClockFormat.ContainsKey($Form))
                {
                    $null = $Lines[$At[0]] -cmatch $Form
                    $When = [datetimeoffset]::ParseExact($Matches[1], $ClockFormat[$Form], $null, [System.Globalization.DateTimeStyles]::AssumeUniversal)
                    ($When -ge $Start -and $When -le $End) | Should -BeTrue -Because "the clock line of $Name, $($Matches[1]), lies between the start and the end of the test"
                }
                # The line's text is not compared; its line number is.
                $Lines[$At[0]] = $Form
            }
            $Kept = $Lines -join "`n"
            if ($Name -like '*.html') { $Kept = [regex]::Replace($Kept, '@\{Value=([^{}]*); Name=([^;{}]*)\}', '@{Name=$2; Value=$1}') }
            $Kept
        }
        foreach ($N in @($Names | Where-Object { $_ -notlike 'Metrics_*' }))
        {
            if ($N -like '*.json') { (script:ConvertTo-SortedJson (ConvertFrom-RdaJsonText -Text $A[$N])) | Should -BeExactly (script:ConvertTo-SortedJson (ConvertFrom-RdaJsonText -Text $B[$N])) -Because "$N is not changed by a failed metric record" }
            else { (& $Norm $N $A[$N]) | Should -BeExactly (& $Norm $N $B[$N]) -Because "$N is not changed by a failed metric record" }
        }
    }

    It 'masks the metric records of a report whose records are all good: only ids and names change' {
        $M = & $script:Masked $script:PlainRun.ZipPath
        $Out = & $script:AssertMaskedMetric $script:PlainRun.ZipPath $M
        @($Out | Where-Object { $null -eq $_['MetricSeries'] }).Count | Should -Be 0 -Because 'no good record has a null series'
    }

    It 'gives a metric record of a resource no inventory row holds the group token of its own id' {
        $Extra = '/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-extra-01/providers/microsoft.storage/storageaccounts/stextra01'
        $Zip = & $script:Change @{ 'Metrics_*.json' = { param($T) $T -replace '^\{"Metrics":\[', ('{{"Metrics":[{{"ID":"{0}","Subscription":"Demo Subscription","ResourceGroup":"rg-extra-01","Name":"stextra01","Location":"eastus","Service":"Storage","Metric":"UsedCapacity","MetricAggregate":"Average","MetricTimeGrain":"01:00:00","MetricMeasure":"Average","MetricPercentile":0,"MetricValue":0,"MetricCount":0,"MetricTotalCount":0,"MetricSeries":0,"MetricError":false}},' -f $Extra) } }
        $M = & $script:Masked $Zip
        $Records = (ConvertFrom-RdaJsonText -Text $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Metrics_*' })[0]])['Metrics']
        $Rec = @($Records | Where-Object { $M.Dict.ResourceIdMap[$_['ID']] -eq $Extra })
        $Rec.Count | Should -Be 1
        $Rec[0]['ResourceGroup'] | Should -Be ($Rec[0]['ID'].Split('/')[4]) -Because 'the record joins by name, group and subscription when ids do not match'
        $M.Dict.ResourceGroupMap[$Rec[0]['ResourceGroup']] | Should -Match '/resourcegroups/rg-extra-01(/|$)'
        $Rec[0]['Name'] | Should -Be ($Rec[0]['ID'].Split('/')[-1])
    }

    It 'labels the page of a report over several subscriptions with their count, as the run does' {
        $M = & $script:Masked (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<b>Subscription:</b> [^<]+', '<b>Subscription:</b> 2 subscriptions (consolidated)' } })
        $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match '2 subscriptions \(consolidated\)'
    }

    It 'masks a report whose bill has rows of the Defender plans VirtualMachines and StorageAccounts beside a VM and a storage account, with the ids <Case>' -ForEach @(
        @{ Case = 'as Azure writes them'; Type = 'providers/Microsoft.Security/pricings'; Plans = @('VirtualMachines', 'StorageAccounts') }
        @{ Case = 'in lower case'; Type = 'providers/microsoft.security/pricings'; Plans = @('virtualmachines', 'storageaccounts') }
        @{ Case = 'in upper case'; Type = 'providers/MICROSOFT.SECURITY/PRICINGS'; Plans = @('VIRTUALMACHINES', 'STORAGEACCOUNTS') }
    ) {
        $Sub = '12345678-1234-1234-1234-123456789012'
        $PlanIds = @($Plans | ForEach-Object { "/subscriptions/$Sub/$Type/$_" })
        # Each plan row is the VM's usage row with the plan's id in both places the row holds its id.
        $AddRows = {
            param($T)
            $Lines = @($T.TrimEnd() -split "`r?`n")
            $OfVm = @($Lines | Where-Object { $_ -match '(?i)/virtualmachines/vm-demo"' })[0]
            $New = @($PlanIds | ForEach-Object { [regex]::Replace($OfVm, '(?i)/subscriptions/[^"]+/virtualmachines/vm-demo(?=")', $_) })
            (($Lines + $New) -join "`r`n") + "`r`n"
        }.GetNewClosure()
        $Zip = & $script:Change @{ 'Consumption_*.csv' = $AddRows }
        $PlainRows = @((script:Read-Zip $Zip).GetEnumerator() | Where-Object { $_.Key -like 'Consumption_*' } | ForEach-Object { $_.Value | ConvertFrom-Csv })
        @($PlainRows | Select-Object -Last 2 | ForEach-Object { $_.ResourceId }) | Should -BeExactly $PlanIds -Because 'the plain bill holds the two plan rows'
        $M = & $script:Masked $Zip
        $Text = $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Consumption_*' })[0]]
        $Rows = @($Text | ConvertFrom-Csv | Select-Object -Last 2)
        $Token = (Get-RdaTokenPattern).TrimStart('^').TrimEnd('$')
        for ($i = 0; $i -lt 2; $i++)
        {
            $Rows[$i].ResourceId | Should -MatchExactly ('^/subscriptions/{0}/{1}/{0}$' -f $Token, [regex]::Escape($Type)) -Because 'the subscription and the plan are tokens'
            (ConvertFrom-RdaJsonText -Text $Rows[$i].InstanceData)['Microsoft.Resources']['ResourceUri'] | Should -BeExactly $Rows[$i].ResourceId
            $M.Dict.ResourceIdMap[$Rows[$i].ResourceId] | Should -BeExactly $PlanIds[$i]
        }
        foreach ($Member in $M.Members.Values) { $Member.Contains($Sub) | Should -BeFalse -Because 'the subscription id is a real value' }
        # The masked inventory holds the two words as Azure's type words, where the scan reads them.
        $Inventory = $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Inventory_*' })[0]]
        foreach ($Word in 'microsoft.compute/virtualmachines/', 'microsoft.storage/storageaccounts/') { $Inventory.Contains($Word) | Should -BeTrue -Because $Word }
    }

    It 'masks a report with a VM named <Name>, a word every report holds as <What>, and leaves the name in no masked field' -ForEach @(
        @{ Name = 'VirtualMachines'; What = 'a section and a type' }
        @{ Name = 'virtualmachinescalesets'; What = 'a type' }
        @{ Name = 'ResourceGroup'; What = 'a field' }
    ) {
        $PlainInventory = ConvertFrom-RdaJsonText -Text (@((script:Read-Zip $script:PlainRun.ZipPath).GetEnumerator() | Where-Object { $_.Key -like 'Inventory_*' })[0].Value)
        $OldId = [string]$PlainInventory['VirtualMachines'][0]['ID']
        $NewId = $OldId.Substring(0, $OldId.LastIndexOf('/') + 1) + $Name.ToLowerInvariant()
        $Rename = { param($T) [regex]::Replace($T, ([regex]::Escape($OldId) + '(?![A-Za-z0-9_.-])'), $NewId, 'IgnoreCase') }
        # The report holds a scale set, whose masked id has its type word. Its AKS row names the same word as the pool
        # type, a field no one masks, and so lets it pass: that is taken out here, so only the code's type words do.
        $RenameNoWord = { param($T) (& $Rename $T) -replace '"virtualmachinescalesets"', '"other"' }
        $M = & $script:Masked (& $script:Change @{ 'Inventory_*.json' = $RenameNoWord; 'Metrics_*.json' = $Rename; 'Consumption_*.csv' = $Rename })
        $M.Dict.ResourceIdMap.Values | Should -Contain $NewId -Because 'the VM of that name is masked, and Reveal gives it back'
        $InventoryText = @($M.Members.GetEnumerator() | Where-Object { $_.Key -like 'Inventory_*' })[0].Value
        $InventoryText.Contains('/virtualmachinescalesets/') | Should -BeTrue -Because 'the masked id of the scale set holds its type'
        $InventoryText | Should -Not -Match '"virtualmachinescalesets"' -Because 'no field but an id holds the word'
        $Masked = ConvertFrom-RdaJsonText -Text $InventoryText
        foreach ($Section in @($Masked.Keys | Where-Object { $_ -ne 'Version' })) { foreach ($Row in @($Masked[$Section])) { foreach ($Field in 'Name', 'ResourceGroup', 'Subscription') { [string]$Row[$Field] | Should -Not -Be $Name }; [string]$Row['ID'] | Should -Not -Match ('/' + $Name + '\z') } }
    }

    It 'masks a report with a tag name that holds a resource id, as a token the dictionary gives back, and keeps the other tag names' {
        $PlainInventory = ConvertFrom-RdaJsonText -Text (@((script:Read-Zip $script:PlainRun.ZipPath).GetEnumerator() | Where-Object { $_.Key -like 'Inventory_*' })[0].Value)
        $Id = [string]$PlainInventory['VirtualMachines'][0]['ID']
        $LinkName = 'hidden-link:' + $Id
        $AddTags = {
            param($T)
            $Inv = ConvertFrom-RdaJsonText -Text $T -OrderedRoot
            @($Inv['VirtualMachines'])[0]['Tags'] = @([ordered]@{ Name = 'owner'; Value = 'team-hush' }, [ordered]@{ Name = $LinkName; Value = 'Resource' })
            ConvertTo-Json -InputObject ([pscustomobject]$Inv) -Depth 99 -Compress
        }
        $M = & $script:Masked (& $script:Change @{ 'Inventory_*.json' = $AddTags })
        $Vm = @((ConvertFrom-RdaJsonText -Text (@($M.Members.GetEnumerator() | Where-Object { $_.Key -like 'Inventory_*' })[0].Value))['VirtualMachines'])[0]
        @($Vm['Tags']).Count | Should -Be 2
        $Vm['Tags'][0]['Name'] | Should -BeExactly 'owner'
        $Vm['Tags'][1]['Name'] | Should -MatchExactly (Get-RdaTokenPattern)
        $M.Dict.FreeTextMap[$Vm['Tags'][1]['Name']] | Should -BeExactly $LinkName
        $M.Dict.TagMap[$Vm['Tags'][1]['Value']] | Should -BeExactly 'Resource'
        foreach ($Member in $M.Members.Keys) { $M.Members[$Member] | Should -Not -Match ([regex]::Escape($Id)) -Because $Member }
    }

    It 'masks a report with a VM named <Case> in its inventory, metrics and bill, and gives it a new token' -ForEach @(
        @{ Case = 'obfuscated'; Name = 'obfuscated' }
        @{ Case = 'like a token'; Name = 'prod_11111111-1111-1111-1111-111111111111' }
    ) {
        $PlainInventory = ConvertFrom-RdaJsonText -Text (@((script:Read-Zip $script:PlainRun.ZipPath).GetEnumerator() | Where-Object { $_.Key -like 'Inventory_*' })[0].Value)
        $OldId = [string]$PlainInventory['VirtualMachines'][0]['ID']
        $OldName = [string]$PlainInventory['VirtualMachines'][0]['Name']
        $NewId = $OldId.Substring(0, $OldId.LastIndexOf('/') + 1) + $Name
        $Rename = { param($T) [regex]::Replace($T, ([regex]::Escape($OldId) + '(?![A-Za-z0-9_.-])'), $NewId, 'IgnoreCase').Replace(('"Name":"' + $OldName + '"'), ('"Name":"' + $Name + '"')) }
        $M = & $script:Masked (& $script:Change @{ 'Inventory_*.json' = $Rename; 'Metrics_*.json' = $Rename; 'Consumption_*.csv' = $Rename })
        $MaskedId = @($M.Dict.ResourceIdMap.Keys | Where-Object { $M.Dict.ResourceIdMap[$_] -eq $NewId })
        $MaskedId.Count | Should -Be 1 -Because 'the VM of that name is masked, and Reveal gives it back'
        $MaskedId[0].Split('/')[-1] | Should -Match '^(?:non)?prod_[0-9a-f-]{36}\z'
        $MaskedId[0].Split('/')[-1] | Should -Not -Be $Name
    }

    It 'refuses a report whose logs, page or consumption hold text a run does not write there' {
        $Refused = {
            param([hashtable]$Changes, [string]$Why)
            $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            $R = script:Invoke-Protect -Path (& $script:Change $Changes) -Out $Out
            $R.ExitCode | Should -Be 1 -Because $Why
            ($R.Text -join "`n") | Should -Not -Match 'contoso-secret' -Because 'the message names no real value'
            Test-Path -LiteralPath $Out | Should -BeFalse
            $R
        }
        # A phase or collector name the code has not.
        $R = & $Refused @{ 'Diagnostics_*.log' = { param($T) $T -replace 'Resource detail collection \(service collectors\)', 'contoso-secret phase' } } 'a phase no run times'
        ($R.Text -join "`n") | Should -Match 'phase or collector'
        $R = & $Refused @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<body>', '<body><div class="coverage-banner"><span class="coverage-icon">&#9888;</span><div><b>Incomplete collection:</b> 1 resource type(s) could not be collected and are MISSING from this report - not empty because there are none, but because the collector errored: <code>contoso-secret</code>. See the Diagnostics log in this bundle for the underlying error, then re-run.</div></div>' } } 'a collector no run has'
        ($R.Text -join "`n") | Should -Match 'collector this code does not have'
        # A full id in a field no run masks: its parts are real values.
        $Foreign = '/subscriptions/99999999-9999-9999-9999-999999999999/resourcegroups/rg-contoso-secret-77/providers/microsoft.compute/images/img-contoso-secret-77'
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) ([regex]'""ImageType"":""""').Replace($T, ('""ImageType"":""{0}""' -f $Foreign), 1) } } 'a foreign id in ImageType'
        ($R.Text -join "`n") | Should -Match 'real'
        # The same id fully escaped (no part plain), and with no first '/', in a consumption cell.
        $Escaped = -join ($Foreign.ToCharArray() | ForEach-Object { '%{0:X2}' -f [int]$_ })
        foreach ($Form in $Escaped, $Foreign.Substring(1))
        {
            $Plant = { param($T) ([regex]'""ImageType"":""""').Replace($T, ('""ImageType"":""{0}""' -f $Form), 1) }.GetNewClosure()
            $R = & $Refused @{ 'Consumption_*.csv' = $Plant } ('a foreign id in ImageType: ' + $Form.Substring(0, 6))
            ($R.Text -join "`n") | Should -Match 'real'
        }
        # A collector name the code has not, in the diagnostics log.
        $R = & $Refused @{ 'Diagnostics_*.log' = { param($T) $T -replace 'Collector failures: 0', ('Collector failures: 1' + "`n" + '  [sub <guid>] contoso-secret: boom') } } 'a collector no run has, in the log'
        ($R.Text -join "`n") | Should -Match 'phase or collector'
        # The row's id, location or meter not its InstanceData's.
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) $Lines = $T -split "`n"; $Lines[1] = $Lines[1] -replace '","eastus","meter-demo",', '","westus","meter-demo",'; $Lines -join "`n" } } 'a row location not its InstanceData location'
        ($R.Text -join "`n") | Should -Match 'row 1 has an id, location or meter'
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) $Lines = $T -split "`n"; $Lines[1] = $Lines[1] -replace '","eastus","meter-demo",', '","eastus","meter-other",'; $Lines -join "`n" } } 'a row meter not its InstanceData meter'
        ($R.Text -join "`n") | Should -Match 'row 1 has an id, location or meter'
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) $Lines = $T -split "`n"; $Lines[1] = $Lines[1] -replace '","(/subscriptions/[^"]+/virtualmachines/)vm-demo","eastus"', '","$1vm-other","eastus"'; $Lines -join "`n" } } 'a row id not its InstanceData id'
        ($R.Text -join "`n") | Should -Match 'row 1 has an id, location or meter'
        # A quantity or time that cannot be read (the whole file is then unusable).
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) ([regex]'","24","1 Hour","').Replace($T, '","2,4","1 Hour","', 1) } } 'a quantity with a comma'
        ($R.Text -join "`n") | Should -Match 'quantity or time'
        # A quantity too big for a number (it overflows a number parse) is refused too.
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) ([regex]'","24","1 Hour","').Replace($T, '","1e999999","1 Hour","', 1) } } 'a quantity that overflows'
        ($R.Text -join "`n") | Should -Match 'quantity or time'
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) ([regex]'"\d{1,2}/\d{1,2}/\d{4} \d{1,2}:\d{2}:\d{2} [AP]M"').Replace($T, '"contoso-secret"', 1) } } 'a time a run does not write'
        ($R.Text -join "`n") | Should -Match 'quantity or time'
        Test-RdaUsageTime '11/1/2026 12:00:00 AM' | Should -BeTrue
        Test-RdaUsageTime '2026-11-01T00:00:00Z' | Should -BeTrue
        Test-RdaUsageTime '01.11.2026 00:00' | Should -BeFalse
        # A record with a cell past the header's count (Import-Csv drops it).
        $R = & $Refused @{ 'Consumption_*.csv' = { param($T) $Lines = $T -split "`n"; $Lines[1] = $Lines[1].TrimEnd("`r") + ',"x"'; $Lines -join "`n" } } 'an extra cell'
        ($R.Text -join "`n") | Should -Match 'row 1 is cut off, or holds more cells'
    }

    It 'writes a row with a negative quantity or an empty MeterId unchanged, as a run does, and counts and names it' {
        # Such a row's usage is not counted; a run writes it as Azure gave it.
        $Zip = & $script:Change @{ 'Consumption_*.csv' = { param($T)
                $Lines = $T -split "`n"
                $Lines[1] = ([regex]'","24","1 Hour","').Replace($Lines[1], '","-24","1 Hour","', 1)
                $Lines[2] = ([regex]',"meter-demo","Hours",').Replace($Lines[2], ',"","Hours",', 1)
                $Lines -join "`n"
            }
        }
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $R = script:Invoke-Protect -Path $Zip -Out $Out
        $R.ExitCode | Should -Be 0 -Because ($R.Text -join ' | ')
        $Line = @($R.Text | Where-Object { $_ -match 'the usage of these consumption rows is not counted' })
        $Line.Count | Should -Be 1 -Because 'the mask must not pass such rows in silence'
        $Line[0] | Should -Match '^In ResourcesReport_.+\.zip, '
        @($R.Text | Where-Object { $_ -match '^  1 row has a negative Quantity: row 1 \(/subscriptions/' }).Count | Should -Be 1 -Because ($R.Text -join ' | ')
        @($R.Text | Where-Object { $_ -match '^  1 row has an empty MeterId: row 2 \(/subscriptions/' }).Count | Should -Be 1 -Because ($R.Text -join ' | ')
        $Folder = @(Get-ChildItem -LiteralPath $Out -Directory)[0].FullName
        $Members = script:Read-Zip @(Get-ChildItem -LiteralPath $Folder -Filter 'ResourcesReport_*.zip')[0].FullName
        $Rows = @($Members[@($Members.Keys | Where-Object { $_ -like 'Consumption_*' })[0]] | ConvertFrom-Csv)
        $Rows[0].Quantity | Should -Be '-24' -Because 'a run writes the quantity Azure gave'
        $Rows[1].MeterId | Should -Be '' -Because 'a run writes the MeterId Azure gave'
        # A report with no such row prints no such line.
        $Clean = script:Invoke-Protect -Path $script:PlainRun.ZipPath -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
        $Clean.ExitCode | Should -Be 0
        @($Clean.Text | Where-Object { $_ -match 'the usage of these consumption rows is not counted|negative Quantity|empty MeterId|empty ResourceId' }).Count | Should -Be 0
    }

    It 'counts the cells of each consumption record as Export-Csv writes them' {
        $F = Join-Path $script:Work 'cells.csv'
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"x, y","line one' + "`n" + 'line ""two"""' + "`r`n" + '"1","2"' + "`r`n") -NoNewline
        Initialize-RdaOfflineType
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 0
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1","2"' + "`r`n" + '"1","2",""' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 2
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1","2' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 1
        # A bare CR between records, a quote inside a cell, text after a closing quote.
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1","2"' + "`r" + '"1","2"' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 1
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1",a"b' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 1
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1","2"x' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 1
        # A cell not in quotes (but an empty one, Export-Csv's null), and a blank line between records.
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1",2' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 1
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + ',"2"' + "`r`n" + '"1",' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 0
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1","2"' + "`r`n`r`n" + '"3","4"' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 2
        Set-Content -LiteralPath $F -Value ('"A","B"' + "`r`n" + '"1","two' + "`r`n" + 'lines"' + "`r`n`r`n" + '"3","4"' + "`r`n") -NoNewline
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 2
        # What Export-Csv writes, a null cell too, reads clean.
        @([pscustomobject]@{ A = $null; B = 'x' }, [pscustomobject]@{ A = '1'; B = "two`nlines" }) | Export-Csv -LiteralPath $F -NoTypeInformation -Encoding utf8
        [RdaCsvCheck]::FirstBadRecord($F, 2) | Should -Be 0
    }

    It 'marks the cells of each consumption record that are empty with no quotes, as Export-Csv writes a null' {
        $F = Join-Path $script:Work 'bare.csv'
        Initialize-RdaOfflineType
        # A quoted "" is an empty string, not marked; a bare empty cell is marked. The header is no record.
        Set-Content -LiteralPath $F -Value ('"A","B","C"' + "`r`n" + ',"","x"' + "`r`n" + '"1",,' + "`r`n") -NoNewline
        [RdaCsvCheck]::BareEmptyCells($F) | Should -Be @(1, 6)
        # A quoted cell that holds a comma, a newline and a quote is one cell, and its record one record.
        Set-Content -LiteralPath $F -Value ('"A","B","C"' + "`r`n" + '"x, y","line one' + "`n" + 'line ""two""",' + "`r`n" + ',"a,b",""' + "`r`n") -NoNewline
        [RdaCsvCheck]::BareEmptyCells($F) | Should -Be @(4, 1)
        # CRLF and LF line ends give the same marks.
        $Body = @('"A","B","C"', ',"","x"', '"1",,', ',,')
        Set-Content -LiteralPath $F -Value (($Body -join "`r`n") + "`r`n") -NoNewline
        [RdaCsvCheck]::BareEmptyCells($F) | Should -Be @(1, 6, 7)
        Set-Content -LiteralPath $F -Value (($Body -join "`n") + "`n") -NoNewline
        [RdaCsvCheck]::BareEmptyCells($F) | Should -Be @(1, 6, 7)
        # A last line with no line break is still a record.
        Set-Content -LiteralPath $F -Value ($Body -join "`r`n") -NoNewline
        [RdaCsvCheck]::BareEmptyCells($F) | Should -Be @(1, 6, 7)
        # A record of more than 31 cells: only the first 31 are marked, and a later bare cell
        # sets no bit (a shift past 31 would wrap onto the first cells).
        $Header = (1..33 | ForEach-Object { '"H{0}"' -f $_ }) -join ','
        $AllBare = ',' * 32
        $LateBare = ((1..31 | ForEach-Object { '"v"' }) -join ',') + ',,'
        Set-Content -LiteralPath $F -Value ($Header + "`r`n" + $AllBare + "`r`n" + $LateBare + "`r`n") -NoNewline
        [RdaCsvCheck]::BareEmptyCells($F) | Should -Be @(0x7FFFFFFF, 0)
        # What Export-Csv writes: a null cell is bare, an empty string is quoted.
        @([pscustomobject]@{ A = $null; B = ''; C = 'x' }, [pscustomobject]@{ A = '1'; B = "two`nlines"; C = $null }) | Export-Csv -LiteralPath $F -NoTypeInformation -Encoding utf8
        [RdaCsvCheck]::BareEmptyCells($F) | Should -Be @(1, 4)
    }

    It 'refuses a file whose name differs from the run''s only in case (files are found by their exact start)' {
        $Zip = & $script:Change @{}
        $Archive = [System.IO.Compression.ZipFile]::Open($Zip, 'Update')
        try
        {
            $Entry = @($Archive.Entries | Where-Object { $_.Name -like 'Metrics_*' })[0]
            $R = [IO.StreamReader]::new($Entry.Open()); $Text = $R.ReadToEnd(); $R.Dispose()
            $Name = 'm' + $Entry.FullName.Substring(1); $Entry.Delete()
            $E = $Archive.CreateEntry($Name); $W = [IO.StreamWriter]::new($E.Open()); $W.Write($Text); $W.Dispose()
        }
        finally { $Archive.Dispose() }
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $Run = script:Invoke-Protect -Path $Zip -Out $Out
        $Run.ExitCode | Should -Be 1
        ($Run.Text -join "`n") | Should -Match 'does not know how to mask'
        Test-Path -LiteralPath $Out | Should -BeFalse
    }

    It 'refuses a report zip whose inventory file is named in another case' {
        $Zip = & $script:Change @{}
        $Archive = [System.IO.Compression.ZipFile]::Open($Zip, 'Update')
        try
        {
            $Entry = @($Archive.Entries | Where-Object { $_.Name -like 'Inventory_*' })[0]
            $R = [IO.StreamReader]::new($Entry.Open()); $Text = $R.ReadToEnd(); $R.Dispose()
            $Name = 'i' + $Entry.FullName.Substring(1); $Entry.Delete()
            $E = $Archive.CreateEntry($Name); $W = [IO.StreamWriter]::new($E.Open()); $W.Write($Text); $W.Dispose()
        }
        finally { $Archive.Dispose() }
        $Run = script:Invoke-Protect -Path $Zip -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
        $Run.ExitCode | Should -Be 1
        ($Run.Text -join "`n") | Should -Match 'not named as a run names one'
    }

    It 'writes the setup time the plain page shows, and refuses one a run does not write' {
        $Plain = (script:Read-Zip $script:PlainRun.ZipPath)[@((script:Read-Zip $script:PlainRun.ZipPath).Keys | Where-Object { $_ -like '*.html' })[0]]
        $Plain -cmatch '<div><b>Setup and resource discovery:</b> [^<]*</div>' | Should -BeTrue
        $Line = $Matches[0]
        $M = & $script:Masked (& $script:Change @{})
        $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match ([regex]::Escape($Line))
        $M = & $script:Masked (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<div><b>Setup and resource discovery:</b> [^<]*</div>', ('<div><b>Setup and resource discovery:</b> 12{0}5 Minutes</div>' -f [char]0x066B) } })
        $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match '<div><b>Setup and resource discovery:</b> 12[.,]5 Minutes</div>'
        foreach ($Form in '3 Seconds', '12/5 Minutes', '12,05 Minutes')
        {
            $M = & $script:Masked (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<div><b>Setup and resource discovery:</b> [^<]*</div>', ('<div><b>Setup and resource discovery:</b> {0}</div>' -f $Form) }.GetNewClosure() })
            $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match ('<div><b>Setup and resource discovery:</b> {0}</div>' -f ($Form -replace '[/,]', '[.,]')) -Because $Form
        }
        foreach ($Bad in '60 Seconds', '12.50 Minutes', '07 Seconds')
        {
            $R = script:Invoke-Protect -Path (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<div><b>Setup and resource discovery:</b> [^<]*</div>', ('<div><b>Setup and resource discovery:</b> {0}</div>' -f $Bad) }.GetNewClosure() }) -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
            $R.ExitCode | Should -Be 1 -Because $Bad
        }
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $R = script:Invoke-Protect -Path (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<div><b>Setup and resource discovery:</b> [^<]*</div>', '<div><b>Setup and resource discovery:</b> contoso-secret</div>' } }) -Out $Out
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match 'run times are not as a run writes them'
        # A total of 60 Seconds (59.5 to 59.99, rounded) and one in minutes are written as the plain page writes them.
        foreach ($Form in '60 Seconds', '1.44 Minutes')
        {
            $M = & $script:Masked (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<div><b>Total collection \(all phases\):</b> [^<]*</div>', ('<div><b>Total collection (all phases):</b> {0}</div>' -f $Form) }.GetNewClosure() })
            $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match ('<div><b>Total collection \(all phases\):</b> {0}</div>' -f ($Form -replace '\.', '[.,]')) -Because $Form
        }
        # The total collection time, when the page has it, is kept too.
        $Plain -cmatch '<div><b>Total collection \(all phases\):</b> [^<]*</div>' | Should -BeTrue
        $Total = $Matches[0]
        $M = & $script:Masked (& $script:Change @{})
        $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match ([regex]::Escape($Total))
        # A run writes the setup time on every page; each time once, in its form.
        foreach ($Change in @( { param($T) $T -replace '<div><b>Setup and resource discovery:</b> [^<]*</div>', '' }, { param($T) $T -replace '(<div><b>Setup and resource discovery:</b> [^<]*</div>)', '$1$1' }, { param($T) $T -replace '<div><b>Total collection \(all phases\):</b> [^<]*</div>', '<div><b>Total collection (all phases):</b> 75 Seconds</div>' }))
        {
            $R = script:Invoke-Protect -Path (& $script:Change @{ 'ResourcesReport_*.html' = $Change }) -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
            $R.ExitCode | Should -Be 1
            ($R.Text -join "`n") | Should -Match 'run times are not as a run writes them'
        }
        # A phase name only in the writer's case.
        $R = script:Invoke-Protect -Path (& $script:Change @{ 'Diagnostics_*.log' = { param($T) $T -replace 'Resource detail collection \(service collectors\)', 'resource detail collection (service collectors)' } }) -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match 'phase or collector'
    }

    It 'writes the environment the plain page shows, and refuses one a run does not write' {
        $Plain = (script:Read-Zip $script:PlainRun.ZipPath)[@((script:Read-Zip $script:PlainRun.ZipPath).Keys | Where-Object { $_ -like '*.html' })[0]]
        $Plain -match '<div><b>Environment:</b> ([^<]*)</div>' | Should -BeTrue
        $Env = $Matches[1]
        $M = & $script:Masked (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<div><b>Environment:</b> [^<]*</div>', '<div><b>Environment:</b> Azure CloudShell</div>' } })
        $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match '<div><b>Environment:</b> Azure CloudShell</div>'
        $M = & $script:Masked (& $script:Change @{})
        $M.Members[@($M.Members.Keys | Where-Object { $_ -like '*.html' })[0]] | Should -Match ('<div><b>Environment:</b> {0}</div>' -f [regex]::Escape($Env))
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $R = script:Invoke-Protect -Path (& $script:Change @{ 'ResourcesReport_*.html' = { param($T) $T -replace '<div><b>Environment:</b> [^<]*</div>', '<div><b>Environment:</b> contoso-secret</div>' } }) -Out $Out
        $R.ExitCode | Should -Be 1
        ($R.Text -join "`n") | Should -Match 'environment a run does not write'
    }

    It 'masks a row whose id the pull kept in Azure''s case, with an ARM-shaped masked id' {
        $Mixed = '/subscriptions/12345678-1234-1234-1234-123456789012/resourceGroups/rg-demo/providers/Microsoft.Compute/virtualMachines/vm-demo'
        $M = & $script:Masked (& $script:Change @{ 'Inventory_*.json' = { param($T) ([regex]'"ID":"/subscriptions/12345678-1234-1234-1234-123456789012/resourcegroups/rg-demo/providers/microsoft.compute/virtualmachines/vm-demo"').Replace($T, ('"ID":"{0}"' -f $Mixed), 1) } })
        $Inv = ConvertFrom-RdaJsonText -Text $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Inventory_*' })[0]]
        $Vm = @($Inv['VirtualMachines'] | Where-Object { $M.Dict.ResourceIdMap[$_['ID']] -ceq $Mixed })
        $Vm.Count | Should -Be 1 -Because 'the run token loop takes the id as pulled'
        $Vm[0]['ID'] | Should -Match '^/subscriptions/(prod|nonprod)_[^/]+/resourcegroups/(prod|nonprod)_[^/]+/providers/'
    }

    It 'refuses an inventory or diagnostics log tool version that is not a run''s three numbers' {
        # The version the synthetic run writes is this tree's (Version.json), and another one.
        $V = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'Version.json') -Raw | ConvertFrom-Json
        $Ver = [regex]::Escape(('{0}.{1}.{2}' -f $V.MajorVersion, $V.MinorVersion, $V.BuildVersion))
        $OtherVer = '{0}.{1}.{2}' -f $V.MajorVersion, $V.MinorVersion, (1 + [int]$V.BuildVersion)
        foreach ($Change in @(@{ 'Inventory_*.json' = { param($T) $T -replace (',"Version":"' + $Ver + '"'), '' }.GetNewClosure() }, @{ 'Diagnostics_*.log' = { param($T) $T -replace ('Tool version    : ' + $Ver), ('Tool version    : ' + $OtherVer) }.GetNewClosure() }, @{ 'Diagnostics_*.log' = { param($T) $T -replace '(?m)^Metrics auth-skipped subscriptions: 0', ('Metrics auth-skipped subscriptions: 1' + "`n" + '  [sub contoso-secret-01] auth') } }, @{ 'Inventory_*.json' = { param($T) $T -replace ('"Version":"' + $Ver + '"'), '"Version":"contoso-secret-01"' }.GetNewClosure() }, @{ 'Inventory_*.json' = { param($T) $T -replace ('"Version":"' + $Ver + '"'), '"Version":3' }.GetNewClosure() }, @{ 'Diagnostics_*.log' = { param($T) $T -replace ('Tool version    : ' + $Ver), 'Tool version    : contoso-secret-01' }.GetNewClosure() }))
        {
            # Each change must change the report, or the case tests nothing.
            $Like = @($Change.Keys)[0]
            $Before = script:Read-Zip $script:PlainRun.ZipPath
            $Name = @($Before.Keys | Where-Object { $_ -like $Like })[0]
            (& $Change[$Like] $Before[$Name]) | Should -Not -BeExactly $Before[$Name] -Because "the change to $Like applies"
            $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            $Run = script:Invoke-Protect -Path (& $script:Change $Change) -Out $Out
            $Run.ExitCode | Should -Be 1
            ($Run.Text -join "`n") | Should -Not -Match 'contoso-secret'
            Test-Path -LiteralPath $Out | Should -BeFalse
        }
    }

    It 'masks a usage row whose id has a namespace that is not as Azure writes one as one token, as a run does' {
        $Odd = @{ 'Consumption_*.csv' = { param($T) $T -replace '/providers/microsoft\.compute/virtualmachines/vm-demo', '/providers/contoso-secret-01/virtualmachines/vm-demo' } }
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $Run = script:Invoke-Protect -Path (& $script:Change $Odd) -Out $Out
        $Run.ExitCode | Should -Be 0 -Because ($Run.Text -join "`n")
        $Members = script:Read-Zip @(Get-ChildItem -LiteralPath $Out -Recurse -File -Filter 'ResourcesReport_*.zip')[0].FullName
        ($Members.Values -join "`n") | Should -Not -Match 'contoso-secret|vm-demo'
        @($Members[@($Members.Keys | Where-Object { $_ -like 'Consumption_*.csv' })[0]] | ConvertFrom-Csv | Where-Object { $_.MeterCategory -eq 'Virtual Machines' }).ResourceId | Should -Match (Get-RdaTokenPattern)
    }

    It 'refuses a metrics file whose list is not a Metrics list as a run writes it' {
        foreach ($Bad in '{"metrics":[]}', '{"Metrics":{"ID":"x"}}')
        {
            $Run = script:Invoke-Protect -Path (& $script:Change @{ 'Metrics_*.json' = { param($T) $Bad }.GetNewClosure() }) -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
            $Run.ExitCode | Should -Be 1 -Because $Bad
            ($Run.Text -join "`n") | Should -Match 'cannot be read whole, or is not the shape a run writes'
        }
    }

    It 'refuses a report zip with no metrics file, which every run writes' {
        $R = & $script:Change @{}
        $Archive = [System.IO.Compression.ZipFile]::Open($R, 'Update')
        try { @($Archive.Entries | Where-Object { $_.Name -like 'Metrics_*' }) | ForEach-Object { $_.Delete() } } finally { $Archive.Dispose() }
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $Run = script:Invoke-Protect -Path $R -Out $Out
        $Run.ExitCode | Should -Be 1
        ($Run.Text -join "`n") | Should -Match 'no metrics file'
        Test-Path -LiteralPath $Out | Should -BeFalse
    }

    It 'checks UTF-8 in bounded chunks: a character cut by a chunk edge is valid, a bad sequence cut by one is not' {
        $File = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.txt')
        # 'abc' + e-acute (C3 A9) + 'def': chunks of 4 bytes cut the character in two (C3 | A9 d e).
        [IO.File]::WriteAllBytes($File, [byte[]](0x61, 0x62, 0x63, 0xC3, 0xA9, 0x64, 0x65, 0x66))
        Test-RdaStrictUtf8File -Path $File -ChunkBytes 4 | Should -BeTrue
        Test-RdaStrictUtf8File -Path $File -ChunkBytes 1 | Should -BeTrue
        # C3 then 28 is not a character; C3 at the end of the file is a cut one.
        [IO.File]::WriteAllBytes($File, [byte[]](0x61, 0x62, 0x63, 0xC3, 0x28, 0x64))
        Test-RdaStrictUtf8File -Path $File -ChunkBytes 4 | Should -BeFalse
        [IO.File]::WriteAllBytes($File, [byte[]](0x61, 0xC3))
        Test-RdaStrictUtf8File -Path $File -ChunkBytes 1 | Should -BeFalse
        # A file of a few MB in the default chunks, a bad byte past the first chunk.
        $Big = [byte[]]::new(3MB); [Array]::Fill($Big, [byte]0x41); $Big[2MB + 5] = 0xFF
        [IO.File]::WriteAllBytes($File, $Big)
        Test-RdaStrictUtf8File -Path $File | Should -BeFalse
        $Big[2MB + 5] = 0x41; [IO.File]::WriteAllBytes($File, $Big)
        Test-RdaStrictUtf8File -Path $File | Should -BeTrue
        Remove-Item -LiteralPath $File -Force
    }

    It 'refuses an unzipped bundle whose outer RunSummary.log holds a byte that is not valid UTF-8' {
        $Folder = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Folder | Out-Null
        Copy-Item -LiteralPath $script:PlainRun.ZipPath -Destination $Folder
        [IO.File]::WriteAllBytes((Join-Path $Folder 'RunSummary.log'), [byte[]](0x52, 0xC3, 0x28))
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $Run = script:Invoke-Protect -Path $Folder -Out $Out
        $Run.ExitCode | Should -Be 1
        ($Run.Text -join ' ') | Should -Match 'not valid UTF-8'
        Test-Path -LiteralPath $Out | Should -BeFalse
        { Test-RdaStrictUtf8File -Path (Join-Path $Folder 'RunSummary.log') -ChunkBytes 0 } | Should -Throw
        { Test-RdaStrictUtf8File -Path (Join-Path $Folder 'RunSummary.log') -ChunkBytes 67108865 } | Should -Throw
    }

    It 'refuses a report with a byte that is not valid UTF-8, in any text file, instead of rewriting it as U+FFFD' {
        foreach ($Like in 'Consumption_*.csv', 'Inventory_*.json', 'ResourcesReport_*.html')
        {
            $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
            Copy-Item -LiteralPath $script:PlainRun.ZipPath -Destination $Copy
            $Archive = [System.IO.Compression.ZipFile]::Open($Copy, 'Update')
            try
            {
                $Entry = @($Archive.Entries | Where-Object { $_.Name -like $Like })[0]
                $Ms = [IO.MemoryStream]::new(); $In = $Entry.Open(); $In.CopyTo($Ms); $In.Dispose()
                $Bytes = $Ms.ToArray() + [byte[]](0xC3, 0x28)
                $Name = $Entry.FullName; $Entry.Delete()
                $Out = $Archive.CreateEntry($Name).Open(); $Out.Write($Bytes, 0, $Bytes.Length); $Out.Dispose()
            }
            finally { $Archive.Dispose() }
            $Run = script:Invoke-Protect -Path $Copy -Out (Join-Path $script:Work ([guid]::NewGuid().ToString('N')))
            $Run.ExitCode | Should -Be 1 -Because $Like
            ($Run.Text -join ' ') | Should -Match 'not valid UTF-8' -Because $Like
        }
    }

    It 'masks a report whose tag value is also an Azure word written in a field no run masks' {
        $M = & $script:Masked (& $script:Change @{ 'Inventory_*.json' = { param($T) $T -replace '"Value":"cc-demo"', '"Value":"standard_d2s_v3"' } })
        $Inv = ConvertFrom-RdaJsonText -Text $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Inventory_*' })[0]]
        @($Inv['VirtualMachines'] | ForEach-Object { $_['Size'] }) | Should -Contain 'standard_d2s_v3'
    }

    It 'links a VM to its scale set when the plain run''s scale set collector failed, as the run''s pull held the set' {
        $Zip = & $script:Change @{
            'ResourcesReport_*.html' = { param($T) $T -replace '<body>', '<body><div class="coverage-banner"><span class="coverage-icon">&#9888;</span><div><b>Incomplete collection:</b> 1 resource type(s) could not be collected and are MISSING from this report - not empty because there are none, but because the collector errored: <code>VMSS</code>. See the Diagnostics log in this bundle for the underlying error, then re-run.</div></div>' }
            'Inventory_*.json' = { param($T) $Inv = ConvertFrom-RdaJsonText -Text $T -OrderedRoot; $Inv['VMSS'] = @(); ConvertTo-Json -InputObject ([pscustomobject]$Inv) -Depth 99 -Compress }
            'Diagnostics_*.log' = { param($T) $T -replace 'Collector failures: 0', ("Collector failures: 3`n  [sub <guid>] VMSS: an earlier subscription's failure`n  [sub <guid>] AKS: another subscription's failure`n  [sub <guid>] VMSS: the collector stopped") }
        }
        $M = & $script:Masked $Zip
        $Inv = ConvertFrom-RdaJsonText -Text $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Inventory_*' })[0]]
        @($Inv['VMSS']).Count | Should -Be 0
        $Sets = @($Inv['VirtualMachines'] | Where-Object { $null -ne $_['Set'] } | ForEach-Object { $_['Set'] })
        $Sets.Count | Should -BeGreaterThan 0
        foreach ($Set in $Sets) { $Set | Should -Match (Get-RdaMaskedIdPattern); $M.Dict.ResourceIdMap[$Set] | Should -Match '/virtualmachinescalesets/' }
        $Diag = $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Diagnostics_*' })[0]]
        $Diag | Should -Match 'Collector failures: 3'
        $Diag | Should -Not -Match 'the collector stopped' -Because 'a failure message can name a resource the report does not hold'
        # The failure the page names is this subscription's (its token); the other one, from an
        # earlier subscription of the worker, stays <guid>, as a run writes a subscription it does not know.
        $SubToken = @($M.Dict.SubscriptionNameMap.Keys)[0]
        # The log lists the worker's earlier subscriptions first: the module's last entry is this one's.
        $VmssLines = @($Diag -split "`r?`n" | Where-Object { $_ -match '\] VMSS:' })
        $VmssLines[0] | Should -Match '\[sub <guid>\]'
        $VmssLines[1] | Should -Match ('\[sub {0}\]' -f [regex]::Escape($SubToken))
        $Diag | Should -Match '\[sub <guid>\] AKS:'
    }

    It 'does not take a failure its page does not name (a stream worker''s log lists other subscriptions'' failures too)' {
        $Zip = & $script:Change @{
            'Inventory_*.json' = { param($T) $Inv = ConvertFrom-RdaJsonText -Text $T -OrderedRoot; $Inv['VMSS'] = @(); ConvertTo-Json -InputObject ([pscustomobject]$Inv) -Depth 99 -Compress }
            'Diagnostics_*.log' = { param($T) $T -replace 'Collector failures: 0', ("Collector failures: 1`n  [sub <guid>] VMSS: stopped on vmss-other-01") }
            # Nor a metric of the set, which would show the run's pull held it.
            'Metrics_*.json' = { param($T) $Mx = ConvertFrom-RdaJsonText -Text $T; ConvertTo-Json -InputObject ([pscustomobject]@{ Metrics = @($Mx['Metrics'] | Where-Object { $_['ID'] -notmatch '/virtualmachinescalesets/' }) }) -Depth 10 -Compress }
        }
        $M = & $script:Masked $Zip
        $Inv = ConvertFrom-RdaJsonText -Text $M.Members[@($M.Members.Keys | Where-Object { $_ -like 'Inventory_*' })[0]]
        @($Inv['VirtualMachines'] | Where-Object { $null -ne $_['Set'] } | ForEach-Object { $_['Set'] }) | Should -Be @('obfuscated') -Because 'the set is no row of this report and its collector did not fail for this report'
        ($M.Members.Values -join "`n") | Should -Not -Match 'vmss-other-01'
    }

    It 'masks a report with Fabric capacities whose Airflow jobs hold fixed words and whole numbers <Case>, writes each job list as the collector does, and Reveal gives the section back' -ForEach @(
        @{ Case = 'as a run writes them'; Tag = $null }
        # OneHourInactivity: the one word of a job the leak scan looks for in any text (a value
        # of letters only is looked for there from 12 letters on, Test-RdaMaskedOutputLeak).
        @{ Case = 'beside a tag value equal to a word of a job'; Tag = 'OneHourInactivity' }
    ) {
        $Zip = & $script:Change @{ 'Inventory_*.json' = { param($T) $T = script:Add-RdaTestFabricSection $T $script:FabricSectionJson; if ($Tag) { $T = $T.Replace('"Value":"cc-demo"', ('"Value":"{0}"' -f $Tag)) }; $T } }
        $PlainMembers = script:Read-Zip $Zip
        $InvName = @($PlainMembers.Keys | Where-Object { $_ -like 'Inventory_*' })[0]
        $PlainMembers[$InvName].Contains('"FabricCapacities":' + $script:FabricSectionJson) | Should -BeTrue -Because 'the section is in the plain report'
        if ($Tag) { $PlainMembers[$InvName].Contains(('"Value":"{0}"' -f $Tag)) | Should -BeTrue -Because 'the tag value is in the plain report' }
        $Plain = @((ConvertFrom-RdaJsonText -Text $PlainMembers[$InvName])['FabricCapacities'])
        $Plain.Count | Should -Be 3

        $MaskedOut = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $R = script:Invoke-Protect -Path $Zip -Out $MaskedOut
        $R.ExitCode | Should -Be 0 -Because ($R.Text -join ' | ')
        $Folder = @(Get-ChildItem -LiteralPath $MaskedOut -Directory)[0].FullName
        $MZip = @(Get-ChildItem -LiteralPath $Folder -Filter 'ResourcesReport_*.zip')[0].FullName
        $DPath = @(Get-ChildItem -LiteralPath $Folder -Filter 'ObfuscationDictionary_*.json')[0].FullName
        $Dict = Read-RdaJsonFile -Path $DPath
        $Text = (script:Read-Zip $MZip)[$InvName]
        $Out = @((ConvertFrom-RdaJsonText -Text $Text)['FabricCapacities'])
        $Out.Count | Should -Be $Plain.Count
        for ($i = 0; $i -lt $Plain.Count; $i++)
        {
            $P = $Plain[$i]; $O = $Out[$i]
            $Dict.ResourceIdMap[$O['ID']] | Should -BeExactly $P['ID'] -Because "row $i's masked id maps back to its plain id"
            foreach ($K in 'Name', 'ResourceGroup', 'Subscription') { $O[$K] | Should -Not -BeExactly $P[$K] -Because "row $i's $K is masked" }
            $Keep = $P.Clone(); $Back = $O.Clone()
            foreach ($K in 'ID', 'Name', 'ResourceGroup', 'Subscription') { $Keep.Remove($K); $Back.Remove($K) }
            (script:ConvertTo-SortedJson $Back) | Should -BeExactly (script:ConvertTo-SortedJson $Keep) -Because "row $i keeps every other field as written"
        }
        # Each job list as the collector writes it: a job's keys in the collector's order, a list of one or none a list.
        foreach ($Jobs in $script:FabricJobLists)
        {
            ([regex]::Matches($Text, [regex]::Escape('"AirflowJobs":' + $Jobs))).Count | Should -Be 1 -Because "the masked inventory holds the job list $Jobs as written"
        }
        $Text | Should -Not -Match 'fabcapdemo|rg-demo|Demo Subscription'
        if ($Tag) { $Text.Contains(('"Value":"{0}"' -f $Tag)) | Should -BeFalse -Because 'the tag value is masked' }

        $RevZip = Join-Path $MaskedOut 'revealed.zip'
        & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InputZip $MZip -DictionaryPath $DPath -All -OutputZip $RevZip *> $null
        $LASTEXITCODE | Should -Be 0 -Because 'Reveal ends with exit code 0'
        $RevText = (script:Read-Zip $RevZip)[$InvName]
        $Rev = @((ConvertFrom-RdaJsonText -Text $RevText)['FabricCapacities'])
        (script:ConvertTo-SortedJson $Rev) | Should -BeExactly (script:ConvertTo-SortedJson $Plain) -Because 'Reveal gives the section back as the plain report holds it'
        foreach ($Jobs in $script:FabricJobLists)
        {
            ([regex]::Matches($RevText, [regex]::Escape('"AirflowJobs":' + $Jobs))).Count | Should -Be 1 -Because "the revealed inventory holds the job list $Jobs as the plain one does"
        }
    }
}

Describe 'Get-RdaFullIdInValue' {
    It 'finds a full id in any text inside a value, in each form, and walks a large metric list fast' {
        $Id = '/subscriptions/0fa1c2d3-0000-4000-8000-00000000abcd/resourcegroups/rg-x/providers/microsoft.compute/disks/disk-x'
        $Value = @{ A = "($Id)"; B = @("u=https://h$($Id)?api-version=1", 7, $null); C = @{ D = [uri]::EscapeDataString($Id) }; E = $Id.Substring(1) + '#frag' }
        $Found = @(Get-RdaFullIdInValue -Value $Value)
        $Found.Count | Should -Be 4
        @($Found | Sort-Object -Unique) | Should -Be @($Id)
        # A group name with parentheses, and an id encoded twice.
        $Paren = '/subscriptions/0fa1c2d3-0000-4000-8000-00000000abcd/resourcegroups/rg(1)/providers/microsoft.compute/disks/disk-y'
        @(Get-RdaFullIdInValue -Value @("see ($Paren) now")) | Should -Be @($Paren)
        @(Get-RdaFullIdInValue -Value @([uri]::EscapeDataString([uri]::EscapeDataString($Id)))) | Should -Contain $Id
        $Four = $Id; for ($k = 0; $k -lt 11; $k++) { $Four = [uri]::EscapeDataString($Four) }
        @(Get-RdaFullIdInValue -Value @($Four)) | Should -Contain $Id
        # An id used as a key.
        @(Get-RdaFullIdInValue -Value @{ Identities = @{ $Id = @{} } }) | Should -Contain $Id
        $Records = @(for ($i = 0; $i -lt 1000; $i++) { @{ ID = $Id; Metric = 'Percentage CPU'; MetricSeries = [object[]][double[]](1..720) } })
        $Watch = [System.Diagnostics.Stopwatch]::StartNew()
        @(Get-RdaFullIdInValue -Value $Records).Count | Should -Be 1000
        $Watch.Elapsed.TotalSeconds | Should -BeLessThan 5
    }
}

Describe 'Protect-RdaReport.ps1 writes the rows whose usage is not counted as a live -Obfuscate run writes them' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        # The same estate with one usage row of a negative quantity, one with an empty MeterId
        # and one with no InstanceData (an empty ResourceId).
        $script:PlainOdd = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain -DroppedRows
        $script:LiveOdd = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -DroppedRows
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectOdd_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        $script:OddOut = Join-Path $script:Work 'masked'
        $script:OddRun = script:Invoke-Protect -Path $script:PlainOdd.ZipPath -Out $script:OddOut
        $Folder = @(Get-ChildItem -LiteralPath $script:OddOut -Directory -ErrorAction SilentlyContinue)[0]
        $script:OddZip = if ($null -ne $Folder) { @(Get-ChildItem -LiteralPath $Folder.FullName -Filter 'ResourcesReport_*.zip')[0].FullName } else { $null }
        $script:OddDict = if ($null -ne $Folder) { @(Get-ChildItem -LiteralPath $Folder.FullName -Filter 'ObfuscationDictionary_*.json')[0].FullName } else { $null }
        # The consumption CSV text of a report zip.
        $script:CsvText = {
            param([string]$Zip)
            $M = script:Read-Zip $Zip
            $M[@($M.Keys | Where-Object { $_ -like 'Consumption_*.csv' })[0]]
        }
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainOdd
        Remove-RdaTestReportZip $script:LiveOdd
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'gives the same bytes for a row with <Label>, tokens aside, and the same values through each side''s dictionary' -ForEach @(
        @{ Label = 'a negative Quantity'; Pick = { param($R) $R.Quantity -eq '-24' } }
        @{ Label = 'an empty MeterId'; Pick = { param($R) $R.MeterId -eq '' } }
        @{ Label = 'an empty ResourceId'; Pick = { param($R) $R.ResourceLocation -eq '' } }
    ) {
        $script:PlainOdd.Exit | Should -Be 0 -Because $script:PlainOdd.Console
        $script:LiveOdd.Exit | Should -Be 0 -Because $script:LiveOdd.Console
        $script:OddRun.ExitCode | Should -Be 0 -Because ($script:OddRun.Text -join ' | ')
        $Lines = @{}
        $Index = @{}
        foreach ($Side in 'Live', 'Offline')
        {
            $Zip = if ($Side -eq 'Live') { $script:LiveOdd.ZipPath } else { $script:OddZip }
            $Text = & $script:CsvText $Zip
            $Lines[$Side] = @($Text -split "`r?`n" | Where-Object { $_ -ne '' })
            $Rows = @($Text | ConvertFrom-Csv)
            $Index[$Side] = @(for ($I = 0; $I -lt $Rows.Count; $I++) { if (& $Pick $Rows[$I]) { $I } })
            $Index[$Side].Count | Should -Be 1 -Because "the $Side report holds one row with $Label"
        }
        $Index['Offline'][0] | Should -Be $Index['Live'][0] -Because 'the row keeps its place'
        $Lines['Offline'][0] | Should -BeExactly $Lines['Live'][0] -Because 'the header is the run''s'
        # The same bytes, each token (the two sides' tokens differ by design) written as <t>.
        $T = (Get-RdaTokenPattern).TrimStart('^').TrimEnd('$')
        $Bytes = foreach ($Side in 'Live', 'Offline') { , [Text.Encoding]::UTF8.GetBytes(($Lines[$Side][$Index[$Side][0] + 1] -replace $T, '<t>')) }
        [Convert]::ToBase64String($Bytes[1]) | Should -BeExactly ([Convert]::ToBase64String($Bytes[0])) -Because ('offline = live for a row with ' + $Label)
        # Every other line too: the header and each row, the same bytes, tokens aside.
        $Lines['Offline'].Count | Should -Be $Lines['Live'].Count -Because 'both files hold the same rows'
        for ($L = 0; $L -lt $Lines['Live'].Count; $L++)
        {
            ($Lines['Offline'][$L] -replace $T, '<t>') | Should -BeExactly ($Lines['Live'][$L] -replace $T, '<t>') -Because ('offline = live on line {0} of the consumption file' -f ($L + 1))
        }
        # And through each side's own dictionary, the same values.
        $Live = script:Get-UnmaskedReport $script:LiveOdd.ZipPath $script:LiveOdd.DictionaryPath
        $Offline = script:Get-UnmaskedReport $script:OddZip $script:OddDict
        script:ConvertTo-SortedJson $Offline['Consumption'][$Index['Offline'][0]] | Should -BeExactly (script:ConvertTo-SortedJson $Live['Consumption'][$Index['Live'][0]])
    }

    It 'names each kind with its count, by row number and masked id only' {
        $Text = @($script:OddRun.Text)
        $Rows = @((& $script:CsvText $script:OddZip) | ConvertFrom-Csv)
        # The row with no InstanceData has no id: it is named "no id", never by the id the
        # mask writes for it.
        foreach ($Kind in @(@{ Text = 'a negative Quantity'; Row = 1 }, @{ Text = 'an empty MeterId'; Row = 2 }, @{ Text = 'an empty ResourceId'; Row = $Rows.Count; Id = 'no id' }))
        {
            $Line = @($Text | Where-Object { $_ -like ('  1 row has {0}: *' -f $Kind.Text) })
            $Line.Count | Should -Be 1 -Because ($Text -join ' | ')
            $Id = if ($Kind.Id) { $Kind.Id } else { $Rows[$Kind.Row - 1].ResourceId }
            $Line[0] | Should -BeExactly ('  1 row has {0}: row {1} ({2})' -f $Kind.Text, $Kind.Row, $Id)
        }
        $Rows[$Rows.Count - 1].ResourceLocation | Should -Be '' -Because 'the last row is the one with no InstanceData'
        $Named = ($Text | Where-Object { $_ -match 'row has|is not counted' }) -join "`n"
        foreach ($Real in 'rg-demo', '12345678-1234-1234-1234-123456789012', 'vm-demo', 'osdisk-vm-demo', 'Consumption_') { $Named.Contains($Real) | Should -BeFalse -Because "'$Real' is a real value or a file name" }
    }

    It 'has a live run, plain and masked, count and name those rows too, as it writes them unchanged' {
        foreach ($Run in $script:PlainOdd, $script:LiveOdd)
        {
            $Run.Console | Should -Match 'Consumption for [^\r\n]+: 1 written row\(s\) have a negative Quantity, 1 an empty MeterId and 1 an empty ResourceId\. They are written as Azure gave them, but their usage is not counted' -Because $Run.Console
        }
    }
}

Describe 'Protect-RdaReport.ps1 masks a Marketplace row as a live -Obfuscate run writes it' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        # The same estate with one Claude record from the Marketplace usage API, which the
        # usage pages also give as a row with only a meter id.
        $script:PlainMp = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain -Marketplace
        $script:LiveMp = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Marketplace
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectMp_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        $script:MpOut = Join-Path $script:Work 'masked'
        $script:MpRun = script:Invoke-Protect -Path $script:PlainMp.ZipPath -Out $script:MpOut
        $Folder = @(Get-ChildItem -LiteralPath $script:MpOut -Directory -ErrorAction SilentlyContinue)[0]
        $script:MpZip = if ($null -ne $Folder) { @(Get-ChildItem -LiteralPath $Folder.FullName -Filter 'ResourcesReport_*.zip')[0].FullName } else { $null }
        $script:MpDict = if ($null -ne $Folder) { @(Get-ChildItem -LiteralPath $Folder.FullName -Filter 'ObfuscationDictionary_*.json')[0].FullName } else { $null }
        # The consumption CSV text of a report zip.
        $script:CsvText = {
            param([string]$Zip)
            $M = script:Read-Zip $Zip
            $M[@($M.Keys | Where-Object { $_ -like 'Consumption_*.csv' })[0]]
        }
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainMp
        Remove-RdaTestReportZip $script:LiveMp
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'has the Marketplace row in the plain report, every tag kept, and not the row with only a meter id' {
        $script:PlainMp.Exit | Should -Be 0 -Because $script:PlainMp.Console
        $Rows = @((& $script:CsvText $script:PlainMp.ZipPath) | ConvertFrom-Csv)
        $Mp = @($Rows | Where-Object { $_.MeterCategory -ceq 'SaaS' })
        $Mp.Count | Should -Be 1
        $Mp[0].Tags | Should -BeExactly '{"deployment":"dep-claude-demo","model":"claude-sonnet-5","usage_type":"input-tokens","owner":"team-demo"}'
        $Mp[0].DeploymentSku | Should -BeExactly 'GlobalStandard'
        $Mp[0].ResourceLocation | Should -BeExactly 'eastus'
        @($Rows | Where-Object { $_.MeterId -ceq 'claude-consumption-units' }).Count | Should -Be 1 -Because 'the usage pages'' row of the same usage is left out'
    }

    It 'gives the same bytes on every line of the consumption file, tokens aside, and the same values through each side''s dictionary' {
        $script:LiveMp.Exit | Should -Be 0 -Because $script:LiveMp.Console
        $script:MpRun.ExitCode | Should -Be 0 -Because ($script:MpRun.Text -join ' | ')
        $T = (Get-RdaTokenPattern).TrimStart('^').TrimEnd('$')
        $Lines = @{}
        foreach ($Side in 'Live', 'Offline')
        {
            $Zip = if ($Side -eq 'Live') { $script:LiveMp.ZipPath } else { $script:MpZip }
            $Lines[$Side] = @((& $script:CsvText $Zip) -split "`r?`n" | Where-Object { $_ -ne '' })
        }
        $Lines['Offline'].Count | Should -Be $Lines['Live'].Count -Because 'both files hold the same rows'
        for ($L = 0; $L -lt $Lines['Live'].Count; $L++)
        {
            ($Lines['Offline'][$L] -replace $T, '<t>') | Should -BeExactly ($Lines['Live'][$L] -replace $T, '<t>') -Because ('offline = live on line {0} of the consumption file' -f ($L + 1))
        }
        $Live = script:Get-UnmaskedReport $script:LiveMp.ZipPath $script:LiveMp.DictionaryPath
        $Offline = script:Get-UnmaskedReport $script:MpZip $script:MpDict
        $At = @(for ($I = 0; $I -lt $Live['Consumption'].Count; $I++) { if ($Live['Consumption'][$I]['MeterCategory'] -ceq 'SaaS') { $I } })
        $At.Count | Should -Be 1
        script:ConvertTo-SortedJson $Offline['Consumption'][$At[0]] | Should -BeExactly (script:ConvertTo-SortedJson $Live['Consumption'][$At[0]])
    }

    It 'keeps only the model and usage type tags, and no part of the account''s id' {
        $Text = & $script:CsvText $script:MpZip
        $Mp = @($Text | ConvertFrom-Csv | Where-Object { $_.MeterCategory -ceq 'SaaS' })
        $Mp.Count | Should -Be 1
        $Mp[0].Tags | Should -BeExactly '{"model":"claude-sonnet-5","usage_type":"input-tokens"}'
        foreach ($Real in 'dep-claude-demo', 'team-demo', 'foundry-demo', 'rg-demo', '12345678-1234-1234-1234-123456789012') { $Text.Contains($Real) | Should -BeFalse -Because "'$Real' is a real value" }
    }
}

Describe 'Protect-RdaReport.ps1 masks the row of a Marketplace record without a meter id as a live -Obfuscate run writes it' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        $script:PlainNm = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain -Marketplace -NoMeterId
        $script:LiveNm = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Marketplace -NoMeterId
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectNm_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        $Out = Join-Path $script:Work 'masked'
        $script:NmRun = script:Invoke-Protect -Path $script:PlainNm.ZipPath -Out $Out
        $Folder = @(Get-ChildItem -LiteralPath $Out -Directory -ErrorAction SilentlyContinue)[0]
        $script:NmZip = if ($null -ne $Folder) { @(Get-ChildItem -LiteralPath $Folder.FullName -Filter 'ResourcesReport_*.zip')[0].FullName } else { $null }
        # The lines of the consumption CSV of a report zip.
        $script:CsvLines = {
            param([string]$Zip)
            $M = script:Read-Zip $Zip
            @($M[@($M.Keys | Where-Object { $_ -like 'Consumption_*.csv' })[0]] -split "`r?`n" | Where-Object { $_ -ne '' })
        }
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainNm
        Remove-RdaTestReportZip $script:LiveNm
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'has the row in the plain report in place of the row with only a meter id, its tags and deployment type empty' {
        $script:PlainNm.Exit | Should -Be 0 -Because $script:PlainNm.Console
        $Rows = @((& $script:CsvLines $script:PlainNm.ZipPath) | ConvertFrom-Csv)
        $Claude = @($Rows | Where-Object { $_.MeterId -ceq 'claude-consumption-units' })
        $Claude.Count | Should -Be 1
        $Claude[0].MeterCategory | Should -BeExactly 'SaaS'
        $Claude[0].MeterName | Should -BeExactly 'Claude in Microsoft Foundry (Anthropic hosted) - claude-ccu-anthropic-hosted-plan - claude-consumption-units'
        $Claude[0].Quantity | Should -BeExactly '24'
        $Claude[0].UsageStartTime | Should -BeExactly $Rows[0].UsageStartTime
        $Claude[0].UsageEndTime | Should -BeExactly $Rows[0].UsageEndTime
        $Claude[0].Tags | Should -BeExactly ''
        $Claude[0].DeploymentSku | Should -BeExactly ''
        $script:PlainNm.Console | Should -Match ([regex]::Escape('2 record(s) read, 1 written, 1 not written: 1 monthly plan charge(s), 0 with no matching usage row.'))
    }

    It 'gives the same bytes on every line of the consumption file, tokens aside, and no real name' {
        $script:LiveNm.Exit | Should -Be 0 -Because $script:LiveNm.Console
        $script:NmRun.ExitCode | Should -Be 0 -Because ($script:NmRun.Text -join ' | ')
        $T = (Get-RdaTokenPattern).TrimStart('^').TrimEnd('$')
        $Live = & $script:CsvLines $script:LiveNm.ZipPath
        $Offline = & $script:CsvLines $script:NmZip
        $Offline.Count | Should -Be $Live.Count -Because 'both files hold the same rows'
        for ($L = 0; $L -lt $Live.Count; $L++)
        {
            ($Offline[$L] -replace $T, '<t>') | Should -BeExactly ($Live[$L] -replace $T, '<t>') -Because ('offline = live on line {0} of the consumption file' -f ($L + 1))
        }
        @($Live | ConvertFrom-Csv | Where-Object { $_.MeterCategory -ceq 'SaaS' }).Count | Should -Be 1
        foreach ($Text in ($Live -join "`n"), ($Offline -join "`n"))
        {
            foreach ($Real in 'foundry-demo', 'rg-demo', 'saas-demo', '12345678-1234-1234-1234-123456789012') { $Text.Contains($Real) | Should -BeFalse -Because "'$Real' is a real value" }
        }
    }
}

# A run names its folder and every file after its -ReportName, ResourcesReport when it is not given
# (ResourceInventory.ps1: the folder <Name><stamp> is $Global:FolderName, <Name>_<stamp>.zip and .html and
# Inventory_/Metrics_/Consumption_<Name>_<stamp>.* are set in InitializeInventoryProcessing, the page title is
# $ReportTitle, the dictionary $Global:DictionaryFile). A -Obfuscate run keeps the name as written; the mask of a plain report of that name keeps it so.
Describe 'Protect-RdaReport.ps1 masks a report made with -ReportName as a run of that name masks it' {
    BeforeAll {
        . (Join-Path $PSScriptRoot 'Helpers/SyntheticReportZip.ps1')
        # The name the README tells a customer to give.
        $script:Name = 'CompanyName'
        $script:PlainNamed = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -Plain -ReportName $script:Name
        $script:LiveNamed = New-RdaSyntheticReportZip -RepoRoot $script:RepoRoot -TestsRoot $PSScriptRoot -ReportName $script:Name
        $script:Work = Join-Path ([IO.Path]::GetTempPath()) ('RdaProtectName_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $script:Work | Out-Null
        # <Name>_<stamp>.zip: the run's stamp.
        $script:StampOf = { param([string]$Zip, [string]$Name) (Split-Path -Leaf $Zip) -replace ('^' + [regex]::Escape($Name) + '_(.+)\.zip$'), '$1' }
        $script:Stamp = & $script:StampOf $script:PlainNamed.ZipPath $script:Name
        # The plain report of the same run as a run of another name writes it: each file named after that name
        # (and, given -NewSub, with its subscription named so in every file).
        $script:Renamed = {
            param([string]$NewName, [string]$NewSub)
            $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
            Copy-Item -LiteralPath $script:PlainNamed.ZipPath -Destination $Copy
            $Archive = [System.IO.Compression.ZipFile]::Open($Copy, 'Update')
            try
            {
                foreach ($Entry in @($Archive.Entries))
                {
                    $R = [IO.StreamReader]::new($Entry.Open()); $Text = $R.ReadToEnd(); $R.Dispose()
                    if ($NewSub) { $Text = $Text.Replace('Demo Subscription', $NewSub) }
                    $NewEntry = $Entry.FullName.Replace(($script:Name + '_' + $script:Stamp), ($NewName + '_' + $script:Stamp))
                    $Entry.Delete()
                    $E = $Archive.CreateEntry($NewEntry); $W = [IO.StreamWriter]::new($E.Open()); $W.Write($Text); $W.Dispose()
                }
            }
            finally { $Archive.Dispose() }
            $Copy
        }
        # The masked report of a plain zip: the run, and the folder, report zip and dictionary of the name.
        $script:MaskNamed = {
            param([string]$Zip, [string]$Name)
            $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
            $Run = script:Invoke-Protect -Path $Zip -Out $Out
            $Folder = Join-Path $Out ($Name + $script:Stamp)
            [pscustomobject]@{ Run = $Run; Out = $Out; Folder = $Folder; Zip = (Join-Path $Folder ('{0}_{1}.zip' -f $Name, $script:Stamp)); Dict = (Join-Path $Folder ('ObfuscationDictionary_{0}_{1}.json' -f $Name, $script:Stamp)) }
        }
        $script:Masked = & $script:MaskNamed $script:PlainNamed.ZipPath $script:Name
    }
    AfterAll {
        Remove-RdaTestReportZip $script:PlainNamed
        Remove-RdaTestReportZip $script:LiveNamed
        if ($script:Work) { Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'keeps the report name in the folder, the report zip, its files, the dictionary and the page title, as the live -Obfuscate run of that name does' {
        $script:PlainNamed.Exit | Should -Be 0 -Because $script:PlainNamed.Console
        $script:LiveNamed.Exit | Should -Be 0 -Because $script:LiveNamed.Console
        $script:Masked.Run.ExitCode | Should -Be 0 -Because ($script:Masked.Run.Text -join ' | ')
        # The live run's own layout.
        $LiveStamp = & $script:StampOf $script:LiveNamed.ZipPath $script:Name
        (Split-Path -Leaf $script:LiveNamed.ZipPath) | Should -BeExactly ('{0}_{1}.zip' -f $script:Name, $LiveStamp)
        # (A run given no -OutputDirectory keeps them in its folder <Name><stamp>, $Global:FolderName in ResourceInventory.ps1; this one was given one.)
        (Split-Path -Leaf $script:LiveNamed.DictionaryPath) | Should -BeExactly ('ObfuscationDictionary_{0}_{1}.json' -f $script:Name, $LiveStamp)
        # The mask's: the same, at the plain run's stamp.
        @(Get-ChildItem -LiteralPath $script:Masked.Out -Force | ForEach-Object { $_.Name }) | Should -Be @($script:Name + $script:Stamp)
        Test-Path -LiteralPath $script:Masked.Zip -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $script:Masked.Dict -PathType Leaf | Should -BeTrue
        $Members = script:Read-Zip $script:Masked.Zip
        $LiveMembers = script:Read-Zip $script:LiveNamed.ZipPath
        @($Members.Keys | Sort-Object) | Should -Be @($LiveMembers.Keys | ForEach-Object { $_.Replace($LiveStamp, $script:Stamp) } | Sort-Object)
        @($Members.Keys) | Should -Be @((script:Read-Zip $script:PlainNamed.ZipPath).Keys)
        # The page's heading and title name the report as the live page does.
        $Page = $Members[('{0}_{1}.html' -f $script:Name, $script:Stamp)]
        $LivePage = $LiveMembers[('{0}_{1}.html' -f $script:Name, $LiveStamp)]
        $Heading = '<h1>Azure Resource Inventory - {0}</h1>' -f $script:Name
        $LivePage.Contains($Heading) | Should -BeTrue -Because 'the live page is headed with the report name'
        $Page.Contains($Heading) | Should -BeTrue -Because 'the masked page is headed as the live page'
        $LivePage | Should -Match ('<title>Azure Resource Inventory - {0} - ' -f [regex]::Escape($script:Name))
        $Page | Should -Match ('<title>Azure Resource Inventory - {0} - ' -f [regex]::Escape($script:Name))
        @($script:Masked.Run.Text | Where-Object { $_ -like 'Masked report (safe to share): *' }) | Should -Be @('Masked report (safe to share): ' + $script:Masked.Zip)
    }

    It 'writes what the live -Obfuscate run of that name writes, value for value through each side''s own dictionary' {
        $Offline = script:Get-UnmaskedReport $script:Masked.Zip $script:Masked.Dict
        $Live = script:Get-UnmaskedReport $script:LiveNamed.ZipPath $script:LiveNamed.DictionaryPath
        @($Offline.Keys | Sort-Object) | Should -Be @($Live.Keys | Sort-Object)
        # As on the synthetic estate of the default name: offline writes 'obfuscated' for the Front Door policy.
        script:Compare-Unmasked $Live $Offline -SkipField 'Frontdoor.WebApplicationFirewall' | Should -BeNullOrEmpty
    }

    It 'is mapped back, under its report name, by the command the mask prints, Reveal.ps1 -InventoryRoot on the output folder' {
        $Printed = @($script:Masked.Run.Text | Where-Object { $_ -like 'To map it back: *' })
        $Printed | Should -Be @("To map it back: ./Reveal.ps1 -InventoryRoot '{0}'" -f $script:Masked.Out)
        $Inner = '{0}_{1}.zip' -f $script:Name, $script:Stamp
        $PlainReport = script:Get-UnmaskedReportFromPlain $script:PlainNamed.ZipPath
        # Every field, into a zip beside the output folder.
        $AllZip = Join-Path $script:Work 'revealed-all.zip'
        $Text = & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InventoryRoot $script:Masked.Out -All -OutputZip $AllZip -StagingDirectory (Join-Path $script:Work 'revealed-all-staging') 2>&1 | ForEach-Object { [string]$_ }
        $LASTEXITCODE | Should -Be 0 -Because ($Text -join ' | ')
        $Ex = Join-Path $script:Work 'revealed-all'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($AllZip, $Ex)
        @(Get-ChildItem -LiteralPath $Ex -Force | ForEach-Object { $_.Name }) | Should -Be @($Inner)
        $Back = script:Get-UnmaskedReportFromPlain (Join-Path $Ex $Inner)
        # Every field but a value a masked run keeps nowhere (as on the synthetic estate of the default name).
        script:Compare-Unmasked $PlainReport $Back -SkipField 'Frontdoor.WebApplicationFirewall', 'Databricks.StorageAccount', 'PublicIP.AssociatedResource', 'SQLMI.InstancePoolName' | Should -BeNullOrEmpty
        # The command as printed, run where it is printed to be run (the folder of Reveal.ps1).
        $Command = "Set-Location -LiteralPath '{0}'; {1}; exit `$LASTEXITCODE" -f $script:RepoRoot, ($Printed[0] -replace '^To map it back: ', '')
        $Text = & $script:Pwsh -NoProfile -NonInteractive -Command $Command 2>&1 | ForEach-Object { [string]$_ }
        $LASTEXITCODE | Should -Be 0 -Because ($Text -join ' | ')
        $Outer = @(Get-ChildItem -LiteralPath $script:Masked.Out -Filter 'AllSubscriptions_Revealed_*.zip' -File)
        $Outer.Count | Should -Be 1 -Because ($Text -join ' | ')
        $Ex2 = Join-Path $script:Work 'revealed-printed'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($Outer[0].FullName, $Ex2)
        @(Get-ChildItem -LiteralPath $Ex2 -Force | ForEach-Object { $_.Name }) | Should -Be @($Inner)
        # Its default fields: the subscription and group names come back, a resource name stays masked.
        $Inv = (script:Get-UnmaskedReportFromPlain (Join-Path $Ex2 $Inner))['Inventory']
        $Vm = @($Inv['VirtualMachines'] | Where-Object { $_['ResourceGroup'] -eq 'rg-demo' })
        $Vm.Count | Should -BeGreaterThan 0
        $Vm[0]['Subscription'] | Should -BeExactly 'Demo Subscription'
        $Vm[0]['Name'] | Should -Match (Get-RdaTokenPattern)
    }

    It 'masks a report made with -ReportName ''<NewName>'' under that name, as written, and Reveal maps it back' -ForEach @(
        @{ NewName = 'Contoso (EU)' }
        @{ NewName = 'Acme_Corp-2' }
        @{ NewName = 'ResourcesReport_Old' }
        @{ NewName = 'Société Générale' }
    ) {
        $M = & $script:MaskNamed (& $script:Renamed $NewName) $NewName
        $M.Run.ExitCode | Should -Be 0 -Because ($M.Run.Text -join ' | ')
        @(Get-ChildItem -LiteralPath $M.Out -Force | ForEach-Object { $_.Name }) | Should -Be @($NewName + $script:Stamp)
        Test-Path -LiteralPath $M.Dict -PathType Leaf | Should -BeTrue
        $Members = script:Read-Zip $M.Zip
        @($Members.Keys) | Should -Be @((script:Read-Zip $script:PlainNamed.ZipPath).Keys | ForEach-Object { $_.Replace(($script:Name + '_'), ($NewName + '_')) })
        $Members[('{0}_{1}.html' -f $NewName, $script:Stamp)].Contains(('<h1>Azure Resource Inventory - {0}</h1>' -f (ConvertTo-HtmlSafe $NewName))) | Should -BeTrue
        $AllZip = Join-Path $M.Out 'revealed.zip'
        $Text = & $script:Pwsh -NoProfile -NonInteractive -File (Join-Path $script:RepoRoot 'Reveal.ps1') -InventoryRoot $M.Out -All -OutputZip $AllZip -StagingDirectory (Join-Path $M.Out 'staging') 2>&1 | ForEach-Object { [string]$_ }
        $LASTEXITCODE | Should -Be 0 -Because ($Text -join ' | ')
        $Ex = Join-Path $M.Out 'revealed'
        [System.IO.Compression.ZipFile]::ExtractToDirectory($AllZip, $Ex)
        @(Get-ChildItem -LiteralPath $Ex -Force | ForEach-Object { $_.Name }) | Should -Be @('{0}_{1}.zip' -f $NewName, $script:Stamp)
    }

    # The leak scan reads file names too (Test-RdaMaskedOutputLeak), and the page names the report: a name that
    # holds a real value the scan looks for is refused. The message names the report as the run names it, so
    # it holds the name it was given, and no other real value.
    It 'refuses a report made with a -ReportName that holds <Case> of the report, exit 1, leaving no output folder' -ForEach @(
        @{ Case = 'a resource group name'; NewName = 'rg-demo' }
        @{ Case = 'a resource name'; NewName = 'vm-demo' }
        @{ Case = 'a resource name and a word of its own'; NewName = 'Acme vm-demo' }
        @{ Case = 'the subscription id'; NewName = '12345678-1234-1234-1234-123456789012' }
    ) {
        $M = & $script:MaskNamed (& $script:Renamed $NewName) $NewName
        $M.Run.ExitCode | Should -Be 1 -Because ($M.Run.Text -join ' | ')
        $Said = $M.Run.Text -join "`n"
        $Said | Should -Match 'A real name or id is still in'
        Test-Path -LiteralPath $M.Out | Should -BeFalse
        $Said.Replace($NewName, '<name>') | Should -Not -Match 'rg-demo|vm-demo|Demo Subscription|12345678-1234' -Because 'the message names no real value but the report name it was given'
    }

    # A subscription name is not a value the leak scan looks for (it is free text), so a report name that holds
    # one is refused on its own, before anything is written, with a message that names neither.
    It 'refuses a report made with a -ReportName that holds a subscription name of the report (<Case>), exit 1, leaving no output folder' -ForEach @(
        @{ Case = 'the name as it is'; NewName = 'Demo Subscription'; NewSub = '' }
        @{ Case = 'the name in another case, with words of its own'; NewName = 'Acme DEMO SUBSCRIPTION Group'; NewSub = '' }
        @{ Case = 'the name across its edge with the stamp, as the folder <name><stamp> shows it'; NewName = 'Acme'; NewSub = 'Acme{0}' }
        @{ Case = 'the name across its edge with Inventory_, as the inventory file name shows it'; NewName = 'Acme'; NewSub = 'Inventory_Acme' }
        @{ Case = 'resourcesreport, the name a run gives when -ReportName is not given only case for case'; NewName = 'resourcesreport'; NewSub = 'SourcesReport' }
    ) {
        # {0}: the first four figures of the stamp (the year the run was made).
        $Given = $NewSub.Replace('{0}', $script:Stamp.Substring(0, 4))
        $Sub = if ($Given) { $Given } else { 'Demo Subscription' }
        $M = & $script:MaskNamed (& $script:Renamed $NewName $Given) $NewName
        $M.Run.ExitCode | Should -Be 1 -Because ($M.Run.Text -join ' | ')
        $Said = $M.Run.Text -join "`n"
        $Said | Should -Match ([regex]::Escape('The report name holds a subscription name of the report, a value of the customer''s'))
        $Said | Should -Not -Match 'A real name or id is still in'
        Test-Path -LiteralPath $M.Out | Should -BeFalse
        $Said.Replace($NewName, '<name>') | Should -Not -Match ('rg-demo|vm-demo|12345678-1234|' + [regex]::Escape($Sub)) -Because 'the message names no real value but the report name it was given'
    }

    It 'takes a report made with a -ReportName that holds no subscription name of the report (<Case>), under that name' -ForEach @(
        @{ Case = 'a word of the subscription name only'; NewName = 'Subscription Team'; NewSub = '' }
        @{ Case = 'a subscription named as text every report''s file names hold'; NewName = 'CompanyName'; NewSub = 'Inventory' }
        @{ Case = 'ResourcesReport, the name a run gives when -ReportName is not given, with a subscription name it holds'; NewName = 'ResourcesReport'; NewSub = 'SourcesReport' }
    ) {
        $M = & $script:MaskNamed (& $script:Renamed $NewName $NewSub) $NewName
        $M.Run.ExitCode | Should -Be 0 -Because ($M.Run.Text -join ' | ')
        @(Get-ChildItem -LiteralPath $M.Out -Force | ForEach-Object { $_.Name }) | Should -Be @($NewName + $script:Stamp)
        Test-Path -LiteralPath $M.Zip -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $M.Dict -PathType Leaf | Should -BeTrue
    }

    It 'Test-RdaReportNameHolds finds a value <Case> (<Holds>)' -ForEach @(
        @{ Case = 'that is the name'; Name = 'Acme'; Value = 'Acme'; Holds = $true }
        @{ Case = 'that is the name in another case'; Name = 'Acme'; Value = 'aCME'; Holds = $true }
        @{ Case = 'that is a part of the name'; Name = 'Acme Corp'; Value = 'Corp'; Holds = $true }
        @{ Case = 'across the stamp, as the folder <name><stamp>'; Name = 'Acme'; Value = 'Acme2026'; Holds = $true }
        @{ Case = 'across the stamp, as <name>_<stamp>'; Name = 'Acme'; Value = 'e_20261121'; Holds = $true }
        @{ Case = 'across Inventory_'; Name = 'Acme'; Value = 'Inventory_A'; Holds = $true }
        @{ Case = 'across Metrics_'; Name = 'Acme'; Value = 'Metrics_Acme'; Holds = $true }
        @{ Case = 'across Consumption_'; Name = 'Acme'; Value = 'Consumption_A'; Holds = $true }
        @{ Case = 'across Diagnostics_'; Name = 'Acme'; Value = 'Diagnostics_Acme'; Holds = $true }
        @{ Case = 'across ObfuscationDictionary_'; Name = 'Acme'; Value = 'ObfuscationDictionary_Acme'; Holds = $true }
        @{ Case = 'across the page title before the name'; Name = 'Acme'; Value = 'Inventory - Acme'; Holds = $true }
        @{ Case = 'across the page title after the name'; Name = 'Acme'; Value = 'Acme - '; Holds = $true }
        @{ Case = 'that is empty'; Name = 'Acme'; Value = ''; Holds = $false }
        @{ Case = 'of white space only'; Name = 'Acme Corp'; Value = ' '; Holds = $false }
        @{ Case = 'of the text before the name only'; Name = 'Acme'; Value = 'Inventory_'; Holds = $false }
        @{ Case = 'of the stamp only'; Name = 'Acme'; Value = '_20261121'; Holds = $false }
        @{ Case = 'of the page title only'; Name = 'Acme'; Value = 'Azure Resource Inventory - '; Holds = $false }
        @{ Case = 'longer than the name, not across its edge'; Name = 'Acme'; Value = 'Acme Corp'; Holds = $false }
        @{ Case = 'of the name and a mark no name made of it puts beside it'; Name = 'Acme'; Value = 'Acme-'; Holds = $false }
    ) {
        Test-RdaReportNameHolds -ReportName $Name -Stamp '20261121125000' -Value $Value | Should -Be $Holds
    }

    It 'refuses a report zip whose inventory file names <Case>, as not named as a run names one' -ForEach @(
        @{ Case = 'no report name'; Entry = 'Inventory_{0}.json' }
        @{ Case = 'an empty report name'; Entry = 'Inventory__{0}.json' }
        @{ Case = 'a report name holding a /'; Entry = 'Inventory_Acme/Corp_{0}.json' }
        @{ Case = 'a report name holding a \'; Entry = 'Inventory_Acme\Corp_{0}.json' }
        @{ Case = 'a report name holding a :'; Entry = 'Inventory_Acme:Corp_{0}.json' }
        @{ Case = 'a report name holding a tab'; Entry = "Inventory_Acme`tCorp_{0}.json" }
        @{ Case = 'a report name holding a delete character'; Entry = "Inventory_Acme$([char]0x7F)Corp_{0}.json" }
        @{ Case = 'a report name holding a *'; Entry = 'Inventory_Acme*Corp_{0}.json' }
        @{ Case = 'a report name holding a ?'; Entry = 'Inventory_Acme?Corp_{0}.json' }
        @{ Case = 'a report name holding a double quote'; Entry = 'Inventory_Acme"Corp_{0}.json' }
        @{ Case = 'a report name holding a less-than sign'; Entry = 'Inventory_Acme<Corp_{0}.json' }
        @{ Case = 'a report name holding a greater-than sign'; Entry = 'Inventory_Acme>Corp_{0}.json' }
        @{ Case = 'a report name holding a |'; Entry = 'Inventory_Acme|Corp_{0}.json' }
        @{ Case = 'a stamp a run does not write'; Entry = 'Inventory_CompanyName_2026-12-22.json' }
    ) {
        $Copy = Join-Path $script:Work ([guid]::NewGuid().ToString('N') + '.zip')
        Copy-Item -LiteralPath $script:PlainNamed.ZipPath -Destination $Copy
        $Archive = [System.IO.Compression.ZipFile]::Open($Copy, 'Update')
        try
        {
            $Inv = @($Archive.Entries | Where-Object { $_.Name -like 'Inventory_*' })[0]
            $R = [IO.StreamReader]::new($Inv.Open()); $Text = $R.ReadToEnd(); $R.Dispose()
            $Inv.Delete()
            $E = $Archive.CreateEntry(($Entry -f $script:Stamp)); $W = [IO.StreamWriter]::new($E.Open()); $W.Write($Text); $W.Dispose()
        }
        finally { $Archive.Dispose() }
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $Run = script:Invoke-Protect -Path $Copy -Out $Out
        $Run.ExitCode | Should -Be 1 -Because ($Run.Text -join ' | ')
        ($Run.Text -join "`n") | Should -Match 'The report''s inventory file is not named as a run names one'
        Test-Path -LiteralPath $Out | Should -BeFalse
    }

    It 'refuses a folder whose report zip is not named ResourcesReport_<stamp>.zip, as the wrapper names each (<Case>)' -ForEach @(
        @{ Case = 'another name after ResourcesReport_'; NewName = 'ResourcesReport_Old'; Says = 'A report zip is not named as a run names one (ResourcesReport_<stamp>.zip)' }
        @{ Case = 'a name of its own'; NewName = 'CompanyName'; Says = 'No ResourcesReport_*.zip report was found in -Path' }
    ) {
        $Folder = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $Folder | Out-Null
        $Zip = if ($NewName -ceq $script:Name) { $script:PlainNamed.ZipPath } else { & $script:Renamed $NewName }
        Copy-Item -LiteralPath $Zip -Destination (Join-Path $Folder ('{0}_{1}.zip' -f $NewName, $script:Stamp))
        $Out = Join-Path $script:Work ([guid]::NewGuid().ToString('N'))
        $Run = script:Invoke-Protect -Path $Folder -Out $Out
        $Run.ExitCode | Should -Be 1 -Because ($Run.Text -join ' | ')
        ($Run.Text -join "`n") | Should -Match ([regex]::Escape($Says))
        Test-Path -LiteralPath $Out | Should -BeFalse
    }
}
