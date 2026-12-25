#Requires -Version 7.0
# =============================================================================
# ConsumptionRowLoop.Tests.ps1
#
# The billing row loop (GetResorceConsumption in ResourceInventory.ps1)
# builds each row and its JSON column as object literals. The Consumption CSV
# it writes must stay byte for byte what the earlier loop (Add-Member per
# column) wrote. Two checks, on the same made-up pages:
# 1. The current function and the earlier one (Helpers/ConsumptionRowLoop.Base.ps1,
#    a frozen copy) are both run, and their CSV files must be the same bytes:
#    plain, under -Obfuscate and with -ResourceGroup, on a 3-page answer and on
#    pages with one row, no row, or no row list at all.
# 2. The 3-page CSV must also have the SHA-256 values below, which were taken
#    from the earlier loop. They may only be taken again from the earlier loop
#    (RDA_CONSUMPTION_TEST_SOURCE pointing at a ResourceInventory.ps1 that has
#    it, with RDA_CONSUMPTION_TEST_PRINT set), never from the current one.
# Under -Obfuscate the run's free-text dictionary is made, as a run makes it,
# so a reservation cell holds its free-text token; the earlier loop wrote
# 'obfuscated' there. Both checks put that word back in those cells only, and
# a test of its own checks the tokens.
# The hash is of the raw file bytes, with the platform's line end (Export-Csv
# writes [Environment]::NewLine) made LF so one value fits every platform; a
# line end other than the platform's fails the test.
# The current function writes two more columns, Tags and DeploymentSku, which
# only Marketplace rows fill (Get-MarketplaceConsumptionRows, mocked here to
# return none). Each test checks that they end every line, empty on each usage
# row, and takes them off before the compare and the hash.
#
# Offline: Azure is replaced by Pester mocks and made-up pages
# (Helpers/ConsumptionTestPages.ps1). Placeholder ids and generic names only.
# =============================================================================

BeforeAll {
    $script:RepoRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path $script:RepoRoot 'Functions/Common.Functions.ps1')
    # The Marketplace helpers the loop calls for each subscription.
    . (Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/ConsumptionTestPages.ps1')
    . (Join-Path $PSScriptRoot 'Helpers/ConsumptionRowLoop.Base.ps1')

    # The billing phase function, from this tree or (to take the expected
    # values from another build) from the file RDA_CONSUMPTION_TEST_SOURCE names.
    $Source = if ($env:RDA_CONSUMPTION_TEST_SOURCE) { $env:RDA_CONSUMPTION_TEST_SOURCE } else { Join-Path $script:RepoRoot 'ResourceInventory.ps1' }
    $Tokens = $null
    $Errors = $null
    $Ast = [System.Management.Automation.Language.Parser]::ParseFile($Source, [ref]$Tokens, [ref]$Errors)
    $Fn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'GetResorceConsumption' }, $true))
    if ($Fn.Count -ne 1) { throw 'GetResorceConsumption was not found.' }
    . ([scriptblock]::Create($Fn[0].Extent.Text))
    # Get-ReportFolderName, which the lifted function calls for the folder name
    # (an older source file may not have it).
    $Helper = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Get-ReportFolderName' }, $true))
    if ($Helper.Count -eq 1) { . ([scriptblock]::Create($Helper[0].Extent.Text)) }
    # The row masking the loop calls (a build from before it was its own function has none).
    $RowFn = @($Ast.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -eq 'Protect-RdaUsageRow' }, $true))
    if ($RowFn.Count -eq 1) { . ([scriptblock]::Create($RowFn[0].Extent.Text)) }
    # The free-text masking the row masking calls for a reservation, as the run
    # loads it (Functions/ResourceInventory.Functions.ps1).
    $FnAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:RepoRoot 'Functions/ResourceInventory.Functions.ps1'), [ref]$null, [ref]$null)
    $FreeTextFn = @($FnAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $N.Name -in @('Global:Protect-FreeTextValue', 'Protect-FreeTextValue') }, $true))
    if ($FreeTextFn.Count -ne 1) { throw 'Protect-FreeTextValue was not found.' }
    . ([scriptblock]::Create($FreeTextFn[0].Extent.Text))
    $script:TokenShape = '^(prod|nonprod)_[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

    function Get-UsageAggregates { param($ReportedStartTime, $ReportedEndTime, $AggregationGranularity, $ShowDetails, $ContinuationToken) }
    function Set-AzContext { param($Subscription, $Context, $Scope) }
    function Get-AzContext { param() }
    function Get-ObfuscatedResourceId { param($ResourceId) }
    function Test-DataPlaneAuthReady { param($Phase) $true }

    $script:Rows = New-ConsumptionTestRows
    # Row 402 is in resource group rg-one and has a resource URI, so a one-row
    # page of it takes the row replace and the -ResourceGroup keep. Its URI is
    # also on earlier rows, so the -Obfuscate runs find it in the dictionary
    # they preload; $script:MissRow is the row whose URI they never preload.
    $script:OneRow = $script:Rows[402]
    $script:MissUri = '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Compute/virtualMachines/VM-ONLY-HERE'
    $script:MissRow = $script:Rows[402].PSObject.Copy()
    $script:MissRow.InstanceData = $script:Rows[402].InstanceData -replace '"resourceUri":"[^"]+"', ('"resourceUri":"{0}"' -f $script:MissUri)
    # Rows whose values take the loop's less common branches: dates that are
    # text or missing, and 'Microsoft.Resources' or additionalInfo that is an
    # array, text or holds a nested object.
    $Odd = { param($Instance, $Start, $End) $R = $script:Rows[402].PSObject.Copy(); $R.InstanceData = $Instance; $R.UsageStartTime = $Start; $R.UsageEndTime = $End; $R }
    $Uri = '/subscriptions/sub-a/resourceGroups/rg-one/providers/Microsoft.Compute/disks/DISK-ODD'
    $script:OddRows = @(
        (& $Odd $script:Rows[402].InstanceData '10/1/2026 12:00:00 AM' $null)
        (& $Odd ('{{"Microsoft.Resources":[{{"resourceUri":"{0}","location":"westeurope"}},{{"resourceUri":"{0}-2","location":"eastus"}}]}}' -f $Uri) $script:Rows[402].UsageStartTime $script:Rows[402].UsageEndTime)
        (& $Odd '{"Microsoft.Resources":"just text"}' $script:Rows[402].UsageStartTime $script:Rows[402].UsageEndTime)
        (& $Odd ('{{"Microsoft.Resources":{{"resourceUri":"{0}","location":"westeurope","additionalInfo":[{{"ImageType":"a"}},{{"ImageType":"b"}}]}}}}' -f $Uri) $script:Rows[402].UsageStartTime $script:Rows[402].UsageEndTime)
        (& $Odd ('{{"Microsoft.Resources":{{"resourceUri":"{0}","location":"westeurope","additionalInfo":"text info"}}}}' -f $Uri) $script:Rows[402].UsageStartTime $script:Rows[402].UsageEndTime)
        (& $Odd ('{{"Microsoft.Resources":{{"resourceUri":"{0}","location":"westeurope","additionalInfo":{{"ImageType":{{"Publisher":"p","Offer":"o"}},"vCores":2}}}}}}' -f $Uri) $script:Rows[402].UsageStartTime $script:Rows[402].UsageEndTime)
    )
    $script:Window = [pscustomobject]@{ Start = [datetime]'2026-10-01'; End = [datetime]'2026-11-01' }

    # Runs one billing phase function for one subscription on $script:Pages
    # (fresh rows each run: the phase changes the rows it is given). Returns
    # the CSV's raw bytes, their SHA-256 (platform line end made LF), the row
    # count, whether every line end is the platform's, and the text.
    function script:Invoke-Phase
    {
        param([string]$Mode = 'Plain', [switch]$Base, [object[]]$Rows = $script:Rows, [int]$PageSize = 1000, [scriptblock]$Shape)
        $script:Pages = New-ConsumptionTestPages -Rows $Rows -PageSize $PageSize
        if ($null -ne $Shape) { $script:Pages = & $Shape $script:Pages }
        $Global:Subscriptions = @([pscustomobject]@{ Id = 'sub-a'; Name = 'Alpha' })
        $Global:ConsumptionFileCsv = Join-Path $TestDrive ('consumption-{0}.csv' -f [guid]::NewGuid().ToString('N').Substring(0, 8))
        $Global:ConsumptionRecordCount = $null
        $Global:ConsumptionFailedSubs = $null
        $script:SubscriptionID = 'sub-a'
        $script:ConsumptionWindow = $script:Window
        $script:ResourceGroup = if ($Mode -eq 'ResourceGroup') { 'rg-one' } else { $null }
        $script:Obfuscate = [switch]($Mode -eq 'Obfuscate')
        # A -Obfuscate run always makes the free-text dictionary (ResourceInventory.ps1
        # sets it to $null, then to a new one under -Obfuscate).
        $Global:FreeTextDictionary = if ($Mode -eq 'Obfuscate') { New-Object 'System.Collections.Generic.Dictionary[string,string]' } else { $null }
        $script:ResourceIdDictionary = @{}
        if ($Mode -eq 'Obfuscate')
        {
            # Half the resources as the inventory masked them, the rest masked by the phase.
            foreach ($R in $Rows | Select-Object -First 400) { if ($R.InstanceData -match '"resourceUri":"([^"]+)"') { $script:ResourceIdDictionary[$Matches[1].ToLowerInvariant()] = '/subscriptions/prod_s1/resourcegroups/prod_r1/providers/microsoft.compute/virtualmachines/prod_' + $Matches[1].Length } }
        }
        if ($Base) { GetResorceConsumptionBase } else { GetResorceConsumption }
        $Bytes = [byte[]]::new(0)
        $Written = Test-Path -LiteralPath $Global:ConsumptionFileCsv
        if ($Written) { $Bytes = [System.IO.File]::ReadAllBytes($Global:ConsumptionFileCsv) }
        $Text = [System.Text.Encoding]::UTF8.GetString($Bytes)
        $NewLine = [Environment]::NewLine
        # Every line end is the platform's: no lone CR or LF of another kind.
        $LineEndsOk = ($NewLine -eq "`n" -and -not $Text.Contains("`r")) -or ($NewLine -eq "`r`n" -and -not ($Text -replace "`r`n", '').Contains("`n") -and -not ($Text -replace "`r`n", '').Contains("`r"))
        # The two Marketplace columns: the header names them last and every usage row
        # ends with them empty (two bare cells). They are taken off, so the bytes
        # left are the 15 columns the frozen loop wrote.
        $NewColumnsOk = $true
        if (-not $Base -and $Text.Length -gt 0)
        {
            $Lines = @($Text -split [regex]::Escape($NewLine))
            for ($i = 0; $i -lt $Lines.Count; $i++)
            {
                if ($i -eq $Lines.Count - 1 -and $Lines[$i] -eq '') { continue }
                $Suffix = if ($i -eq 0) { ',"Tags","DeploymentSku"' } else { ',,' }
                if (-not $Lines[$i].EndsWith($Suffix, [System.StringComparison]::Ordinal)) { $NewColumnsOk = $false; continue }
                $Lines[$i] = $Lines[$i].Substring(0, $Lines[$i].Length - $Suffix.Length)
            }
            $Text = $Lines -join $NewLine
            $Bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        }
        # A reservation cell of a -Obfuscate run holds the run's free-text token,
        # where the frozen loop wrote 'obfuscated'. The Frozen values put that
        # word back in those cells only, so every other byte is held to the
        # frozen loop's; the tests check the tokens on their own. They are taken
        # from the 15 columns, so the frozen bytes and the hash are the frozen loop's.
        $FreeText = @{}
        $FrozenText = $Text
        if ($null -ne $Global:FreeTextDictionary)
        {
            foreach ($Real in $Global:FreeTextDictionary.Keys) { $FreeText[$Real] = $Global:FreeTextDictionary[$Real] }
            foreach ($Token in $FreeText.Values) { $FrozenText = $FrozenText.Replace(('"{0}"' -f $Token), '"obfuscated"') }
        }
        # The comma keeps an empty array an array (an answer with no rows writes no bytes).
        $FrozenBytes = if ($Bytes.Count -eq 0) { , $Bytes } else { , [System.Text.Encoding]::UTF8.GetBytes($FrozenText) }
        $Lf = if ($NewLine -eq "`n") { $Text } else { $Text.Replace($NewLine, "`n") }
        $FrozenLf = if ($NewLine -eq "`n") { $FrozenText } else { $FrozenText.Replace($NewLine, "`n") }
        $Hasher = [System.Security.Cryptography.SHA256]::Create()
        $Hash = [System.BitConverter]::ToString($Hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($FrozenLf))).Replace('-', '')
        $Hasher.Dispose()
        $Lines = if ($Lf.Length -eq 0) { @() } else { @($Lf.TrimEnd("`n") -split "`n") }
        [pscustomobject]@{
            Bytes       = $Bytes
            FrozenBytes = $FrozenBytes
            FreeText    = $FreeText
            Text        = $Lf
            Hash        = $Hash
            Rows        = [math]::Max(0, $Lines.Count - 1)
            LineEndsOk  = $LineEndsOk
            NewColumnsOk = $NewColumnsOk
            Bom         = ($Bytes.Count -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF)
            Written     = $Written
            FailedSubs  = @($Global:ConsumptionFailedSubs).Count
            RecordCount = $Global:ConsumptionRecordCount
        }
    }
}

AfterAll {
    # A later file in the same session must not find a -Obfuscate free-text dictionary.
    Remove-Variable -Name 'FreeTextDictionary' -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Billing row loop: the Consumption CSV byte for byte' {
    BeforeEach {
        $script:SavedCulture = [System.Threading.Thread]::CurrentThread.CurrentCulture
        $script:SavedUICulture = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        Mock Write-Log { }
        Mock Set-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = $Subscription } } }
        Mock Get-AzContext { [pscustomobject]@{ Subscription = [pscustomobject]@{ Id = 'sub-a' } } }
        Mock Get-UsageAggregates {
            $Index = if ([string]::IsNullOrEmpty($ContinuationToken)) { 0 } else { [int]($ContinuationToken -replace '^page-', '') - 1 }
            $script:Pages[$Index]
        }
        Mock Get-ObfuscatedResourceId { if ([string]::IsNullOrEmpty($ResourceId)) { '' } else { '/subscriptions/prod_s2/resourcegroups/prod_r2/providers/masked/prod_' + $ResourceId.Length } }
        # No Marketplace usage: the pages are the only rows.
        Mock Get-MarketplaceConsumptionRows { , [System.Collections.Generic.List[object]]::new() }
    }

    AfterEach {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $script:SavedCulture
        [System.Threading.Thread]::CurrentThread.CurrentUICulture = $script:SavedUICulture
    }

    # SHA-256 the Add-Member loop's CSV has on the 3-page answer (2,437 rows).
    It 'writes the bytes the Add-Member loop wrote, <Mode>' -ForEach @(
        @{ Mode = 'Plain'; Rows = 2412; Hash = '445993E63BFB4C08C25B64213F0882E239218DFA96479361C4B0493FD7BB960C' }
        @{ Mode = 'Obfuscate'; Rows = 2412; Hash = 'EB674CDD4D95401E978E40F910ECC35BCE47933616C4C78D7E58A0451DC7FE1A' }
        @{ Mode = 'ResourceGroup'; Rows = 738; Hash = '0F2A0DCBEA315C71EC4F30D9A361CF329CEF8B015FA77AAC399A0A1F1E57E61A' }
    ) {
        $Run = Invoke-Phase -Mode $Mode
        if ($env:RDA_CONSUMPTION_TEST_PRINT) { Write-Information -InformationAction Continue ('EXPECTED {0} Rows={1} Hash={2} Bom={3}' -f $Mode, $Run.Rows, $Run.Hash, $Run.Bom) }
        $Run.Rows | Should -Be $Rows
        $Run.Hash | Should -Be $Hash
        $Run.LineEndsOk | Should -BeTrue
        # A source that the values are taken from again has no Marketplace columns.
        if (-not $env:RDA_CONSUMPTION_TEST_SOURCE) { $Run.NewColumnsOk | Should -BeTrue }
    }

    It 'writes the same bytes as the frozen Add-Member loop, <Mode>, <Case>' -ForEach @(
        foreach ($Mode in 'Plain', 'Obfuscate', 'ResourceGroup')
        {
            @{ Mode = $Mode; Case = '3 pages of up to 1,000 rows'; Count = 2437; PageSize = 1000; Shape = $null; Pick = $null }
            @{ Mode = $Mode; Case = 'a last page of one row (row 402)'; Count = 0; PageSize = 1000; Shape = $null; Pick = { @($script:Rows | Select-Object -First 2000) + @($script:OneRow) } }
            @{ Mode = $Mode; Case = 'a single page of one row (row 402)'; Count = 0; PageSize = 1000; Shape = $null; Pick = { @($script:OneRow) } }
            @{ Mode = $Mode; Case = 'rows with text or missing dates, and Microsoft.Resources or additionalInfo as an array, text or nested object'; Count = 0; PageSize = 1000; Shape = $null; Pick = { $script:OddRows } }
            @{ Mode = $Mode; Case = 'each of those odd rows on a page of its own'; Count = 0; PageSize = 1; Shape = $null; Pick = { $script:OddRows } }
            @{ Mode = $Mode; Case = 'an empty page between two pages'; Count = 1500; PageSize = 1000; Pick = $null; Shape = {
                    param($Pages)
                    @($Pages[0], [pscustomobject]@{ UsageAggregations = @(); ContinuationToken = 'page-3' }, [pscustomobject]@{ UsageAggregations = $Pages[1].UsageAggregations; ContinuationToken = $null })
                }
            }
            @{ Mode = $Mode; Case = 'a page with no row list after a page'; Count = 1500; PageSize = 1000; Pick = $null; Shape = {
                    param($Pages)
                    @([pscustomobject]@{ UsageAggregations = $Pages[0].UsageAggregations; ContinuationToken = 'page-2' }, [pscustomobject]@{ UsageAggregations = $null; ContinuationToken = $null })
                }
            }
            @{ Mode = $Mode; Case = 'an answer with no rows'; Count = 1; PageSize = 1000; Pick = $null; Shape = { param($Pages) @([pscustomobject]@{ UsageAggregations = @(); ContinuationToken = $null }) } }
        }
    ) {
        $Rows = if ($null -ne $Pick) { @(& $Pick) } else { @($script:Rows | Select-Object -First $Count) }
        $Old = Invoke-Phase -Mode $Mode -Base -Rows $Rows -PageSize $PageSize -Shape $Shape
        $New = Invoke-Phase -Mode $Mode -Rows $Rows -PageSize $PageSize -Shape $Shape
        $New.NewColumnsOk | Should -BeTrue
        [System.Convert]::ToBase64String($New.FrozenBytes) | Should -BeExactly ([System.Convert]::ToBase64String($Old.Bytes))
        $New.RecordCount | Should -Be $Old.RecordCount
        $New.FailedSubs | Should -Be $Old.FailedSubs
        $New.FailedSubs | Should -Be 0
        $New.Written | Should -Be $Old.Written
        # An answer with no rows leaves an empty file (Export-CsvRow on no input), in both loops.
        if ($Case -eq 'an answer with no rows') { $New.Bytes.Count | Should -Be 0 } else { $New.RecordCount | Should -BeGreaterThan 0 }
        # No page shape adds a row of its own (a page with no row list writes
        # nothing): every data row has its meter id.
        @($New.Text | ConvertFrom-Csv | Where-Object { [string]::IsNullOrEmpty($_.MeterId) }).Count | Should -Be 0
    }

    It 'masks a resource the preloaded dictionary does not hold, the same as the frozen loop, under -Obfuscate' {
        $Rows = @($script:Rows | Select-Object -First 2000) + @($script:MissRow)
        @($Rows | Where-Object { $_.InstanceData -like ('*{0}*' -f $script:MissUri) }).Count | Should -Be 1
        $Old = Invoke-Phase -Mode Obfuscate -Base -Rows $Rows
        $New = Invoke-Phase -Mode Obfuscate -Rows $Rows
        $New.NewColumnsOk | Should -BeTrue
        [System.Convert]::ToBase64String($New.FrozenBytes) | Should -BeExactly ([System.Convert]::ToBase64String($Old.Bytes))
        Should -Invoke Get-ObfuscatedResourceId -ParameterFilter { $ResourceId -eq $script:MissUri.ToLowerInvariant() } -Times 2 -Exactly
        $Masked = '/subscriptions/prod_s2/resourcegroups/prod_r2/providers/masked/prod_' + $script:MissUri.Length
        $Last = @($New.Text | ConvertFrom-Csv)[-1]
        $Last.ResourceId | Should -Be $Masked
        $Last.InstanceData | Should -BeLike ('*"resourceUri":"{0}"*' -f $Masked)
        $New.Text | Should -Not -Match 'vm-only-here'
        $script:ResourceIdDictionary[$script:MissUri.ToLowerInvariant()] | Should -Be $Masked
    }

    # A wait for the disk each page would slow a large bill: the run asks for it once, after its last page.
    It 'writes each page with no wait for the disk' {
        # A function of that name runs in place of the writer for the phase, and
        # keeps, for each call, whether it named the switch.
        $script:CsvCalls = [System.Collections.Generic.List[bool]]::new()
        $Writer = (Get-Item -Path function:Export-CsvRow).ScriptBlock
        Set-Item -Path function:Export-CsvRow -Value {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline = $true)][object]$InputObject, [string]$LiteralPath, [switch]$ToDisk)
            begin { $script:CsvCalls.Add($PSBoundParameters.ContainsKey('ToDisk')) }
            process { }
        }
        try { $Run = Invoke-Phase -Mode Plain }
        finally { Set-Item -Path function:Export-CsvRow -Value $Writer }
        $Run.FailedSubs | Should -Be 0
        $script:CsvCalls | Should -HaveCount 3
        @($script:CsvCalls | Where-Object { $_ }) | Should -HaveCount 0
    }

    It 'covers a row with no additionalInfo, a reservation row and a row of another resource group' {
        $Run = Invoke-Phase -Mode Plain
        $Run.Text | Should -Match ([regex]::Escape('"additionalInfo"":{""ConsumptionMeter"":"""",""ImageType"":"""",""AHB"":"""",""vCores"":0'))
        $Run.Text | Should -Match 'reservationorders/order-1/reservations/res-1'
        $Run.Text | Should -Match '"res-1","order-1"'
        $Run.Text | Should -Match 'resourcegroups/rg-two/'
        (Invoke-Phase -Mode ResourceGroup).Text | Should -Not -Match 'resourcegroups/rg-two/'
    }

    It 'gives a reservation and its order their free-text tokens under -Obfuscate, as a run does' {
        $Run = Invoke-Phase -Mode Obfuscate
        @($Run.FreeText.Keys | Sort-Object) | Should -Be @('order-1', 'res-1')
        $Run.FreeText['res-1'] | Should -Match $script:TokenShape
        $Run.FreeText['order-1'] | Should -Match $script:TokenShape
        $Run.Text | Should -Match ('"{0}","{1}"' -f $Run.FreeText['res-1'], $Run.FreeText['order-1'])
        $Run.Text | Should -Not -Match '"obfuscated"'
        $Run.Text | Should -Not -Match 'res-1|order-1'
    }
}
